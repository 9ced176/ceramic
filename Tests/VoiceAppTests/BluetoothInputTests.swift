import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized)
struct BluetoothInputTests {
    private func stamp(_ position: Double, host: Double? = nil) -> AudioTimeStamp {
        var value = AudioTimeStamp()
        value.mSampleTime = position
        value.mFlags = .sampleTimeValid
        if let host {
            value.mFlags.insert(.hostTimeValid)
            value.mHostTime = AudioConvertNanosToHostTime(UInt64(host * 1e9))
        }
        return value
    }

    @Test func onlyBluetoothInputsUseTheHeadsetQueue() {
        #expect(MicrophoneDevice.bluetooth(kAudioDeviceTransportTypeBluetooth))
        #expect(MicrophoneDevice.bluetooth(kAudioDeviceTransportTypeBluetoothLE))
        for transport in [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
                          kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeUnknown] {
            #expect(!MicrophoneDevice.bluetooth(transport))
        }
    }

    @Test func continuousBuffersSurvivePlaybackChangesAndKeepCaptureTime() async {
        let stream = HeadsetStream()
        let base = Timebase.now
        for i in 0..<100 {
            let start = base + Double(i) / 50
            stream.push(Array(repeating: Float(i), count: 320), stamp: stamp(Double(i * 320), host: start),
                        now: start + 0.09)
            if i == 5 {
                // The playback route can change ~100 ms after the mic opens.
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: self)
                stream.check(selected: true, now: start + 0.10)
            }
        }
        stream.finish()
        stream.check(selected: false)
        stream.push([0], stamp: stamp(0))
        var count = 0
        for await packet in stream.packets {
            guard case .samples(let samples, let end, let health) = packet else {
                Issue.record("Uninterrupted audio was rejected")
                return
            }
            #expect(health?.intact == true)
            #expect(samples.count == 320 && samples.first == Float(count))
            #expect(abs(end - (base + Double(count + 1) / 50)) < 0.0001)
            count += 1
        }
        #expect(count == 100)
    }

    @Test func missingDuplicatedStalledOrReplacedAudioInvalidatesQueuedSpeech() async {
        for fault in ["gap", "overlap", "invalid", "drop", "stall", "changed", "delayed", "unstamped gap"] {
            let stream = HeadsetStream(capacity: fault == "drop" ? 1 : 10)
            let now = Timebase.now
            stream.push([0, 0], stamp: stamp(100), now: now)
            switch fault {
            case "gap": stream.push([0], stamp: stamp(103))
            case "overlap": stream.push([0], stamp: stamp(101))
            case "invalid": stream.push([0], stamp: stamp(.nan))
            case "drop": stream.push([0], stamp: stamp(102))
            case "stall": stream.check(selected: true, now: now + 3.1)
            case "changed": stream.check(selected: false)
            case "delayed": stream.push([0], stamp: stamp(102, host: now - 4), now: now)
            default:
                stream.push([0], stamp: AudioTimeStamp())
                stream.push([0], stamp: stamp(104))
            }
            #expect(!stream.active, "\(fault)")
            stream.finish()
            var sawFault = false
            for await packet in stream.packets {
                switch packet {
                case .samples(_, _, let health): #expect(health?.intact == false, "\(fault)")
                case .unavailable: sawFault = true
                }
            }
            // A saturated queue may have room only for the invalidated buffer.
            #expect(sawFault || fault == "drop")
        }
    }

    @Test func failureBeforeFirstBufferAndLateCallbacksAreIsolated() async {
        let old = HeadsetStream()
        old.check(selected: false)
        old.finish()
        let fresh = HeadsetStream()
        old.push([1], stamp: stamp(0))
        fresh.push([1], stamp: AudioTimeStamp())
        fresh.finish()
        var faults = 0
        for await packet in old.packets {
            if case .unavailable = packet { faults += 1 } else { Issue.record("Late audio") }
        }
        #expect(faults == 1)
        var received = 0
        for await packet in fresh.packets {
            if case .samples(_, _, let health) = packet, health?.intact == true { received += 1 }
        }
        #expect(received == 1)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func headsetInputAcrossHoldsCommandsAndInterruptedConversations() async throws {
        let r = AudioRig(folder: URL(fileURLWithPath: try #require(AudioLoopTests.folder)))
        var current: HeadsetStream?
        r.io.start = {
            let stream = HeadsetStream()
            current = stream
            return stream.packets
        }
        r.io.stop = { current?.finish() }
        defer { r.model.shutdown() }
        func feed(_ file: String, endpoint: Bool = false) throws {
            let stream = try #require(current)
            var samples = try r.samples(file)
            if endpoint {
                samples = Array(repeating: 0, count: 5_000) + samples + Array(repeating: 0, count: 24_000)
            }
            for i in stride(from: 0, to: samples.count, by: 320) {
                stream.push(Array(samples[i..<min(i + 320, samples.count)]), stamp: stamp(Double(i)))
            }
        }
        func settled() async throws {
            try await r.settle({ !r.model.busy && r.model.mode == nil }, "headset session did not settle")
        }
        for _ in 0..<2 {
            r.model.handle(.start(.hold))
            try feed("literal")
            r.model.handle(.finish)
            try await settled()
        }
        #expect(r.inserts.map(\.folded) == ["send, delete, stop.", "send, delete, stop."])
        #expect(r.h.screen.ran.isEmpty)
        r.field = .other
        for gesture in [SpokenGesture.hold, .doubleTap] {
            r.model.handle(.start(gesture))
            try feed("open")
            current?.check(selected: false)
            try await settled()
            #expect(r.model.feedback?.kind == .failure && r.model.approval == nil)
            #expect(r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty)
        }
        r.model.handle(.start(.hold))
        try feed("open")
        r.model.handle(.finish)
        try await settled()
        #expect(r.h.screen.ran == [.open("T3")])
        #expect(r.inserts.count == 2 && !r.model.capturing)

        // A review after a hold opens a separate response stream. A spoken
        // cancellation should close that stream without executing the action.
        let previous = current
        try await ResponseWindowTests().start(r)
        try #require(r.model.listeningForAnswer && r.model.approval != nil && current !== previous)
        try await Task.sleep(for: .milliseconds(350))
        try feed("cancel", endpoint: true)
        try await settled()
        #expect(current?.active == false && r.model.approval == nil)
        #expect(r.model.feedback?.title == "Cancelled.")
        #expect(r.h.screen.ran == [.open("T3")] && r.h.planner.requests.isEmpty)
    }
}

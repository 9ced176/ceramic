import AudioToolbox
import CoreAudio
import Foundation

/// Read the system's choice without changing either default device.
enum MicrophoneDevice {
    private static func read<T>(_ property: AudioObjectPropertySelector, from object: AudioObjectID,
                                into value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: property, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!) == noErr &&
                size == bytes.count
        }
    }

    static var current: AudioDeviceID {
        var device = AudioDeviceID(kAudioObjectUnknown)
        guard read(kAudioHardwarePropertyDefaultInputDevice, from: AudioObjectID(kAudioObjectSystemObject),
                   into: &device) else { return kAudioObjectUnknown }
        return device
    }

    static func bluetooth(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func selectedHeadset() throws -> (AudioDeviceID, CFString)? {
        let device = current
        var transport: UInt32 = 0
        guard device != kAudioObjectUnknown,
              read(kAudioDevicePropertyTransportType, from: device, into: &transport),
              bluetooth(transport) else { return nil }
        var uid: Unmanaged<CFString>?
        guard read(kAudioDevicePropertyDeviceUID, from: device, into: &uid), let uid else {
            throw MacIssue("The Bluetooth microphone isn’t ready. Check the input in Sound settings.")
        }
        return (device, uid.takeRetainedValue())
    }

    static func available(_ device: AudioDeviceID) -> Bool {
        var alive: UInt32 = 0
        return current == device && read(kAudioDevicePropertyDeviceIsAlive, from: device, into: &alive) && alive != 0
    }
}

/// Serialized on the input queue. A missing buffer invalidates *all* audio
/// from that session, including samples waiting for the speech decoder.
final class HeadsetStream {
    let packets: AsyncStream<MicInput.Packet>
    private let sink: AsyncStream<MicInput.Packet>.Continuation
    private let health = CaptureHealth()
    private var nextSample: Double?
    private(set) var active = true
    private var lastAudio = Timebase.now
    private static let stallLimit: Double = 3

    init(capacity: Int = 2048) {
        (packets, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    }

    func push(_ samples: [Float], stamp: AudioTimeStamp, now: Double = Timebase.now) {
        guard active, !samples.isEmpty else { return }
        // A delayed callback must not make speech from before an approval
        // prompt look like a fresh response. Host time shares Timebase's clock.
        var end = now
        if stamp.mFlags.contains(.hostTimeValid), stamp.mHostTime != 0 {
            let start = Double(AudioConvertHostTimeToNanos(stamp.mHostTime)) / 1e9
            end = min(now, start + Double(samples.count) / Double(Recording.rate))
        }
        guard now - end <= Self.stallLimit, now - lastAudio <= Self.stallLimit else {
            fail()
            return
        }
        if stamp.mFlags.contains(.sampleTimeValid) {
            let position = stamp.mSampleTime
            guard position.isFinite, nextSample.map({ abs(position - $0) < 0.5 }) ?? true else {
                fail()
                return
            }
            nextSample = position
        }
        nextSample? += Double(samples.count)
        lastAudio = now
        guard case .enqueued = sink.yield(.samples(samples, endingAt: end, health: health)) else {
            fail()
            return
        }
    }

    func check(selected: Bool, now: Double = Timebase.now) {
        if !selected || now - lastAudio > Self.stallLimit { fail() }
    }

    func fail() {
        guard active else { return }
        health.failed()
        sink.yield(.unavailable)
        finish()
    }

    func finish() {
        guard active else { return }
        active = false
        sink.finish()
    }
}

/// Opening the AirPods microphone switches the playback profile. AVAudioEngine
/// stops the whole graph on that change. A device-bound input queue has no
/// playback graph, and Core Audio converts directly to the recognizer's PCM.
final class BluetoothInput {
    private let callbacks = DispatchQueue(label: "Ceramic.BluetoothInput", qos: .userInitiated)
    private let stream = HeadsetStream()
    private var queue: AudioQueueRef?
    private var watchdog: DispatchSourceTimer?
    private let device: AudioDeviceID

    init(device: AudioDeviceID) { self.device = device }

    func start(uid: CFString) throws -> AsyncStream<MicInput.Packet> {
        let bytes = UInt32(MemoryLayout<Float>.stride)
        var format = AudioStreamBasicDescription(mSampleRate: Double(Recording.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: bytes, mFramesPerPacket: 1,
            mBytesPerFrame: bytes, mChannelsPerFrame: 1, mBitsPerChannel: bytes * 8, mReserved: 0)
        let stream = self.stream
        var input: AudioQueueRef?
        let status = AudioQueueNewInputWithDispatchQueue(&input, &format, 0, callbacks) { queue, buffer, stamp, _, _ in
            guard stream.active else { return }
            let data = buffer.pointee
            let size = data.mAudioDataByteSize
            guard size <= data.mAudioDataBytesCapacity, size % bytes == 0 else { stream.fail(); return }
            if size > 0 {
                let pcm = UnsafeBufferPointer(start: data.mAudioData.assumingMemoryBound(to: Float.self),
                                              count: Int(size / bytes))
                stream.push(Array(pcm), stamp: stamp.pointee)
            }
            if stream.active && AudioQueueEnqueueBuffer(queue, buffer, 0, nil) != noErr { stream.fail() }
        }
        let unavailable = MacIssue("Couldn’t start the Bluetooth microphone. Check the input in Sound settings.")
        guard status == noErr, let input else { throw unavailable }
        queue = input
        let selected = withUnsafePointer(to: uid) {
            AudioQueueSetProperty(input, kAudioQueueProperty_CurrentDevice, $0, UInt32(MemoryLayout<CFString>.size))
        }
        guard selected == noErr else { throw unavailable }
        // 20 ms per buffer at 16 kHz. Avoid losing the end of a short hold.
        for _ in 0..<12 {
            var buffer: AudioQueueBufferRef?
            guard AudioQueueAllocateBuffer(input, UInt32(Recording.rate / 50) * bytes, &buffer) == noErr,
                  let buffer, AudioQueueEnqueueBuffer(input, buffer, 0, nil) == noErr else { throw unavailable }
        }
        guard MicrophoneDevice.available(device), AudioQueueStart(input, nil) == noErr else { throw unavailable }
        let monitor = DispatchSource.makeTimerSource(queue: callbacks)
        monitor.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
        monitor.setEventHandler { [device] in
            stream.check(selected: MicrophoneDevice.available(device))
        }
        watchdog = monitor
        monitor.resume()
        return stream.packets
    }

    func stop() {
        guard let queue else { return }
        self.queue = nil
        watchdog?.cancel()
        watchdog = nil
        callbacks.sync {
            stream.check(selected: MicrophoneDevice.available(device))
            stream.finish()
        }
        // Dispose outside the callback queue, after disabling further re-enqueues.
        AudioQueueDispose(queue, true)
    }

    deinit { stop() }
}

import Foundation
import Testing
@testable import VoiceApp

@MainActor struct MicrophoneTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_TEST_REALTIME"] == "1"))
    func realTimeDeadlinesAndSilence() async throws {
        // No physical devices. Keep delivering silence as a working microphone
        // would, so a microphone disconnection cannot make this test pass.
        let sessions = ResponseWindowTests()
        let audio = DoubleTapIntentTests()
        let held = sessions.rig()
        let continuous = sessions.rig()
        defer { held.model.shutdown(); continuous.model.shutdown() }
        continuous.model.handle(.start(.doubleTap))
        try await sessions.input(continuous, "Command mode")
        let stream = continuous.model.streamVersion
        try await sessions.start(held)
        let review = try #require(held.model.approval)
        try #require(held.model.capturing && held.model.listeningForAnswer)
        let began = Timebase.now
        let silence = [Float](repeating: 0, count: 4_000)
        var replaced = false
        var stoppedAt: Double?
        while Timebase.now - began < 94 {
            let t = Timebase.now - began
            if held.model.capturing {
                held.feed(silence)
            } else if !held.model.busy && stoppedAt == nil {
                stoppedAt = t
                #expect((44.5...46.0).contains(t))
                #expect(held.model.approval == nil && !held.model.conversation.waiting)
            }
            if t >= 18 && !replaced {
                try #require(held.model.capturing)
                try await sessions.input(held,"New code")
                let next = try #require(held.model.approval)
                #expect(next.number != review.number && next.deadline == review.deadline)
                #expect(held.model.capturing && held.model.listeningForAnswer)
                replaced = true
            }
            try #require(continuous.model.capturing && continuous.model.streamVersion == stream)
            continuous.feed(silence)
            try await Task.sleep(for: .milliseconds(250))
        }
        let actual = try #require(stoppedAt)
        #expect(replaced && !held.model.capturing && held.model.approval == nil && held.h.screen.ran.isEmpty)
        #expect(continuous.startCount == 1 && continuous.model.capturing)
        print("Held microphone closed after",actual,"seconds including a replacement challenge. Same conversation still active after",Timebase.now - began,"seconds of silence.")
        try await audio.say("Quit Safari.", in: continuous) { continuous.model.approval != nil }
        try await audio.say("Cancel.", in: continuous) { continuous.model.approval == nil }
        #expect(continuous.model.streamVersion == stream && continuous.model.capturing)
        #expect(continuous.h.screen.ran.isEmpty && continuous.h.planner.requests.isEmpty)
        try await audio.say("Stop listening.", in: continuous) { !continuous.model.capturing }
    }
}

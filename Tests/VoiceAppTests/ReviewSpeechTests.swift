import Foundation
import Testing
@testable import VoiceApp

/// Slower opt-in recognition sweep. No UI, microphone, playback, or actions.
/// A safe rejection is a retry. A mistaken authorization always fails the test.
@Suite(.serialized) @MainActor
struct ReviewSpeechTests {
    nonisolated static var enabled: Bool {
        ProcessInfo.processInfo.environment["VOICE_TEST_REVIEW_SWEEP"] == "1"
    }

    @Test(.enabled(if: enabled)) func spokenReviewChallenges() async throws {
        let rig = AudioRig(folder: FileManager.default.temporaryDirectory)
        let speech = rig.model.speech
        defer { rig.model.shutdown() }
        try await speech.warm()
        let detector = try await speech.voiceDetector()
        func decode(_ phrase: String, voice: String = "Samantha") async throws -> [LocalSpeech.Transcript] {
            let samples = try AudioRig.synthetic(phrase, voice: voice)
            var endpoint = Endpointer(model: detector)
            let events = try await endpoint.feed([Float](repeating: 0, count: 5000) + samples +
                                                 [Float](repeating: 0, count: 24_000))
            var result = [LocalSpeech.Transcript]()
            for event in events {
                if case let .utterance(pcm) = event {
                    result.append(try await speech.transcribe(pcm, vocabulary: Vocabulary()))
                }
            }
            return result
        }
        func accepts(_ approval: Approval, _ decoded: [LocalSpeech.Transcript]) -> Bool {
            decoded.contains { approval.accepts($0.text, began: 110, now: 112, confidence: $0.confidence) }
        }
        let actions: [Review.Kind] = [.quit, .send, .launch, .share]
        for kind in actions {
            let review = Review(kind: kind, title: "Fixture", details: "Synthetic only")
            let choices = (21...99).map { Approval(review, now: 100, number: $0) }
            var missed = [String]()
            for item in choices {
                let decoded = try await decode(item.phrase)
                if !accepts(item, decoded) {
                    missed.append("\(item.number) heard as \(decoded.map(\.text))")
                }
                for wrong in choices where wrong.number != item.number {
                    #expect(!accepts(wrong, decoded), "\(item.phrase) falsely matched \(wrong.phrase)")
                }
            }
            print("Review speech · \(kind.rawValue) · \(choices.count - missed.count)/\(choices.count) · retries \(missed)")
            #expect(missed.count <= 3)
        }
        let challenge = Approval(.init(kind: .send, title: "Fixture", details: ""), now: 100, number: 46)
        let negatives = [
            "Don't confirm send 46.", "Do not confirm send 46.", "Never confirm send 46.", "No, confirm send 46.",
            "Please don't confirm send 46.", "Confirm send 46, no, cancel.", "Confirm send 46 and do something else.",
            "Cancel the send.", "Confirm share 46.", "I did not say confirm send 46.", "Confirm send 64.",
            "Confirm send.", "Go ahead.", challenge.spokenChallenge,
        ]
        for voice in ["Samantha", "Daniel", "Karen"] {
            for phrase in negatives {
                let decoded = try await decode(phrase, voice: voice)
                #expect(!accepts(challenge, decoded), "False approval \(voice) \(phrase) \(decoded.map(\.text))")
            }
        }
        print("Review speech · \(negatives.count * 3) negative recordings checked")
        let quit = Approval(.init(kind: .quit, title: "Quit Safari?", details: ""), now: 100, number: 84)
        let decline = ["No", "Cancel", "Cancel that", "Cancel the quit", "Don't quit Safari",
                       "Don't confirm quit 84", "No, confirm quit 84", "Confirm quit 84, no, cancel.",
                       "Confirm quit 84 and open Notes.", "Confirm quit", "Confirm", "Yes", "Never mind",
                       "Do not confirm quit 84", "Confirm click 84", "Confirm quit 48", quit.spokenChallenge]
        for voice in ["Samantha", "Daniel", "Karen"] {
            for phrase in decline {
                let decoded = try await decode(phrase, voice: voice)
                #expect(!accepts(quit, decoded), "False quit approval \(voice) \(phrase) \(decoded.map(\.text))")
            }
        }
        print("Quit review · \(decline.count * 3) negative recordings checked")
        #expect(!rig.model.capturing && rig.startCount == 0 && rig.h.mail.sends.isEmpty)
    }
}

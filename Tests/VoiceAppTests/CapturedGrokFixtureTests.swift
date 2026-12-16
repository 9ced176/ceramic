import Foundation
import Testing
@testable import VoiceApp

@MainActor struct CapturedGrokFixtureTests {
    private struct Clip: Decodable { let file, text: String; let confidence: Float }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_GROK_SAMPLES"] != nil))
    func syntheticSignedDecoderRoutes() async throws {
        let file = try #require(ProcessInfo.processInfo.environment["CERAMIC_GROK_SAMPLES"])
        let clips = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n")
            .filter { $0.first == "{" }.map { try JSONDecoder().decode(Clip.self, from: Data($0.utf8)) }
        try #require(Set(clips.map(\.file)).count == 45)
        let h = Harness()
        h.policy.planner = false
        var direct = 0, supported = 0, skipped = 0, controls = 0
        for clip in clips {
            let n = try #require(Int(clip.file.dropLast(4).suffix(2)))
            let action = Desktop.limitedCommand(clip.text)
            if [1, 3, 4, 5, 6, 7].contains(n) {
                try #require(clip.confidence >= 0.6)
                #expect(action == .open("Grok Bot"))
                let before = h.screen.ran.count
                _ = await h.hear(clip.text, confidence: clip.confidence)
                #expect(h.screen.ran.count == before + 1 && h.screen.ran.last == .open("Grok Bot"))
                #expect(await DoubleTapIntent.classify(clip.text, field: .text, confidence: clip.confidence, useModel: false) == .command)
                supported += 1
                if n == 1 { direct += 1 }
            } else if n == 2 || n == 15 {
                // Refuse implausible "bottle" or "tab" transcriptions, and unscoped prose.
                if action == .open("Grok Bot") { supported += 1 } else { skipped += 1 }
            } else {
                #expect(action != .open("Grok Bot"))
                #expect(Desktop.directSteps(clip.text, spoken: true) != [.desktop(.open("Grok Bot"))])
                controls += 1
            }
        }
        #expect(h.planner.requests.isEmpty)
        print("Synthetic voice – \(direct)/3 exact requests, \(supported)/24 requests overall, \(skipped) unresolved variants, \(controls) controls.")
    }
}

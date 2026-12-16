import Foundation
import Testing
@testable import VoiceApp

/// The signed app's CLI performs acoustic decoding without executing a
/// command. Feed those exact signed outputs into isolated policy checks.
@MainActor @Suite(.serialized)
struct SignedRouteTests {
    struct Clip: Decodable { let file: String; let text: String; let confidence: Float }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_SIGNED_OUTPUT"] != nil))
    func signedVoiceCommandsAndNegatives() async throws {
        let d = try #require(ProcessInfo.processInfo.environment["CERAMIC_SIGNED_OUTPUT"])
        func read(_ name: String) throws -> [Clip] {
            try String(contentsOfFile: d + "/" + name, encoding: .utf8).split(separator: "\n")
                .filter { $0.first == "{" }.map { try JSONDecoder().decode(Clip.self, from: Data($0.utf8)) }
        }
        let quit = try read("transcribe.log")
        try #require(quit.count == 57)
        let full = try read("full-screen.log")
        try #require(full.count == 6)
        var requested = 0, controls = 0
        for row in quit {
            let n = try #require(Int(row.file.dropLast(4).suffix(2)))
            let direct = Desktop.directSteps(row.text, spoken: true)
            if [1,2,19].contains(n) {
                #expect(direct == [.desktop(.quit("Safari"))] && row.confidence >= 0.6)
                #expect(HeldRequest.match(row.text, confidence: row.confidence) == .local)
                let h = Harness()
                let reply = await h.session.hear(row.text, policy: h.policy, voiceBegan: h.now, confidence: row.confidence, limited: true)
                #expect(reply.approval?.review.kind == .quit && h.screen.ran.isEmpty && h.planner.requests.isEmpty)
                _ = await h.session.hear("Cancel", policy: h.policy, voiceBegan: h.now, answering: true)
                #expect(!h.session.waiting && h.screen.ran.isEmpty)
                requested += 1
            } else {
                #expect(direct != [.desktop(.quit("Safari"))])
                controls += 1
            }
        }
        for row in full {
            #expect(Desktop.directSteps(row.text, spoken: true) == [.desktop(.openFullScreen("Safari"))])
            #expect(HeldRequest.match(row.text, confidence: row.confidence) == .local)
        }
        let grok = try read("grok119.log")
        let polite = grok.filter { $0.file.hasSuffix("15.wav") }
        #expect(polite.count == 3)
        for row in polite { #expect(Desktop.limitedCommand(row.text) == .open("Grok Bot")) }
        print("Signed app · \(requested) named quit requests reviewed and cancelled, \(controls) controls, \(full.count) full-screen variants, \(polite.count) polite launches")
    }
}

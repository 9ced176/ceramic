import Testing
import Foundation
@testable import VoiceApp

struct PlatformTests {
    @Test func keyRoundTrips() throws {
        let chord = try #require(Shortcut("ctrl+alt+d"))
        #expect(chord.keyCode == 2)
        #expect(chord.display == "⌃⌥D")
        #expect(Shortcut.modifiers(fromFlags: chord.flags.rawValue) == chord.modifiers)
        #expect(ShortcutRules.conflict(chord, others: [chord]) != nil)
        #expect(ShortcutRules.allowed(chord))
        let paste = try #require(Shortcut("cmd+v"))
        #expect(!ShortcutRules.allowed(paste))
        for action in ShortcutAction.allCases {
            #expect(Shortcut(action.combo) != nil)
        }
        #expect(Shortcut("invalid+v") == nil)
    }

    @Test func exactLocalDestinations() {
        func destination(_ query: String, _ roots: Set<String>) -> OpenTarget? {
            OpenTarget.resolve(query, home: "/Users/example", isFolder: { _ in true },
                               list: { roots.contains($0) ? ["Sample.app"] : [] })
        }
        #expect(destination("sample", ["/Applications"]) == .app(path: "/Applications/Sample.app"))
        #expect(destination("sample", ["/Applications", "/Users/example/Applications"]) == nil)
        #expect(destination("../sample", ["/Applications"]) == nil)
        #expect(destination("Documents", []) == .folder("/Users/example/Documents"))
    }

    @Test func accountChecks() {
        #expect(ChatGPTPlan.classify(exitCode: 0, output: "Logged in using ChatGPT\n").usable)
        #expect(!ChatGPTPlan.classify(exitCode: 0, output: "Logged in using API key").usable)
        #expect(!ChatGPTPlan.classify(exitCode: 1, output: "Logged in using ChatGPT").usable)
    }
}

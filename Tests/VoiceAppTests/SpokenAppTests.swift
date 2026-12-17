import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct SpokenAppTests {
    @Test func aliasRequiresOneUniqueVerifiedAppAndNoExactConflicts() {
        func repair(_ spoken: String = "Grogbot", apps: [String], extra: [String] = [],
                    id: String? = "com.anysphere.sand") -> Bool {
            OpenTarget.spokenGrokBot(spoken, home: "/fictional", list: { root in
                if root == "/Applications" { return apps }
                if root == "/fictional/Applications" { return extra }
                return []
            }, identifier: { _ in id })
        }
        let expected = ["Grok Bot.app"]
        #expect(repair(apps: expected))
        #expect(repair("Grogbot app", apps: expected))
        #expect(!repair(apps: []))
        #expect(!repair(apps: expected, extra: expected))
        #expect(!repair(apps: expected, id: "wrong.app"))
        #expect(!repair(apps: expected, id: nil))
        #expect(!repair(apps: expected + ["Grogbot.app"]))
        #expect(!repair(apps: expected + ["Grogbot.app"], extra: ["grogbot.app"]))
        #expect(!repair("Groc Dot app", apps: expected, extra: ["Groc Dot.app"]))
        for name in ["Grok Bot", "Brock", "Grok", "grot bottle", "rock band", "Grok Bot and Notes", "Grok.app"] {
            #expect(!repair(name, apps: expected))
        }
    }

    @Test func foregroundGrammarAndLiteralSafety() {
        #expect(Language.direct("Bring Safari to the front.") == [.desktop(.open("Safari"))])
        #expect(Language.direct("Could you bring Notes to front?") == [.desktop(.open("Notes"))])
        #expect(Desktop.directSteps("Open Grokbot", spoken: false) == [.desktop(.open("Grokbot"))])
        #expect(Desktop.directSteps("Type Open Grokbot", spoken: true) == [.desktop(.insert("Open Grokbot"))])
        for words in ["Don't open Grokbot", "Bring this window to the front", "Open Grokbot and Notes",
                      "Please do not bring Grokbot to the front", "I will bring Grokbot to the front"] {
            #expect(Desktop.limitedCommand(words) == nil)
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/Applications/Grok Bot.app")))
    func spokenAliasesMatchInstalledAppWithoutLaunching() async throws {
        #expect(try Desktop.target("Grok Bot").1 == "com.anysphere.sand")
        let h = Harness()
        _ = await h.hear("Open Grogbot", confidence: 0.59)
        #expect(h.screen.ran.isEmpty && h.planner.requests.isEmpty)
        let model = MacModel(isolated: true)
        defer { model.shutdown() }
        let desktop = Desktop(deixis: model.deixis, planner: h.planner)
        var restricted = ControlPolicy()
        restricted.scope = .app(id: "com.apple.Safari", name: "Safari")
        await #expect(throws: MacIssue.self) { try await desktop.prepare(.open("Grok Bot"), policy: restricted) }
        for words in ["Bring up Groc Got.", "Bring up Gragbot.", "Can you open GrocDot?",
                      "Launch Groc Dot.", "Open the Grogbot app.", "Open Grok Bot.", "Open Grokbot", "Open Grocbot.", "Open Grogbot.",
                      "Bring Grokbot to the front.", "Bring Grockbot to the front.", "Switch to Grogbot."] {
            #expect(Desktop.limitedCommand(words) == .open("Grok Bot"))
            #expect(await DoubleTapIntent.classify(words, field: .text, confidence: 0.8, useModel: false) == .command)
        }
        #expect(await DoubleTapIntent.classify("Open Grokbot", field: .text, confidence: 0.4) == .ambiguous)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil && FileManager.default.fileExists(atPath: "/Applications/Grok Bot.app")))
    func heldSpeechWithUnknownFocus() async throws {
        let rig = AudioRig(folder: URL(fileURLWithPath: try #require(AudioLoopTests.folder)))
        defer { rig.model.shutdown() }
        rig.field = .unknown
        for voice in ["Daniel", "Karen", "Samantha"] {
            let samples = try AudioRig.synthetic("Open Grok Bot.", voice: voice)
            rig.model.handle(.start(.hold))
            rig.feed(samples)
            rig.model.handle(.finish)
            try await rig.settle({ rig.model.mode == nil && !rig.model.busy }, "held launch")
        }
        #expect(rig.h.screen.ran == Array(repeating: .open("Grok Bot"), count: 3))
        #expect(rig.inserts.isEmpty && rig.h.planner.requests.isEmpty)
        let missing = try AudioRig.synthetic("Open Purple Mountain.")
        rig.model.handle(.start(.hold))
        rig.feed(missing)
        rig.model.handle(.finish)
        try await rig.settle({ rig.model.mode == nil && !rig.model.busy }, "missing target")
        #expect(rig.h.screen.ran.count == 3 && rig.inserts.isEmpty && rig.h.planner.requests.isEmpty)
    }
}

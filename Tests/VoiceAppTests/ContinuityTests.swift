import AppKit
import Testing
@testable import VoiceApp

@Suite(.serialized) @MainActor
struct ContinuityTests {
    @Test func localIntentBoundary() async throws {
        for word in ["Play my music", "Resume music in Apple Music", "Put on some music.", "Could you start Apple Music?"] {
            #expect(Desktop.limitedCommand(word) == .playback(.play))
        }
        for word in ["stop music", "pause the music please"] {
            #expect(Desktop.limitedCommand(word) == .playback(.pause))
        }
        for word in ["don't play music", "play music then click", "open Documents", "click Play",
                     "type Play music", "confirm send 76", "pause", "start a new thread"] {
            #expect(Desktop.limitedCommand(word) == nil)
        }
        #expect(Desktop.limitedCommand("Launch Safari") == .open("Safari"))
        #expect(throws: MacIssue.self) {
            try Playback.pause.proposal(ControlPolicy(scope: .app(id: "example.test", name: "Test")))
        }
        var guide = ControlPolicy()
        guide.guide = true
        let outcome = try await Playback.play.proposal(guide).perform()
        #expect(outcome.text.contains("Controls"))
        #expect(Playback.play.decide("Play", attempted: false) == .press)
        #expect(Playback.play.decide("Play", attempted: true) == .wait)
        #expect(Playback.play.decide("Pause", attempted: true) == .satisfied)
        #expect(Playback.pause.decide("Play", attempted: false) == .satisfied)
        #expect(Playback.pause.decide(nil, attempted: false) == .wait)
    }

    @Test func correctionWindow() throws {
        let sample = try #require(SpellingEdit(insertion: "Find maren.", at: 3, document: "🌊 Find maren. end"))
        #expect(sample.candidate("🌊 Find Maren. end") == "Maren")
        #expect(sample.candidate("🌊 Find Marin. end") == "Marin")
        for replacement in ["🌊 Find Marin. new", "🌊 Ask Marin. end", "🌊 Find Alan. end",
                            "🌊 Find 12345. end", "🌊 Find maren. end", "🌊 Find Maren Lee. end"] {
            #expect(sample.candidate(replacement) == nil)
        }
        #expect(SpellingEdit(insertion: "not here", at: 0, document: "nothing") == nil)
    }

    @Test func preferenceCompatibilityAndPriority() throws {
        var config = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(Preferences()))
        #expect(config.adapts && config.corrections == nil)
        config.vocabulary = "acme = AcmeCorp"
        config.remember("Acme")
        config.remember("AcmeCorp")
        config.remember("Maren")
        config.remember("MAren")
        #expect(config.corrections == ["MAren"])
        let names = ApplicationHints.names(from: ["Signal.app", "Signal (Beta).app", ".Secret.app", "Word.txt", "Thing (Preview).app"])
        #expect(names == ["Signal","Thing"])
        let hints = config.dictation(using: names).vocabulary
        #expect(hints.terms.contains("Signal"))
        #expect(hints.apply("signal acme maren") == "signal AcmeCorp MAren")
        config.adaptSpelling = false
        config.remember("More")
        #expect(config.corrections == ["MAren"])
        #expect(config.dictation(using: names).vocabulary == Vocabulary(config.vocabulary))
        config.adaptSpelling = true
        for number in 0...70 { config.remember("Word" + String(repeating: "a", count: number / 10) + String(repeating: "b", count: number % 10)) }
        #expect(config.corrections?.count == 64)
    }

    @Test func readOnlyRetries() async throws {
        let owner = ProcessIdentity(pid: 80, startSec: 50, startUsec: 7)
        let mark = EditorMark(owner: owner, selection: NSRange(location: 3, length: 0), value: nil)
        let caret = NSRange(location: 7, length: 0)
        #expect(!mark.verified("a 🌊", in: nil, caret: caret))
        #expect(!mark.verified("a 🌊", in: nil, caret: nil, substring: { _ in "a 🌊" }))
        #expect(mark.verified("a 🌊", in: nil, caret: caret, substring: { r in
            r == NSRange(location: 3, length: 4) ? "a\u{a0}🌊" : nil
        }))
        var reads = 0
        let result = try await FocusSnapshot.confirmEdit {
            reads += 1
            return reads == 7 ? .verified : nil
        }
        #expect(result == .verified && reads == 7)
        let lost = try await FocusSnapshot.confirmEdit { .unverified }
        #expect(lost == .unverified)
        #expect(FocusSnapshot.prefersPaste("com.anysphere.sand", bundle: nil))
        #expect(FocusSnapshot.prefersPaste(AppNames.dia, bundle: nil))
        #expect(!FocusSnapshot.prefersPaste("com.apple.TextEdit", bundle: nil))
    }

    @Test func recoveryClipboardOwnership() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func write(_ text: String) {
            board.clearContents()
            board.setString(text, forType: .string)
        }
        write("original")
        let backup = CopyGuard(board)
        let lease = try #require(PasteLease("temporary", board: board))
        #expect(backup.leaveCopy("dictated", replacing: lease))
        lease.restore()
        #expect(board.string(forType: .string) == "dictated")
        let first = CopyGuard(board)
        write("newer")
        let second = try #require(PasteLease("temporary", board: board))
        #expect(!first.leaveCopy("discard", replacing: second))
        second.restore()
        #expect(board.string(forType: .string) == "newer")
        let third = CopyGuard(board)
        let active = try #require(PasteLease("temporary", board: board))
        write("another")
        #expect(!third.leaveCopy("discard", replacing: active))
        active.restore()
        #expect(board.string(forType: .string) == "another")
        board.clearContents()
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        #expect(!CopyGuard(board).leaveCopy("discard"))
        #expect(MacModel.recoverShortcut.display == "⌃⇧⌘C")
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func routingThroughDecoder() async throws {
        let dir = try #require(AudioLoopTests.folder)
        let rig = AudioRig(folder: URL(fileURLWithPath: dir))
        let app = rig.model
        defer { app.shutdown() }
        app.settings.policy.guide = true
        try await rig.dictate("literal")
        app.handle(.toggleLock)
        app.settings.policy.guide = false
        app.settings.policy.guide = true
        try #require(app.capturing && app.mode == .locked)
        try rig.feed("literal")
        app.handle(.toggleLock)
        try await rig.settle({ app.mode == nil && !app.busy }, "locked dictation did not finish")
        #expect(rig.inserts.count == 2 && rig.h.screen.ran.isEmpty)
        app.settings.policy.guide = false
        let phrase = try AudioRig.synthetic("Play music.")
        func hold(_ kind: FieldKind, _ samples: [Float]) async throws {
            rig.field = kind
            app.handle(.start(.hold))
            rig.feed(samples)
            app.handle(.finish)
            try await rig.settle({ app.mode == nil && !app.busy }, "request did not settle")
        }
        try await hold(.text, phrase)
        #expect(rig.inserts.count == 3 && rig.h.screen.ran.isEmpty)
        try await hold(.unknown, phrase)
        try await hold(.other, phrase)
        #expect(rig.h.screen.ran == [.playback(.play), .playback(.play)])
        try await hold(.unknown, rig.samples("literal"))
        #expect(app.recovery != nil && app.approval == nil)
        #expect(rig.h.planner.requests.isEmpty && rig.h.mail.sends.isEmpty && rig.h.t3.started.isEmpty)
        rig.field = .text
        rig.insertResult = .copied
        try await rig.dictate("insert")
        #expect(app.recovery == nil && app.feedback?.title.contains("⌘V") == true)
        app.handle(.start(.hold))
        app.settings.policy.scope = .app(id: "other", name: "Other")
        #expect(!app.capturing)
    }
}

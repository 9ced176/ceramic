import AppKit
import DesktopIPC
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized)
struct ScreenLockTests {
    @Test func acceptsOnlyAnExplicitLocalRequest() async throws {
        for words in ["Lock my screen.", "Please lock the screen", "Lock this Mac now!",
                      "Could you lock my MacBook?", "Lock my computer, please."] {
            #expect(Desktop.directSteps(words, spoken: true) == [.desktop(.lockScreen)])
            #expect(Desktop.limitedCommand(words) == nil)
        }
        for words in ["Lock", "Unlock my screen", "Don’t lock my Mac", "How do I lock my screen?",
                      "Lock my screen in ten minutes", "Lock my screen and send that", "Lock the draft",
                      "Click lock screen", "Tell Maya to lock my Mac", "Open lock screen settings"] {
            #expect(Language.direct(words)?.contains(.desktop(.lockScreen)) != true)
        }
        #expect(Language.direct("Type lock my screen.") == [.desktop(.insert("lock my screen."))])
        #expect(DesktopAction.remote(DeskRequest(action: "shortcut", target: "lock screen")) == nil)
        #expect(DesktopAction.remote(DeskRequest(action: "lockScreen")) == nil)
        let step: Object = ["op":"shortcut", "target":"lock screen", "detail":"", "index":0, "tasks":[String](), "latest":false]
        #expect(throws: MacIssue.self) { try Planner.decode(["steps":[step]], request: "Lock my screen") }
        let h = Harness()
        h.policy.planner = false
        let uncertain = await h.hear("Lock my screen.", confidence: 0.5)
        #expect(uncertain.kind == .question && h.screen.prepared.isEmpty)
        _ = await h.hear("Lock my screen.")
        #expect(h.screen.ran == [.lockScreen] && h.planner.requests.isEmpty)
    }

    private func simulated(_ post: @escaping (Shortcut) throws -> Void) -> ScreenLock {
        ScreenLock(notifications: NotificationCenter(), canPost: { true }, protectedInput: { false },
                   neutralModifiers: { true }, send: post)
    }

    @Test func sendsTheSystemShortcutOnceAndWaitsForEvidence() async throws {
        var sent = [Shortcut]()
        let center = NotificationCenter()
        var lock = simulated { key in
            sent.append(key)
            center.post(name: ScreenLock.didLock, object: nil)
        }
        lock.notifications = center
        let proposal = try lock.proposal(ControlPolicy())
        #expect(sent.isEmpty && proposal.review == nil)
        let result = try await proposal.perform()
        #expect(result.verified && sent.count == 1)
        let key = try #require(sent.first)
        #expect(key.keyCode == 12 && key.modifiers == [.control, .command])
        #expect(!ShortcutRules.allowed(key))
    }

    @Test func cannotLockFromGuideRestrictedScopeOrUnsafeInput() async throws {
        var count = 0
        let lock = simulated { _ in count += 1 }
        let guide = try await lock.proposal(ControlPolicy(guide: true)).perform()
        #expect(guide.text.contains("Control + Command + Q"))
        #expect(throws: MacIssue.self) {
            try lock.proposal(ControlPolicy(scope: .app(id: "example.app", name: "Example")))
        }
        var blocked = lock
        blocked.canPost = { false }
        await #expect(throws: MacIssue.self) { try await blocked.proposal(ControlPolicy()).perform() }
        blocked = lock
        blocked.protectedInput = { true }
        await #expect(throws: MacIssue.self) { try await blocked.proposal(ControlPolicy()).perform() }
        blocked = lock
        blocked.neutralModifiers = { false }
        await #expect(throws: MacIssue.self) { try await blocked.proposal(ControlPolicy()).perform() }
        let cancelled = Task { try await lock.proposal(ControlPolicy()).perform() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(count == 0)
    }

    @Test func missingLockNoticeIsNeverSuccessOrARetry() async throws {
        var count = 0
        let lock = simulated { _ in count += 1 }
        let result = try await lock.proposal(ControlPolicy()).perform()
        #expect(!result.verified && count == 1)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func voiceCommandWhileEditingAndLiteralDictation() async throws {
        let rig = AudioRig(folder: URL(fileURLWithPath: try #require(AudioLoopTests.folder)))
        defer { rig.model.shutdown() }
        rig.model.settings.policy.planner = false
        let audio = try AudioRig.synthetic("Lock my screen.")
        rig.field = .text
        rig.model.handle(.start(.hold))
        rig.feed(audio)
        rig.model.handle(.finish)
        try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "dictation did not settle")
        #expect(rig.inserts.first?.utterance.folded == "lock my screen" && rig.h.screen.ran.isEmpty)
        rig.model.handle(.start(.doubleTap))
        rig.feed(audio, endpoint: true)
        try await rig.settle({ !rig.h.screen.ran.isEmpty && !rig.model.busy }, "lock did not reach the synthetic desktop")
        #expect(rig.h.screen.ran == [.lockScreen] && rig.h.planner.requests.isEmpty && rig.inserts.count == 1)
    }
}

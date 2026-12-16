import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct QuitTests {
    @Test func directReviewAndCancellation() async throws {
        let h = Harness()
        #expect(await DoubleTapIntent.classify("Quit Safari.", field: .text, confidence: 1, useModel: false) == .command)
        #expect(Language.direct("Type quit Safari") == [.desktop(.insert("quit Safari"))])
        #expect(Desktop.limitedCommand("Quit Safari") == nil)
        for text in ["Do not quit Safari", "Never quit Safari", "Quit Safari and Notes", "Quit it", "Quit all apps"] {
            _ = await h.hear(text)
            #expect(h.screen.prepared.isEmpty)
            h.session.interrupt()
        }
        #expect(await h.hear("Quit Safari", confidence: 0.52).kind == .question)
        #expect(h.screen.prepared.isEmpty)
        #expect(await h.hear("Could you please quit Safari?").approval?.review.kind == .quit)
        _ = await h.hear("cancel")
        #expect(h.screen.ran.isEmpty && h.session.approval == nil)
        #expect(await h.hear("quit Safari").kind == .approval)
        _ = try await h.confirm()
        #expect(h.screen.ran == [.quit("Safari")] && h.planner.requests.isEmpty)
    }

    @Test func normalTerminationOnly() async throws {
        var count = 0, matches = 1, ended = false, secure = false
        let app = AppQuit(name: "Fixture", identifier: "fixture", current: { matches == 1 },
                          request: { count += 1; return true }, terminated: { ended },
                          protected: { secure }, pause: {})
        #expect(throws: MacIssue.self) { try app.proposal(ControlPolicy(scope: .app(id: "other", name: "Other"))) }
        let guide = try app.proposal(ControlPolicy(guide: true))
        #expect(guide.review == nil)
        _ = try await guide.perform()
        let action = try app.proposal(ControlPolicy())
        #expect(action.review?.kind == .quit)
        for number in [0,2] {
            matches = number
            #expect(throws: MacIssue.self) { try app.proposal(ControlPolicy()) }
            await #expect(throws: MacIssue.self) { try await action.perform() }
        }
        matches = 1
        secure = true
        await #expect(throws: MacIssue.self) { try await action.perform() }
        #expect(count == 0)
        secure = false
        let blocked = try await action.perform()
        #expect(!blocked.verified && blocked.text.contains("save prompt") && count == 1)
        ended = true
        #expect(try await app.proposal(ControlPolicy()).perform().verified)
        #expect(count == 2)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func repeatedChoicesStayLocal() async throws {
        let rig = try DoubleTapIntentTests().session()
        defer { rig.model.shutdown() }
        func route(_ text: String) async throws {
            try await rig.model.routeDoubleTap(.init(text: text, confidence: 1), began: Timebase.now,
                                               id: rig.model.streamVersion, split: false)
        }
        for text in ["Command mode", "Switch to command mode", "Command mode"] {
            try await route(text)
            #expect(rig.model.doubleTap.commands && rig.model.capturing && !rig.model.busy)
        }
        try await route("Quit Safari")
        try await rig.settle({ rig.model.approval?.review.kind == .quit }, "review", timeout: 4)
        try await route("Switch to dictation mode")
        #expect(rig.model.approval == nil)
        try await route("Quit Safari")
        try await route("Dictation mode")
        #expect(rig.model.doubleTap.draft == "Quit Safari")
        try await route("Switch to command mode")
        #expect(rig.model.doubleTap.commands && rig.model.capturing)
        #expect(rig.inserts.count == 1 && rig.h.screen.ran.isEmpty && rig.h.planner.requests.isEmpty)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func confirmedQuitDoesNotChangeLaterDictationOrProtectedInput() async throws {
        let rig = try DoubleTapIntentTests().session()
        defer { rig.model.shutdown() }
        func say(_ words: String) async throws {
            try await rig.model.routeDoubleTap(.init(text: words, confidence: 1), began: Timebase.now,
                                               id: rig.model.streamVersion, split: false)
            try await rig.settle({ !rig.model.busy }, "synthetic turn", timeout: 3)
        }
        try await say("Command mode")
        try await say("Quit Safari")
        let approval = try #require(rig.model.approval)
        try await say(approval.phrase)
        rig.h.planner.steps = [.answer("Synthetic answer.")]
        try await say("Why is ice cold?")
        try await say("Start dictation")
        try await say("Open Fixture")
        try await say("Cancel dictation")
        #expect(rig.h.screen.ran == [.quit("Safari")])
        #expect(rig.h.planner.requests.count == 1 && rig.inserts.isEmpty)
        rig.model.submit("Open Fixture")
        try await rig.settle({ !rig.model.busy }, "typed", timeout: 3)
        let executed = rig.h.screen.ran
        rig.protected = true
        rig.model.submit("Open Fixture", began: Timebase.now, spoken: true)
        #expect(!rig.model.capturing && rig.h.screen.ran == executed)
    }

    nonisolated static var samples: String? { ProcessInfo.processInfo.environment["CERAMIC_LOCAL_AUDIO"] }

    @Test(.enabled(if: samples != nil)) func quitAndSwitchByVoiceWithNoLiveApp() async throws {
        let folder = URL(fileURLWithPath: try #require(Self.samples))
        let rig = AudioRig(folder: folder)
        defer { rig.model.shutdown() }
        rig.model.handle(.start(.doubleTap))
        try await rig.speak("Samantha01") { rig.model.approval?.review.kind == .quit }
        #expect(rig.h.screen.ran.isEmpty && rig.h.planner.requests.isEmpty)
        try await rig.speak("Samantha12") { rig.model.approval == nil && rig.model.capturing }
        #expect(rig.h.screen.ran.isEmpty)
        try await rig.speak("Samantha07") { rig.model.doubleTap.writing }
        try await rig.speak("Samantha01") { rig.model.doubleTap.draft.folded.contains("safari") }
        try await rig.speak("Samantha05") { rig.model.doubleTap.commands && rig.inserts.count == 1 }
        #expect(rig.inserts[0].folded.contains("safari") && rig.h.screen.ran.isEmpty)
        try await rig.speak("Samantha02") { rig.model.approval?.review.kind == .quit }
        try await rig.confirm(.quit)
        try await rig.settle({ rig.h.screen.ran.count == 1 }, "expected one fixture quit", timeout: 6)
        #expect(rig.h.screen.ran == [.quit("Safari")] && rig.h.planner.requests.isEmpty && rig.inserts.count == 1)
    }

    @Test func rejectionCannotApproveQuit() {
        let approval = Approval(.init(kind: .quit, title: "Quit Fixture?", details: "Test only"), now: 0, number: 42)
        for negative in ["Confirm quick 42", "Confirm quid 42", "Do not confirm quit 42", "Confirm", "Confirm quit 41",
                         "Confirm quit forty-two and close it", "Cancel", "Confirm launch 42"] {
            #expect(!approval.accepts(negative, began: 1, now: 2, confidence: 1))
        }
        #expect(!approval.accepts(approval.phrase, began: 1, now: 2, confidence: 0.4))
        #expect(!approval.accepts(approval.phrase, began: 1, now: 94, confidence: 1))
        #expect(approval.accepts(approval.phrase, began: 1, now: 2, confidence: 1))
    }
}

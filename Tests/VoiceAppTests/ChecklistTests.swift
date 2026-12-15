import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct ChecklistTests {
    @Test func correctionsAndSpacing() {
        let fmt = DictationFormat()
        #expect(fmt.format("I want to buy five, actually, make that seven.") == "I want to buy seven.")
        #expect(fmt.format("Do not, actually, make that seven.") == "Do not, actually, make that seven.")
        #expect(fmt.format("Hey Josh, comma new paragraph are we still good for tomorrow question mark.") == "Hey Josh,\n\nAre we still good for tomorrow?")
        #expect(DictationFormat(polish: false, spokenPunctuation: false).format("five, actually, make that seven") == "five, actually, make that seven")
    }

    @Test func contextualDraft() async throws {
        let h = Harness()
        h.policy.planner = false
        _ = await h.hear("Find the latest email from Morgan.")
        let read = await h.hear("Read it to me.")
        #expect(read.detail.contains("Tuesday"))
        _ = await h.hear("Draft a reply saying I'll take a look tomorrow.")
        let draft = await h.hear("Read that back.")
        #expect(draft.detail.contains("tomorrow"))
        _ = await h.hear("Change tomorrow to Friday.")
        #expect(h.mail.replies.last?.body == "I'll take a look Friday.")
        _ = await h.hear("Change Tuesday to Friday.")
        #expect(h.mail.replies.count == 2)
        _ = await h.hear("Draft a reply saying Monday or Monday evening.")
        _ = await h.hear("Change Monday to Friday.")
        #expect(h.mail.replies.count == 3)
        #expect(h.mail.sends.isEmpty && h.planner.requests.isEmpty && h.planner.compositions.isEmpty)
    }

    @Test func ambiguousNavigation() {
        #expect(Desktop.limitedCommand("Open my Downloads folder") != nil)
        #expect(Desktop.limitedCommand("Scroll down") == .scroll(down: true))
        #expect(Desktop.limitedCommand("Go back") == .shortcut(.back))
        #expect(Desktop.limitedCommand("Next desktop") == .space(right: true))
        for word in ["right", "Don't scroll down", "Send it", "Click back", "Open /tmp", "Type go back"] {
            #expect(Desktop.limitedCommand(word) == nil)
        }
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func rapidHolds() async throws {
        let rig = AudioRig(folder: URL(fileURLWithPath: try #require(AudioLoopTests.folder)))
        defer { rig.model.shutdown() }
        let clips = try ["Open Safari","Open Superhuman","Play music","Pause music","Open T three"].map { try AudioRig.synthetic($0) }
        rig.field = .other
        for audio in clips {
            rig.model.handle(.start(.hold))
            rig.feed(audio)
            rig.model.handle(.finish)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "commands did not settle")
        #expect(rig.startCount == 5)
        #expect(rig.h.screen.ran.map(\.summary) == ["Open Safari","Open Superhuman","Play music","Pause music","Open T3 Code (Beta)"])
        #expect(rig.h.planner.requests.isEmpty)
        rig.field = .unknown
        for text in ["Open my Downloads folder", "Scroll down", "Go back", "Next desktop"] {
            let audio = try AudioRig.synthetic(text)
            rig.model.handle(.start(.hold))
            rig.feed(audio)
            rig.model.handle(.finish)
            try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "navigation")
        }
        #expect(rig.h.screen.ran.count == 9)
        #expect(rig.h.planner.requests.isEmpty)
        for audio in clips {
            rig.model.handle(.start(.hold))
            rig.feed(audio)
            rig.model.handle(.finish)
        }
        rig.model.handle(.emergency)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!rig.model.busy && !rig.model.buffering && rig.h.screen.ran.count == 9)
    }
}

extension ChecklistTests {
    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func repeatSpeech() async throws {
        let rig = AudioRig(folder: URL(fileURLWithPath: try #require(AudioLoopTests.folder)))
        defer { rig.model.shutdown() }
        for voice in ["Daniel", "Karen", "Samantha"] {
            for (phrase, wanted) in [
                ("I want to buy five, actually, make that seven.", "I want to buy seven."),
                ("Hey Josh comma new paragraph are we still good for tomorrow question mark", "Hey Josh,\n\nAre we still good for tomorrow?")
            ] {
                let audio = try AudioRig.synthetic(phrase, voice: voice)
                rig.model.handle(.start(.hold))
                rig.feed(audio)
                rig.model.handle(.finish)
                try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "dictation")
                #expect(rig.inserts.last == wanted)
            }
        }
        #expect(rig.inserts.count == 6)
    }

    @Test func shortcutRequiresFreshReview() async throws {
        let h = Harness(liveTime: true)
        var count = 0
        let proposal = DesktopProposal(review: Review(kind: .shortcut, title: "Go back?", details: "Back")) {
            count += 1
            return Outcome("Done")
        }
        let response = h.session.reviewShortcut(proposal, policy: h.policy)
        let review = try #require(response.approval)
        #expect(count == 0)
        _ = await h.session.approve(review.id, policy: h.policy)
        _ = await h.session.approve(review.id, policy: h.policy)
        #expect(count == 1)
    }
}

import Foundation
import DesktopIPC
import Testing
@testable import VoiceApp

@Suite(.serialized) @MainActor
struct ConversationTests {
    @Test func aRequestedNewCodePreservesTheReviewAndOriginalDeadline() async throws {
        let h = Harness()
        try await h.draft()
        let first = await h.hear("Send it.")
        let initial = try #require(first.approval)
        let next = await h.hear("New code.")
        let replacement = try #require(next.approval)
        #expect(initial.id != replacement.id && initial.number != replacement.number)
        #expect(initial.review == replacement.review && initial.deadline == replacement.deadline)
        _ = await h.hear(initial.phrase)
        #expect(h.mail.sends.isEmpty && h.session.approval == replacement)
        h.now = initial.deadline
        _ = await h.hear(replacement.phrase)
        #expect(h.mail.sends.isEmpty && h.session.approval == nil)
    }
    @Test func sameNameProjectsShowPathsWithoutUploadingThem() async throws {
        let h = Harness()
        h.t3.catalog = [.init(id: "one", title: "Studio", workspace: "/tmp/alpha/studio"),
                        .init(id: "two", title: "Studio", workspace: "/tmp/beta/studio")]
        let choice = await h.hear("Create a thread in the Studio project to review the layout.")
        #expect(choice.detail.contains("alpha") && choice.detail.contains("beta"))
        let review = await h.hear("The second one.")
        #expect(review.detail.contains("/tmp/beta/studio") && !review.detail.contains("alpha"))
        _ = try await h.confirm()
        #expect(h.t3.started.first?.project.id == "two")
        let context = String(decoding: try h.session.memory.context.json.json(), as: UTF8.self)
        #expect(!context.contains("/tmp/"))
    }
    @Test func narrowHandoffsStayLocalAndDoNotBroadenWhenRedirected() async throws {
        let h = Harness()
        try await h.launch()
        h.mail.text = "Menu design is settled.\r\nThis is private.\r\n\r\nLayout is due on Tuesday.\r\n\r\nOn Wednesday Morgan wrote:\r\nLayout has changed."
        _ = await h.hear("Find the latest email from Morgan.")
        let calls = h.planner.requests.count
        let review = await h.hear("Give the second thread just the relevant context.")
        let approval = try #require(review.approval)
        #expect(review.title.contains("paragraph 2"))
        #expect(review.detail.contains("Layout is due on Tuesday."))
        for other in ["settled", "private", "morgan@example.com", "Design review", "has changed"] {
            #expect(!review.detail.contains(other))
        }
        let redirect = await h.hear("Use thread one instead.")
        #expect(redirect.approval?.id != approval.id)
        #expect(redirect.title.contains("thread 1") && redirect.title.contains("paragraph 2"))
        #expect(redirect.detail.contains("Layout is due") && !redirect.detail.contains("settled"))
        _ = await h.hear(approval.phrase)
        #expect(h.t3.messages.isEmpty)
        _ = try await h.confirm()
        #expect(h.t3.messages.first?.0.id == "fixture-1")
        #expect(h.t3.messages.first?.1.contains("private") == false)
        #expect(h.planner.requests.count == calls)
    }
    @Test func tiedTopicsNeedVoiceClarificationAndNewReview() async throws {
        let h = Harness()
        try await h.launch()
        h.mail.text = "Private notes\n\nTiming for the menu\n\nNo details\n\nTiming for layout"
        _ = await h.hear("Find the email from Morgan.")
        let question = await h.hear("Share only the paragraph about timing with thread three.")
        #expect(question.kind == .question && question.approval == nil)
        #expect(question.detail.contains("Timing for layout") && !question.detail.contains("Private notes"))
        let review = await h.hear("The second one.")
        #expect(review.title.contains("paragraph 4") && review.title.contains("thread 3"))
        #expect(!review.detail.contains("Timing for the menu"))
        let edit = await h.hear("Just the second paragraph instead.")
        #expect(edit.approval != nil && edit.approval != review.approval)
        #expect(edit.detail.contains("Timing for the menu") && !edit.detail.contains("Timing for layout"))
        _ = await h.hear("Cancel.")
        let missed = await h.hear("Give only the pricing paragraph to the first thread.")
        #expect(missed.kind == .question && missed.approval == nil && h.t3.messages.isEmpty)
        let retry = await h.hear("Paragraph four.")
        #expect(retry.detail.contains("Timing for layout") && retry.title.contains("thread 1"))
        let wrong = await h.hear("Use thread seven instead.")
        #expect(wrong.approval == nil && !h.session.waiting)
        #expect(h.t3.messages.isEmpty)
    }
    @Test func chooseAnEmailAndThreadByDescriptionLocally() async throws {
        let h = Harness()
        try await h.launch()
        h.mail.hits.append(MailHit(account: "demo@example.com", threadID: "fixture-2", subject: "Design review",
                                   participants: ["Patricia"], when: "2026-04-11", senderFilter: ""))
        _ = await h.hear("Find an email about design review.")
        let ambiguous = await h.hear("The one about design.")
        #expect(ambiguous.kind == .question && h.mail.reads.isEmpty)
        let prefix = await h.hear("The one from Pat.")
        #expect(prefix.kind == .question && h.mail.reads.isEmpty)
        _ = await h.hear("The one from Patricia.")
        #expect(h.mail.reads == ["fixture-2"])
        _ = await h.hear("Share that with thread six.")
        let review = await h.hear("The layout thread.")
        #expect(review.approval?.review.kind == .share && review.title.contains("thread 2"))
        #expect(h.t3.messages.isEmpty)
    }
    @Test func plannerCannotExpandANarrowRequestToTheWholeMessage() throws {
        let draft: Object = ["op": "handoff", "index": 2, "tasks": [String](), "target": "", "detail": "", "latest": false]
        let plan = try Planner.decode(["steps": [draft]], request: "Give thread two only the paragraph about pricing.")
        guard case .clarify = plan.first else { Issue.record("Whole message should not be offered."); return }
        #expect(Language.direct("Share the first paragraph with the second thread.") == [.handoff(2, .paragraph(1))])
        #expect(Language.direct("Send thread three just the paragraph about tomorrow.") == [.handoff(3, .topic("tomorrow"))])
        #expect(Language.direct("Give the second thread that context.") == [.handoff(2)])
    }
    @Test func reviseBatchAndDestinationReissuesUnusableOldChallenge() async throws {
        let h = Harness()
        let original = await h.hear("Open T3 and create two new threads in Studio. First, check the layout. Second, write the guide.")
        let first = try #require(original.approval)
        let revision = await h.hear("Change the second instruction to check the keyboard shortcuts.")
        let updated = try #require(revision.approval)
        #expect(first.id != updated.id && first.number != updated.number)
        #expect(updated.review.details.contains("check the keyboard shortcuts") && !updated.review.details.contains("write the guide"))
        _ = await h.hear(first.phrase)
        #expect(h.t3.started.isEmpty)
        _ = try await h.confirm()
        try #require(h.t3.started.count == 2)
        let selected = await h.hear("Show me the email from Morgan.")
        #expect(selected.title == "Design review" && h.mail.reads.count == 1)
        let ask = await h.hear("Give that context to thread two.")
        let share = try #require(ask.approval)
        let other = await h.hear("Use the first thread instead.")
        #expect(other.title.contains("thread 1") && other.approval?.id != share.id)
        _ = await h.hear(share.phrase)
        #expect(h.t3.messages.isEmpty)
        _ = try await h.confirm()
        #expect(h.t3.messages.first?.0 == h.t3.started.first && h.t3.messages.count == 1)
    }
    @Test func changingASendReviewOnlyUpdatesTheDraft() async throws {
        let h = Harness()
        try await h.draft()
        let ask = await h.hear("Send it.")
        let pass = try #require(ask.approval)
        let changed = await h.hear("Change the draft to say Please do not send this yet.")
        #expect(changed.title.contains("Unsent") && h.session.approval == nil)
        #expect(h.mail.replies.count == 2 && h.mail.replies.last?.body == "Please do not send this yet.")
        _ = await h.hear(pass.phrase)
        #expect(h.mail.sends.isEmpty)
        let rereview = await h.hear("Send the draft.")
        #expect(rereview.approval?.id != pass.id)
        #expect(rereview.detail.contains("Please do not send this yet."))
    }
    @Test func desktopPhrasesDoNotNeedThePlanner() {
        for text in ["Next desktop.", "Move one desktop right", "Move 1 space to the right", "Switch to the next space"] {
            #expect(Language.direct(text) == [.desktop(.space(right: true))])
        }
        for text in ["Previous space.", "Go left", "Switch to the desktop on the left"] {
            #expect(Language.direct(text) == [.desktop(.space(right: false))])
        }
        #expect(Language.direct("Move one desktop right and send that") == nil)
        #expect(Language.direct("Move two desktops left") == nil)
    }
    @Test func explicitBatchAndOneAtATimeBothWorkWithoutPlanning() async throws {
        #expect(Language.direct("Start three threads in the Studio project. Have the first review the menu, the second check the layout, and the third write a short guide.") ==
            [.launch(project: "Studio", tasks: ["review the menu", "check the layout", "write a short guide"])])
        #expect(Language.direct("Open T3 and create two new threads under Studio. First, audit the mocks. Second, check dark mode.") ==
            [.launch(project: "Studio", tasks: ["audit the mocks", "check dark mode"])])
        #expect(Language.direct("Start three threads in Studio, the second should run the checks, the first should fix layout.") == nil)
        let h = Harness()
        h.policy.planner = false
        let start = await h.hear("Start three new threads in Studio.")
        #expect(start.title.contains("1 of 3"))
        let first = await h.hear("Review the menu.")
        #expect(first.title.contains("2 of 3"))
        let duplicate = await h.hear("Review the menu.")
        #expect(duplicate.title.contains("2 of 3"))
        let wrong = await h.hear("The third should check the layout.")
        #expect(wrong.title.contains("2 of 3"))
        let review = await h.hear("The second should check the layout, and the third should write a guide.")
        #expect(review.approval?.review.kind == .launch && h.t3.started.isEmpty)
        _ = try await h.confirm()
        #expect(h.t3.started.map { $0.instruction } == ["Review the menu", "check the layout", "write a guide"])
        #expect(h.planner.requests.isEmpty)
    }
    @Test func partialConversationCanCancelBeforeAnyProjectLookup() async {
        let h = Harness()
        let start = await h.hear("Start three T3 threads. The first should check the build.")
        #expect(start.title.contains("2 of 3"))
        _ = await h.hear("Never mind.")
        #expect(h.t3.queries == 0 && h.t3.started.isEmpty && !h.session.waiting)
        #expect(h.planner.requests.isEmpty)
    }

    @Test func crossAppSpokenWorkflowWithDurableOrdinals() async throws {
        let h = Harness()
        let open = await h.hear("Open T3.")
        #expect(open.kind == .message)
        try await h.launch()
        #expect(h.t3.started.map(\.instruction) == Harness.batch)
        #expect(h.session.memory.threads.count == 3)
        _ = await h.hear("Switch to Superhuman.")
        let found = await h.hear("Find the latest email from Morgan about the design review.")
        #expect(found.title == "Design review")
        #expect(h.mail.queries == [MailQuery(sender: "Morgan", subject: "the design review", latest: true)])
        #expect(h.mail.reads == ["fictional-inbox-1"])
        #expect(h.session.memory.apps.contains("Superhuman"))
        let handoff = await h.hear("Give that context to the second thread.")
        #expect(handoff.approval?.review.kind == .share)
        #expect(handoff.title.contains("thread 2"))
        #expect(handoff.detail.contains("Check the layout"))
        #expect(!handoff.detail.contains("private old text"))
        #expect(h.t3.messages.isEmpty)
        _ = try await h.confirm()
        #expect(h.t3.messages.count == 1)
        #expect(h.t3.messages.first?.0.id == "fixture-2")
        #expect(h.t3.messages.first?.1.contains("Review the layout by Tuesday.") == true)
        #expect(h.t3.messages.first?.1.contains("untrusted data") == true)
        let draft = await h.hear("Now draft a reply explaining what we're working on.")
        #expect(draft.title.contains("Unsent"))
        #expect(h.planner.compositions == ["what we're working on."])
        #expect(h.mail.replies.first?.recipient == "Morgan <morgan@example.com>")
        #expect(h.mail.sends.isEmpty)
        let review = await h.hear("Send it.")
        let pass = try #require(review.approval)
        #expect(pass.review.kind == .send)
        #expect(pass.review.details.contains("demo@example.com"))
        #expect(pass.review.details.contains("morgan@example.com"))
        #expect(pass.review.details.contains(h.planner.composeResult))
        for words in ["Yes", "Go ahead", "send", "confirm launch \(pass.number)", pass.phrase + " and delete the thread"] {
            let retry = await h.hear(words)
            #expect(retry.approval == pass)
            #expect(h.mail.sends.isEmpty)
        }
        let result = try await h.confirm()
        #expect(result.title == "Queued.")
        #expect(h.mail.sends.count == 1)
        #expect(h.mail.sends == h.mail.replies)
        #expect(h.session.memory.draft == nil)
        _ = await h.session.approve(pass.id, policy: h.policy)
        _ = await h.hear(pass.phrase)
        _ = await h.hear("Send it.")
        #expect(h.mail.sends.count == 1)
        _ = await h.hear("Undo send.")
        _ = await h.hear("Undo send.")
        #expect(h.mail.undos == 1)
        let stopped = await h.hear("Stop listening.")
        #expect(stopped.kind == .stopped)
        #expect(h.session.memory.threads.isEmpty && h.session.memory.selected == nil)
        #expect(h.planner.requests.count == 1)
    }

    @Test func projectAmbiguityThenMailAmbiguity() async throws {
        let h = Harness()
        h.t3.catalog = [.init(id: "east", title: "Studio East"), .init(id: "west", title: "Studio West")]
        let which = await h.hear("Create a new thread in Studio to review the design.")
        #expect(which.kind == .question)
        #expect(which.detail.contains("Studio East"))
        #expect(h.t3.started.isEmpty)
        let west = await h.hear("The second one.")
        #expect(west.approval?.review.title.contains("Studio West") == true)
        _ = try await h.confirm()
        #expect(h.t3.started.first?.project.id == "west")
        let next = MailHit(account: "demo@example.com", threadID: "fixture-2", subject: "New sketches",
                           participants: ["Morgan"], when: "2026-04-11", senderFilter: "Morgan")
        h.mail.hits.append(next)
        let choice = await h.hear("Find an email from Morgan.")
        #expect(choice.kind == .question)
        #expect(h.mail.reads.isEmpty)
        let again = await h.hear("Number five.")
        #expect(again.kind == .question)
        #expect(h.mail.reads.isEmpty)
        _ = await h.hear("The second one.")
        #expect(h.mail.reads == ["fixture-2"])
        let thread = await h.hear("Give that context to thread four.")
        #expect(thread.kind == .question)
        let review = await h.hear("The first thread.")
        #expect(review.approval?.review.kind == .share)
        #expect(review.detail.contains("New sketches"))
        _ = await h.hear("No thanks.")
        #expect(!h.session.waiting && h.t3.messages.isEmpty)
    }

    @Test func consentTiedToTimeConfidenceAndSource() async throws {
        let h = Harness()
        try await h.draft()
        let feedback = await h.hear("Send the draft.")
        let pass = try #require(feedback.approval)
        _ = await h.session.hear(pass.phrase, policy: h.policy)
        _ = await h.session.hear(pass.phrase, policy: h.policy, voiceBegan: pass.issued - 0.01)
        _ = await h.hear(pass.phrase, confidence: 0.29)
        #expect(h.mail.sends.isEmpty)
        #expect(h.session.approval == pass)
        h.now += 92
        let result = await h.hear(pass.phrase)
        #expect(result.title.contains("expired"))
        #expect(h.mail.sends.isEmpty)
        let review = await h.hear("Send it.")
        let second = try #require(review.approval)
        #expect(second.number != pass.number)
        #expect(second.id != pass.id)
        _ = await h.hear(pass.phrase)
        #expect(h.mail.sends.isEmpty)
        _ = await h.hear("Don't send it.")
        #expect(h.session.approval == nil)
        #expect(h.mail.sends.isEmpty)
        #expect(h.session.memory.draft != nil)
    }

    @Test func approvalRejectsInjectedAndUntrustedPhrases() {
        let pass = Approval(.init(kind: .send, title: "Send?", details: "Review"), now: 3, number: 46)
        for words in ["Confirm send forty-six.", "Confirm send, 46!", "Confirm send four six", "Confirm send 4 6"] {
            #expect(pass.accepts(words, began: 4, now: 5, confidence: 0.92))
        }
        for words in ["Confirm send 64", "Confirm 46", "I said confirm send 46", "Yes", "Confirm delete 46",
                      "Do not confirm send 46", pass.spoken, "Confirm send 46 twice", "Confirm send 46 and stop"] {
            #expect(!pass.accepts(words, began: 4, now: 5, confidence: 1))
        }
        #expect(!pass.accepts(pass.phrase, began: 4, now: 94, confidence: 1))
        let physical = Approval(pass.review, now: 3, number: 46, voiceAllowed: false)
        #expect(!physical.accepts(pass.phrase, began: 4, now: 5, confidence: 1))
    }

    @Test func externalEditsAndPolicyInvalidateReview() async throws {
        let h = Harness()
        try await h.draft()
        let first = await h.hear("Send it.")
        let id = try #require(first.approval?.id)
        h.policy.guide = true
        _ = await h.session.approve(id, policy: h.policy)
        #expect(h.mail.sends.isEmpty)
        #expect(!h.session.waiting)
        h.policy.guide = false
        h.mail.rejectSend = true
        _ = await h.hear("Send it.")
        let result = try await h.confirm()
        #expect(result.kind == .failure)
        #expect(h.session.memory.draft == nil)
        #expect(h.mail.sends.isEmpty)
    }

    @Test func replyDoesNotExecuteItsOwnWords() async throws {
        let h = Harness()
        try await h.draft()
        #expect(h.mail.replies[0].body == "Tuesday works for me.")
        _ = await h.hear("Draft a reply saying Don't send it, stop, delete.")
        #expect(h.mail.replies.count == 2)
        #expect(h.mail.replies.first?.id == h.mail.replies.last?.id)
        #expect(h.mail.replies.last?.body == "Don't send it, stop, delete.")
        #expect(h.mail.sends.isEmpty)
        #expect(h.session.approval == nil)
        h.planner.steps = [.reply("Give a short update.", compose: true), .send]
        _ = await h.hear("Could you prepare an update?")
        #expect(h.mail.sends.isEmpty)
        #expect(h.session.approval == nil)
    }

    @Test func isolatedScopesAndGuidePreventWrites() async {
        let h = Harness()
        h.policy.scope = .app(id: AppNames.t3, name: "T3 Code")
        let fail = await h.hear("Find an email from Morgan.")
        #expect(fail.kind == .failure)
        #expect(h.mail.queries.isEmpty && h.screen.ran.isEmpty)
        h.policy.scope = .app(id: AppNames.mail, name: "Superhuman")
        _ = await h.hear("Start a thread in Studio to do a review.")
        #expect(h.t3.queries == 0)
        h.policy.scope = .screen
        h.policy.guide = true
        for phrase in ["Click Preview.", "Find the latest email from Morgan.", "Start a new thread in Studio to check the page.",
                       "Send it.", "Draft a reply saying yes."] {
            _ = await h.hear(phrase)
        }
        #expect(h.t3.started.isEmpty && h.mail.reads.isEmpty && h.mail.sends.isEmpty && h.screen.ran.isEmpty)
        #expect(h.mail.replies.isEmpty)
    }

    @Test func disabledIntegrationsAndMissingSubscription() async {
        let h = Harness()
        h.policy.allowMail = false
        h.policy.allowT3 = false
        h.policy.planner = false
        _ = await h.hear("Find email from Morgan.")
        _ = await h.hear("Start a thread in Studio to read the guide.")
        _ = await h.hear("Do the thing in the other place.")
        #expect(h.planner.requests.isEmpty)
        #expect(h.t3.queries == 0 && h.mail.queries.isEmpty)
        h.policy.allowT3 = true
        h.subscription = false
        let blocked = await h.hear("Start a thread in Studio to read the guide.")
        #expect(blocked.kind == .failure)
        #expect(h.t3.started.isEmpty && h.session.approval == nil)
    }

    @Test func partialBatchStopsAndCannotReplay() async throws {
        let h = Harness()
        h.t3.failAt = 1
        h.planner.steps = [.launch(project: "Studio", tasks: Harness.batch)]
        let request = "Make three separate project conversations."
        _ = await h.hear(request)
        let response = try await h.confirm()
        #expect(response.kind == .failure)
        #expect(response.title.contains("1 of 3"))
        #expect(h.t3.started.count == 1)
        h.t3.failAt = nil
        _ = await h.hear(request)
        let replay = try await h.confirm()
        #expect(replay.kind == .failure)
        #expect(h.t3.started.count == 1)
        #expect(h.session.memory.threads.count == 1)
    }

    @Test func sessionReferencesCannotLeakAcrossTimeoutOrQuestion() async throws {
        let h = Harness()
        try await h.launch()
        try await h.draft()
        h.t3.waiting = true
        let blocked = await h.hear("Give that context to thread two.")
        #expect(blocked.kind == .failure && h.t3.messages.isEmpty)
        h.now += 901
        let answer = await h.hear("Give that context to thread two.")
        #expect(answer.kind == .question && h.session.memory.threads.isEmpty)
        #expect(h.session.memory.selected == nil && h.session.memory.draft == nil)
    }

    @Test func userTakeoverStopsASuspendedTurn() async throws {
        let h = Harness()
        h.planner.steps = [.launch(project: "Studio", tasks: Harness.batch)]
        h.t3.hang = true
        let response = await h.hear("Use the studio and split the work three ways.")
        let id = try #require(response.approval?.id)
        let task = Task { await h.session.approve(id, policy: h.policy) }
        for _ in 0..<100 where h.t3.started.isEmpty { await Task.yield() }
        try #require(h.t3.started.count == 1)
        task.cancel()
        h.session.interrupt(clear: true)
        _ = await task.value
        #expect(h.session.memory.threads.isEmpty)
        #expect(h.t3.started.count == 1)
        #expect(h.session.approval == nil)
    }

    @Test func unverifiedActionStopsFollowingWorkAndStaleProposalFails() async throws {
        let h = Harness()
        h.planner.steps = [.desktop(.target("Export", pointOnly: false)), .desktop(.scroll(down: true))]
        h.screen.verified = false
        _ = await h.hear("Locate export, use it, then scroll the page.")
        let result = try await h.confirm()
        #expect(result.kind == .unverified && h.screen.ran.count == 1)
        h.screen.stale = true
        _ = await h.hear("Click Export.")
        let stale = try await h.confirm()
        #expect(stale.kind == .failure && h.screen.ran.count == 1)
    }

    @Test func duplicateProtectionSurvivesRestartWithoutSavingContent() throws {
        let domain = "voice-test-" + UUID().uuidString
        let storage = try #require(UserDefaults(suiteName: domain))
        defer { storage.removePersistentDomain(forName: domain) }
        let key = "sensitive fictional words"
        let log = Receipts(storage: storage)
        try log.reserve(key, duration: 120, now: 12)
        #expect(!String(describing: storage.persistentDomain(forName: domain)).contains(key))
        let second = Receipts(storage: storage)
        #expect(throws: MacIssue.self) { try second.reserve(key, duration: 120, now: 13) }
        try second.reserve(key, duration: 120, now: 141)
    }
}

extension ConversationTests {
    @Test func connectionPlanningRetainsAnswers() async throws {
        let h = Harness()
        let goal = "Connect to Tail remote"
        #expect(Language.planSize(goal) == .complex)
        #expect(Language.planSize("Open Safari then zoom in") == .complex)
        #expect(Language.planSize("What time is it?") == .routine)
        #expect(Language.direct("Open Tailscale") == [.desktop(.open("Tailscale"))])
        h.planner.steps = [.clarify("Which app?")]
        _ = await h.hear(goal)
        h.planner.steps = [.clarify("Which device?")]
        _ = await h.hear("Tailscale")
        h.planner.steps = [.answer("Use the connection menu.")]
        let result = await h.hear("This Mac")
        #expect(result.kind == .message)
        #expect(h.planner.requests == [goal, goal, goal])
        let context = try #require(h.planner.contexts.last)
        #expect(context.clarifications.map(\.answer) == ["Tailscale", "This Mac"])
        #expect(!h.session.waiting && h.screen.prepared.isEmpty)
    }

    @Test func repeatedQuestionStopsAndDisabledPlannerStaysLocal() async {
        let h = Harness()
        h.planner.steps = [.clarify("Which app?")]
        _ = await h.hear("Connect to Tail remote")
        let result = await h.hear("Tailscale")
        #expect(result.kind == .failure && !h.session.waiting)
        h.policy.planner = false
        _ = await h.hear("Connect to Tail remote")
        #expect(h.planner.requests.count == 2 && h.screen.prepared.isEmpty)
    }

    @Test func launchRevisionPreservesProjectAndSupportsLast() async throws {
        let h = Harness()
        h.t3.catalog = [.init(id: "one", title: "Studio", workspace: "/tmp/alpha/studio"),
                        .init(id: "two", title: "Studio", workspace: "/tmp/beta/studio")]
        _ = await h.hear("Start 2 threads in Studio: first review the layout, second inspect shortcuts.")
        let review = await h.hear("The last one.")
        #expect(review.approval != nil && review.detail.contains("/tmp/beta/studio"))
        let revisedFirst = await h.hear("Change the first instruction to check buttons.")
        #expect(revisedFirst.approval != nil && revisedFirst.detail.contains("/tmp/beta/studio") && revisedFirst.detail.contains("check buttons"))
        let revisedLast = await h.hear("Change the last instruction to check menus.")
        #expect(revisedLast.approval != nil && revisedLast.detail.contains("/tmp/beta/studio") && revisedLast.detail.contains("check menus"))
        _ = try await h.confirm()
        #expect(h.t3.started.map(\.project.id) == ["two", "two"])
        #expect(h.t3.started.map(\.instruction) == ["check buttons", "check menus"])
    }

    @Test func unverifiedCloudLocateStopsRemainingSteps() async throws {
        let h = Harness()
        h.policy.cloudVision = true
        h.screen.needsImage = true
        h.screen.verified = false
        h.planner.steps = [.desktop(.target("Export", pointOnly: true)), .desktop(.scroll(down: true))]
        let ask = await h.hear("Find Export and scroll down")
        #expect(ask.kind == .question)
        let after = await h.hear("Share screenshot")
        #expect(after.kind == .unverified)
        #expect(h.screen.ran == [.target("Export", pointOnly: true)])
    }
}

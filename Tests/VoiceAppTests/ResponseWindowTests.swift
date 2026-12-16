import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct ResponseWindowTests {
    func rig(_ limit: Double = 45) -> AudioRig {
        let r = AudioRig(folder: FileManager.default.temporaryDirectory)
        r.field = .unknown
        r.testAppID = AppNames.t3
        r.responseLimit = limit
        r.model.settings.policy.planner = true
        return r
    }

    func wait(_ r: AudioRig) async throws {
        try await r.settle({ !r.model.busy }, "response did not settle", timeout: 4)
    }

    func start(_ r: AudioRig, words: String = "Quit Safari", limited: Bool = true) async throws {
        r.model.submit(words, began: Timebase.now, confidence: 0.95, spoken: true, limited: limited)
        try await wait(r)
    }

    func input(_ r: AudioRig, _ text: String, confidence: Float = 1, id: Int? = nil) async throws {
        try await r.model.routeDoubleTap(.init(text: text, confidence: confidence), began: Timebase.now,
                                         id: id ?? r.model.streamVersion, split: false)
        try await wait(r)
    }

    @Test func policyLimitsAndWholeUtterances() throws {
        for s in ["Quit Safari", "Can we just quit Safari?", "Can you go ahead and quit Safari?", "Please quit Safari in the background", "Could you quit the Safari app for me?",
                  "Quid Safari", "Make this full screen", "Exit full screen", "Pause it", "Play music"] {
            #expect(HeldRequest.match(s, confidence: 0.95) == .local, "\(s)")
            #expect(HeldRequest.match(s, confidence: 0.5) == nil)
        }
        for s in ["What's on my screen?", "Describe the window", "What can you see?"] {
            #expect(HeldRequest.match(s, confidence: 0.9) == .screen)
        }
        for s in ["Help me connect to Tail Remote", "How can I set up Tailscale?", "Connect to TailRemote"] {
            #expect(HeldRequest.match(s, confidence: 0.9) == .guidance)
        }
        for s in ["Don't quit Safari", "Quit Safari and Mail", "Never quit Safari", "Quit all apps",
                  "Type Quit Safari", "I need to quit Safari", "Quit it", "Force quit Safari", "Lock my screen",
                  "Open the package and call me", "Open enrollment tomorrow", "Tell Sam I'm ready",
                  "Explain my bank statement", "Connect to private account", "Help me connect to admin@example.org",
                  "Connect to 192.0.2.5", "How do I set up a password", "Connect to my computer and delete the file",
                  "How do I use my card?", "What's on my screen and share it?", "Help me use a token",
                  "Ask ChatGPT", "Confirm quit 54", "Click Weather", "Type this remotely", "Read my email"] {
            #expect(HeldRequest.match(s, confidence: 1) == nil, "\(s)")
        }
        #expect(Desktop.directSteps("Quid Safari", spoken: false) == nil)
        #expect(Desktop.directSteps("Can we just open Grockbot?", spoken: false) == nil)
        #expect(Desktop.limitedCommand("Quit Safari") == nil)
        #expect(Approval(.init(kind: .quit, title: "Quit Safari?", details: "")).buttonLabel == "Quit Safari")
        #expect(Approval(.init(kind: .quit, title: "Quit?", details: "")).buttonLabel == "Quit app")
    }

    @Test func freshChallengeOnlyAndNoDelayedAudio() async throws {
        let r = rig()
        defer { r.model.shutdown() }
        try await start(r)
        let first = try #require(r.model.approval)
        let id = r.model.streamVersion
        try await input(r, first.phrase, confidence: 0.45)
        #expect(r.model.approval == first && r.model.capturing)
        try await input(r, "Yes")
        #expect(r.model.approval == first && r.model.listeningForAnswer)
        try await input(r, "New code")
        let next = try #require(r.model.approval)
        #expect(next.id != first.id && next.number != first.number && next.deadline == first.deadline)
        try await input(r, first.phrase, id: id)
        try await input(r, first.phrase)
        #expect(r.h.screen.ran.isEmpty && r.model.approval?.id == next.id)
        let issued = r.model.streamVersion
        try await input(r, next.phrase)
        #expect(!r.model.capturing && r.model.mode == nil && r.model.approval == nil)
        try await input(r, next.phrase, id: issued)
        r.model.approve(next.id)
        #expect(r.h.screen.ran == [.quit("Safari")] && r.h.planner.requests.isEmpty)
    }

    @Test func cancellationPathsAndProtectedInput() async throws {
        for method in ["no", "cancel", "No, don't quit Safari", "stop listening", "button", "escape",
                       "emergency", "protect", "disabled", "reviewByShortcut"] {
            let r = rig()
            defer { r.model.shutdown() }
            try await start(r)
            let id = r.model.streamVersion
            let original = try #require(r.model.approval)
            switch method {
            case "button": r.model.cancelFromCard()
            case "escape": r.model.handle(.cancel)
            case "emergency": r.model.handle(.emergency)
            case "protect":
                r.protected = true
                try await input(r, original.phrase)
                r.protected = false
            case "disabled": r.model.settings.enabled = false
            case "reviewByShortcut":
                r.model.handle(.start(.explicitCommand))
                #expect(r.model.mode == .command && r.model.approval == original && !r.model.listeningForAnswer)
                r.model.handle(.cancel)
            default: try await input(r, method)
            }
            #expect(!r.model.capturing && !r.model.conversation.waiting && r.model.mode == nil, "\(method)")
            try await input(r, original.phrase, id: id)
            #expect(r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty)
        }
    }

    @Test func boundedExpiryAndRetryCannotRenewMicrophone() async throws {
        let r = rig(0.8)
        defer { r.model.shutdown() }
        try await start(r)
        let review = try #require(r.model.approval)
        let stream = r.model.streamVersion
        try await Task.sleep(for: .milliseconds(440))
        try await input(r, "Not the review phrase")
        #expect(r.model.approval == review && r.model.listeningForAnswer)
        try await r.settle({ !r.model.capturing }, "expired microphone remained active", timeout: 0.55)
        #expect(r.model.mode == nil && r.model.approval == nil && !r.model.conversation.waiting)
        try await input(r, review.phrase, id: stream)
        #expect(r.h.screen.ran.isEmpty)
    }

    @Test func microphoneBoundariesAndRecovery() async throws {
        let r = rig()
        defer { r.model.shutdown() }
        r.model.submit("Quit Safari")
        try await wait(r)
        #expect(r.model.approval != nil && r.startCount == 0)
        r.model.cancelFromCard()
        r.model.settings.spokenAnswers = false
        try await start(r)
        #expect(r.model.approval != nil && !r.model.capturing && r.startCount == 0)
        r.model.cancelFromCard()
        r.model.settings.spokenAnswers = true
        r.refuseMic = true
        try await start(r)
        #expect(r.model.approval != nil && !r.model.listeningForAnswer && !r.model.capturing)
        r.model.cancelFromCard()
        r.refuseMic = false
        try await start(r, words: "Play music")
        #expect(!r.model.capturing && r.startCount == 0)
        try await start(r)
        #expect(r.model.listeningForAnswer && r.startCount == 1)
        r.model.settings.spokenAnswers = false
        #expect(!r.model.listeningForAnswer && !r.model.capturing)
        let review = try #require(r.model.approval)
        r.h.screen.stale = true
        r.model.approve(review.id)
        try await wait(r)
        #expect(r.h.screen.ran == [.playback(.play)] && r.model.feedback?.kind == .failure)
    }

    @Test func clickAndSpokenApprovalCannotBothCommit() async throws {
        let r = rig()
        defer { r.model.shutdown() }
        try await start(r)
        let id = r.model.streamVersion
        let review = try #require(r.model.approval)
        r.model.approve(review.id)
        try await input(r, review.phrase, id: id)
        #expect(r.h.screen.ran == [.quit("Safari")] && !r.model.capturing)
        #expect(r.model.approval == nil && !r.model.listeningForAnswer)
    }

    @Test func uninterruptedSessionAndFailedInsertions() async throws {
        let r = rig()
        defer { r.model.shutdown() }
        r.field = .text
        r.model.handle(.start(.doubleTap))
        let id = r.model.streamVersion
        try await input(r, "Command mode")
        r.model.handle(.start(.explicitCommand))
        r.model.handle(.finish)
        #expect(id == r.model.streamVersion && r.model.capturing)
        for result in [FocusSnapshot.Result.moved, .copied, .unsupported, .unverified, .verified] {
            r.insertResult = result
            try await input(r, "Start dictation")
            try await input(r, "Don't read this secret draft")
            try await input(r, "Finish dictation")
            if [.moved, .unsupported, .unverified].contains(result) {
                #expect(r.model.recovery != nil)
                try await input(r, result == .moved ? "Copy text" : "Discard text")
                #expect(r.model.recovery == nil)
            }
            #expect(r.model.mode == .assistant && r.model.capturing && r.model.streamVersion == id)
        }
        r.refuseEdit = true
        try await input(r, "Start dictation")
        try await input(r, "Open Safari")
        try await input(r, "Finish dictation")
        #expect(r.model.recovery != nil && r.model.capturing)
        try await input(r, "Discard text")
        try await input(r, "Quit Safari")
        #expect(r.model.approval != nil && !r.model.listeningForAnswer)
        r.model.handle(.cancel)
        #expect(r.model.capturing && r.model.approval == nil && r.startCount == 1)
        try await input(r, "Stop listening")
        #expect(!r.model.capturing && r.inserts.count == 1 && r.copies.count == 1)
        #expect(r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty)
    }

    @Test func boundedCloudGuidanceIsFreshAndReadOnly() async throws {
        for test in ["yes", "code", "cancel", "disable", "wrong", "stale", "answer", "action", "multiple", "ambiguous"] {
            let r = rig()
            defer { r.model.shutdown() }
            if test == "disable" { r.model.settings.policy.planner = false }
            r.h.planner.steps = test == "action" ? [.desktop(.lockScreen)] :
                test == "multiple" ? [.answer("Sure"), .desktop(.quit("Safari"))] : [.answer("Synthetic help")]
            try await start(r, words: "Help me connect to Tail Remote")
            #expect(r.h.planner.requests.isEmpty && r.h.siteReads == 0)
            if test == "disable" {
                #expect(!r.model.capturing && r.model.feedback?.kind == .message)
                continue
            }
            try #require(r.model.listeningForAnswer)
            switch test {
            case "cancel": try await input(r,"Cancel")
            case "yes": try await input(r, "Yes")
            case "code": try await input(r, "Confirm quit 84")
            case "wrong": try await input(r,"Open Safari")
            case "ambiguous": try await input(r,"Ask ChatGPT", confidence: 0.63)
            case "stale":
                try await r.model.routeDoubleTap(.init(text: "Ask ChatGPT", confidence: 1), began: Timebase.now - 3,
                                                 id: r.model.streamVersion, split: false)
                try await wait(r)
            default: try await input(r,"Ask ChatGPT")
            }
            if ["answer","action","multiple"].contains(test) {
                #expect(r.h.planner.requests.count == 1 && r.h.planner.requests[0].contains("Tail Remote"))
                let context = try #require(r.h.planner.contexts.first)
                #expect(context.recent.isEmpty && context.threads.isEmpty && context.previousApps.isEmpty && context.siteHost == nil)
                #expect((r.model.feedback?.title == "Synthetic help") == (test == "answer"))
            } else { #expect(r.h.planner.requests.isEmpty) }
            #expect(r.h.screen.ran.isEmpty && r.h.screen.prepared.isEmpty && r.h.t3.started.isEmpty)
            #expect(!r.model.capturing && !r.model.conversation.waiting)
        }
    }

    @Test func noUnrelatedActionsDuringPlannerQuestion() async throws {
        let r = rig()
        defer { r.model.shutdown() }
        r.h.planner.steps = [.clarify("Which app?")]
        try await start(r, words: "Help me organize several windows", limited: false)
        try #require(r.model.listeningForAnswer)
        try await input(r, "Lock my screen")
        #expect(!r.model.capturing && !r.model.conversation.waiting)
        #expect(r.h.screen.ran.isEmpty && r.h.planner.requests.count == 1)
    }
}

extension ResponseWindowTests {
    @Test func boundedGuidanceCanClarifyOneTimeWithoutHistory() async throws {
        for test in ["answer", "cancel", "expired", "sensitive", "repeated", "secretRequest", "inject"] {
            let h = Harness()
            h.policy.planner = true
            h.planner.steps = [.clarify(test == "secretRequest" ? "What is the password?" : "Which computer do you want to view?")]
            let first = await h.session.hear("Help me connect to Tail Remote", policy: h.policy, voiceBegan: h.now, limited: true)
            #expect(first.kind == .question && h.planner.requests.isEmpty)
            h.now += 1
            let second = await h.session.hear("Ask ChatGPT", policy: h.policy, voiceBegan: h.now, answering: true)
            if test == "secretRequest" {
                #expect(!h.session.waiting && second.kind == .message && !second.title.contains("password"))
                continue
            }
            try #require(second.kind == .question && h.session.waiting && !second.detail.isEmpty)
            let follow = test == "cancel" ? "Cancel" : test == "sensitive" ? "My code is 12345" :
                test == "inject" ? "Quit Safari" : "My office Mac mini over Tailscale."
            h.now += test == "expired" ? 48 : 1
            if test != "repeated" { h.planner.steps = [.answer("Use the viewer link.")] }
            let final = await h.session.hear(follow, policy: h.policy, voiceBegan: h.now, answering: true)
            #expect(!h.session.waiting && h.screen.prepared.isEmpty && h.session.memory.recent.isEmpty)
            #expect((final.title == "Use the viewer link.") == (test == "answer"))
            #expect(h.planner.requests.count == (["answer","repeated"].contains(test) ? 2 : 1))
            for context in h.planner.contexts {
                #expect(context.guidanceOnly && Set(context.json.keys) == ["clarifications"])
                #expect(context.clarifications.count <= 1)
            }
        }
    }

    @Test func syntheticFocusChangesNeverCarryCommandsAcrossApps() async throws {
        for scenario in ["terminal", "otherOwner", "otherApp", "secure", "editor", "low"] {
            let r = rig()
            defer { r.model.shutdown() }
            if scenario == "terminal" { r.testAppID = "com.apple.Terminal" }
            r.model.handle(.start(.hold))
            if scenario == "low" {
                r.model.handle(.abandon)
                let declined = await r.h.session.hear("Quit Safari", policy: r.model.settings.policy,
                                                      voiceBegan: Timebase.now, confidence: 0.4, limited: true)
                #expect(declined.kind == .failure)
            } else {
                r.feed(try AudioRig.synthetic("Quit Safari."))
                switch scenario {
                case "otherOwner": r.owner = ProcessIdentity(pid: 10, startSec: 1300, startUsec: 26)
                case "otherApp": r.testAppID = "com.example.Changed"
                case "secure": r.field = .protected
                case "editor": r.field = .text
                default: break
                }
                r.model.handle(.finish)
                try await wait(r)
            }
            #expect(!r.model.capturing && r.model.approval == nil && r.h.screen.prepared.isEmpty, "\(scenario)")
            #expect(r.h.planner.requests.isEmpty && r.inserts.isEmpty)
        }
    }

    @Test func speechConsentAndControlPhraseThroughDecoder() async throws {
        let r = rig()
        defer { r.model.shutdown() }
        r.h.planner.steps = [.clarify("Which computer do you mean?")]
        try await FocusVoiceTests().hold("Help me connect to Tail Remote.", r)
        try #require(r.model.listeningForAnswer && r.h.planner.requests.isEmpty)
        try await Task.sleep(for: .milliseconds(340))
        try await DoubleTapIntentTests().say("Ask ChatGPT.", in: r) { r.h.planner.requests.count == 1 && r.model.listeningForAnswer }
        r.h.planner.steps = [.answer("Use the viewer link.")]
        try await Task.sleep(for: .milliseconds(340))
        try await DoubleTapIntentTests().say("My office computer.", in: r) { !r.model.capturing && !r.model.busy }
        #expect(r.model.feedback?.title == "Use the viewer link." && r.h.planner.requests.count == 2)
        #expect(r.h.screen.prepared.isEmpty)
    }
}

extension ResponseWindowTests {
    // Opt-in with one synthetic spoken example. No app, domain, account,
    // screen, clipboard, microphone, file or conversation history is supplied.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOICE_TEST_PLANNER_TURNS"] == "1"))
    func guidanceWithSubscriptionNoExecution() async throws {
        let desktop = SyntheticDesktop()
        let flow = Conversation(planner: Planner(codex: Codex()), desktop: desktop, mail: SyntheticMail(),
                                t3: SyntheticT3(), ledger: Receipts(), subscription: { true })
        var policy = ControlPolicy()
        policy.planner = true
        let request = await flow.hear("Help me connect to Tail Remote", policy: policy, voiceBegan: Timebase.now, limited: true)
        try #require(request.kind == .question && request.title.contains("ChatGPT"))
        var result = await flow.hear("Ask ChatGPT", policy: policy, voiceBegan: Timebase.now, answering: true)
        let clarified = result.kind == .question
        if clarified {
            result = await flow.hear("My office Mac mini over Tailscale", policy: policy, voiceBegan: Timebase.now, answering: true)
        }
        #expect(result.kind == .message && result.title.folded.contains("tailremote"))
        #expect(!flow.waiting && desktop.prepared.isEmpty && flow.memory.recent.isEmpty)
        print("Private guidance fixture · clarification \(clarified), actions \(desktop.prepared.count)")
    }
}

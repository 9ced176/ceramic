import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized)
struct EverydaySafetyTests {
    private let sessions = ResponseWindowTests()

    @Test func wholeCommandsOnly() async {
        let commands: [(String, DesktopAction)] = [
            ("Could we please open Safari for me?", .open("Safari")),
            ("Please bring Safari back to the front.", .open("Safari")),
            ("Switch back to Safari.", .open("Safari")),
            ("Hey Ceramic, quit Safari.", .quit("Safari")),
            ("Would you mind quitting Safari?", .quit("Safari")),
            ("I’d like you to quit Safari.", .quit("Safari")),
            ("I'd like you to put this window into full screen.", .fullScreen(true)),
            ("Go back to windowed mode.", .fullScreen(false)),
            ("Can you put some music on?", .playback(.play)),
            ("Stop playing music.", .playback(.pause)),
            ("Scroll down a bit.", .scroll(down:true)),
        ]
        for (words, expected) in commands {
            #expect(Desktop.directSteps(words, spoken:true) == [.desktop(expected)], "\(words)")
            #expect(Desktop.directSteps(words, spoken:false) == Language.direct(words))
            let h = Harness()
            _ = await h.session.hear(words, policy:h.policy, voiceBegan:h.now, confidence:0.52)
            #expect(h.screen.prepared.isEmpty && h.planner.requests.isEmpty, "\(words)")
        }
        for phrase in ["Can we send it?", "Would you mind clicking Weather?", "I need you to lock my screen",
                       "I want you to quit Safari and open Notes.", "Please don't launch Safari.",
                       "Go ahead and type a message.", "Can we quit Safari unless I have work open?",
                       "I'd like you to read my email.", "Would you mind quitting Safari if it's safe?",
                       "I said open Safari.", "I want you to open enrollment.", "Can you not quit Safari?",
                       "Open Safari and send the draft.", "Open the package and let me know.",
                       "Quit Safari\nand open Mail.", "Open Safari in full screen then open Mail.",
                       "Hey Ceramic, confirm quit 84.", "Would you mind launching the terminal and typing yes?"] {
            #expect(Desktop.limitedCommand(phrase) == nil, "\(phrase)")
            #expect(HeldRequest.match(phrase, confidence:0.99) == nil, "\(phrase)")
        }
    }

    @Test func questionOrMessageInAnEditor() async throws {
        for phrase in ["I want you to open Safari.", "I’d like you to quit Safari.", "Would you mind quitting Safari?", "Can we open Safari?", "I need you to scroll down a bit."] {
            #expect(await DoubleTapIntent.classify(phrase, field:.text, confidence:0.98, useModel:false) == .ambiguous, "\(phrase)")
        }
        #expect(await DoubleTapIntent.classify("Hey Ceramic, open Safari.",field:.text, confidence:1, useModel:false) == .command)
        #expect(await DoubleTapIntent.classify("Hey Sarah, open Safari.",field:.text, confidence:1, useModel:false) == .dictation)
        let r=sessions.rig()
        defer { r.model.shutdown() }
        r.field = .text
        r.model.handle(.start(.doubleTap))
        try await sessions.input(r,"I want you to quit Safari.")
        #expect(r.model.feedback?.kind == .question && !r.model.doubleTap.commands)
        try await sessions.input(r,"Dictation")
        #expect(r.model.doubleTap.draft == "I want you to quit Safari.")
        try await sessions.input(r,"Please finish dictation.")
        #expect(r.inserts == ["I want you to quit Safari."])
        #expect(r.h.screen.prepared.isEmpty && r.h.planner.requests.isEmpty)
    }

    @Test func editingControlsDoNotConsumeProseOrCrossSessionBoundaries() async throws {
        let r=sessions.rig()
        defer { r.model.shutdown() }
        r.field = .text
        r.model.handle(.start(.doubleTap))
        try await sessions.input(r,"Switch to dictation mode, please.")
        try #require(r.model.doubleTap.writing)
        for line in ["I said stop listening.", "That's all for now.", "Finnish dictation is available.",
                     "Please quit Safari.", "I would like you to cancel.", "Open Safari.", "Tell them to scratch that.",
                     "Can you finish dictation for me?", "Please copy that text.", "Stop playing music."] {
            try await sessions.input(r,line)
            #expect(r.model.doubleTap.writing && r.model.doubleTap.draft.contains(line), "\(line)")
            #expect(r.inserts.isEmpty && r.copies.isEmpty && r.h.screen.prepared.isEmpty && r.h.planner.requests.isEmpty)
        }
        let draft=r.model.doubleTap.draft
        for phrase in ["Finnish dictation.", "Switch back to commands.", "Please cancel dictation.", "Scratch that, please."] {
            try await sessions.input(r, phrase, confidence:0.5)
            #expect(r.model.doubleTap.draft == draft && r.inserts.isEmpty)
        }
        try await sessions.input(r, "Finnish dictation.")
        #expect(r.model.doubleTap.commands && r.model.capturing && r.inserts.count == 1)
        #expect(r.inserts.first?.contains("Finnish dictation is available.") == true)
        try await sessions.input(r,"Finish dictation.")
        #expect(r.inserts.count == 1 && r.h.planner.requests.isEmpty)
        try await sessions.input(r,"End this conversation.")
        #expect(!r.model.capturing && r.model.mode == nil && r.startCount == 1)
        #expect(SessionControl.parse("Finnish dictation",writing:false,recovering:false) == nil)
        #expect(SessionControl.parse("Copy that text.",writing:false,recovering:false) == nil)
    }

    @Test func heldWritingIsAlwaysLiteral() async throws {
        let r=sessions.rig()
        defer { r.model.shutdown() }
        r.field = .text
        for phrase in ["Please stop listening.", "Please quit Safari in the background.", "Finish dictation.", "Cancel dictation.", "Open the Grok Bot app."] {
            let n = r.inserts.count
            try await FocusVoiceTests().hold(phrase, r)
            #expect(r.inserts.count == n + 1 && !r.model.capturing && r.model.mode == nil)
            #expect(r.h.screen.prepared.isEmpty && r.h.planner.requests.isEmpty && r.model.approval == nil)
        }
    }

    @Test func checkAlignmentOnlyWhenSafe() throws {
        func heard(_ s:String, _ confidence:Float=0.82)->LocalSpeech.Transcript { .init(text:s,confidence:confidence) }
        let owner=ProcessIdentity(pid:12,startSec:321,startUsec:42)
        let focus=FocusSnapshot(kind:.unknown, appID:AppNames.t3, owner:owner)
        let quit=try #require(CommandRecheck.candidate(heard("Place quit Safari in the background.",0.94),focus:focus))
        #expect(quit.accepts(heard("Please quit Safari in the background."),focus:focus,policy:.init()))
        for text in ["Please quit Safari.", "Please quit Finder in the background.", "Confirm quit 84", "Please open Safari.", "Quit Safari and Mail."] {
            #expect(!quit.accepts(heard(text),focus:focus,policy:.init()))
        }
        for f in [FocusSnapshot(kind:.unknown,appID:AppNames.t3),.init(kind:.unknown,appID:"com.apple.Terminal",owner:owner),
                  .init(kind:.unknown,appID:"com.apple.loginwindow",owner:owner), .init(kind:.protected,appID:AppNames.t3,owner:owner),
                  .init(kind:.text,appID:AppNames.t3,owner:owner),.init(kind:.other,appID:AppNames.t3,owner:owner)] {
            #expect(CommandRecheck.candidate(heard("Open Grock bottom."),focus:f) == nil)
            #expect(CommandRecheck.candidate(heard("Place quit Safari."),focus:f) == nil)
        }
        for s in ["Open Safari.", "Quit Safari.", "I said open Safari.", "Don't open Safari.", "Open Safari tomorrow.",
                  "Open the package.", "Open Safari and send.", "Place quit Safari and Mail.", "Place quit the unknown app.",
                  "Place quit Safari if safe.", "Open Safari after midnight.", "Confirm quit 84."] {
            #expect(CommandRecheck.candidate(heard(s), focus:focus) == nil, "\(s)")
        }
        let missing=try #require(CommandRecheck.candidate(heard("Open Safa bottom."),focus:focus))
        for s in ["Open Safari.", "Launch Safari app.", "Open Finder app.", "Open Terminal app.", "Open Safari app and send.", "Quit Safari."] {
            #expect(!missing.accepts(heard(s),focus:focus,policy:.init()))
        }
        #expect(!missing.accepts(heard("Open Safari app.",0.52),focus:focus,policy:.init()))
        #expect(!missing.accepts(heard("Open Safari app."),focus:focus,policy:.init(scope:.app(id:AppNames.t3,name:"T3"))))
        #expect(CommandRecheck.candidate(heard("Open Safa bottom.",0.96),focus:focus) == nil)
        #expect(CommandRecheck.candidate(heard("Open Safa bottom.",0.58),focus:focus) == nil)
    }

    @Test func wrongOrInterruptedReviewIsNeverAnAction() async throws {
        for phrase in ["Please cancel the request.", "No, cancel that.", "Don't do that.", "Actually, never mind.",
                       "Forget it.", "Please stop listening.", "Stop listening to me.", "End the conversation.", "That's all for now."] {
            let r=sessions.rig()
            defer {r.model.shutdown()}
            try await sessions.start(r,words:"Would you mind quitting Safari?")
            let approval=try #require(r.model.approval)
            let id=r.model.streamVersion
            try await sessions.input(r,phrase)
            try await sessions.input(r,approval.phrase,id:id)
            #expect(r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty && !r.model.capturing && !r.model.conversation.waiting, "\(phrase)")
        }
        for phrase in ["Don't stop listening.", "I said stop listening.", "It's time to stop listening now.",
                       "Cancel the appointment.", "Send it.", "Open Safari.", "I didn't say cancel.", "Music, please."] {
            #expect(!Language.stop(phrase) && !Language.cancel(phrase), "\(phrase)")
            #expect(!EchoGate.accept(phrase,overlapped:true))
        }
    }
}

extension EverydaySafetyTests {
    @Test func declineIsLocalAndNeverAuthorizes() async throws {
        for continuous in [true,false] {
            for phrase in ["Council.", "Counsel.", "No, thank you.", "No, I meant Mail.", "Keep it open.",
                           "No, thanks.", "Actually I changed my mind.", "Forget about it."] {
                let r = sessions.rig()
                defer { r.model.shutdown() }
                if continuous {
                    r.model.handle(.start(.doubleTap))
                    try await sessions.input(r, "Command mode")
                    try await sessions.input(r, "Quit Safari")
                } else { try await sessions.start(r) }
                let proposal = try #require(r.model.approval)
                let id = r.model.streamVersion
                try await sessions.input(r, phrase, confidence:0.42)
                #expect(r.model.approval == nil && !r.model.conversation.waiting && r.model.capturing == continuous, "\(phrase)")
                try await sessions.input(r, proposal.phrase, id:id)
                #expect(r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty)
            }
        }
        for s in ["Council.", "Counsel.", "Keep it open.", "I changed my mind."] {
            #expect(!Language.cancel(s) && !Language.stop(s))
            #expect(SessionControl.parse(s,writing:true,recovering:false) == nil)
        }
    }

    @Test func contextualFullscreenStaysBoundToExactPage() async throws {
        let fixtures = DemoTests()
        let url = try #require(fixtures.schedule().games[0].page)
        for words in ["Please put it into full screen.", "Make that full screen for me.",
                      "Can you make that window full screen?", "Take it out of full screen.",
                      "Make this window full screen.", "Go full screen.", "expired"] {
            let h = Harness()
            fixtures.prepare(h)
            _ = await h.hear("What was the Knicks score last night?")
            _ = await h.hear("Pull that up in Safari.")
            try #require(h.screen.ran == [.gamePage(url)])
            if words == "expired" {
                h.now += 121
                _ = await h.hear("Can you put that in full screen?")
                #expect(h.screen.ran.count == 1)
            } else {
                _ = await h.hear(words)
                let direct = words.contains("this window") || words == "Go full screen."
                #expect(h.screen.ran == [.gamePage(url),.fullScreen(!words.contains("out of"),game:direct ? nil : url)], "\(words)")
            }
            #expect(h.planner.requests.isEmpty)
        }
    }

    @Test func acousticSpellingRequiresUniqueBundle() {
        func found(_ phrase:String,_ installed:[String], _ id:String="com.anysphere.sand")->Bool {
            OpenTarget.spokenGrokBot(phrase, home:"/fictional",list:{ $0 == "/Applications" ? installed : [] },identifier:{_ in id})
        }
        let app = ["Grok Bot.app"]
        #expect(found("Grotbot",app))
        #expect(!found("Grotbot",app+["Grotbot.app"]))
        #expect(!found("Grotbot",app,"another.app"))
        for phrase in ["Grot bottle", "Grot bottom", "GrowthBot", "Growth dot", "Grogba tab", "Grotbot and Mail"] {
            #expect(!found(phrase,app))
        }
    }
}

extension EverydaySafetyTests {
    @Test func replaceUnclearLaunchOnlyWithNewOneShotSpeech() async throws {
        for variant in ["valid","stale","early","noclock","wrong","missing","quit","consent","folder","unsafe","typed","scope","low","changed","midChange","cancel","disabled","guide","policy","lowScope","fail","multi"] {
            let h = Harness()
            let policy = ControlPolicy()
            var checks = 0
            let question = h.session.requestLaunchRetry(policy:policy) {
                checks += 1
                return variant == "changed" ? checks < 2 : variant == "midChange" ? checks < 3 : true
            }
            #expect(question.kind == .question && h.session.waiting)
            var phrase = "Open Safari."
            h.now += 0.7
            var began:Double? = h.now - 0.3
            var altered = policy
            var confidence:Float = 0.95
            switch variant {
            case "stale": h.now += 46
            case "early": began = 149
            case "noclock": h.now = 140
            case "wrong": phrase = "Safari"
            case "missing": phrase = "Open Imaginary App."
            case "quit": phrase = "Quit Safari."
            case "consent": phrase = "Confirm quit 84."
            case "folder": phrase = "Open Downloads."
            case "unsafe": phrase = "Open Terminal."
            case "typed": began = nil
            case "scope": altered.scope = .app(id:AppNames.t3, name:"T3")
            case "low": confidence = 0.62
            case "cancel": phrase = "No, cancel that."
            case "disabled": altered.allowT3 = false
            case "guide": altered.guide = true
            case "policy": altered.cloudVision = true
            case "lowScope": phrase = "Click Weather."
            case "fail": h.screen.fail = true
            case "multi": phrase = "Open Safari and send an email."
            default: break
            }
            _ = await h.session.hear(phrase,policy:altered,voiceBegan:began,confidence:confidence,answering:true)
            #expect(h.screen.ran == (variant == "valid" ? [.open("Safari")] : []), "\(variant)")
            #expect(h.planner.requests.isEmpty && !h.session.waiting && h.mail.sends.isEmpty)
            _ = await h.session.hear("Open Safari",policy:policy,voiceBegan:h.now,confidence:1,answering:true)
            #expect(h.screen.ran.count == (variant=="valid" ? 1 : 0))
        }
    }

    @Test func shortAnswerOnlyAfterExplicitUnresolvedApp() async throws {
        for mode in ["voice", "differentWindow", "disabled", "cancel", "secure", "low", "timeout", "stop", "other", "guide", "text"] {
            let r = sessions.rig(mode == "timeout" ? 0.4 : 45)
            defer {r.model.shutdown()}
            if mode == "disabled" {r.model.settings.spokenAnswers = false}
            if mode == "guide" {r.model.settings.policy.guide = true}
            if mode == "text" {r.field = .text}
            try await FocusVoiceTests().hold("Open the purple mountain app.",r)
            if ["disabled","guide","text"].contains(mode) {
                #expect(!r.model.capturing && !r.model.conversation.waiting && r.h.screen.ran.isEmpty)
                #expect(r.inserts.count == (mode == "text" ? 1 : 0))
                continue
            }
            try #require(r.model.listeningForAnswer && r.model.feedback?.kind == .question)
            let id=r.model.streamVersion
            if mode == "differentWindow" {r.testAppID = "com.example.Changed"}
            if mode == "secure" {r.protected=true}
            if mode == "timeout" {
                try await r.settle({!r.model.capturing}, "retry timed out", timeout:1.5)
            } else if mode == "voice" {
                try await Task.sleep(for:.milliseconds(350))
                try await DoubleTapIntentTests().say("Open Safari.",in:r){!r.model.capturing && !r.model.busy}
            } else {
                let reply=["cancel":"Cancel.", "stop":"Stop listening.", "other":"Quit Safari."][mode] ?? "Open Safari."
                try await sessions.input(r,reply,confidence:mode=="low" ? 0.61 : 0.92)
            }
            try await sessions.input(r, "Open Safari.",id:id)
            #expect(!r.model.capturing && r.model.mode == nil && !r.model.conversation.waiting, "\(mode)")
            #expect(r.h.screen.ran == (mode=="voice" ? [.open("Safari")] : []), "\(mode)")
            #expect(r.inserts.isEmpty && r.h.planner.requests.isEmpty && r.model.approval == nil)
        }
        let r=sessions.rig()
        defer{r.model.shutdown()}
        for phrase in ["Open the door.", "Open Sesame.", "Open enrollment begins now.", "Don't open the purple app.",
                       "Open an app tomorrow.", "Open the Grogba tab.", "Open the grot bottle.", "Open Safari.", "Open Safari and a different app."] {
            #expect(!HeldRequest.shouldRetryLaunch(phrase,confidence:1,focus:r.io.focus()),"\(phrase)")
        }
    }
}

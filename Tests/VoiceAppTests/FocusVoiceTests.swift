import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct FocusVoiceTests {
    func rig(_ field: FieldKind) -> AudioRig {
        let rig = AudioRig(folder: FileManager.default.temporaryDirectory)
        rig.field = field
        rig.testAppID = AppNames.t3
        rig.model.settings.policy.planner = false
        return rig
    }

    func hold(_ input:String, _ rig: AudioRig, _ gesture:SpokenGesture = .hold) async throws {
        let samples = try AudioRig.synthetic(input)
        rig.model.handle(.start(gesture))
        try #require(rig.model.capturing)
        rig.feed(samples)
        rig.model.handle(.finish)
        try await rig.settle({ (rig.model.mode == nil || rig.model.listeningForAnswer) && !rig.model.busy }, "held phrase")
        print("Synthetic fixture",input,rig.model.feedback?.title ?? "-",rig.h.screen.ran.count,rig.inserts.count)
    }

    @Test func sameSpokenRequestAtDifferentFocus() async throws {
        let r = rig(.unknown)
        defer { r.model.shutdown() }
        try await hold("Open Safari.",r)
        try await hold("Make this full screen.",r)
        try await hold("Quit Safari.",r)
        try #require(r.model.approval?.review.kind == .quit && r.model.listeningForAnswer && r.model.capturing)
        #expect(r.h.screen.ran == [.open("Safari"), .fullScreen(true)])
        try await DoubleTapIntentTests().say("Cancel.", in: r) { r.model.mode == nil && !r.model.capturing }
        #expect(r.model.approval == nil && !r.model.conversation.waiting)
        r.field = .text
        try await hold("Quit Safari.",r)
        #expect(r.inserts.count == 1 && r.inserts.first?.folded.contains("safari") == true)
        #expect(!r.model.capturing && r.model.approval == nil)
        try await hold("Quit Safari.",r,.explicitCommand)
        try #require(r.model.listeningForAnswer)
        r.model.cancelFromCard()
        #expect(!r.model.capturing && !r.model.conversation.waiting)
        r.field = .other
        try await hold("Quit Safari.",r)
        try #require(r.model.approval?.review.kind == .quit && r.model.listeningForAnswer)
        r.model.handle(.cancel)
        #expect(!r.model.capturing && r.model.approval == nil)
        #expect(r.h.screen.ran.count == 2 && r.h.planner.requests.isEmpty)
    }

    @Test func actualDecoderHeldQuitAndCodedVoiceAnswer() async throws {
        let r = rig(.unknown)
        defer { r.model.shutdown() }
        for voice in ["Daniel", "Karen", "Samantha"] {
            let samples = try AudioRig.synthetic("Quit Safari.", voice: voice)
            r.model.handle(.start(.hold))
            r.feed(samples)
            r.model.handle(.finish)
            try await r.settle({ !r.model.busy && (r.model.listeningForAnswer || r.model.mode == nil) }, "first request")
            try #require(r.model.listeningForAnswer && r.model.capturing && r.model.approval?.review.kind == .quit)
            if voice != "Samantha" {
                try await DoubleTapIntentTests().say("Cancel.", in: r) { !r.model.capturing && r.model.approval == nil }
                #expect(r.h.screen.ran.isEmpty)
            }
        }
        try await r.confirm(.quit)
        try await r.settle({ r.model.mode == nil && !r.model.busy }, "response must stop")
        #expect(!r.model.capturing && !r.model.conversation.waiting && r.h.screen.ran == [.quit("Safari")])
        #expect(r.h.planner.requests.isEmpty && r.inserts.isEmpty)
    }

    @Test func verifiedAppInFullScreenOrNoAction() async throws {
        for phrase in ["Open Safari in full screen.", "Open Safari and full screen.", "Open Safari and make it full screen.",
                       "Could you open Safari and then make that fullscreen?", "Launch Safari, then go full screen."] {
            #expect(Desktop.directSteps(phrase, spoken: true) == [.desktop(.openFullScreen("Safari"))])
            #expect(HeldRequest.match(phrase, confidence: 0.92) == .local)
            #expect(await DoubleTapIntent.classify(phrase, field: .text, confidence: 0.92, useModel: false) == .command)
        }
        for phrase in ["Open the package in full screen.", "Open Safari and lock my screen",
                       "Open Safari and Notes in full screen.", "Open my Downloads folder in full screen.",
                       "Open enrollment in full screen", "Don't open Safari in full screen",
                       "Open Safari, then quit it and make it full screen."] {
            #expect(HeldRequest.match(phrase, confidence: 0.95) == nil, "\(phrase)")
        }
        let r = rig(.unknown)
        defer { r.model.shutdown() }
        try await hold("Open Safari in full screen.", r)
        #expect(r.h.screen.ran == [.openFullScreen("Safari")] && r.h.planner.requests.isEmpty)
        #expect(!r.model.capturing)
    }

    @Test func playbackAndConsentAtUnknownFocus() async throws {
        let r = rig(.unknown)
        defer { r.model.shutdown() }
        try await hold("Play some music.",r)
        try await hold("Pause it.",r)
        #expect(r.h.screen.ran == [.playback(.play),.playback(.pause)])
        #expect(!r.model.capturing)
        var shares = 0
        r.model.settings.policy.planner = true
        r.model.settings.policy.cloudVision = true
        r.model.conversation.observeScreen = { _,_ in
            ScreenContext(title: "Example", local: "Orchard", valid: { true }, explain: { shares += 1; return "Explained." })
        }
        try await hold("What's on my screen?",r)
        try #require(r.model.listeningForAnswer && r.model.feedback?.kind == .question)
        try await DoubleTapIntentTests().say("Cancel.",in:r){ !r.model.capturing && !r.model.conversation.waiting }
        #expect(shares == 0 && r.h.planner.requests.isEmpty)
    }

    @Test func oneContinuousVoiceSession() async throws {
        let r = rig(.text)
        defer { r.model.shutdown() }
        let harness = DoubleTapIntentTests()
        r.model.handle(.start(.doubleTap))
        try await harness.say("Start dictation.", in:r){ r.model.doubleTap.writing }
        try await harness.say("Open Safari.", in:r){ r.model.doubleTap.draft.folded.contains("safari") }
        try await harness.say("Finish dictation.", in:r){ r.inserts.count==1 }
        try #require(r.h.screen.ran.isEmpty && r.model.capturing)
        try await harness.say("Open Safari.", in:r){ r.h.screen.ran.count==1 }
        r.field = .unknown
        try await harness.say("Make this full screen.", in:r){ r.h.screen.ran.count==2 }
        try await harness.say("Exit full screen.", in:r){ r.h.screen.ran.count==3 }
        try await harness.say("Play some music.", in:r){ r.h.screen.ran.count==4 }
        try await harness.say("Pause it.", in:r){ r.h.screen.ran.count==5 }
        try await harness.say("Quit Safari.", in:r){ r.model.approval?.review.kind == .quit }
        try #require(r.model.capturing && r.model.mode == .assistant)
        try await harness.say("Cancel.", in:r){ r.model.approval == nil && r.model.capturing }
        print("Synthetic continuous flow", r.h.screen.ran.map(\.summary), "inserts",r.inserts.count)
        try await harness.say("Stop listening.",in:r){ r.model.mode == nil }
        #expect(r.h.screen.ran.count==5 && r.h.planner.requests.isEmpty)
    }

    @Test func scratchThatUserChecklist() async throws {
        let r = rig(.text)
        defer { r.model.shutdown() }
        let h = DoubleTapIntentTests()
        r.model.handle(.start(.doubleTap))
        try await h.say("Start dictation.", in:r){ r.model.doubleTap.writing }
        try await h.say("We should meet on Tuesday.", in:r){ r.model.doubleTap.draft.folded.contains("tuesday") }
        try await h.say("Actually, let’s meet on Friday.", in:r){ r.model.doubleTap.draft.folded.contains("friday") }
        try await h.say("Scratch that.", in:r){ !r.model.doubleTap.draft.folded.contains("friday") }
        try await h.say("Let’s meet on Thursday.", in:r){ r.model.doubleTap.draft.folded.contains("thursday") }
        try await h.say("Finish dictation.", in:r){ r.inserts.count==1 }
        print("Synthetic dictation fixture", r.inserts)
        #expect(!r.inserts[0].folded.contains("friday") && r.inserts[0].folded.contains("thursday"))
        #expect(r.model.capturing && r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty)
    }
}

import AppKit
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct DoubleTapIntentTests {
    func session() throws -> AudioRig {
        let rig = AudioRig(folder: URL(fileURLWithPath: try #require(AudioLoopTests.folder)))
        rig.model.handle(.start(.doubleTap))
        return rig
    }

    func say(_ words: String, in rig: AudioRig, until done: () -> Bool) async throws {
        try #require(rig.model.capturing && rig.model.mode == .assistant)
        try rig.synthesize(words)
        try await rig.settle(done, words, timeout: 8)
    }

    @Test func routing() async {
        for text in ["Open Safari and find my flight.", "Click the blue button.", "Help me set this up.", "What is on my screen?"] {
            #expect(await DoubleTapIntent.classify(text, field: .text, confidence: 1) == .command)
        }
        #expect(await DoubleTapIntent.classify("Hey Josh, open Safari.", field: .text, confidence: 1) == .dictation)
        #expect(await DoubleTapIntent.classify("Can you send me the report?", field: .text, confidence: 1) == .ambiguous)
        #expect(await DoubleTapIntent.classify("Open Safari", field: .text, confidence: 0.41) == .ambiguous)
        #expect(await DoubleTapIntent.classify("Quit smoking", field: .text, confidence: 0.95, useModel: false) == .ambiguous)
        #expect(await DoubleTapIntent.classify("Quit the job", field: .text, confidence: 0.95, useModel: false) == .ambiguous)
        #expect(await DoubleTapIntent.classify("Quit it", field: .text, confidence: 0.95, useModel: false) == .ambiguous)
        #expect(await DoubleTapIntent.classify("Quit Safari", field: .text, confidence: 0.95, useModel: false) == .command)
        #expect(SpokenRequest("Hey Ceramic, would you mind pausing music?")?.simpleAction == .playback(.pause))
        #expect(SpokenRequest("Okay, do you mind opening Safari?")?.launchName == "Safari")
        #expect(SpokenRequest("mind opening Safari")?.launchName == nil)
        var session = DoubleTapSession()
        session.append("The first sentence. The second sentence.")
        session.removeSentence()
        #expect(session.draft == "The first sentence.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_INTENT_LOCAL"] == "1"))
    func localModel() async {
        for text in ["I wanted to follow up with you on the proposal.", "I think we should do that tomorrow."] {
            #expect(await DoubleTapIntent.predict(text, field: .text) == .dictation)
        }
        #expect(await DoubleTapIntent.predict("Open Safari and find my flight.", field: .text) == .command)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func literalThenCommandAndBack() async throws {
        let rig = try session()
        defer { rig.model.shutdown() }
        try await say("Hey Josh, following up on our conversation yesterday.", in: rig) { rig.model.doubleTap.writing }
        try await say("Open Safari.", in: rig) { rig.model.preview.folded.contains("safari") }
        try await say("Scratch that.", in: rig) { !rig.model.preview.folded.contains("safari") }
        try await say("Click the blue button.", in: rig) { rig.model.preview.folded.contains("blue") }
        #expect(rig.inserts.isEmpty && rig.h.screen.prepared.isEmpty && rig.h.planner.requests.isEmpty)
        try await say("Finish dictation.", in: rig) { rig.inserts.count == 1 }
        #expect(rig.inserts[0].folded.contains("yesterday") && rig.inserts[0].folded.contains("click the blue"))
        try await say("Scroll down.", in: rig) { rig.h.screen.ran == [.scroll(down: true)] }
        try await say("Start dictation.", in: rig) { rig.model.doubleTap.writing }
        try await say("Lock my screen.", in: rig) { rig.model.preview.folded.contains("lock") }
        rig.model.handle(.start(.doubleTap))
        try await rig.settle({ rig.model.mode == nil }, "double tap finish")
        #expect(rig.inserts.count == 2 && rig.startCount == 1 && rig.h.screen.ran.count == 1)
        #expect(rig.h.planner.requests.isEmpty && rig.h.session.memory.recent.isEmpty)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func ambiguity() async throws {
        for choice in ["Dictation.", "Command.", "Cancel."] {
            let rig = try session()
            defer { rig.model.shutdown() }
            rig.h.planner.steps = [.answer("Synthetic answer")]
            try await say("Can you send me the report?", in: rig) { rig.model.feedback?.title == "Dictation or command?" }
            #expect(rig.h.planner.requests.isEmpty && rig.inserts.isEmpty)
            try await Task.sleep(for: .milliseconds(350))
            try await say(choice, in: rig) { rig.model.feedback?.title != "Dictation or command?" }
            if choice == "Dictation." {
                try await say("Stop listening.", in: rig) { rig.model.mode == nil }
                #expect(rig.inserts.first?.folded.contains("report") == true && rig.h.planner.requests.isEmpty)
            } else if choice == "Command." {
                try await rig.settle({ !rig.h.planner.requests.isEmpty }, "missing original request")
                #expect(rig.h.planner.requests.first?.folded.contains("report") == true && rig.inserts.isEmpty)
            } else { #expect(rig.h.planner.requests.isEmpty && rig.inserts.isEmpty) }
        }
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func movedAndCancelled() async throws {
        let rig = try session()
        defer { rig.model.shutdown() }
        rig.insertResult = .moved
        try await say("Hello Josh, how are you?", in: rig) { rig.model.doubleTap.writing }
        try await say("Finish dictation.", in: rig) { rig.model.recovery != nil }
        #expect(rig.inserts.isEmpty && rig.h.planner.requests.isEmpty && rig.model.mode == .assistant)
        #expect(rig.model.capturing && rig.model.recovery?.folded.contains("hello") == true)
        try await say("Start dictation.", in: rig) { rig.model.doubleTap.writing }
        try await say("Cancel dictation.", in: rig) { rig.model.doubleTap.commands }
        #expect(rig.inserts.isEmpty && rig.model.doubleTap.draft.isEmpty && rig.h.planner.requests.isEmpty)
    }
}

extension DoubleTapIntentTests {
    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func longLocalSpeech() async throws {
        let rig = try session()
        defer { rig.model.shutdown() }
        try await say("Hey Josh, here are the notes.", in: rig) { rig.model.doubleTap.writing }
        let block = try rig.samples("long")
        #expect(block.count * 2 > Recording.rate * 90)
        for count in 1...2 {
            rig.feed(block, endpoint: true)
            try await rig.settle({
                rig.model.doubleTap.draft.folded.components(separatedBy: "the total").count > 3 * count
            }, "long dictation segment", timeout: 25)
            #expect(rig.model.mode == .assistant && rig.inserts.isEmpty && rig.h.screen.ran.isEmpty)
        }
        try await say("Stop listening.", in: rig) { rig.model.mode == nil }
        let text = try #require(rig.inserts.first?.folded)
        for marker in ["updated schedule","the total","not approve"] {
            #expect(text.components(separatedBy: marker).count == 7)
        }
        #expect(rig.inserts.count == 1 && rig.h.planner.requests.isEmpty && rig.h.screen.prepared.isEmpty)
    }
}

extension DoubleTapIntentTests {
    @Test func messageImperativesAndSentenceBoundaries() async {
        for text in ["Please open the package and let me know what you think.",
                     "Open enrollment starts on Monday.", "Can you open the door for me?"] {
            #expect(await DoubleTapIntent.classify(text, field: .text, confidence: 1) == .ambiguous)
        }
        for text in ["Open Safari.", "Please open Safari and find my flight."] {
            #expect(await DoubleTapIntent.classify(text, field: .text, confidence: 1) == .command)
        }
        for text in ["Please pay $2.50 tomorrow.", "Send it to Dr. Smith.", "Check example.com later."] {
            var session = DoubleTapSession()
            session.append("Keep this.")
            session.append(text)
            session.removeSentence()
            #expect(session.draft == "Keep this.")
        }
    }
}

extension DoubleTapIntentTests {
    @Test func noModelFallbackPreservesCommandsAndAmbiguity() async {
        for field in [FieldKind.other, .text] {
            for words in ["Okay, can you uh check if the Knicks are playing tonight?",
                          "Draft an email to Morgan saying Thanks.", "Open Apple Music.", "Lock my screen."] {
                #expect(await DoubleTapIntent.classify(words, field: field, confidence: 1, useModel: false) == .command)
            }
        }
        for words in ["Open enrollment starts on Monday.", "Please send me the report.", "Can you open the door?"] {
            #expect(await DoubleTapIntent.classify(words, field: .text, confidence: 1, useModel: false) == .ambiguous)
        }
        #expect(await DoubleTapIntent.classify("I think this is ready.", field: .text, confidence: 1, useModel: false) == .dictation)
    }

    @Test(.enabled(if: AudioLoopTests.folder != nil))
    func lowConfidenceModeSwitchAndNoFieldStayLocal() async throws {
        let rig = try session()
        defer { rig.model.shutdown() }
        for control in ["start dictation", "command mode"] {
            try await rig.model.routeDoubleTap(.init(text: control, confidence: 0.45), began: Timebase.now, id: rig.model.streamVersion, split: false)
            #expect(!rig.model.doubleTap.writing && !rig.model.doubleTap.commands)
        }
        rig.field = .other
        try await say("Start dictation.", in: rig) { rig.model.doubleTap.commands }
        #expect(rig.model.mode == .assistant && rig.model.capturing)
        try await say("Scroll down.", in: rig) { rig.h.screen.ran == [.scroll(down: true)] }
        #expect(rig.inserts.isEmpty && rig.h.planner.requests.isEmpty)
    }
}

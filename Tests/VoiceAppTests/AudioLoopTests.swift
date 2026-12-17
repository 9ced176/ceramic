import AppKit
import Foundation
import Testing
@testable import VoiceApp

/// Only device boundaries are substituted. The stream, held and continuous
/// sessions, endpointing, Core ML decoding, routing, UI state, cancellation
/// and review checks are the same implementations used in the shipped app.
@MainActor
final class AudioRig {
    let h = Harness(liveTime: true)
    let folder: URL
    var field: FieldKind = .text
    var testAppID = "fixture.example"
    var owner = ProcessIdentity(pid: 10, startSec: 1200, startUsec: 24)
    var protected = false
    var startCount = 0
    var refuseMic = false
    var refuseEdit = false
    var responseLimit: Double = 45
    var copies = [String]()
    var insertResult: FocusSnapshot.Result = .verified
    var inserts: [String] = []
    var sink: AsyncStream<MicInput.Packet>.Continuation?
    var fixture = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 160))
    lazy var io = VoiceIO(focus: { [unowned self] in FocusSnapshot(kind: field, appID: testAppID, owner: owner) },
                          protected: { [unowned self] in protected },
                          start: { [unowned self] in
        if refuseMic { throw MacIssue("Synthetic mic unavailable.") }
        startCount += 1
        let (stream, writer) = AsyncStream<MicInput.Packet>.makeStream()
        sink = writer
        return stream
    }, stop: { [unowned self] in sink?.finish(); sink = nil }, insert: { [unowned self] _, text in
        if refuseEdit { throw MacIssue("Synthetic write failure.") }
        if insertResult == .verified {
            fixture.insertText(text, replacementRange: fixture.selectedRange())
            inserts.append(text)
        }
        return insertResult
    }, copyLocally: { [unowned self] in copies.append($0); return true })
    lazy var model: MacModel = {
        let app = MacModel(assets: Assets(root: URL(fileURLWithPath: ProcessInfo.processInfo.environment["VOICE_ASSETS"] ?? "/unavailable")),
            isolated: true, io: io, workflow: h.session, screen: h.screen, responseLimit: responseLimit)
        app.permissions = AccessState(mic: true, accessibility: true, keys: true, screen: true)
        app.start()
        return app
    }()
    init(folder: URL) { self.folder = folder }
    func samples(_ file: String) throws -> [Float] {
        try LocalSpeech.samples(at: folder.appendingPathComponent(file + ".wav"))
    }
    func feed(_ samples: [Float], endpoint: Bool = false) {
        if endpoint { sink?.yield(.samples([Float](repeating: 0, count: 5000))) }
        for start in stride(from: 0, to: samples.count, by: 672) {
            sink?.yield(.samples(Array(samples[start..<min(start + 672, samples.count)])))
        }
        if endpoint { sink?.yield(.samples([Float](repeating: 0, count: 24_000))) }
    }
    func feed(_ file: String, endpoint: Bool = false) throws { feed(try samples(file), endpoint: endpoint) }
    func settle(_ condition: () -> Bool, _ description: String, timeout: Double = 16) async throws {
        let until = Timebase.now + timeout
        while !condition(), Timebase.now < until { try await Task.sleep(for: .milliseconds(24)) }
        guard condition() else {
            throw MacIssue("\(description) · \(model.mode?.rawValue ?? "off") · \(model.working ?? model.feedback?.title ?? "no result")")
        }
    }
    func dictate(_ name: String) async throws {
        model.handle(.start(.hold))
        try #require(model.mode == .dictate && model.capturing)
        try feed(name)
        model.handle(.finish)
        try await settle({ !self.model.busy && self.model.mode == nil }, "dictation did not finish")
    }
    func speak(_ name: String, until condition: () -> Bool) async throws {
        try #require(model.capturing && model.mode == .assistant)
        try feed(name, endpoint: true)
        try await settle(condition, "no response to \(name)")
    }
    func confirm(_ expected: Review.Kind) async throws {
        let pass = try #require(model.approval)
        try #require(pass.review.kind == expected)
        if Timebase.now - pass.issued < 0.35 { try await Task.sleep(for: .milliseconds(350)) }
        try synthesize(pass.phrase)
        try await settle({
            !self.model.busy && (self.model.approval?.id != pass.id ||
                self.model.feedback?.spoken?.hasPrefix("Still waiting.") == true)
        }, "approval for \(expected.rawValue) did not transcribe", timeout: 35)
        // The decoder occasionally returns “sent” for “send.” Exercise
        // the same explicit re-challenge as a user. Never repeat a write.
        if model.approval?.id == pass.id {
            try synthesize("New code.")
            try await settle({ self.model.approval?.id != pass.id && !self.model.busy }, "code did not change")
            let replacement = try #require(model.approval)
            try #require(replacement.review == pass.review && replacement.deadline == pass.deadline)
            try await Task.sleep(for: .milliseconds(350))
            try synthesize(replacement.phrase)
            try await settle({ self.model.approval?.id != replacement.id && !self.model.busy }, "new code did not transcribe", timeout: 35)
        }
    }
    func synthesize(_ phrase: String) throws {
        feed(try Self.synthetic(phrase), endpoint: true)
    }
    static func synthetic(_ phrase: String, voice: String = "Samantha") throws -> [Float] {
        // Generate a new local recording for the actual random challenge.
        // Never play a synthesized reply into the user's speakers.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, "-v", voice, "--file-format=WAVE", "--data-format=LEI16@16000", phrase]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)
        return try LocalSpeech.samples(at: file)
    }
}

@Suite(.serialized)
@MainActor
struct AudioLoopTests {
    nonisolated static var folder: String? { ProcessInfo.processInfo.environment["VOICE_TEST_SYNTHETIC_SPEECH"] }
    private func rig() throws -> AudioRig {
        let dir = try #require(Self.folder)
        let rig = AudioRig(folder: URL(fileURLWithPath: dir))
        try #require(rig.model.assets.hasVoice)
        return rig
    }

    @Test(.enabled(if: folder != nil))
    func systemFeedbackRendersLocallyWithoutPlayback() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        try await FeedbackProbe.check(rig.model.speech)
        #expect(rig.startCount == 0 && !rig.model.capturing)
    }

    @Test(.enabled(if: folder != nil))
    func literalCommandsAreAlwaysTextAndNoTasksRun() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        for word in ["literal", "send", "stop", "approve", "deny", "batch", "find", "correction", "punctuation"] {
            try await rig.dictate(word)
        }
        #expect(rig.inserts.count == 9)
        #expect(rig.inserts[0].folded == "send, delete, stop.")
        #expect(rig.inserts[2].utterance.folded == "stop")
        #expect(rig.inserts[3].contains("46"))
        #expect(rig.inserts[4].folded.contains("don't send"))
        #expect(rig.inserts[7].contains("meet Wednesday"))
        #expect(rig.inserts[8].contains("\n\n"))
        #expect(rig.fixture.string == rig.inserts.joined())
        #expect(rig.h.t3.started.isEmpty && rig.h.mail.queries.isEmpty && rig.h.mail.sends.isEmpty)
        #expect(rig.h.planner.requests.isEmpty && rig.h.screen.prepared.isEmpty)
        #expect(await rig.model.deixis.livePID() == nil)
    }

    @Test(.enabled(if: folder != nil))
    func changedFocusRecoveryProtectedAndUnverified() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        rig.field = .protected
        rig.model.handle(.start(.hold))
        rig.model.handle(.start(.doubleTap))
        #expect(rig.startCount == 0)
        rig.field = .text
        for result in [FocusSnapshot.Result.moved, .unverified, .unsupported] {
            rig.insertResult = result
            try await rig.dictate("insert")
            #expect(rig.model.recovery?.contains("not approve") == true)
            #expect(rig.fixture.string.isEmpty)
        }
        rig.model.handle(.emergency)
        #expect(rig.model.recovery == nil && rig.model.mode == nil)
        #expect(rig.h.screen.prepared.isEmpty && rig.h.planner.requests.isEmpty)
    }

    @Test(.enabled(if: folder != nil))
    func heldCommandOutsideEditorsAndOverrideInside() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        rig.field = .other
        rig.model.handle(.start(.hold))
        try #require(rig.model.mode == .command)
        try rig.feed("open")
        rig.model.handle(.finish)
        try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "command did not settle")
        #expect(rig.h.screen.ran == [.open("T3")])
        rig.field = .text
        rig.model.handle(.start(.explicitCommand))
        try rig.feed("switch")
        rig.model.handle(.finish)
        try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "override did not settle")
        #expect(rig.h.screen.ran.count == 2)
        #expect(rig.inserts.isEmpty && rig.h.planner.requests.isEmpty)
        rig.model.handle(.start(.hold))
        try rig.feed("literal")
        rig.model.handle(.abandon)
        #expect(rig.inserts.isEmpty && !rig.model.capturing && rig.model.mode == nil)
    }

    @Test(.enabled(if: folder != nil))
    func aDroppedBufferInvalidatesTheWholeInput() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        for field in [FieldKind.text, .other] {
            rig.field = field
            rig.model.handle(.start(.hold))
            let source = CaptureHealth()
            rig.sink?.yield(.samples(try rig.samples("batch"), health: source))
            source.failed()
            rig.model.handle(.finish)
            try await rig.settle({ rig.model.mode == nil && !rig.model.busy }, "audio fault did not stop")
            #expect(rig.model.feedback?.kind == .failure && rig.model.approval == nil)
        }
        #expect(rig.inserts.isEmpty && rig.h.screen.prepared.isEmpty && rig.h.planner.requests.isEmpty)
    }

    @Test(.enabled(if: folder != nil))
    func automaticCommandRechecksFieldAndOwnerBeforeRouting() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        for field in [FieldKind.text, .protected, .unknown, .other] {
            rig.field = .other
            rig.model.handle(.start(.hold))
            try rig.feed("batch")
            rig.field = field
            if field == .other { rig.owner = ProcessIdentity(pid: 10, startSec: 1201, startUsec: 24) }
            rig.model.handle(.finish)
            try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "command did not settle")
            #expect(rig.model.feedback?.kind == .failure)
        }
        #expect(rig.inserts.isEmpty && rig.h.planner.requests.isEmpty)
        #expect(rig.h.screen.prepared.isEmpty && rig.h.t3.started.isEmpty)
    }

    @Test(.enabled(if: folder != nil))
    func silenceAndSwitchingToContinuousKeepTheOriginalReview() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        rig.model.submit("Start a new thread in Studio to review the menu.")
        try await rig.settle({ rig.model.approval != nil }, "no review")
        let review = try #require(rig.model.approval)
        rig.model.handle(.start(.explicitCommand))
        rig.feed([Float](repeating: 0, count: 16_000))
        rig.model.handle(.finish)
        try await rig.settle({ rig.model.mode == nil }, "silence did not end")
        #expect(rig.model.approval == review)
        rig.model.handle(.start(.doubleTap))
        #expect(rig.model.approval == review && rig.model.mode == .assistant)
        try await rig.speak("cancel") { rig.model.approval == nil && rig.model.feedback?.title == "Cancelled." }
        #expect(rig.h.t3.started.isEmpty && !rig.h.session.waiting)
    }

    @Test(.enabled(if: folder != nil))
    func aSpokenRequestCanReplaceButNeverApproveItsChallenge() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        rig.model.settings.policy.planner = false
        rig.model.handle(.start(.doubleTap))
        try await rig.speak("batch") { rig.model.approval?.review.kind == .launch }
        let first = try #require(rig.model.approval)
        try rig.synthesize("New code.")
        try await rig.settle({ rig.model.approval?.id != first.id && !rig.model.busy }, "no new spoken challenge")
        let replacement = try #require(rig.model.approval)
        #expect(replacement.review == first.review && replacement.number != first.number)
        #expect(replacement.deadline == first.deadline && rig.h.t3.started.isEmpty)
        try rig.synthesize(first.phrase)
        try await rig.settle({ rig.model.feedback?.spoken?.hasPrefix("Still waiting.") == true }, "stale challenge not rejected")
        #expect(rig.model.approval == replacement && rig.h.t3.started.isEmpty)
        try await rig.speak("cancel") { rig.model.approval == nil }
        #expect(rig.h.t3.started.isEmpty && rig.h.planner.requests.isEmpty)
    }

    @Test(.enabled(if: folder != nil))
    func lockedDictationWritesOnceAcrossARealLongRecording() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        let audio = try rig.samples("long")
        try #require(audio.count > Recording.rate * 60)
        rig.model.handle(.toggleLock)
        try #require(rig.model.mode == .locked)
        rig.feed(audio)
        rig.model.handle(.finish)  // a modifier release is ignored while locked
        try await rig.settle({ !rig.model.preview.isEmpty }, "no local preview")
        #expect(rig.inserts.isEmpty && rig.model.capturing)
        rig.model.handle(.toggleLock)
        try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "locked recording did not finish", timeout: 25)
        try #require(rig.inserts.count == 1)
        let text = rig.inserts[0].folded
        for phrase in ["updated schedule", "thursday", "final design", "not approve", "project notes", "the total"] {
            #expect(text.components(separatedBy: phrase).count == 4)
        }
        #expect(rig.h.planner.requests.isEmpty && rig.h.screen.prepared.isEmpty)
    }

    @Test(.enabled(if: folder != nil))
    func realContinuousSpeechThroughSyntheticWorkspacesAndVoiceApprovals() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        rig.model.settings.policy.planner = false
        rig.model.handle(.start(.doubleTap))
        try #require(rig.model.mode == .assistant)
        try await rig.speak("batch") { rig.model.approval?.review.kind == .launch }
        #expect(rig.h.t3.started.isEmpty)
        try await rig.confirm(.launch)
        try #require(rig.h.t3.started.count == 3)
        #expect(rig.h.t3.started.map { $0.instruction.folded } == ["check the menu", "check the layout", "write a guide"])
        try await rig.speak("find") { rig.h.session.memory.selected != nil }
        try await rig.speak("share") { rig.model.approval?.review.kind == .share }
        #expect(rig.h.t3.messages.isEmpty)
        try await rig.confirm(.share)
        #expect(rig.h.t3.messages.first?.0 == rig.h.t3.started[1])
        try await rig.speak("reply") { rig.h.session.memory.draft != nil }
        #expect(rig.h.mail.sends.isEmpty)
        try await rig.speak("send") { rig.model.approval?.review.kind == .send }
        try await rig.speak("cancel") { rig.model.approval == nil && rig.model.feedback?.title == "Cancelled." }
        #expect(rig.h.mail.sends.isEmpty)
        try await rig.speak("send") { rig.model.approval?.review.kind == .send }
        try await rig.confirm(.send)
        #expect(rig.h.mail.sends.count == 1)
        try await rig.speak("stop") { rig.model.mode == nil }
        #expect(!rig.model.capturing && rig.h.session.memory.threads.isEmpty)
        #expect(rig.inserts.isEmpty && rig.h.planner.requests.isEmpty)
    }

    /// Feed 45 minutes faster than real time. Use the real rolling decoder,
    /// reuse cache, preview cadence and pause splitting. Keep only one
    /// 90-second block of source PCM in memory to avoid masking leaks.
    @Test(.enabled(if: folder != nil && ProcessInfo.processInfo.environment["VOICE_TEST_LONG_SPEECH"] == "1"))
    func dictationAtDurationLimit() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        var recording = Recording()
        let speech = rig.model.speech
        let format = DictationFormat()
        let blockLength = Recording.rate * 90
        var block = try rig.samples("long")
        try #require(block.count < blockLength)
        block.append(contentsOf: [Float](repeating: 0, count: blockLength - block.count))
        var previews = 0
        let start = Timebase.now
        for _ in 0..<30 {
            for offset in stride(from: 0, to: blockLength, by: 4_000) {
                try #require(!recording.full)
                let samples = Array(block[offset..<(offset + 4_000)])
                if try await recording.append(samples, speech: speech, format: format, writing: true) != nil { previews += 1 }
            }
        }
        try #require(recording.full && recording.elapsed == 2700 && previews > 100)
        let result = try await recording.finish(speech: speech, format: format, writing: true)
        let content = result.text.folded
        for phrase in ["updated schedule", "thursday", "final design", "not approve", "project notes", "the total"] {
            #expect(content.components(separatedBy: phrase).count - 1 == 90, "Missing or repeated phrase \(phrase)")
        }
        print(String(format: "Long dictation · 2700 seconds · %d previews · %d characters · %.2f s wall time",
                     previews, result.text.count, Timebase.now - start))
        #expect(rig.startCount == 0 && rig.h.planner.requests.isEmpty && rig.h.screen.prepared.isEmpty)
    }

    @Test(.enabled(if: folder != nil))
    func interruptionCancelsPlannerAndClearsListeningOnEmergency() async throws {
        let rig = try rig()
        defer { rig.model.shutdown() }
        rig.h.planner.pause = true
        rig.h.planner.steps = [.launch(project: "Studio", tasks: Harness.batch)]
        rig.model.handle(.start(.doubleTap))
        // The fixture is message prose. Select commands explicitly for this planner interruption test.
        try rig.synthesize("Command mode.")
        try await rig.settle({ rig.model.doubleTap.commands }, "command mode not selected")
        try await rig.speak("clean") { rig.model.busy && !rig.h.planner.requests.isEmpty }
        try await rig.speak("cancel") { rig.model.feedback?.title == "Cancelled." }
        #expect(rig.h.t3.started.isEmpty && rig.model.approval == nil)
        rig.model.handle(.emergency)
        #expect(!rig.model.capturing && !rig.model.busy && rig.model.mode == nil)
        #expect(rig.sink == nil)
    }
}

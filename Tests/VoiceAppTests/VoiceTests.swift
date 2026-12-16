import AppKit
import AVFoundation
import DesktopIPC
import SwiftUI
import Foundation
import Testing
@testable import VoiceApp

@Suite struct VoiceTests {
    @Test func modesDependOnlyOnGestureAndField() throws {
        #expect(try Routing.mode(for: .hold, field: .text) == .dictate)
        #expect(try Routing.mode(for: .hold, field: .other) == .command)
        #expect(try Routing.mode(for: .explicitCommand, field: .text) == .command)
        #expect(try Routing.mode(for: .doubleTap, field: .text) == .assistant)
        #expect(try Routing.mode(for: .lockDictation, field: .text) == .locked)
        #expect(try Routing.mode(for: .hold, field: .unknown) == .command)
        #expect(throws: MacIssue.self) { try Routing.mode(for: .lockDictation, field: .other) }
        for gesture in [SpokenGesture.hold, .doubleTap, .lockDictation, .explicitCommand] {
            #expect(throws: MacIssue.self) { try Routing.mode(for: gesture, field: .protected) }
        }
    }
    @Test func pressReleaseAndChordContamination() {
        var key = VoiceGesture()
        key.down(at: 1)
        #expect(key.fire(at: 1.1) == nil)
        #expect(key.fire(at: 1.18) == .begin)
        #expect(key.fire(at: 1.20) == nil)
        #expect(key.up(at: 4) == .end)
        #expect(key.up(at: 4.1) == nil)
        key.down(at: 5)
        #expect(key.up(at: 5.1) == nil)
        key.down(at: 5.31)
        #expect(key.up(at: 5.4) == .assistant)
        key.down(at: 6)
        #expect(key.up(at: 6.1) == nil)
        key.down(at: 7)
        #expect(key.up(at: 7.1) == nil)
        key.down(at: 7.2)
        #expect(key.invalidate() == nil)
        #expect(key.up(at: 7.3) == nil)
        key.down(at: 9)
        #expect(key.fire(at: 9.19) == .begin)
        #expect(key.invalidate() == .abandon)
        #expect(key.up(at: 9.8) == nil)
    }
    @Test func shortcutsAreUniqueAndRoundTrip() throws {
        var keys = Bindings()
        #expect(keys.valid)
        #expect(keys.label == "⌃⌥")
        #expect(keys.lock.display == "⌃⌥D")
        #expect(keys.command.display == "⌃⌥C")
        keys.primary = Shortcut("ctrl+shift+f")
        #expect(keys.valid)
        #expect(try JSONDecoder().decode(Bindings.self, from: JSONEncoder().encode(keys)) == keys)
        keys.primary = keys.command
        #expect(!keys.valid)
        keys.primary = Shortcut(keyCode: 53, modifiers: [.option])
        #expect(!keys.valid)
        #expect(!ShortcutRules.allowed(Shortcut(keyCode: 200, modifiers: [.command])))
    }

    @Test func keepLiteralCommandsAndNegation() {
        let format = DictationFormat()
        for phrase in ["Send, delete, stop.", "Don't send it.", "Cancel the card.", "Never press Return.",
                       "Send it", "Delete", "Stop.", "Confirm send 46.", "Double tap to start.",
                       "I paid $104.09, not $140.09.", "I will not approve the transfer.",
                       "New York, New York.", "Very very important.", "I'll explain what I mean later.",
                       "Please do not, I mean never, send that.", "Don't, I mean don't, do that.",
                       "The cost was $3.30 this morning.", "I need to make that decision.",
                       "Add this to to-do list.", "I can, can't I?", "Wait... what?", "Hmm..."] {
            #expect(format.format(phrase) == phrase)
        }
    }
    @Test func localCorrectionsAndPunctuation() {
        let f = DictationFormat()
        #expect(f.format("Hello comma Morgan question mark") == "Hello, Morgan?")
        #expect(f.format("Plan A, new paragraph Plan B, new line Monday.") == "Plan A\n\nPlan B\nMonday.")
        #expect(f.format("Thank you. New paragraph can you help question mark") == "Thank you.\n\nCan you help?")
        #expect(f.format("Hello, new paragraph iPhone and SwiftUI. New line.") == "Hello\n\niPhone and SwiftUI.\n")
        #expect(f.format("New line") == "\n")
        #expect(f.format("New paragraph") == "\n\n")
        #expect(f.format("What's new? New paragraph eBay customers.") == "What's new?\n\neBay customers.")
        #expect(f.format("We we can meet Tuesday, sorry, I mean Wednesday.") == "We can meet Wednesday.")
        #expect(f.format("Please, please send the list.") == "Please send the list.")
        #expect(f.format("Um, let's use t three and superhuman.") == "Let's use T3 and Superhuman.")
        #expect(f.format("Um, iPhone and, uh, Mac.") == "iPhone and Mac.")
        #expect(f.format("Meet Thursday at 3.30 in the afternoon.") == "Meet Thursday at 3:30 in the afternoon.")
        #expect(f.format("We can meet Tuesday, make that Wednesday.") == "We can meet Wednesday.")
        #expect(f.format("Hello?.") == "Hello?")
        #expect(f.format("Hello..") == "Hello.")
        let verbatim = DictationFormat(vocabulary: Vocabulary(""), polish: false, spokenPunctuation: false)
        #expect(verbatim.format("Um, yes comma stop.") == "Um, yes comma stop.")
    }
    @Test func customVocabularyIsLiteralAndNotRecursive() {
        let entries = Vocabulary("Sea plus plus = C++\nsea = see\nsee = C\n$ money = $100\nCorp\nCORP = Wrong\n = \n")
        #expect(entries.apply("Sea plus plus at sea. Seat, $ money and corp") == "C++ at see. Seat, $100 and Corp")
        #expect(entries.apply("Seashells, corpus and (SEA).") == "Seashells, corpus and (see).")
        #expect(entries.entries.count == 5)
        #expect(Vocabulary("hi=\u{202e}ok").entries.isEmpty)
        #expect(Vocabulary((0...500).map { "a\($0)" }.joined(separator: "\n")).entries.count == 256)
    }
    @Test func spacingAndUnicodeCaret() {
        #expect(DictationFormat.spaced("hello", before: "a", after: "b") == " hello ")
        #expect(DictationFormat.spaced("hello", before: "(", after: ")") == "hello")
        #expect(DictationFormat.spaced(", then", before: "s", after: nil) == ", then")
        let id = ProcessIdentity(pid: 42, startSec: 3, startUsec: 7)
        let mark = EditorMark(owner: id, selection: NSRange(location: 3, length: 0), value: "🎤 a")
        #expect(mark.before == " ")
        #expect(mark.after == "a")
        #expect(mark.verified("yes ", in: "🎤 yes\u{a0}a", caret: NSRange(location: 7, length: 0)))
        #expect(!mark.verified("yes ", in: "🎤 a yes ", caret: nil))
        #expect(!mark.verified("yes ", in: nil, caret: nil))
    }
    @Test func focusAndProcessIdentityMustRemainBound() {
        let id = ProcessIdentity(pid: 62, startSec: 2, startUsec: 0)
        let pos = NSRange(location: 4, length: 0)
        let mark = EditorMark(owner: id, selection: pos, value: "text")
        #expect(mark.accepts(mark, sameElement: true, sameWindow: true, field: .text))
        for field in [FieldKind.protected, .unknown, .other] {
            #expect(!mark.accepts(mark, sameElement: true, sameWindow: true, field: field))
        }
        #expect(!mark.accepts(mark, sameElement: false, sameWindow: true, field: .text))
        #expect(!mark.accepts(mark, sameElement: true, sameWindow: false, field: .text))
        let blind = EditorMark(owner: id, selection: nil, value: nil)
        #expect(!blind.accepts(blind, sameElement: true, sameWindow: true, field: .text))
        #expect(FocusSnapshot.terminalDescription("xterm-helper-textarea"))
        #expect(FocusSnapshot.terminalDescription("Integrated Terminal"))
        #expect(!FocusSnapshot.terminalDescription("Message composer"))
        #expect(FocusSnapshot.restrictedOwner("com.apple.SecurityAgent"))
        #expect(FocusSnapshot.restrictedOwner("com.apple.Passwords"))
        #expect(!FocusSnapshot.restrictedOwner("com.apple.TextEdit"))
        let pidReuse = ProcessIdentity(pid: 62, startSec: 2, startUsec: 1)
        for changed in [EditorMark(owner: id, selection: pos, value: "next"), EditorMark(owner: pidReuse, selection: pos, value: "text"),
                        EditorMark(owner: id, selection: NSRange(location: 3, length: 1), value: "text")] {
            #expect(!mark.accepts(changed, sameElement: true, sameWindow: true, field: .text))
        }
    }
    @MainActor @Test func pasteRestoresOnlyItsOwnClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        let empty = try #require(PasteLease("On an empty clipboard", board: board))
        empty.restore()
        #expect(board.string(forType: .string) == nil)
        board.setString("fictional prior item", forType: .string)
        let first = try #require(PasteLease("Don’t send", board: board))
        #expect(board.string(forType: .string) == "Don’t send")
        #expect(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        first.restore()
        #expect(board.string(forType: .string) == "fictional prior item")
        let second = try #require(PasteLease("Delete", board: board))
        board.clearContents()
        board.setString("A new copy", forType: .string)
        second.restore()
        #expect(board.string(forType: .string) == "A new copy")
        board.clearContents()
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        let refused = PasteLease("No overwrite", board: board)
        #expect(refused == nil)
    }
    @MainActor @Test func settingsCannotInterruptDictationOrFinalInsertion() {
        let model = MacModel(isolated: true)
        defer { model.shutdown() }
        #expect(model.canOpenSettings)
        for mode in [VoiceMode.dictate, .locked] {
            model.mode = mode
            model.capturing = true
            #expect(!model.prepareForSettings())
            #expect(model.capturing && model.mode == mode)
            model.capturing = false
            model.working = "Transcribing…"
            #expect(!model.prepareForSettings())
            #expect(model.busy && model.mode == mode)
            model.working = nil
        }
        model.mode = nil
        model.recovery = "Preserve this text"
        model.show(.message("Focus changed."))
        #expect(model.prepareForSettings())
        #expect(model.recovery == "Preserve this text")
        #expect(model.feedback?.title == "Focus changed.")
    }

    @MainActor @Test func doubleTapInsertionProtectsSettings() async throws {
        var resumeInsert: CheckedContinuation<FocusSnapshot.Result, Error>?
        var inserted = [String]()
        let io = VoiceIO(focus: { FocusSnapshot(kind: .text, appID: "fixture.example") }, protected: { false },
                         start: { AsyncStream { _ in } }, stop: {}, insert: { _, text in
            inserted.append(text)
            return try await withCheckedThrowingContinuation { resumeInsert = $0 }
        }, copyLocally: { _ in false })
        let model = MacModel(assets: Assets(root: URL(fileURLWithPath: "/unavailable")), isolated: true, io: io)
        defer { model.shutdown() }
        model.mode = .assistant
        model.capturing = true
        try await model.routeDoubleTap(.init(text: "Start dictation", confidence: 1), began: Timebase.now, id: model.streamVersion, split: false)
        try await model.routeDoubleTap(.init(text: "Hello world.", confidence: 1), began: Timebase.now, id: model.streamVersion, split: false)
        try #require(model.doubleTap.writing)
        let task = Task {
            try await model.routeDoubleTap(.init(text: "Finish dictation", confidence: 1), began: Timebase.now, id: model.streamVersion, split: false)
        }
        for _ in 0..<100 where resumeInsert == nil { try await Task.sleep(for: .milliseconds(10)) }
        let cont = try #require(resumeInsert)
        #expect(!model.canOpenSettings && !model.prepareForSettings())
        cont.resume(returning: .verified)
        try await task.value
        #expect(inserted == ["Hello world."] && !model.doubleTap.writing && model.canOpenSettings)
    }

    @MainActor @Test func settingsWindowKeepsItsSizeAcrossPanes() async throws {
        _ = NSApplication.shared
        let model = MacModel(isolated: true)
        let window = SettingsSurface.present(model: model, pane: .setup)
        defer { window.contentView = nil; window.close(); model.shutdown() }
        for pane in SectionName.allCases + [.setup] {
            let reused = SettingsSurface.present(model: model, pane: pane, in: window)
            #expect(reused === window)
            let host = try #require(window.contentView)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            #expect(window.frame.size == SettingsSurface.size)
            #expect(host.bounds.size == SettingsSurface.size)
        }
    }

    @MainActor @Test func practiceFieldAppearsWithLoginNoticeAndWithoutScreenAccess() async throws {
        _ = NSApplication.shared
        let model = MacModel(isolated: true)
        model.permissions = .init(mic: true, accessibility: true, keys: true, screen: false)
        model.loginNote = "Approve this app in System Settings > General > Login Items."
        let window = SettingsSurface.present(model: model, pane: .setup)
        defer { window.contentView = nil; window.close(); model.shutdown() }
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        content.layoutSubtreeIfNeeded()
        #expect(window.frame.size == SettingsSurface.size)
        #expect(content.bounds.size == SettingsSurface.size)
        func findEditor(_ view: NSView) -> PracticeEditor? {
            if let editor = view as? PracticeEditor { return editor }
            for child in view.subviews {
                if let result = findEditor(child) { return result }
            }
            return nil
        }
        let editor = try #require(findEditor(content))
        #expect(editor.isEditable)
        #expect(!editor.isHiddenOrHasHiddenAncestor)
        #expect(editor.visibleRect.width > 250 && editor.visibleRect.height > 24)
        let mark = try #require(editor.mark)
        let snapshot = FocusSnapshot(kind: .text, appID: "test.app", mark: mark, owner: mark.owner, practice: editor)
        // A non-key practice window cannot receive real dictation.
        #expect(try await snapshot.insert("No focus") == .moved)
        #expect(editor.string.isEmpty)
        #expect(editor.write("Send, delete, stop.", original: mark) == .verified)
        #expect(editor.string == "Send, delete, stop.")
        #expect(!model.capturing && !window.isVisible)
        model.settings.policy.guide = true
        try await Task.sleep(for: .milliseconds(80))
        content.layoutSubtreeIfNeeded()
        #expect(findEditor(content) != nil)
    }

    @MainActor @Test func practiceEditorReplacesOneSelectionAndNeverSubmits() throws {
        let editor = PracticeEditor(frame: NSRect(x: 0, y: 0, width: 450, height: 80))
        editor.string = "Call Morgan today."
        editor.setSelectedRange(NSRange(location: 5, length: 6))
        let original = try #require(editor.mark)
        #expect(editor.write("Lee", original: original) == .verified)
        #expect(editor.string == "Call Lee today.")
        #expect(editor.write("send", original: original) == .moved)
        let stale = try #require(editor.mark)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        #expect(editor.write("delete", original: stale) == .moved)
        let caret = try #require(editor.mark)
        #expect(editor.write("Send, delete, stop.\n\nNever submit.", original: caret) == .verified)
        #expect(editor.string == "Call Lee today. Send, delete, stop.\n\nNever submit.")
    }
    @Test func noEchoConfirmations() {
        var gate = EchoGate()
        gate.start(at: 1.2)
        #expect(gate.overlaps(2.5))
        gate.finish(at: 5)
        #expect(gate.overlaps(4.8))
        #expect(gate.overlaps(5.4))
        #expect(!gate.overlaps(5.7))
        for text in ["Send it", "Confirm send 68", "Open T3", "The code is 68", "Click send"] {
            #expect(!EchoGate.accept(text, overlapped: true))
        }
        #expect(EchoGate.accept("Cancel.", overlapped: true))
        #expect(EchoGate.accept("Stop.", overlapped: true))
    }
    @Test func longRecordingBreaksAtSilence() throws {
        let pcm = [Float](repeating: 0.3, count: 3 * Recording.rate)
        #expect(Recording.breakPoint(in: pcm) == nil)
        var pause = pcm
        pause.replaceSubrange(16000..<24000, with: [Float](repeating: 0, count: 8000))
        let split = try #require(Recording.breakPoint(in: pause))
        #expect((18000...22000).contains(split))
    }
    @Test func convertsContinuousStereoAndMonoWithoutMicAccess() throws {
        for (rate, channels) in [(48000, 2), (44100, 2), (48000, 1), (24000, 1), (16000, 1), (8000, 1)] {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)))
            let converter = try MicResampler(format)
            var samples: [Float] = []
            for start in stride(from: 0, to: rate, by: 1024) {
                let len = min(1024, rate - start)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(len)))
                buffer.frameLength = AVAudioFrameCount(len)
                for i in 0..<len {
                    let wave = Float(0.25 * sin(Double(start + i) * .pi * 880.0 / Double(rate)))
                    for channel in 0..<channels { buffer.floatChannelData![channel][i] = wave }
                }
                samples.append(contentsOf: try #require(converter.convert(buffer)))
            }
            #expect((15_900...16_001).contains(samples.count))
            let changes = zip(samples, samples.dropFirst()).filter { a, b in a < 0 && b >= 0 }
            #expect((435...441).contains(changes.count))
            #expect(samples.allSatisfy { $0.isFinite && abs($0) < 0.6 })
        }
    }
    @Test func missingSpeechNeverTriggersADownload() async {
        let speech = LocalSpeech(assets: Assets(root: URL(fileURLWithPath: "/no-such-voice-fixture")))
        await #expect(throws: MacIssue.self) { try await speech.warm() }
        await #expect(throws: MacIssue.self) { try await speech.voiceDetector() }
        let empty = try? await speech.transcribe([Float](repeating: 0, count: 32_000), vocabulary: Vocabulary())
        #expect(empty?.text == "")
    }
}

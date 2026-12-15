import AppKit
import SwiftUI

/// A throwaway native editor for trying the real dictation route in setup.
/// Its content lives only in this view and is never submitted anywhere.
@MainActor
final class PracticeEditor: NSTextView {
    var prompt: String = "" { didSet { if oldValue != prompt { needsDisplay = true } } }
    var focusedHere: Bool {
        guard let window else { return false }
        return NSApp.isActive && window.isKeyWindow && window.firstResponder === self
    }
    var mark: EditorMark? {
        guard let owner = ProcessIdentity.of(getpid()) else { return nil }
        return EditorMark(owner: owner, selection: selectedRange(), value: string)
    }
    func write(_ transcript: String, original: EditorMark) -> FocusSnapshot.Result {
        guard original.accepts(mark, sameElement: true, sameWindow: true, field: .text),
              let range = original.selection, !transcript.isEmpty, isEditable else { return .moved }
        let text = DictationFormat.spaced(transcript, before: original.before, after: original.after)
        insertText(text, replacementRange: range)
        return original.verified(text, in: string, caret: selectedRange()) ? .verified : .unverified
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            let inset = textContainerInset
            let start = NSPoint(x: inset.width + (textContainer?.lineFragmentPadding ?? 0), y: inset.height)
            (prompt as NSString).draw(at: start, withAttributes: [
                .font: font ?? NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor
            ])
        }
    }
}

struct PracticeField: NSViewRepresentable {
    let shortcut: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = PracticeEditor(frame: NSRect(x: 0, y: 0, width: 490, height: 50))
        editor.textContainerInset = NSSize(width: 7, height: 9)
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.font = .systemFont(ofSize: 13)
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.containerSize = NSSize(width: 490, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel("Try dictation. This text disappears when you leave setup.")
        scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) {
        (nsView.documentView as? PracticeEditor)?.prompt = "Click here and hold \(shortcut) to try dictation."
    }
}

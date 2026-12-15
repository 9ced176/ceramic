import AppKit
import Carbon
import CryptoKit
import Foundation

struct EditorMark: Equatable {
    let owner: ProcessIdentity
    let selection: NSRange?
    let digest: Data?
    let before: Character?
    let after: Character?

    init(owner: ProcessIdentity, selection: NSRange?, value: String?) {
        self.owner = owner
        self.selection = selection
        self.digest = value.map { Data(SHA256.hash(data: Data($0.utf8))) }
        if let value, let selection, let range = Range(selection, in: value) {
            before = value[..<range.lowerBound].last
            after = value[range.upperBound...].first
        } else {
            before = nil
            after = nil
        }
    }

    func accepts(_ current: EditorMark?, sameElement: Bool, sameWindow: Bool, field: FieldKind) -> Bool {
        field == .text && sameElement && sameWindow && (selection != nil || digest != nil) && current == self
    }
    func verified(_ text: String, in value: String?, caret: NSRange?,
                  substring: (NSRange) -> String? = { _ in nil }) -> Bool {
        func normalize(_ input: String) -> String {
            input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{a0}", with: " ")
        }
        guard !text.isEmpty else { return false }
        let expected = normalize(text)
        let changed = value.map { Data(SHA256.hash(data: Data($0.utf8))) != digest } == true && digest != nil
        guard let selection else { return changed && value.map { normalize($0).contains(expected) } == true }
        let count = expected.utf16.count
        guard selection.location >= 0, selection.location <= Int.max - count else { return false }
        let span = NSRange(location: selection.location, length: count)
        let atEnd = caret == NSRange(location: NSMaxRange(span), length: 0)
        if let value, let range = Range(span, in: value), normalize(String(value[range])) == expected {
            return changed || atEnd
        }
        return atEnd && substring(span).map(normalize) == expected
    }
}

extension AXNode {
    func readCharacters(_ span: NSRange) -> String? {
        var bounds = CFRange(location: span.location, length: span.length)
        var reply: CFTypeRef?
        guard let request = AXValueCreate(.cfRange, &bounds), !insideProtectedControl,
              AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         request, &reply) == .success else { return nil }
        return reply as? String
    }
    var selectionRange: NSRange? {
        guard let raw = attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0,
              range.location <= Int.max - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
    var owningWindow: AXNode? {
        guard let raw = attr(kAXWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return AXNode(raw as! AXUIElement)
    }
    var sensitive: Bool {
        isSecure || (attr("AXProtectedContent") as? Bool == true) ||
            (string("AXDOMInputType")?.lowercased() == "password") ||
            subrole.lowercased().contains("secure")
    }
    var insideProtectedControl: Bool {
        var current: AXNode? = self
        for _ in 0..<8 {
            guard let item = current else { break }
            if item.sensitive { return true }
            if ["AXWindow", "AXApplication", "AXWebArea"].contains(item.role) { break }
            current = item.parent
        }
        return false
    }
    var inTerminal: Bool {
        var current: AXNode? = self
        for _ in 0..<7 {
            guard let item = current, !["AXApplication", "AXWindow", "AXWebArea"].contains(item.role) else { break }
            if FocusSnapshot.terminalDescription([item.label, item.title, item.identifier, item.subrole,
                                                 item.string(kAXRoleDescriptionAttribute) ?? "",
                                                 item.string("AXDOMIdentifier") ?? ""].joined(separator: " ")) { return true }
            current = item.parent
        }
        return false
    }
}

/// Retains the original AX references, selection and a fingerprint. Never
/// stores the field contents or consults the screenshot or planner.
@MainActor
struct FocusSnapshot {
    let kind: FieldKind
    var appID: String? = nil
    var node: AXNode? = nil
    var window: AXNode? = nil
    var mark: EditorMark? = nil
    var owner: ProcessIdentity? = nil
    var pastePreferred = false
    weak var practice: PracticeEditor? = nil

    nonisolated static func terminalDescription(_ value: String) -> Bool {
        value.folded.matches(#"\b(?:terminal|xterm|pty|console|repl|shell prompt|command prompt|command line)\b"#) != nil
    }
    static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
        "org.alacritty", "org.wezfurlong.wezterm", "net.kovidgoyal.kitty", "co.zeit.hyper"
    ]
    nonisolated static func restrictedOwner(_ identifier: String) -> Bool {
        // Authentication sheets may intentionally omit their AX tree.
        // Lack of a visible text role there never means it is safe to act.
        ["com.apple.loginwindow", "com.apple.securityagent", "com.apple.authorizationhost",
         "com.apple.coreauthui", "com.apple.passwords", "com.apple.keychainaccess",
         "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop"]
            .contains(identifier.lowercased())
    }

    static let electronApps: Set<String> = [
        "com.t3tools.t3code", "com.superhuman.electron", "com.microsoft.VSCode",
        "com.tinyspeck.slackmacgap", "com.openai.chat", "com.google.Chrome", "com.openai.codex"
    ]
    static func prefersPaste(_ identifier: String, bundle: URL?) -> Bool {
        if electronApps.contains(identifier) || [AppNames.dia, "com.anysphere.sand", "company.thebrowser.Browser",
                                                "com.microsoft.edgemac", "com.brave.Browser"].contains(identifier) { return true }
        guard let bundle else { return false }
        let runtime = bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: runtime.path)
    }
    static func current(prepareElectron: Bool = false) -> Self {
        guard !IsSecureEventInputEnabled() else { return .init(kind: .protected) }
        if let editor = NSApp.keyWindow?.firstResponder as? PracticeEditor, editor.focusedHere, let mark = editor.mark {
            return .init(kind: .text, appID: Bundle.main.bundleIdentifier, mark: mark, owner: mark.owner, practice: editor)
        }
        guard AXIsProcessTrusted(), let app = Apps.frontmost, let identity = ProcessIdentity.of(app.processIdentifier)
        else { return .init(kind: .unknown) }
        let id = app.bundleIdentifier ?? ""
        if restrictedOwner(id) { return .init(kind: .protected, appID: id) }
        guard app.processIdentifier != getpid() else { return .init(kind: .unknown, appID: id, owner: identity) }
        let root = AXNode.application(pid: identity.pid)
        AXUIElementSetMessagingTimeout(root.element, 0.22)
        let web = prefersPaste(id, bundle: app.bundleURL)
        if prepareElectron && web, root.attr("AXManualAccessibility") as? Bool != true {
            root.set("AXManualAccessibility", kCFBooleanTrue)
        }
        guard let focus = root.focused, focus.pid == identity.pid, !focus.role.isEmpty else {
            return .init(kind: id == "com.apple.finder" ? .other : .unknown, appID: id, owner: identity)
        }
        if focus.insideProtectedControl { return .init(kind: .protected, appID: id) }
        let role = focus.role
        let editable = focus.isText || focus.attr("AXEditable") as? Bool == true ||
            focus.isSettable(kAXSelectedTextAttribute) || focus.isSettable(kAXSelectedTextRangeAttribute)
        guard editable else {
            // An unexpanded Electron tree is not evidence that the user wants
            // a command. In particular, never route a missed editor to Codex.
            let ambiguous = terminals.contains(id) ||
                web && ["AXGroup", "AXWebArea", "AXWindow", "AXApplication", "AXUnknown"].contains(role)
            return .init(kind: ambiguous ? .unknown : .other, appID: id, owner: identity)
        }
        guard focus.enabled else { return .init(kind: .unknown, appID: id) }
        let mark = EditorMark(owner: identity, selection: focus.selectionRange, value: focus.value)
        return .init(kind: .text, appID: id, node: focus, window: focus.owningWindow, mark: mark, owner: identity, pastePreferred: web)
    }

    func stillNonText(_ other: Self) -> Bool {
        kind == .other && other.kind == .other && appID == other.appID && owner != nil && owner == other.owner
    }
    static var neutralModifiers: Bool {
        CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]).isEmpty
    }
    static func isProtectedNow() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard AXIsProcessTrusted(), let app = Apps.frontmost else { return true }
        if restrictedOwner(app.bundleIdentifier ?? "") { return true }
        if app.processIdentifier == getpid() { return false }
        return AXNode.application(pid: app.processIdentifier).focused?.insideProtectedControl == true
    }
    func matches(_ now: Self, allowEdits: Bool = false) -> Bool {
        guard let node, let other = now.node, let mark, let current = now.mark, now.kind == .text,
              appID == now.appID, mark.owner == current.owner,
              CFEqual(node.element, other.element) else { return false }
        let sameWindow: Bool
        switch (window, now.window) {
        case (nil, nil): sameWindow = true
        case let (a?, b?): sameWindow = CFEqual(a.element, b.element)
        default: sameWindow = false
        }
        return sameWindow && (allowEdits || mark.accepts(current, sameElement: true, sameWindow: sameWindow, field: now.kind))
    }

    enum Result { case verified, unverified, moved, unsupported, copied }
    func insert(_ transcript: String, localDictation: Bool = false) async throws -> Result {
        let backup = localDictation ? CopyGuard() : nil
        try Task.checkCancellation()
        if let practice, let mark {
            guard practice.focusedHere, !IsSecureEventInputEnabled() else { return .moved }
            let result = practice.write(transcript, original: mark)
            if result == .unverified, backup?.leaveCopy(transcript) == true { return .copied }
            return result
        }
        guard kind == .text, let mark, let node, !transcript.isEmpty, matches(Self.current()) else { return .moved }
        // A line break pasted into a terminal can run a command. Never insert
        // into a shell, including accessible child views of an integrated terminal.
        guard !Self.terminals.contains(appID ?? ""), !node.inTerminal,
              !transcript.contains("\u{0}") else { return .unsupported }
        let text = DictationFormat.spaced(transcript, before: mark.before, after: mark.after)
        var restore: PasteLease?
        defer { restore?.restore() }
        if !pastePreferred && node.isSettable(kAXSelectedTextAttribute) {
            guard matches(Self.current()) else { return .moved }
            // Only one write attempt. A timeout may still mean the edit landed.
            CommandEvent.directInsertion.record()
            _ = node.set(kAXSelectedTextAttribute, text as CFString)
        } else {
            // Chromium contenteditable often reports a successful AX write but
            // doesn't notify the editor. Use one targeted Paste, never Return.
            // The first modifier released ends a chord. Wait for the second
            // one too so a real key can't turn Paste into another shortcut.
            for _ in 0..<30 where !Self.neutralModifiers { try await Task.sleep(for: .milliseconds(24)) }
            guard matches(Self.current()) else { return .moved }
            guard CGPreflightPostEventAccess(), Self.neutralModifiers,
                  let lease = PasteLease(text) else {
                CommandEvent.pasteBlocked.record()
                return .unsupported
            }
            restore = lease
            try Task.checkCancellation()
            guard matches(Self.current()), lease.ours, Self.neutralModifiers else { return .moved }
            CommandEvent.pasteInsertion.record()
            try LocalInput.send(Shortcut("cmd+v")!, to: mark.owner.pid)
        }
        let result = try await Self.confirmEdit {
            let observed = Self.current()
            if observed.kind == .unknown && observed.owner == mark.owner { return nil }
            guard matches(observed, allowEdits: true), let field = observed.node else { return .unverified }
            return mark.verified(text, in: field.value, caret: observed.mark?.selection,
                                 substring: field.readCharacters) ? .verified : nil
        }
        try Task.checkCancellation()
        if result == .unverified, let backup, !Self.isProtectedNow(),
           backup.leaveCopy(transcript, replacing: restore) { return .copied }
        return result
    }

    // Only the evidence check repeats. Never resubmit the write.
    static func confirmEdit(_ evidence: () -> Result?) async throws -> Result {
        let end = Timebase.now + 1.2
        var interval = 25
        while Timebase.now < end {
            try await Task.sleep(for: .milliseconds(interval))
            if let outcome = evidence() { return outcome }
            interval = min(95, interval + 15)
        }
        return .unverified
    }
}

@MainActor
struct CopyGuard {
    let board: NSPasteboard
    let revision: Int
    private let types: [NSPasteboard.PasteboardType]
    init(_ board: NSPasteboard = .general) {
        self.board = board
        revision = board.changeCount
        types = board.types ?? []
    }

    func leaveCopy(_ text: String, replacing lease: PasteLease? = nil) -> Bool {
        guard !text.isEmpty, !types.contains(where: { $0.rawValue.lowercased().contains("concealed") }) else { return false }
        if let lease {
            guard lease.ours, lease.originalRevision == revision, lease.board === board else { return false }
        } else {
            guard board.changeCount == revision, (board.types ?? []) == types else { return false }
        }
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
    }
}

/// Preserve every representation, skip promises and sensitive items. A newer
/// clipboard owner always wins. Transcripts are marked local and transient.
@MainActor
final class PasteLease {
    fileprivate let board: NSPasteboard
    fileprivate let originalRevision: Int
    private var previous: [NSPasteboardItem] = []
    private var change = -1
    var ours: Bool { change == board.changeCount }

    init?(_ text: String, board: NSPasteboard = .general) {
        self.board = board
        originalRevision = board.changeCount
        var bytes = 0
        let items = board.pasteboardItems ?? []
        guard items.count <= 32, !items.isEmpty || (board.types ?? []).isEmpty else { return nil }
        for item in items {
            let snapshot = NSPasteboardItem()
            for type in item.types {
                guard !type.rawValue.lowercased().contains("promise"), !type.rawValue.lowercased().contains("concealed"),
                      let value = item.data(forType: type), value.count <= 8_388_608 - bytes,
                      snapshot.setData(value, forType: type) else { return nil }
                bytes += value.count
            }
            previous.append(snapshot)
        }
        guard originalRevision == board.changeCount else { return nil }
        let paste = NSPasteboardItem()
        paste.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        paste.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        guard paste.setString(text, forType: .string) else { return nil }
        change = board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([paste]) else { restore(); return nil }
        change = board.changeCount
    }
    func restore() {
        guard ours else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !previous.isEmpty { board.writeObjects(previous) }
        change = -1
    }
}

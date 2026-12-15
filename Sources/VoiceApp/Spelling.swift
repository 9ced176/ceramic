import AppKit
import CryptoKit
import Carbon

/// Store only the inserted words and a digest. Reconstruct the original
/// document in memory to reject edits anywhere outside the dictated span.
struct SpellingEdit {
    private let inserted: String
    private let offset: Int
    private let size: Int
    private let digest: SHA256.Digest

    init?(insertion: String, at offset: Int, document: String) {
        let width = insertion.utf16.count
        guard (3...1500).contains(width), document.utf16.count <= 32768,
              offset >= 0, offset <= document.utf16.count - width,
              let span = Range(NSRange(location: offset, length: width), in: document),
              document[span] == insertion else { return nil }
        self.offset = offset
        inserted = insertion
        digest = SHA256.hash(data: Data(document.utf8))
        size = document.utf16.count
    }

    static func isWord(_ s: String) -> Bool {
        (3...32).contains(s.count) && s.allSatisfy { $0.isLetter }
    }

    func candidate(_ document: String) -> String? {
        let delta = document.utf16.count - size
        guard abs(delta) <= 29, inserted.utf16.count + delta > 0,
              let changed = Range(NSRange(location: offset, length: inserted.utf16.count + delta), in: document)
        else { return nil }
        let replacement = document[changed]
        guard replacement != inserted else { return nil }
        let prior = document.replacingCharacters(in: changed, with: inserted)
        guard SHA256.hash(data: Data(prior.utf8)) == digest else { return nil }
        let from = inserted.split(whereSeparator: { $0.isWhitespace })
        let to = replacement.split(whereSeparator: { $0.isWhitespace })
        guard from.count == to.count else { return nil }
        let edits = zip(from, to).filter { $0 != $1 }
        guard edits.count == 1 else { return nil }
        let punctuation = CharacterSet(charactersIn: ".,!?“”\"()")
        let a = edits[0].0.trimmingCharacters(in: punctuation)
        let b = edits[0].1.trimmingCharacters(in: punctuation)
        guard a != b, Self.isWord(a), Self.isWord(b), a.folded.first == b.folded.first,
              b.folded.difference(from: a.folded).count <= 4 else { return nil }
        return b
    }
}

extension FocusSnapshot {
    func eligibleDocument() -> String? {
        guard !IsSecureEventInputEnabled(), kind == .text else { return nil }
        if let practice { return practice.focusedHere ? practice.string : nil }
        guard !Self.terminals.contains(appID ?? ""), let node, !node.inTerminal,
              AXIsProcessTrusted(), let mark, NSWorkspace.shared.frontmostApplication?.processIdentifier == mark.owner.pid,
              ProcessIdentity.of(mark.owner.pid) == mark.owner else { return nil }
        let root = AXNode.application(pid: mark.owner.pid)
        AXUIElementSetMessagingTimeout(root.element, 0.2)
        guard let active = root.focused, CFEqual(node.element, active.element),
              !active.insideProtectedControl, !active.inTerminal else { return nil }
        switch (window, active.owningWindow) {
        case (.none, .none): return active.value
        case (.some(let original), .some(let current)) where CFEqual(original.element, current.element): return active.value
        default: return nil
        }
    }
}

enum ApplicationHints {
    static func names(from filenames: [String]) -> [String] {
        var unique = Set<String>()
        for file in filenames where file.hasSuffix(".app") && !file.hasPrefix(".") {
            let name = String(file.dropLast(4)).replacing(#" \((Beta|Preview)\)$"#, with: "")
            guard name == name.displaySafe, name.matches(#"^\p{L}[\p{L}\p{N} .+-]{2,44}$"#) != nil else { continue }
            unique.insert(name)
        }
        return Array(unique.sorted().prefix(128))
    }
}

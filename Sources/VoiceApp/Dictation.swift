import Foundation

/// A vocabulary line is either a canonical spelling or “heard phrase = spelling”.
/// Keep corrections literal, bounded, and wholly independent of command parsing.
struct Vocabulary: Equatable, Sendable {
    static let defaults = """
    Superhuman
    T3
    T three = T3
    T 3 = T3
    T-three = T3
    Codex
    ChatGPT
    Dexter
    GitHub
    SwiftUI
    """
    struct Entry: Equatable, Sendable {
        let heard: String
        let spelling: String
    }
    let entries: [Entry]
    private let recognitionHints: [String]
    init(_ lines: String = defaults, learned: [String] = [], applications: [String] = []) {
        var seen = Set<String>()
        var items: [Entry] = []
        for line in lines.split(whereSeparator: \.isNewline).prefix(256) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).trimmed }
            guard let key = parts.first, let value = parts.last, (1...96).contains(key.count),
                  (1...128).contains(value.count), seen.insert(key.folded).inserted,
                  key == key.displaySafe, value == value.displaySafe else { continue }
            items.append(.init(heard: key, spelling: value))
        }
        let reserved = seen.union(items.map { $0.spelling.folded })
        recognitionHints = (learned + applications).filter { !reserved.contains($0.folded) }
        // App names influence decoding only. Never rewrite ordinary words as app names.
        for word in learned where !reserved.contains(word.folded) && word.contains(where: { $0.isUppercase }) {
            if seen.insert(word.folded).inserted { items.append(.init(heard: word, spelling: word)) }
        }
        entries = items.sorted { $0.heard.count > $1.heard.count }
    }
    var terms: [String] {
        Array(Set((recognitionHints + entries.map(\.spelling)).filter { $0.count >= 3 && $0.count <= 56 })).sorted()
    }
    func apply(_ text: String) -> String {
        guard !entries.isEmpty, !text.isEmpty else { return text }
        let options = entries.map { NSRegularExpression.escapedPattern(for: $0.heard) }.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}_])(?:"# + options + #")(?![\p{L}\p{N}_])"#,
                                                   options: .caseInsensitive) else { return text }
        let map = Dictionary(uniqueKeysWithValues: entries.map { ($0.heard.folded, $0.spelling) })
        let output = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            if let range = Range(match.range, in: text), let word = map[String(text[range]).folded] {
                output.replaceCharacters(in: match.range, with: word)
            }
        }
        return output as String
    }
}

struct DictationFormat: Sendable {
    var vocabulary = Vocabulary()
    var polish = true
    var spokenPunctuation = true

    /// Bias the decoder only while writing with spoken formatting enabled.
    /// Never teach command recognition that a contact's name means punctuation.
    static let punctuationTerms = ["comma", "question mark", "new paragraph", "new line",
                                   "exclamation mark", "semicolon", "full stop"]
    private func capitalizedStart(_ line: String) -> String {
        guard let first = line.first, first.isLowercase, line.dropFirst().first?.isUppercase != true else { return line }
        return first.uppercased() + line.dropFirst()
    }

    func format(_ text: String) -> String {
        var s = text.trimmed
        guard !s.isEmpty else { return "" }
        if spokenPunctuation {
            // These are characters in the insertion string. Never emit key events.
            for (words, value) in [("new paragraph", "\n\n"), ("new line", "\n"),
                                   ("question mark", "?"), ("exclamation (?:mark|point)", "!"),
                                   ("semicolon", ";"), ("comma", ","), ("full stop", ".")] {
                let prefix = value.hasPrefix("\n") ? #"[ \t]*,?[ \t]*"# : #"[ \t]*[,.:]?[ \t]*"#
                s = s.replacing(prefix + #"\b(?:"# + words + #")\b[,.!?]?[ \t]*"#,
                                with: value.hasPrefix("\n") ? value : value + " ")
            }
        }
        if spokenPunctuation { s = s.replacing(#"[ \t]+(?=\n)"#, with: "") }
        if polish {
            // Only remove clear disfluencies. Keep negation, repetitions for
            // emphasis, amounts, “send”, “delete”, and “stop” as dictated.
            let leading = s.matches(#"^(?:um+|uh+|erm+)\b[, ]+"#) != nil
            s = s.replacing(#",[ \t]*(?:um+|uh+|erm+),[ \t]+"#, with: " ")
                .replacing(#"(?<![\p{L}\d])(?:um+|uh+|erm+)\b[, ]+"#, with: "")
            if leading { s = capitalizedStart(s) }
            if spokenPunctuation && s.contains("\n\n") {
                s = s.components(separatedBy: "\n\n").enumerated().map { index, line in
                    index == 0 ? line : capitalizedStart(line)
                }.joined(separator: "\n\n")
            }
            s = s.replacing(#"\b(I|we|the|to|a|it|can|could|would|please|and)(?:,?[ \t]+\1)+(?![\p{L}\p{N}'’\-])"#, with: "$1")
            // Require a delimited, explicit repair. In particular, ordinary
            // phrases such as “what I mean” can never eat their previous word.
            s = s.replacing(#"(?<![\p{L}\p{N}'’\-])(?!actually\b|no\b|not\b|never\b|without\b|don\b|can\b|won\b|cannot\b|nothing\b|none\b)([\p{L}]+),[ \t]+(?:(?:sorry,?[ \t]+)?(?:I mean|make that|correction)|actually,?[ \t]+make that)[,:]?[ \t]+([\p{L}]+)\b"#,
                            with: "$2")
            s = s.replacing(#"(?<![\p{N}.$€£])\b(0?[1-9]|1[0-2])\.([0-5]\d)(?=[ \t]+(?:[ap]\.?m\.?\b|(?:in the|this) (?:morning|afternoon|evening)|tonight)\b)"#, with: "$1:$2")
            s = s.replacing(#"[ \t]+([,.;:!?])"#, with: "$1").replacing(#"[ \t]{2,}"#, with: " ")
            s = s.replacing(#"(?<!\.)([.?!])\.(?=\s|$)"#, with: "$1")
        }
        s = vocabulary.apply(s.trimmingCharacters(in: .whitespaces))
        return s
    }

    /// Stitch separately decoded paragraphs without mutating existing text.
    static func spaced(_ text: String, before: Character?, after: Character?) -> String {
        var s = text
        if let left = before, let first = s.first, !left.isWhitespace, !first.isWhitespace,
           !("([{<“‘/@#$-".contains(left) || ".,;:!?)]}”’".contains(first)) { s = " " + s }
        if let right = after, let last = s.last, right.isLetter || right.isNumber, !last.isWhitespace,
           !"([{<“‘/@#$-".contains(last) { s += " " }
        return s
    }
}

enum FieldKind: Equatable { case text, other, protected, unknown }
enum VoiceMode: String, Equatable { case dictate = "Dictation", command = "Command", assistant = "Assistant", locked = "Locked dictation"
    var isWriting: Bool { self == .dictate || self == .locked }
}
enum SpokenGesture: Equatable { case hold, doubleTap, explicitCommand, lockDictation }

/// Select the capture path. Only double-tap resolves intent after speech.
enum Routing {
    static func mode(for gesture: SpokenGesture, field: FieldKind) throws -> VoiceMode {
        guard field != .protected else { throw MacIssue("Dictation is off in password fields.") }
        switch gesture {
        case .doubleTap: return .assistant
        case .explicitCommand: return .command
        case .lockDictation:
            guard field == .text else { throw MacIssue("Click a text field to lock dictation.") }
            return .locked
        case .hold:
            return field == .text ? .dictate : .command
        }
    }
}

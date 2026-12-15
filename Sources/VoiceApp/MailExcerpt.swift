import Foundation

/// A request for part of a message must never expand into the entire email
/// because of a missed target. Work only on the already selected inbound text.
enum MailExcerpt: Equatable, Sendable {
    case message, paragraph(Int), topic(String), relevant

    static func parse(_ request: String) -> Self? {
        let clean = request.utterance.folded
            .replacing(#"^(?:(?:use|send|give|share|pass|just|only|instead|the|a) )+"#, with: "")
            .replacing(#" instead$"#, with: "")
        if clean.matches(#"^(?:relevant|related) (?:email )?(?:context|parts?|details|information|paragraphs?|sections?)$"#) != nil {
            return .relevant
        }
        if let ordinal = clean.matches(#"^(?:(\S+) (?:paragraph|section)|(?:paragraph|section) (?:number )?(\S+))$"#),
           let n = Language.number(ordinal[1] + ordinal[2]), n != 0 { return .paragraph(n) }
        if let filter = clean.matches(#"^(?:(?:part|paragraph|section|context|details) (?:about|on|mentioning|regarding) (?:the )?(.{1,90})|(.{1,90}?) (?:paragraph|section|details))$"#) {
            let term = (filter[1] + filter[2]).trimmed
            guard term.matches(#"[\p{L}\p{N}]"#) != nil, !Language.negative(term),
                  term.matches(#"\b(?:and|then|instead|except|but|excluding|only)\b"#) == nil else { return nil }
            return .topic(term)
        }
        return nil
    }

    static func direct(_ request: String) -> Step? {
        let verb = #"(?:give|send|pass|share|direct|add|forward|relay)"#
        let destination = #"(?:the )?(?:thread (?:number )?(\S+)|(\S+) (?:t3 )?thread)"#
        let item: String, target: String
        if let m = request.matches("^" + verb + " (.{1,150}?) (?:over )?(?:to|with|into) " + destination + "$") {
            item = m[1]
            target = m[2] + m[3]
        } else if let m = request.matches("^" + verb + " " + destination + " (.{1,150})$") {
            item = m[3]
            target = m[1] + m[2]
        } else { return nil }
        guard let index = Language.number(target) else { return nil }
        if let filter = parse(item) { return .handoff(index, filter) }
        if item.matches(#"^(?:that|it|this|the)(?: email| context| message| information| email context)?$"#) != nil {
            return .handoff(index)
        }
        return nil
    }

    /// Keep ordinals bound to the original paragraph order even when several
    /// candidates are tied. A new topic or recipient always gets a new review.
    func candidates(in paragraphs: [String], instruction: String) -> [Int] {
        func words(_ s: String) -> [String] {
            s.folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        switch self {
        case .message: return []
        case .paragraph(let ordinal):
            let index = ordinal == -1 ? paragraphs.count - 1 : ordinal - 1
            return paragraphs.indices.contains(index) ? [index] : []
        case .topic(let topic):
            let phrase = words(topic).joined(separator: " ")
            guard !phrase.isEmpty else { return [] }
            return paragraphs.indices.filter { index in
                (" " + words(paragraphs[index]).joined(separator: " ") + " ").contains(" " + phrase + " ")
            }
        case .relevant:
            let common: Set<String> = ["that", "with", "this", "from", "review", "check", "write", "please", "what",
                                       "should", "have", "will", "your", "about", "into", "make", "update", "task",
                                       "email", "thread", "project", "create", "need", "when", "work", "which", "their"]
            let terms = Set(words(instruction).filter { $0.count >= 4 }).subtracting(common)
            let scores = paragraphs.map { terms.intersection(words($0)).count }
            guard let best = scores.max(), best > 0 else { return [] }
            return scores.indices.filter { scores[$0] == best }
        }
    }
}

extension MailMessage {
    var paragraphs: [String] {
        Self.latestText(body).replacing(#"\n[ \t]*\n(?:[ \t]*\n)*"#, with: "\n\n")
            .components(separatedBy: "\n\n").map(\.trimmed).filter { !$0.isEmpty }
    }
}

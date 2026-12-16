import Foundation

/// Local, unsent draft. Kept apart from verified Superhuman replies and from
/// the planning transcript. A calendar day and tip time come from one game.
struct NewMessage: Equatable {
    let name: String
    let subject: String
    var body: String
    var time: String? = nil
    var addedTime = false
    var recipient: Recipient?

    enum Recipient: Equatable { case fullName(String), address(String) }

    static func recognizes(_ words: String) -> Bool {
        guard words.matches(#"^(?:draft|write|prepare|compose)(?: me)? (?:a |an )?(?:new )?(?:email|e-mail|message in (?:apple )?mail) to\b"#) != nil
        else { return false }
        return words.matches(#"\bto (?:it|that|this|the email) (?:saying|that says|reading|explaining|about|telling|outlining|to explain) "#) == nil
    }

    static func validAddress(_ address: String) -> Bool {
        !address.hasPrefix(".") && !address.contains("..") && !address.contains(".@") &&
            address.utf8.count < 255 &&
            address.matches(#"^[A-Z0-9._%+\-]+@(?:[A-Z0-9](?:[A-Z0-9\-]*[A-Z0-9])?\.)+[A-Z]{2,}\z"#) != nil
    }

    func recipientChoice(_ phrase: String) -> Recipient? {
        let value = phrase.replacing(#"^(?:use|address it to|the address is|the email is|her email is|his email is|their email is) "#, with: "")
        let address = value.lowercased().replacing(#" (?:at|@) "#, with: "@")
            .replacing(#" (?:dot|period) "#, with: ".")
            .replacing(#" (?:dash|hyphen) "#, with: "-")
            .replacing(#" underscore "#, with: "_")
            .replacing(#" plus "#, with: "+")
        if Self.validAddress(address) { return .address(address) }
        let first = String(name.split(separator: " ").first ?? "")
        guard value.folded.hasPrefix(first.folded + " "), value.count <= 70,
              value.matches(#"^[\p{L}’'\-]+(?: [\p{L}’'\-]+){1,3}$"#) != nil,
              value.matches(#"\b(?:or|and|at|dot|send|instead|not|cancel)\b"#) == nil else { return nil }
        return .fullName(value)
    }

    private static func components(_ words: String) -> [String]? {
        guard let parts = words.matches(#"^(?:draft|write|prepare|compose)(?: me)? (?:a |an )?(?:new )?(?:email|e-mail|message in (?:apple )?mail) to ([\p{L}’'\-]+(?: [\p{L}’'\-]+){0,3}?) (?:and )?(saying|that says|asking|ask|see if|to see if) (.{1,1500})$"#),
              parts[1].count <= 70, !["it","this","that","them","the email","the sender"].contains(parts[1].folded),
              parts[1].matches(#"\b(?:and|or|not|send)\b"#) == nil else { return nil }
        return parts
    }

    static func parse(_ words: String, game: GameContext?, now: Date, original: String) throws -> Self? {
        guard let parts = components(words) else { return nil }
        let name = parts[1]
        let first = String(name.split(separator: " ").first ?? "")
        let content = parts[3]
        if ["saying", "that says"].contains(parts[2].folded) {
            guard let literal = original.matches(#"\b(?:saying|that says) (.+)$"#), literal[1].count <= 1500 else { return nil }
            return Self(name: name, subject: "", body: literal[1])
        }
        guard let invite = content.folded.matches(#"^(?:(?:if|whether) )?(?:she|he|they|you) (?:wants?|would like) to (?:come over and )?watch (?:the )?(?:([a-z0-9 ]+) )?game (tomorrow|tonight|today)$"#)
            ?? content.folded.matches(#"^(?:(?:if|whether) )?(?:she|he|they|you) (?:wants?|would like) to (?:come over and )?watch (?:the )?next(?: ([a-z0-9 ]+))? game()$"#)
        else { return nil }
        guard let game, (0...900).contains(now.timeIntervalSince(game.schedule.checked)),
              invite[1].isEmpty || NBAClub.named(invite[1]) == game.schedule.club else {
            throw MacIssue("Ask me for that team’s schedule first so I can check the game.")
        }
        let team = game.schedule.club.name
        let match: GameSchedule.Game?
        if invite[2].isEmpty {
            match = game.schedule.next(after: now)
        } else {
            let day = GameSchedule.calendar.date(byAdding: .day, value: invite[2] == "tomorrow" ? 1 : 0, to: now)!
            match = game.schedule.game(on: day)
        }
        guard let match, match.state == "pre", match.date > now else {
            let next = game.schedule.next(after: now).map { GameSchedule.line($0, now: now) }
            throw MacIssue("I couldn’t verify an upcoming \(team) game for that day. " +
                (next.map { "Next game is \($0). Try asking about the next game." } ?? "I left the draft alone."))
        }
        let date = GameSchedule.day(match, now: now)
        let when = date == "Today" ? "tonight" : date == "Tomorrow" ? "tomorrow" : "on " + date
        let subject = "\(team) game \(when)"
        let invitation = content.folded.contains("come over and") ? "come over and watch" : "watch"
        return Self(name: name, subject: subject,
                    body: "Hey \(first),\n\nWant to \(invitation) the \(subject)?",
                    time: match.timeKnown ? GameSchedule.time(match) + " ET" : nil)
    }

    func editing(_ words: String) throws -> Self? {
        var updated = self
        let command = words.replacing(#"^and "#, with: "")
        if command.matches(#"^(?:put|add|include) (?:in )?(?:the |its )?(?:game |tip[- ]?off )?time(?: in (?:there|the (?:draft|email|message)))?(?: too| as well)?$"#) != nil {
            guard let time else { throw MacIssue("I don’t have a confirmed game time for this draft.") }
            guard !addedTime else { return self }
            let parts = body.components(separatedBy: "\n\n")
            guard parts.count >= 2 else { return nil }
            var paragraphs = parts
            paragraphs[1] += " Tipoff’s at \(time)."
            updated.body = paragraphs.joined(separator: "\n\n")
            updated.addedTime = true
        } else if let parts = command.matches(#"^ask(?: (?:her|him|them))? (?:if|whether) (i|we) should (.{1,200})$"#) {
            let question = "Should \(parts[1].folded == "i" ? "I" : "we") \(parts[2])?"
            if !body.hasSuffix(question) { updated.body += "\n\n" + question }
        } else if let parts = command.matches(#"^(?:add|append) (?:a line |a sentence )?(?:saying|that says) (.{1,420})$"#) {
            updated.body += "\n\n" + parts[1]
        } else { return nil }
        guard updated.body.count <= 4500 else { throw MacIssue("This draft is too long to edit by voice.") }
        return updated
    }
}

struct MessageWindow: Equatable {
    let messageID: String
    let windowID: String
    let address: String
    let process: Int32
    var sender = ""
}

enum DraftError: Error { case privateFocus, unresolvedAddress }

struct UnsentLetter {
    let contents: NewMessage
    let window: MessageWindow?
    let created: Double

    func preview(_ title: String, read: Bool = false) -> Feedback {
        var result = Feedback.message(title, contents.body, voice: read ? contents.body : title)
        result.copyableDraft = contents.body
        return result
    }
}

extension Conversation {
    /// Returning nil lets existing mail, site and desktop commands continue.
    /// No send operation is exposed by the new-message driver.
    func composeLocal(_ command: String, raw: String, confidence: Float, timestamp: Double,
                      policy: ControlPolicy, date: Date, token: UInt64) async throws -> Feedback? {
        guard let composeMessage else { return nil }
        let creating = NewMessage.recognizes(command)
        let prior: UnsentLetter?
        let contents: NewMessage
        if creating {
            clearMailTargets()
            guard confidence >= 0.60 else { return .ask("Please repeat the draft request.") }
            guard let fresh = try NewMessage.parse(command, game: memory.game, now: date, original: raw) else {
                return .message("For a new draft, say “draft an email to” followed by a name, then “saying” and your message.")
            }
            contents = fresh
            prior = nil
        } else if let existing = memory.letter {
            if Language.isDirectSend(command) || command.folded.matches(#"^(?:looks good[,.! ]+)?send (?:it|this|that)(?: now)?$"#) != nil {
                return existing.window == nil ? existing.preview("This draft is in Ceramic only. Nothing sent.") :
                    .message("I left your new message unsent. Review it in Mail before sending.")
            }
            if ["show my draft", "show the draft", "read that back", "read my draft", "read it back", "read the draft"].contains(command.folded) {
                return existing.preview("Your last unsent draft in Ceramic", read: command.folded.hasPrefix("read"))
            }
            let missing = existing.window?.address.isEmpty == true
            let choice = missing ? existing.contents.recipientChoice(command) : nil
            if let choice {
                guard memory.awaitingRecipient else { return .message("I left the address blank. No change made.") }
                var updated = existing.contents
                updated.recipient = choice
                contents = updated
            } else if let change = try existing.contents.editing(command) {
                guard change != existing.contents else {
                    return existing.window == nil ? existing.preview("That’s already in the draft.") :
                        .message("That’s already in the draft.")
                }
                contents = change
            } else if missing && (command.folded.hasPrefix("use ") || command.contains("@") ||
                                  command.folded.contains(" at ") || command.folded.hasPrefix("address it to ")) {
                return .ask("I left To blank. Say “use” and the full name or email address, or “cancel”.")
            } else { return nil }
            guard (0...300).contains(timestamp - existing.created) else {
                throw MacIssue("That draft is no longer active. I didn’t change it.")
            }
            prior = existing
        } else { return nil }
        guard confidence >= 0.60 else { return .ask("Please repeat the draft request.") }
        try policy.scope.require(AppNames.appleMail)
        guard policy.allowMail else { throw MacIssue("Email commands are off in Settings.") }
        guard !policy.guide else { return .message("In Mail, use File → New Message. Leave it unsent.", contents.body) }
        return try await writeMessage(contents, prior: prior, using: composeMessage, token: token)
    }
}

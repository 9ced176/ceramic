import Foundation

/// A web view with no exposed cursor might still be an editor. Only a
/// complete, locally recognized request may leave the text recovery path.
/// This policy never applies to queued audio, terminals or protected inputs.
@MainActor enum HeldRequest: Equatable {
    case local, screen, guidance

    // Reopen the microphone only for an explicit app request, never for
    // arbitrary unrecognized prose in a possible editor. A second utterance
    // must give a complete command. No spelling suggestions authorize action.
    static func shouldRetryLaunch(_ words: String, confidence: Float, focus: FocusSnapshot) -> Bool {
        guard focus.kind == .unknown, focus.owner != nil, let id = focus.appID,
              !FocusSnapshot.terminals.contains(id), !FocusSnapshot.restrictedOwner(id),
              words == words.displaySafe, !words.contains("\n"), confidence >= 0.65,
              let input = SpokenRequest(words), let name = input.launchName,
              name.split(separator:" ").count <= 4,
              name.matches(#"\b(?:and|if|when|after|before|then|or|except|unless|instead|next|while|for|in|with|tomorrow|today|later|on|at|door|package|enrollment|folder|tab|file|window|document|button|password|email|message|type|confirm|send|delete|quit|lock)\b"#) == nil,
              input.body.matches(#"^(?:open|launch|switch back to) (?:the )?[\p{L}\p{N}][\p{L}\p{N} '-]{0,48} (?:app|browser)$"#) != nil ||
              input.body.matches(#"^switch back to [\p{L}\p{N}][\p{L}\p{N}-]{1,28}$"#) != nil
        else { return false }
        return (try? Desktop.target(name)) == nil && Desktop.limitedCommand(words) == nil
    }

    // Exclude sensitive text before offering connected setup guidance.
    private static func permitsGuidanceText(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 800, text.displaySafe == text else { return false }
        return text.folded.matches(#"[@/:=\d]|\w\.\w|\w{22,}|\b(?:type|typing|insert|paste|dictat\w*|write|send|compose|draft|reply|email|mail|message|thread|clipboard|screen\w*|password\w*|passcode|passphrase|pass word|pass code|security|authenticator|verification|recovery|access|bearer|log in|sign in|payment|routing|credit|debit|wallet|seed|mnemonic|medical|health|phone|contact|recipient|subject|body|pasteboard|file|document|folder|copy|read|text|say|saying|called|named|tell|secret\w*|token\w*|pin|key|credential\w*|login|code|account|address|card|bank|social security|confirm|otp|one.time|private|confidential|ssn)\b"#) == nil
    }

    static func canAsk(_ prompt: String) -> Bool {
        // Never relay a request for secrets or ask the user to authorize an
        // unrelated action in a voice window opened for guidance.
        prompt.count <= 180 && permitsGuidanceText(prompt) &&
        prompt.matches(#"\b(?:confirm|approve|perform|execute|authorize|paste|run|lock|quit|delete|open|send|click|press|share|say|speak|read aloud|credentials?|phrase|token|url|links?|number|keys?)\b"#) == nil
    }

    static func canShareAnswer(_ answer: String) -> Bool {
        let words = answer.utterance
        return words.count <= 160 && permitsGuidanceText(answer) &&
            words.matches(#"^[\p{L}][\p{L} ,'\x{2019}-]+$"#) != nil &&
            words.matches(#"\b(?:approve|unlock|authorize|send|share|pin|token|email|code|address|secret|pass.?word|recovery|numbers?|keys?)\b"#) == nil &&
            !Language.negative(words) && Language.direct(words) == nil
    }

    static func match(_ words: String, confidence: Float) -> Self? {
        guard confidence >= 0.6, words.count <= 200, words == words.displaySafe,
              !Language.negative(words) else { return nil }
        let input = Language.conversational(words).folded
        if ["pause it", "pause that", "resume it", "resume that"].contains(input) { return .local }
        if let steps = Desktop.directSteps(words, spoken: true), steps.count == 1, case .desktop(let action) = steps[0] {
            switch action {
            case .quit(let name):
                guard let (app, _) = try? Desktop.target(name), case .app = app else { return nil }
                return .local
            case .openFullScreen, .fullScreen, .playback: return .local
            default: return nil
            }
        }
        guard confidence >= 0.7 else { return nil }
        if SpokenRequest(words)?.asksAboutScreen == true { return .screen }
        // This branch can offer to share the request only. An explicit voice
        // answer is needed before consulting ChatGPT, even with planning on.
        guard permitsGuidanceText(words), !input.contains("\n"),
              input.matches(#"^(?:(?:how (?:can|do) i |help me |walk me through (?:how to )?)?(?:connect to|set up|configure|troubleshoot|reconnect to)|how (?:do|can) i (?:use|open|change|switch|install|fix)) [\p{L}][\p{L} '-]{1,100}$"#) != nil,
              input.matches(#"\b(?:and|then|send|delete|erase|lock|quit|force|execute|run|purchase|buy|pay|type|upload|share|confirm|press|click|post|message|call|dictate|draft|compose|publish|approve|transfer)\b"#) == nil else { return nil }
        return .guidance
    }
}

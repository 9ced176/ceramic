import Foundation

/// A second opinion for short held requests in an unidentified control.
/// Never guess an app from a similar name, or change a recognized target.
/// Both padded decodes must independently hear the same explicit request.
enum CommandRecheck: Equatable {
    case launch(verb: String, fragment: String)
    case quit(String)
    case scroll(down: Bool)

    @MainActor static func candidate(_ heard: LocalSpeech.Transcript, focus: FocusSnapshot) -> Self? {
        guard focus.kind == .unknown, let id = focus.appID, focus.owner != nil,
              !FocusSnapshot.restrictedOwner(id), !FocusSnapshot.terminals.contains(id),
              heard.confidence >= 0.7, heard.text == heard.text.displaySafe,
              !Language.negative(heard.text), !heard.text.contains("\n") else { return nil }
        let original = heard.text.utterance.folded
        if let scroll = original.matches(#"^scroll (up|down) a bid$"#) {
            return .scroll(down: scroll[1] == "down")
        }
        if let match = original.matches(#"^place quit ([\p{L} 0-9-]{1,64})$"#),
           HeldRequest.match("Please quit " + match[1], confidence: heard.confidence) == .local {
            return .quit(match[1])
        }
        guard heard.confidence < 0.90,
              let verb = original.matches(#"^(open|launch) (?:the )?([a-z]{4,})[a-z -]*$"#),
              let name = DoubleTapIntent.launchRequest(heard.text, confidence: heard.confidence, focus: focus),
              (try? Desktop.target(name)) == nil,
              name.matches(#"\b(?:later|now|tomorrow|today|when|for|from|in|on|into|with|at|until|but|only|unless|except|instead|next|after|before|also|while|then)\b"#) == nil else { return nil }
        return .launch(verb: verb[1], fragment: String(verb[2].prefix(4)))
    }

    @MainActor func accepts(_ alternate: LocalSpeech.Transcript, focus: FocusSnapshot, policy: ControlPolicy) -> Bool {
        guard alternate.confidence >= 0.75 else { return false }
        let words = alternate.text.utterance.folded
        switch self {
        case .scroll(let down):
            return words == (down ? "scroll down a bit" : "scroll up a bit")
        case .quit(let name):
            // Preserve the complete app name, including any qualifiers. This
            // can only request an ordinary, separately confirmed quit review.
            return words == "please quit " + name && HeldRequest.match(alternate.text, confidence: alternate.confidence) == .local
        case .launch(let verb, let fragment):
            guard words.hasPrefix(verb + " "), words.hasSuffix(" app"),
                  let name = words.matches(#"^(?:open|launch) (?:the )?([a-z -]+) app$"#)?[1],
                  name.hasPrefix(fragment),
                  let resolved = DoubleTapIntent.launchRequest(alternate.text, confidence: alternate.confidence, focus: focus),
                  let (target, bundle) = try? Desktop.target(resolved), case .app = target,
                  !FocusSnapshot.terminals.contains(bundle), !FocusSnapshot.restrictedOwner(bundle),
                  policy.scope.permits(bundle), (try? policy.requireIntegration(for: bundle)) != nil else { return false }
            return true
        }
    }

    @MainActor func replay(_ samples: [Float], speech: LocalSpeech, focus: FocusSnapshot,
                           policy: ControlPolicy) async throws -> LocalSpeech.Transcript? {
        guard samples.count <= 4 * Recording.rate else { return nil }
        var first: LocalSpeech.Transcript?
        // Vary the alignment without cutting a single sample of the request.
        for lead in [Recording.rate / 10, Recording.rate * 3 / 20] {
            try Task.checkCancellation()
            let alternate = try await speech.transcribe([Float](repeating: 0, count: lead) + samples, vocabulary: Vocabulary())
            guard accepts(alternate, focus: focus, policy: policy) else { return nil }
            if let first {
                guard first.text.utterance.folded == alternate.text.utterance.folded else { return nil }
                return first.confidence < alternate.confidence ? first : alternate
            }
            first = alternate
        }
        return nil
    }
}

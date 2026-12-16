import Foundation

/// Parse everyday phrasing only at a voice-command boundary. Keep the
/// original words for dictation, consent, typed requests and the planner.
struct SpokenRequest {
    let body: String

    init?(_ words: String) {
        guard !words.isEmpty, words.count <= 180, words == words.displaySafe,
              !words.contains("\n"), !Language.negative(words) else { return nil }
        // Strip courtesy words only if the remaining command matches a
        // complete grammar below. Never shorten a multi-action instruction.
        var request = Language.conversational(words)
            .replacing(#"^(?:(?:can|could|would) we |i (?:want|need) you to |i(?:'d|’d| would) like you to )"#, with: "")
            .replacing(#"^(?:please |just |go ahead and ){1,3}"#, with: "")
            .replacing(#",? for me$"#, with: "")
        let cleaned = words.utterance
            .replacing(#"^(?:(?:okay|ok|hey ceramic|yeah,? that['’]s the one|um|uh)[,.! ]+)+"#, with: "")
            .replacing(#"^((?:can|could|would) you )(?:(?:uh|um)[, ]+)+"#, with: "$1")
        if cleaned.matches(#"^(?:would|do) you mind "#) != nil,
           let match = request.matches(#"^(?:do you )?mind (\w+) (.+)$"#),
           let verb = ["opening":"open", "launching":"launch", "quitting":"quit",
                       "playing":"play", "pausing":"pause", "scrolling":"scroll",
                       "switching":"switch"][match[1].folded] {
            request = verb + " " + match[2]
        }
        guard !request.isEmpty else { return nil }
        body = request
    }

    var launchName: String? {
        if let m = body.matches(#"^(?:open(?: up)?|launch|bring up|switch (?:back )?to|go back to|activate) ([\p{L}\p{N} '().-]{1,64})$"#) {
            return m[1]
        }
        return body.matches(#"^bring ([\p{L}\p{N} '().-]{1,64}?) (?:back )?to (?:the )?front$"#)?[1]
    }

    // A reference to "it" or "that" must preserve the game page and
    // exact Safari window checks, even with courtesy words or a new verb.
    var refersToPriorWindow: Bool {
        body.folded.matches(#"^(?:make|put|take) (?:it|that|that window) "#) != nil
    }

    var simpleAction: DesktopAction? {
        let s = body.folded
        if s.matches(#"^(?:(?:make|put) (?:it|this|that|(?:this|that|the) window) (?:in(?:to)? )?|(?:enter|go|switch)(?: in(?:to)?| to)? )full[ -]?screen(?: mode)?$"#) != nil { return .fullScreen(true) }
        if s.matches(#"^(?:(?:exit|leave|get out of|come out of|take (?:it|this|that|(?:this|that|the) window) out of) full[ -]?screen(?: mode)?|(?:go back|switch|return) to window(?:ed)? mode)$"#) != nil { return .fullScreen(false) }
        if let m = s.matches(#"^scroll (?:a (?:little |little bit |bit ))?(up|down)(?: a (?:little|little bit|bit))?$"#) {
            return .scroll(down: m[1] == "down")
        }
        let music = s.replacing(#"^(start|stop|resume) playing "#, with: "$1 ")
            .replacing(#"^put ((?:my |some |the )?(?:apple )?music) on$"#, with: "play $1")
        if let playback = Playback.parse(music) { return .playback(playback) }
        return nil
    }

    var asksAboutScreen: Bool {
        body.folded.matches(#"^(?:(?:(?:(?:tell me|see) )?what(?:'s| is) (?:on|in)|what (?:can|do) you see on|describe|explain|read|look at|summarize) (?:my|the|this|current|the current) (?:screen|display|window|desktop|dialog|error)|what (?:can|do) you see|what am i looking at)$"#) != nil
    }

    static func isAlternateCommand(_ words: String) -> Bool {
        guard let req = SpokenRequest(words) else { return false }
        return req.simpleAction != nil || req.launchName != nil || req.asksAboutScreen ||
            req.body.matches(#"^(?:quit|quid|open|launch|bring up) "#) != nil
    }
}

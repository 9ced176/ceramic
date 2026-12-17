import Foundation

enum Scope: Equatable, Codable, Sendable {
    case screen
    case app(id: String, name: String)
    func permits(_ id: String) -> Bool {
        switch self {
        case .screen: return true
        case let .app(allowed, _): return !allowed.isEmpty && allowed == id
        }
    }
    var title: String {
        switch self {
        case .screen: return "Whole Screen"
        case let .app(_, name): return name
        }
    }
    func require(_ id: String) throws {
        guard permits(id) else { throw MacIssue("Only \(title) is selected. Change the scope in Settings first.") }
    }
}

struct ControlPolicy: Equatable, Codable {
    var scope: Scope = .screen
    var guide = false
    var deixis = true
    var planner = true
    var cloudVision = false
    var account = ""
    var allowT3 = true
    var allowMail = true
    // Keep the saved name, so a choice made before Deixis replaced Dexter still applies.
    private enum CodingKeys: String, CodingKey {
        case scope, guide, deixis = "dexter", planner, cloudVision, account, allowT3, allowMail
    }
    func requireIntegration(for identifier: String) throws {
        if [AppNames.mail, AppNames.appleMail].contains(identifier) && !allowMail {
            throw MacIssue("Email commands are disabled in Settings.")
        }
        if identifier == AppNames.t3 && !allowT3 { throw MacIssue("T3 commands are disabled in Settings.") }
    }
}

enum AppNames {
    static let t3 = "com.t3tools.t3code"
    static let dia = "company.thebrowser.dia"
    static let mail = "com.superhuman.electron"
    static let appleMail = "com.apple.mail"
    static func requiresNamedControl(_ bundleID: String) -> Bool {
        [mail, appleMail, t3].contains(bundleID)
    }
    static func normalized(_ text: String) -> String {
        let name = text.utterance.replacing(#"^(?:the |my )"#, with: "")
        switch name.folded {
        case "t3", "t3 code", "t 3", "t three", "t-three", "t3 code beta", "t3 code (beta)": return "T3 Code (Beta)"
        case "email", "mail", "inbox", "super human", "superhuman mail", "superhuman": return "Superhuman"
        case "dia", "dia browser", "d i a", "d.i.a": return "Dia"
        case "calendar", "calendars": return "Calendar"
        case "chrome": return "Chrome"
        case "safari": return "Safari"
        case "apple music": return "Music"
        case "settings", "system preferences", "system settings": return "System Settings"
        case "the finder", "finder": return "Finder"
        default: return name.replacing(#"(?: folder)? in finder$| folder$"#, with: "")
        }
    }
}

enum ShortcutAction: String, CaseIterable, Sendable {
    case newTab = "new tab", nextTab = "next tab", previousTab = "previous tab"
    case newWindow = "new window", find, zoomIn = "zoom in", zoomOut = "zoom out", resetZoom = "reset zoom"
    case back, forward, focusAddress = "address bar", top, bottom
    var combo: String {
        switch self {
        case .newTab: return "cmd+t"
        case .nextTab: return "control+tab"
        case .previousTab: return "control+shift+tab"
        case .newWindow: return "cmd+n"
        case .find: return "cmd+f"
        case .zoomIn: return "cmd+="
        case .zoomOut: return "cmd+-"
        case .resetZoom: return "cmd+0"
        case .back: return "cmd+["
        case .forward: return "cmd+]"
        case .focusAddress: return "cmd+l"
        case .top: return "cmd+up"
        case .bottom: return "cmd+down"
        }
    }
}

enum DesktopAction: Equatable, Sendable {
    case playback(Playback)
    case quit(String)
    case lockScreen
    case fullScreen(Bool, game: URL? = nil), gamePage(URL)
    case open(String), openFullScreen(String), space(right: Bool), shortcut(ShortcutAction), scroll(down: Bool)
    case target(String, pointOnly: Bool)
    case insert(String), remoteText(String), navigation(String)
    var summary: String {
        switch self {
        case .playback(let request): return request.rawValue + " music"
        case .quit(let name): return "Quit " + name
        case .lockScreen: return "Lock screen"
        case .fullScreen(let enter, _): return enter ? "Enter full screen" : "Exit full screen"
        case .gamePage: return "Open ESPN in Safari"
        case let .open(name): return "Open " + AppNames.normalized(name)
        case let .openFullScreen(name): return "Open " + AppNames.normalized(name) + " in full screen"
        case let .space(right): return "Move one desktop " + (right ? "right" : "left")
        case let .shortcut(key): return key.rawValue.capitalized
        case let .scroll(down): return down ? "Scroll down" : "Scroll up"
        case let .target(name, pointOnly): return (pointOnly ? "Show " : "Click ") + name
        case .remoteText: return "Type in remote view"
        case .navigation(let key): return "Press " + key
        case let .insert(text): return "Insert “" + text + "”"
        }
    }
}

enum Step: Equatable, Sendable {
    case desktop(DesktopAction)
    case launch(project: String, tasks: [String])
    case gather(project: String, count: Int, tasks: [String])
    case find(MailQuery)
    case handoff(Int, MailExcerpt = .message)
    case tell(Int, String)
    case status(Int)
    case reply(String, compose: Bool)
    case send, undoSend, readDraft, readMail, list, clarify(String), answer(String)
}

enum Language {
    static let numbers = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
    static let ordinals = ["", "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
    static func number(_ word: String) -> Int? {
        let s = word.utterance.folded
        if ["last", "latest", "most recent"].contains(s) { return -1 }
        if s.isEmpty { return nil }
        if let i = numbers.firstIndex(of: s) ?? ordinals.firstIndex(of: s) { return i }
        guard let parsed = Int(s.replacing(#"^#?(\d+)(?:st|nd|rd|th)?$"#, with: "$1")), (0...100).contains(parsed) else { return nil }
        return parsed
    }
    static func answerNumber(_ words: String) -> Int? {
        let response = words.utterance.folded.replacing(#"^(?:(?:the|use|choose|pick|option|thread|message|number)\s+)+"#, with: "")
            .replacing(#"\s+(?:thread|one|message|please)$"#, with: "")
        return number(response)
    }
    /// A follow-up can describe a choice in ordinary speech. Keep whole
    /// words so "Pat" cannot resolve to "Patricia" or "patch".
    static func choice(_ answer: String, among labels: [String]) -> Int? {
        func normalize(_ text: String) -> String {
            text.folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let words = short(answer).folded
            .replacing(#"^(?:use |choose |pick )?(?:the )?(?:(?:one|email|message|thread) (?:from|about|for|on|with|called) )?(?:the )?"#, with: "")
            .replacing(#" (?:one|email|message|thread)$"#, with: "")
        let hint = normalize(words)
        guard hint.count >= 2, !negative(words) else { return nil }
        let matches = labels.indices.filter { (" " + normalize(labels[$0]) + " ").contains(" " + hint + " ") }
        return matches.count == 1 ? matches.first : nil
    }
    /// Match the entire utterance. The explicit subset is also a session
    /// control while writing. Casual farewells there can be part of a draft.
    static func explicitEnd(_ phrase: String) -> Bool {
        guard phrase.count <= 100 else { return false }
        return conversational(phrase).folded.matches(#"^(?:stop listening(?: to me)?|(?:stop|end|finish) (?:(?:a|the|this|our) )?(?:session|conversation))(?: now)?$"#) != nil
    }
    static func possibleSessionEnd(_ words: String) -> Bool {
        words.count < 60 && words.utterance.folded.matches(#"^and (?:a |this |the |our )?(?:conversation|session)$"#) != nil
    }

    static func stop(_ phrase: String) -> Bool {
        guard phrase.count <= 100 else { return false }
        if explicitEnd(phrase) { return true }
        let s = conversational(phrase).folded
        return s.matches(#"^(?:stop(?: everything| now| ceramic)?|go to sleep|that'?s all(?: for now)?|goodbye)$"#) != nil
    }
    static func cancel(_ phrase: String) -> Bool {
        guard phrase.count <= 100 else { return false }
        let answer = conversational(phrase).folded
            .replacing(#"^(?:actually|no)[, ]+(?=cancel\b|never ?mind\b|forget\b|don'?t\b)"#, with: "")
        return answer.matches(#"^(?:cancel(?: it| that| this| (?:the |that |this )?(?:request|quit|action|command))?|never ?mind|forget (?:it|that)|no(?:,? thanks|,? thank you)?|don'?t(?: do (?:that|it))?|do not(?: do (?:that|it))?|abort|wait|hold on|pause)$"#) != nil
    }
    /// A short refusal during an action review must disarm the proposal
    /// even when the acoustic model chooses a homophone of “cancel”.
    /// Never apply this to spoken content, dictation or ordinary questions.
    static func declinesReview(_ phrase: String) -> Bool {
        guard phrase.count < 100 else { return false }
        let s = conversational(phrase).folded
        return s.matches(#"^(?:(?:actually|no)[, ]+)?(?:council|counsel|canceled|cancelled|never ?mind(?: that)?|forget about it|no(?:,? (?:thanks|thank you|i changed my mind))?|i changed my mind|don'?t do (?:it|that)|leave it (?:alone|open)|keep it open|stop that|abort that)$"#) != nil
            || s.hasPrefix("no, ") || s.hasPrefix("no. ")
    }
    static func negative(_ phrase: String) -> Bool {
        phrase.folded.matches(#"\b(?:don'?t|do not|never|avoid|without|shouldn'?t|mustn'?t|not to|not now|cancel|refuse|instead of)\b"#) != nil
    }
    static func short(_ phrase: String) -> String {
        phrase.utterance.replacing(#"^(?:please |(?:can|could|would) you (?:please )?|now[,]? )+"#, with: "")
            .replacing(#",? please$"#, with: "").trimmed
    }
    static func conversational(_ phrase: String) -> String {
        // Normalize only the command prefix. Literal dictation and quoted content stay intact.
        short(phrase.replacing(#"^(?:(?:okay|ok|hey ceramic|yeah,? that['’]s the one|um|uh)[,.! ]+)+"#, with: "")
            .replacing(#"^((?:can|could|would) you )(?:(?:uh|um)[, ]+)+"#, with: "$1"))
    }

    static func planSize(_ text: String) -> PlanSize {
        text.count > 155 || text.matches(#"\b(?:threads|sessions|several|then|follow up|connect|reconnect|disconnect|remote|tailremote|screen sharing|vpn|troubleshoot|configure|set up|draft|respond|summarize|compare|research|analyze|explain)\b"#) != nil
            ? .complex : .routine
    }
    static func isDirectSend(_ text: String) -> Bool {
        short(text).matches(#"^send (?:it|that|this|the (?:email|draft|reply)|this (?:email|draft|reply)|that (?:email|draft|reply))(?: now)?$"#) != nil
    }

    /// A fully enumerated batch is losslessly separable on this Mac. We
    /// also accept just its heading, then collect the instructions by voice.
    /// Less structured requests are left to the subscription planner.
    static func batch(_ words: String) -> Step? {
        guard let header = words.matches(#"^(?:(?:open |in )?t3(?: code)?(?:,? and|,)? )?(?:start|open|create|launch) (a|an|one|two|three|four|five|six|seven|eight|[1-8]) (?:new )?(?:t3 )?(?:threads?|sessions?)\b(.*)$"#),
              let count = number(header[1]) ?? (["a", "an"].contains(header[1].folded) ? 1 : nil) else { return nil }
        let tail = header[2]
        let parts = splitAssignments(tail)
        let heading = (parts?.prefix ?? tail).trimmingCharacters(in: CharacterSet(charactersIn: " ,.:;"))
        var project = ""
        if !heading.isEmpty {
            guard let name = heading.matches(#"^(?:in|under|for) (?:the )?([\p{L}\p{N} &._()'\-]{1,88}?)(?: project)?$"#),
                  name[1].matches(#"\b(?:to|and|then|ask|have|tell|that|with|where|first|second)\b"#) == nil
            else { return nil }
            project = name[1]
        }
        let tasks = parts?.tasks ?? []
        guard tasks.count <= count else { return nil }
        if tasks.count == count { return .launch(project: project, tasks: tasks) }
        return .gather(project: project, count: count, tasks: tasks)
    }

    static func splitAssignments(_ text: String, from index: Int = 1) -> (prefix: String, tasks: [String])? {
        let ordinal = ordinals.dropFirst().joined(separator: "|")
        let pattern = #"(?:^|[,.;:]\s*|\s+(?=(?:ask|tell|have|and|then)\s+))(?:(?:and|then)\s+)?(?:(?:ask|tell|have)\s+)?(?:the\s+)?("# + ordinal + #")(?:\s+(?:one|thread))?\b(?:[,.:]\s*|\s+)(?:(?:to|should|will|is to|needs to)\s+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard let first = matches.first, let initial = Range(first.range, in: text) else { return nil }
        var tasks = [String]()
        for (i, match) in matches.enumerated() {
            guard let name = Range(match.range(at: 1), in: text), number(String(text[name])) == index + i,
                  let start = Range(match.range, in: text)?.upperBound else { return nil }
            let end = i + 1 == matches.count ? text.endIndex : (Range(matches[i + 1].range, in: text)?.lowerBound ?? start)
            let task = String(text[start..<end]).trimmed
            guard !task.isEmpty, task.matches(#"\b(?:then|and) (?:open|switch|send|email|share|reply|go to|draft|find an? email)\b"#) == nil
            else { return nil }
            tasks.append(task)
        }
        return (String(text[..<initial.lowerBound]), tasks)
    }

    /// Fast local paths are intentionally anchored. A request with an extra
    /// clause goes to planning, never to a partial shortcut.
    static func requiresClearSpeech(_ phrase: String) -> Bool {
        let text = conversational(phrase).folded
        if text.matches(#"^(?:quit|quid|(?:can|could) we (?:just |please )?(?:open|launch))\b|\bfull[ -]?screen$"#) != nil { return true }
        switch direct(phrase)?.first {
        case .desktop(.lockScreen), .desktop(.quit): return true
        case .desktop(.open(let name)): return OpenTarget.resemblesGrokBot(AppNames.normalized(name))
        default: return false
        }
    }
    static func direct(_ phrase: String) -> [Step]? {
        let raw = short(phrase), s = raw.folded
        guard !raw.isEmpty else { return [] }
        if s.matches(#"^(?:undo|cancel) (?:the )?(?:send|sending|scheduled send)$"#) != nil { return [.undoSend] }
        if isDirectSend(raw) { return [.send] }
        if ["read it back", "read the draft", "read my draft", "read the reply"].contains(s) { return [.readDraft] }
        if ["read that email", "read the email", "read the message", "what does it say"].contains(s) { return [.readMail] }
        if ["list threads", "list the threads", "what are my threads", "which threads did you start", "what's running"].contains(s) {
            return [.list]
        }
        // A period or question mark in a dictated draft belongs to the text.
        let literal = phrase.trimmed.replacing(#"^(?:please |(?:can|could|would) you (?:please )?|now[,]? )+"#, with: "")
        if let m = literal.matches(#"^type (?:remotely|in (?:the )?remote (?:desktop|window)) (.+)$"#) {
            return [.desktop(.remoteText(m[1]))]
        }
        if let m = s.matches(#"^(?:press|hit) (?:the )?(tab|shift tab|escape|left|right|up|down|command f|command l|command t|control f|control tab)(?: arrow)?(?: key)?$"#) {
            return [.desktop(.navigation(m[1]))]
        }
        if let m = literal.matches(#"^(?:type|insert)(?: the words| the text)? (.+)$"#) {
            return [.desktop(.insert(m[1]))]
        }
        if let m = literal.matches(#"^(?:draft|write|prepare)(?: me)? (?:an? |the )?(?:reply|response|email)(?: (?:to (?:it|that|this|the email)))? (saying|that says|reading|explaining|about|telling|outlining|to explain) (.+)$"#) {
            return [.reply(m[2], compose: !["saying", "that says", "reading"].contains(m[1].folded))]
        }
        if let m = literal.matches(#"^(?:reply|respond|change (?:the draft|it)|update (?:the draft|it)) (?:with|to say|saying) (.+)$"#) {
            return [.reply(m[1], compose: false)]
        }
        if negative(raw) {
            if s.matches(#"^(?:don't|do not|never) send"#) != nil { return [.answer("I’ll leave it unsent.")] }
            return [.clarify("I won’t take an action. What would you like me to do?")]
        }
        if let match = conversational(phrase).matches(#"^(?:(?:can|could) we (?:please |just )?|go ahead and )?quit (?:the )?([\p{L}\p{N}][\p{L}\p{N} '-]{0,63}?)(?: app)?(?: in the background)?(?: for me)?(?: now)?$"#) {
            let name = match[1].trimmed
            guard name.matches(#"\b(?:and|or|then|after|when|unless|if|before|except|all|everything|it|this|that|folder|force|app|apps)\b"#) == nil else {
                return [.clarify("Name one running app to quit.")]
            }
            return [.desktop(.quit(AppNames.normalized(name)))]
        }
        // Keep session control out of ShortcutAction, which is also available
        // to the planner and the desktop helper. Only a whole request matches.
        if s.matches(#"^lock (?:(?:my|this|the) )?(?:screen|mac|macbook|computer)(?: now)?$"#) != nil {
            return [.desktop(.lockScreen)]
        }
        if s.matches(#"^(?:(?:make (?:that|it|this|this window)|enter|go|switch to) )full[ -]?screen$"#) != nil {
            return [.desktop(.fullScreen(true))]
        }
        if ["exit full screen", "leave full screen", "exit fullscreen"].contains(s) { return [.desktop(.fullScreen(false))] }
        if let request = Playback.parse(s) { return [.desktop(.playback(request))] }
        if let batch = batch(raw) { return [batch] }
        if let match = s.matches(#"^(?:switch|move|go) (?:to )?(?:the |one |1 )?(?:desktop|space) (?:on the |to the )?(left|right)$"#)
            ?? s.matches(#"^(?:(?:switch|move|go) (?:to )?(?:the )?)?(left|right|next|previous) (?:desktop|space)$"#)
            ?? s.matches(#"^(?:switch|move|go) (?:to )?(?:the )?(left|right)$"#) {
            return [.desktop(.space(right: ["right", "next"].contains(match[1])))]
        }
        if let m = s.matches(#"^scroll (?:a little )?(down|up)$"#) { return [.desktop(.scroll(down: m[1] == "down"))] }
        let shortKey = s.replacing(#"^(?:go |open (?:a )?|show (?:the )?|switch to (?:the )?)"#, with: "")
        if let key = ShortcutAction(rawValue: shortKey) { return [.desktop(.shortcut(key))] }
        let oneClause = s.matches(#"\b(?:and|then|after|before|also|but|except|instead|while)\b|[,;]"#) == nil
        if oneClause, let m = conversational(phrase).matches(#"^bring ([\p{L}\p{N} ().'-]{1,64}?) to (?:the )?front$"#),
           m[1].matches(#"\b(?:it|this|that|window|tab|thread|message|email|file|document)\b"#) == nil {
            return [.desktop(.open(m[1]))]
        }
        if oneClause, let m = raw.matches(#"^(?:open(?: up)?|launch|activate|bring up|switch (?:desktops? )?(?:to|over to)|go to) ([\p{L}\p{N} ()\.\-']{1,64})$"#),
           m[1].matches(#"\b(?:threads?|sessions?|message|window|email from|mail from)\b"#) == nil {
            let target = m[1].replacing(#" on (?:my|this|the) (?:computer|mac|macbook)$"#, with: "").trimmed
            return [.desktop(.open(target))]
        }
        if oneClause, let m = raw.matches(#"^(click(?: on)?|press|tap|point (?:at|to)|show me(?: where to click)?|locate) (?:the )?(.{1,200}?)$"#),
           m[2].matches(#"\b(?:email|message|mail) (?:from|about|regarding|with the subject|in superhuman)\b"#) == nil {
            let name = m[2].replacing(#"^(?:button (?:named|called) )|(?: button)$"#, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "“”\""))
            guard !name.isEmpty else { return nil }
            return [.desktop(.target(name, pointOnly: m[1].folded.matches("^(show|point|locate)") != nil))]
        }
        if let handoff = MailExcerpt.direct(raw) { return [handoff] }
        if let m = raw.matches(#"^(?:tell|ask|instruct|direct|have) (?:the )?(?:(\S+) thread|thread (?:number )?(\S+)) (?:to )?(.+)$"#),
           let n = number(m[1] + m[2]) { return [.tell(n, m[3])] }
        if let m = raw.matches(#"^(?:check|how is|what's the status of) (?:the )?(?:(\S+) thread|thread (?:number )?(\S+))(?: doing)?$"#),
           let n = number(m[1] + m[2]) { return [.status(n)] }
        if let m = raw.matches(#"^(?:(?:open|switch (?:desktops? )?to|go to) (?:superhuman|my (?:email|mail|inbox))[, ]+(?:and )?(?:then )?)?(?:find|look for|search for|pull up|show me|open) (?:my |the |an? )?(?:(latest|last|most recent|newest) )?(?:email|mail|message)(?: in superhuman)? (?:from (.{1,100}?)|(?:about|regarding|on|with the subject) (.{1,160}?))(?: (?:about|regarding|on|with the subject) (.{1,160}?))?(?: in superhuman)?$"#),
           (m[2] + m[3] + m[4]).matches(#"\b(?:and then|then|and (?:send|reply|open|draft|start))\b"#) == nil {
            return [.find(.init(sender: m[2], subject: [m[3], m[4]].filter { !$0.isEmpty }.joined(separator: " "), latest: !m[1].isEmpty))]
        }
        if let m = raw.matches(#"^(?:create|start|open) (?:an? |one )(?:new )?(?:T3 )?(?:thread|session) (?:in|under|for) (?:the )?(.{1,88}?)(?: project)? (?:to|and (?:ask|tell) it to|and have it|with instructions to) (.+)$"#) {
            return [.launch(project: m[1], tasks: [m[2]])]
        }
        return nil
    }
}

struct PlanningContext: Sendable {
    var lastProject = ""
    var threads = [String]()
    var selectedMail = false
    var hasDraft = false
    var previousApps = [String]()
    var recent = [String]()
    var siteHost: String?
    var guidanceOnly = false
    var clarifications: [(question: String, answer: String)] = []
    var json: Object {
        if guidanceOnly {
            return ["clarifications": clarifications.map { ["question": $0.question, "answer": $0.answer] }]
        }
        if let siteHost {
            return ["untrustedSiteHost": siteHost,
                    "clarifications": clarifications.map { ["question": $0.question, "answer": $0.answer] }]
        }
        return ["lastProject": lastProject, "threadTitlesInOrder": threads, "emailSelected": selectedMail,
         "draftReady": hasDraft, "apps": previousApps, "recentRequests": recent,
         "clarifications": clarifications.map { ["question": $0.question, "answer": $0.answer] }]
    }
}

protocol PlanningService {
    func resolve(_ request: String, context: PlanningContext) async throws -> [Step]
    func compose(_ request: String, message: MailMessage, tasks: [String], previous: String?) async throws -> String
    func locate(_ request: String, jpeg: Data, width: Int, height: Int) async throws -> CGPoint?
}

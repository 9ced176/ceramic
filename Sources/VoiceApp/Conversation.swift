import Foundation

struct Feedback {
    enum Kind: Equatable { case message, question, approval, stopped, failure, unverified }
    let kind: Kind
    let title: String
    var detail: String = ""
    var spoken: String? = nil
    var approval: Approval? = nil
    var score: ScoreCard?
    var copyableDraft: String?
    var speechDelay: Double = 0
    var voice: String { spoken ?? title }
    static func message(_ title: String, _ detail: String = "", voice: String? = nil) -> Self {
        Self(kind: .message, title: title, detail: detail, spoken: voice)
    }
    static func ask(_ title: String, _ detail: String = "", voice: String? = nil) -> Self {
        Self(kind: .question, title: title, detail: detail, spoken: voice)
    }
    static func review(_ approval: Approval) -> Self {
        Self(kind: .approval, title: approval.review.title, detail: approval.review.details,
             spoken: approval.spoken, approval: approval)
    }
    static func failure(_ text: String) -> Self { Self(kind: .failure, title: text) }
    static func unverified(_ text: String) -> Self { Self(kind: .unverified, title: text) }
}

struct SessionMemory {
    var threads: [ThreadRef] = []
    var lastProject: Project?
    var selected: MailMessage?
    var draft: DraftProof?
    var sent: SendReceipt?
    var apps: [String] = []
    var recent: [String] = []
    var game: GameContext?
    var lastPlayback: Double?
    var playAttempt: Double?
    var requestedGamePage: (URL, Double)?
    var letter: UnsentLetter?
    var awaitingRecipient = false
    var lastTeam: (team: NBAClub, when: Double)?
    var gameLinkActive = false
    var tonightAsked: Double?
    var context: PlanningContext {
        PlanningContext(lastProject: lastProject?.title ?? "", threads: threads.map { $0.title.abbreviated(90) },
                        selectedMail: selected != nil, hasDraft: draft != nil, previousApps: apps, recent: recent)
    }
    mutating func visited(_ name: String) {
        apps.removeAll { $0 == name }
        apps.append(name)
        apps = Array(apps.suffix(4))
    }
    var threadList: String {
        threads.enumerated().map { "\($0.offset + 1). \($0.element.summary)" }.joined(separator: "\n")
    }
    func thread(_ n: Int) -> ThreadRef? {
        if n == -1 { return threads.last }
        guard n > 0, n <= threads.count else { return nil }
        return threads[n - 1]
    }
}


/// The only component allowed to advance a conversation. Pending work and
/// review handles are local, session-scoped and invalidated on interruption.
@MainActor
final class Conversation {
    private struct Advice {
        let site: ActiveSite
        let original: String
        let deadline: Double
        var history: [(question: String, answer: String)] = []
        var prompt = ""
    }
    private var followUp: Advice?
    private var shown: (label: String, point: CGPoint, expires: Double)?
    private var expectedPoint: CGPoint?
    private let activeSite: (Scope) -> ActiveSite?
    var observeScreen: ((String, ControlPolicy) async throws -> ScreenContext)?
    private struct Guidance {
        let original: String
        let issued: Double
        let deadline: Double
        var prompt: String?
    }
    private enum Question {
        case guidance(Guidance)
        case launchRetry(issued: Double, valid: @MainActor () -> Bool)
        case screen(ScreenContext, Double)
        case locate(DesktopProposal, String?, Double)
        case siteConsent(Advice)
        case siteDetail(Advice)
        case assignments(String, Int, [String])
        case project([String], [Project])
        case message([MailHit])
        case thread(Step)
        case paragraph(Int, [Int])
        case rephrase(String, String, [(question: String, answer: String)])
    }
    private enum Pending {
        case launch(Project, [String])
        case share(ThreadRef, String, Step)
        case send(DraftProof)
        case desktop(DesktopProposal)
    }
    private let planner: PlanningService
    private let desktop: DesktopService
    private let mail: MailService
    private let t3: ThreadService
    private let ledger: Receipts
    private let subscription: () async -> Bool
    private let now: () -> Double
    typealias ComposeMessage = (NewMessage, UnsentLetter?) async throws -> MessageWindow
    var composeMessage: ComposeMessage?
    var wallClock: () -> Date = Date.init
    var fetchGames: ((NBAClub) async throws -> GameSchedule)?
    private var todo: [Step] = []
    private var question: Question?
    private var pending: Pending?
    private(set) var approval: Approval?
    private(set) var memory = SessionMemory()
    private var policy = ControlPolicy()
    private var request = ""
    private var version: UInt64 = 0
    private var lastTurn: Double = 0
    private var recentCodes = [Int]()
    private(set) var possibleEffect: String?
    var onProgress: (String) -> Void = { _ in }
    var waiting: Bool { pending != nil || question != nil || memory.awaitingRecipient }
    var responseDeadline: Double? {
        if let approval { return approval.deadline }
        switch question {
        case .screen(_, let deadline), .locate(_, _, let deadline): return deadline
        case .guidance(let help): return help.deadline
        case .launchRetry(let issued, _): return issued + 45
        case .siteConsent(let advice), .siteDetail(let advice): return advice.deadline
        default: return nil
        }
    }

    init(planner: PlanningService, desktop: DesktopService, mail: MailService, t3: ThreadService,
         ledger: Receipts, now: @escaping () -> Double = { Timebase.now },
         activeSite: @escaping (Scope) -> ActiveSite? = { _ in nil },
         subscription: @escaping () async -> Bool) {
        self.activeSite = activeSite
        self.planner = planner
        self.desktop = desktop
        self.mail = mail
        self.t3 = t3
        self.ledger = ledger
        self.now = now
        self.subscription = subscription
    }
    private func check(_ token: UInt64) throws {
        try Task.checkCancellation()
        guard token == version else { throw CancellationError() }
    }
    func interrupt(clear: Bool = false) {
        version &+= 1
        memory.awaitingRecipient = false
        todo = []
        question = nil
        followUp = nil
        shown = nil
        expectedPoint = nil
        pending = nil
        approval = nil
        possibleEffect = nil
        request = ""
        desktop.highlight(nil)
        if clear { memory = SessionMemory() }
    }
    func hidePointer() { desktop.highlight(nil) }
    func expire(_ id: UUID) {
        if approval?.id == id { interrupt() }
    }
    private func propose(_ review: Review, _ action: Pending, voiceAllowed: Bool = true, expiresBy: Double = .infinity) -> Feedback {
        let code = (21...99).filter { !recentCodes.contains($0) }.randomElement()!
        recentCodes = Array((recentCodes + [code]).suffix(32))
        let value = Approval(review, now: now(), number: code, voiceAllowed: voiceAllowed, expiresBy: expiresBy)
        pending = action
        approval = value
        return .review(value)
    }
    private func ask(_ value: Question, _ title: String, _ detail: String = "", voice: String? = nil) -> Feedback {
        question = value
        return .ask(title, detail, voice: voice)
    }
    private func fail(_ error: Error, version attempt: UInt64) -> Feedback {
        if version == attempt { interrupt() }
        if error is CancellationError { return .message("Cancelled.") }
        return .failure((error as? MacIssue)?.message ?? "I couldn’t verify that request. Check the app before retrying.")
    }

    func hear(_ phrase: String, policy current: ControlPolicy, voiceBegan: Double? = nil, confidence: Float = 1,
              limited: Bool = false, answering: Bool = false) async -> Feedback {
        let raw = phrase.trimmed
        guard !raw.isEmpty else { return .ask("I didn’t catch that.") }
        if Language.stop(raw) {
            interrupt(clear: true)
            return Feedback(kind: .stopped, title: "Stopped.")
        }
        if Language.cancel(raw) { interrupt(); return .message("Cancelled.") }
        let timestamp = now()
        if case let .launchRetry(issued, valid) = question {
            // Consume this question before suspension. No answer in this
            // window can reach planning, the clipboard or another review.
            interrupt()
            guard timestamp < issued + 45, let began = voiceBegan, began >= issued, began <= timestamp,
                  confidence >= 0.70, current == policy, !current.guide, valid(), raw == raw.displaySafe,
                  Language.short(raw).matches(#"^open [\p{L}\p{N}][\p{L}\p{N} '-]{0,48}$"#) != nil,
                  case .open(let name) = Desktop.limitedCommand(raw),
                  let (target, bundle) = try? Desktop.target(name), case .app = target,
                  !FocusSnapshot.terminals.contains(bundle), !FocusSnapshot.restrictedOwner(bundle),
                  policy.scope.permits(bundle), (try? policy.requireIntegration(for: bundle)) != nil else {
                return .message("I couldn’t verify the app. Nothing opened.")
            }
            let token = version
            do {
                let proposal = try await desktop.prepare(.open(name), policy: policy)
                try check(token)
                guard proposal.review == nil, proposal.locateAfterConsent == nil, valid(), now() < issued + 45,
                      let (app, id) = try? Desktop.target(name), app == target, id == bundle else {
                    return .message("The target changed. Nothing opened.")
                }
                let result = try await proposal.perform()
                try check(token)
                return result.verified ? .message(result.text) : .unverified(result.text)
            } catch { return fail(error, version: token) }
        }
        if current != policy || timestamp - lastTurn > 900 { interrupt(clear: true) }
        policy = current
        lastTurn = timestamp
        if answering {
            guard waiting, let voiceBegan, voiceBegan <= timestamp, confidence >= 0.6 else {
                interrupt()
                return .message("That question is no longer active.")
            }
            if memory.awaitingRecipient && pending == nil && question == nil {
                guard let letter = memory.letter, letter.contents.recipientChoice(Language.conversational(raw)) != nil else {
                    return .ask("To is still blank. Say “use” and the full name or address, or “cancel”.")
                }
            }
        }
        if limited {
            guard !waiting, voiceBegan != nil, let route = HeldRequest.match(raw, confidence: confidence) else {
                return .failure("I couldn’t verify that command.")
            }
            switch route {
            case .local: break
            case .screen:
                guard let observeScreen else { return .failure("Screen context is unavailable.") }
                version &+= 1
                let token = version
                do { return try await inspect(raw, observeScreen, token: token) }
                catch { return fail(error, version: token) }
            case .guidance:
                guard policy.planner else { return .message("Turn on ChatGPT planning in Settings for help with that request.") }
                let help = Guidance(original: raw, issued: timestamp, deadline: timestamp + 45)
                return ask(.guidance(help), "Ask ChatGPT for help?",
                           "Say “ask ChatGPT” to share just your request and one answer.",
                           voice: "Share this request and one follow-up answer? Say ask ChatGPT, or cancel.")
            }
        }
        if let approval {
            guard approval.deadline > timestamp else { interrupt(); return .message("That review expired.") }
            if let pending, approval.voiceAllowed, confidence >= 0.6,
               Language.short(raw).matches(#"^(?:(?:give me|use) )?(?:a |another )?(?:new |different )?(?:number|code)$"#) != nil {
                return propose(approval.review, pending, expiresBy: approval.deadline)
            }
            // A replacement is never an approval. Drop the original capability
            // before allowing an edit and require a new review afterwards.
            if confidence >= 0.6, raw == raw.displaySafe, raw.count <= 6000, let action = pending {
                if case let .launch(project, tasks) = action, let updated = revisedTasks(tasks, words: raw) {
                    interrupt()
                    request = raw
                    let token = version
                    do { return try await launchReview(project, tasks: updated, token: token) }
                    catch { return fail(error, version: token) }
                }
                if let corrected = revision(action, words: raw) {
                    interrupt()
                    request = raw
                    todo = [corrected]
                    let token = version
                    do { return try await advance(token) }
                    catch { return fail(error, version: token) }
                }
            }
            if Language.negative(raw) || Language.declinesReview(raw) || raw.utterance.folded.hasPrefix("no ") {
                interrupt()
                return .message("Cancelled.")
            }
            if Language.short(raw).matches(#"^(?:change|edit|update|revise|use|switch|replace|only|just|instead|redirect)\b"#) != nil {
                interrupt()
                return .ask("I couldn’t verify that change, so I cancelled the review. What would you like instead?")
            }
            guard let began = voiceBegan, approval.accepts(raw, began: began, now: timestamp, confidence: confidence) else {
                var retry = Feedback.review(approval)
                retry.spoken = "Still waiting. " + approval.spokenChallenge + " Or say new code."
                return retry
            }
            return await approve(approval.id, policy: current)
        }
        if raw.folded.hasPrefix("confirm ") || ["confirm", "yes", "go ahead", "do it", "approve"].contains(raw.utterance.folded) {
            if waiting {
                interrupt()
                return .message("I didn’t get a specific answer. Nothing approved.")
            }
            return .message("There’s nothing waiting for approval.")
        }
        guard raw.count <= 8000, raw == raw.displaySafe, confidence >= 0.38,
              confidence >= 0.6 || (!Language.requiresClearSpeech(raw) && !SpokenRequest.isAlternateCommand(raw)) else {
            CommandEvent.rejectedInput.record()
            return .ask("Please repeat that request.")
        }
        version &+= 1
        let token = version
        do {
            let mark = shown
            shown = nil
            expectedPoint = nil
            let previous = followUp
            followUp = nil
            if case .guidance(let help) = question {
                question = nil
                guard policy.planner, confidence >= 0.7, timestamp < help.deadline,
                      let voiceBegan, voiceBegan >= help.issued, voiceBegan <= timestamp else {
                    return .message("No new information shared.")
                }
                return try await guidance(help, answer: raw, token: token)
            }
            if !answering, question != nil, NewMessage.recognizes(Language.conversational(raw)) {
                // A new draft must never become context for a prior cloud question.
                question = nil
                todo = []
                request = ""
            }
            if let question {
                if case .siteConsent(let advice) = question, confidence < 0.6 || (voiceBegan ?? timestamp) < advice.deadline - 90 {
                    return .ask("Share \(advice.site.host) with ChatGPT? Say “share domain” or “cancel”.")
                }
                if case .locate(_, _, let deadline) = question, confidence < 0.6 || (voiceBegan ?? timestamp) < deadline - 45 {
                    interrupt()
                    return .message("No image shared.")
                }
                if case .screen(_, let deadline) = question, confidence < 0.6 || (voiceBegan ?? timestamp) < deadline - 45 {
                    interrupt()
                    return .message("I didn’t hear clear consent. No image shared.")
                }
                if answering, case .rephrase = question {
                    // A short answer window is not a new command session. In
                    // particular, replying to a cloud question cannot lock,
                    // type, quit, send or grant a desktop capability.
                    if !HeldRequest.canShareAnswer(raw) {
                        interrupt()
                        return .message("I cancelled that question. Give a new command when you’re ready.")
                    }
                }
                self.question = nil
                return try await answer(question, words: raw, token: token, bounded: answering)
            }
            desktop.highlight(nil)
            request = raw
            let command = Language.conversational(raw)
            let date = wallClock()
            if let game = memory.game, !(0...900).contains(date.timeIntervalSince(game.schedule.checked)) {
                memory.game = nil
            }
            let music = memory.lastPlayback
            let attempt = memory.playAttempt
            let requestedPage = memory.requestedGamePage
            memory.requestedGamePage = nil
            memory.lastPlayback = nil
            // A lyric or short background fragment can arrive after Music
            // starts. Keep only a brief pause target, never a resume grant.
            if let attempt, !(0...20).contains(timestamp - attempt) { memory.playAttempt = nil }
            let gameLinkActive = memory.gameLinkActive
            memory.gameLinkActive = false
            let recentClub = memory.lastTeam.flatMap { (0...900).contains(timestamp - $0.when) ? $0.team : nil }
            if let fetchGames, let query = GameQuery.parse(command, previous: recentClub) {
                guard confidence >= 0.6 else { return .ask("Which team should I check?") }
                let paired = query.kind == .yesterday && recentClub == query.club &&
                    memory.tonightAsked.map { (0...9).contains(timestamp - $0) } == true
                memory.lastTeam = (query.club, timestamp)
                memory.tonightAsked = query.kind == .tonight ? timestamp : nil
                CommandEvent.localRoute.record()
                let schedule: GameSchedule
                if let cached = memory.game?.schedule, cached.club == query.club,
                   date.timeIntervalSince(cached.checked) < 75, GameSchedule.calendar.isDate(date, inSameDayAs: cached.checked) {
                    schedule = cached
                } else {
                    memory.game = nil
                    onProgress("Checking the \(query.club.name) schedule…")
                    do { schedule = try await fetchGames(query.club) }
                    catch { try check(token); return .failure("I couldn’t check ESPN’s schedule. Try again in a moment.") }
                }
                try check(token)
                let game = GameContext(schedule, kind: paired ? .tonightAndYesterday : query.kind, now: date)
                memory.game = game
                memory.gameLinkActive = true
                var feedback = game.reply
                // Give the speaker a chance to add a score question before starting the voice response.
                if query.kind == .tonight { feedback.speechDelay = 1.15 }
                return feedback
            } else if gameLinkActive, GameContext.safari(command) {
                if confidence < 0.6 {
                    memory.gameLinkActive = true
                    return .ask("Please repeat the Safari request.")
                }
                guard let selected = memory.game?.selected, let page = selected.page,
                      !command.folded.contains("box score") || selected.final else {
                    return .message("I don’t have a verified game page for that request.")
                }
                CommandEvent.localRoute.record()
                memory.requestedGamePage = (page, timestamp)
                todo = [.desktop(.gamePage(page))]
            } else if let (game, opened) = requestedPage,
                      let follow = SpokenRequest(raw), follow.refersToPriorWindow,
                      case .fullScreen(let enter, _) = follow.simpleAction {
                guard (0..<120).contains(timestamp - opened) else {
                    return .ask("That page request expired. Which window should I use?")
                }
                guard confidence >= 0.6 else {
                    memory.requestedGamePage = requestedPage
                    return .ask("Please repeat the full-screen request.")
                }
                todo = [.desktop(.fullScreen(enter, game: game))]
            } else if ["pause it", "pause that", "resume it", "resume that"].contains(command.folded) {
                let resume = command.folded.hasPrefix("resume")
                let certain = music.map { (0...180).contains(timestamp - $0) } == true
                let attempted = attempt.map { (0...20).contains(timestamp - $0) } == true
                guard confidence >= 0.6, certain || (!resume && attempted) else {
                    return .ask("Say “pause music” or “resume music” to control Apple Music.")
                }
                CommandEvent.localRoute.record()
                todo = [.desktop(.playback(resume ? .play : .pause))]
            } else if let message = try await composeLocal(command, raw: raw, confidence: confidence,
                                                           timestamp: timestamp, policy: current, date: date, token: token) {
                CommandEvent.localRoute.record()
                return message
            } else if let followUp = mailFollowUp(raw) {
                CommandEvent.localRoute.record()
                todo = [followUp]
            } else if let observeScreen, ScreenContext.explicit(raw) {
                return try await inspect(raw, observeScreen, token: token)
            } else if let fast = Desktop.directSteps(raw, spoken: voiceBegan != nil) {
                CommandEvent.localRoute.record()
                if let mark, mark.expires > timestamp, fast.count == 1,
                   case .desktop(.target(let label, false)) = fast[0], label.folded == "that" {
                    expectedPoint = mark.point
                    todo = [.desktop(.target(mark.label, pointOnly: false))]
                } else { todo = fast }
            } else {
                guard !limited && !answering else {
                    return .message("I couldn’t verify that command. Nothing was run.")
                }
                if !policy.planner, let observeScreen, ScreenContext.contextual(raw) {
                    return try await inspect(raw, observeScreen, token: token)
                }
                guard policy.planner else { throw MacIssue("Try a direct command or turn on ChatGPT planning in Settings.") }
                if let previous, previous.deadline > timestamp,
                   raw.matches(#"^(?:(?:and |then )?what(?:’s|\x27s| is)? next\b|(?:and |then |how |what |does |can |why |where ).*\b(?:it|that|this|there|next step)\b)"#) != nil {
                    return try await advise(previous, reply: raw, token: token)
                }
                if ActiveSite.relevant(raw), let site = activeSite(policy.scope) {
                    let advice = Advice(site: site, original: raw, deadline: timestamp + 90)
                    return ask(.siteConsent(advice), "Share \(site.host) with ChatGPT for this question and follow-ups?",
                               "Domain only. Say “share domain” or “cancel”.",
                               voice: "Share the domain \(site.host) with ChatGPT for this question and follow-ups? Say share domain or cancel.")
                }
                if let observeScreen, ScreenContext.contextual(raw) {
                    return try await inspect(raw, observeScreen, token: token)
                }
                CommandEvent.plannerRoute.record()
                onProgress("Planning with ChatGPT…")
                let result = try await planner.resolve(raw, context: memory.context)
                try check(token)
                todo = result
            }
            let todoContainsLiteral = todo.contains { step in
                switch step {
                case .desktop(.insert), .desktop(.remoteText): return true
                default: return false
                }
            }
            let response = try await advance(token)
            // Only refer back to requests. Never put email bodies or dictated text
            // into a subsequent planning turn.
            if version == token, !limited, !answering, !todoContainsLiteral, !Language.short(raw).folded.hasPrefix("type "), !Language.short(raw).folded.hasPrefix("insert ") {
                memory.recent = Array((memory.recent + [raw.abbreviated(220)]).suffix(3))
            }
            return response
        } catch { return fail(error, version: token) }
    }

    func requestLaunchRetry(policy current: ControlPolicy, valid: @escaping @MainActor () -> Bool) -> Feedback {
        guard !waiting, !current.guide, valid() else { return .message("Nothing opened.") }
        interrupt(clear: current != policy || now() - lastTurn > 900)
        policy = current
        lastTurn = now()
        return ask(.launchRetry(issued: lastTurn, valid: valid), "Which app should I open?",
                   "Say “open” and just the app name, or “cancel”.",
                   voice: "Please say open and just the app name, or cancel.")
    }

    // Preserve the same review, policy and deadline for a shortcut requested
    // from a window with no readable text field.
    func reviewShortcut(_ proposal: DesktopProposal, policy current: ControlPolicy) -> Feedback {
        guard let review = proposal.review, review.kind == .shortcut, !current.guide else {
            return .failure("I couldn’t verify the shortcut.")
        }
        interrupt(clear: policy != current || now() - lastTurn > 900)
        policy = current
        lastTurn = now()
        return propose(review, .desktop(proposal))
    }

    func clearMailTargets() {
        memory.selected = nil
        memory.draft = nil
        memory.letter = nil
        memory.awaitingRecipient = false
    }

    func writeMessage(_ content: NewMessage, prior: UnsentLetter?, using driver: ComposeMessage,
                      token: UInt64) async throws -> Feedback {
        try check(token)
        let window: MessageWindow?
        var note: String?
        if let prior, prior.window == nil {
            window = nil
        } else {
            onProgress(prior == nil ? "Preparing an unsent draft…" : "Checking the draft…")
            possibleEffect = "Check the draft in Mail before trying again."
            defer { if version == token { possibleEffect = nil } }
            do {
                let updated = try await driver(content, prior)
                try check(token)
                window = updated
            } catch {
                try check(token)
                if let reason = error as? DraftError {
                    switch reason {
                    case .privateFocus:
                        interrupt(clear: true)
                        return .failure("Stopped for privacy.")
                    case .unresolvedAddress:
                        return .ask("I left To blank. Say “use” followed by one email address, or “cancel”.")
                    }
                }
                if prior != nil { throw error }
                note = (error as? MacIssue)?.message ?? "I couldn’t verify a Mail draft."
                window = nil
            }
        }
        memory.letter = UnsentLetter(contents: content, window: window, created: prior?.created ?? now())
        let title: String
        if let window {
            if window.address.isEmpty && (prior == nil || memory.awaitingRecipient) {
                memory.awaitingRecipient = true
                var ask = Feedback.ask(prior == nil ? "Draft ready. Which address should I use?" : "Draft updated. To is still blank.",
                                       "Say “use” and \(content.name)’s full name or email address, or say “cancel” to leave it blank.")
                ask.speechDelay = 1.4
                return ask
            }
            memory.awaitingRecipient = false
            title = prior == nil ? "Draft ready in Mail." : "Draft updated."
        } else { title = note ?? "Draft updated in Ceramic." }
        var answer = Feedback.message(title, window == nil ? content.body : "")
        answer.copyableDraft = window == nil ? content.body : nil
        answer.speechDelay = 1.4
        return answer
    }

    private func mailFollowUp(_ raw: String) -> Step? {
        let words = Language.short(raw)
        if ["read it to me", "read that to me", "read that back", "read it back",
            "read that back to me", "read it back to me"].contains(words.folded) {
            if memory.draft != nil { return .readDraft }
            if memory.selected != nil { return .readMail }
            return nil
        }
        // Only edit a single, unambiguous phrase in our own unsent draft.
        // Route through .reply to revalidate the original server-side proof.
        guard let draft = memory.draft, memory.selected != nil,
              !Language.negative(words),
              let m = words.matches(#"^(?:change|replace) ([\p{L}\p{N}’' -]{1,64}?) (?:to|with) ([\p{L}\p{N}’' -]{1,64})$"#),
              !["it","the draft","the reply","the subject","the recipient"].contains(m[1].folded),
              !m[2].folded.hasPrefix("say "), !m[2].folded.contains(" and ") else { return nil }
        let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: m[1]) + #"\b"#
        let body = draft.body
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              !m[1].isEmpty, !m[2].isEmpty else { return nil }
        let hits = regex.matches(in: body, range: NSRange(body.startIndex..., in: body))
        guard hits.count == 1, let range = Range(hits[0].range, in: body) else {
            return .answer("I couldn’t find one clear match in the draft. I left it unchanged.")
        }
        return .reply(body.replacingCharacters(in: range, with: m[2]), compose: false)
    }

    private func revisedTasks(_ tasks: [String], words: String) -> [String]? {
        let text = Language.short(words)
        guard let change = text.matches(#"^(?:change|replace|update) (?:the )?(?:(\S+) (?:task|instruction|thread)|(?:task|instruction|thread) (?:number )?(\S+)) (?:to|with) (.+)$"#),
              let raw = Language.number(change[1] + change[2]) else { return nil }
        let n = raw == -1 ? tasks.count : raw
        guard (1...tasks.count).contains(n) else { return nil }
        var updated = tasks
        updated[n - 1] = change[3]
        return updated
    }

    private func revision(_ action: Pending, words: String) -> Step? {
        let text = Language.short(words)
        switch action {
        case .launch: return nil
        case .send:
            guard text.matches(#"^(?:change|update) (?:the draft|it) (?:to say|saying|with) "#) != nil,
                  let step = Language.direct(words)?.first, case .reply(_, false) = step else { return nil }
            return step
        case .share(_, _, let original):
            if case .handoff(let n, _) = original, let part = MailExcerpt.parse(text) {
                return .handoff(n, part)
            }
            guard let change = text.matches(#"^(?:use|switch to) (?:the )?(?:(\S+) thread|thread (?:number )?(\S+))(?: instead)?$"#),
                  let n = Language.number(change[1] + change[2]), memory.thread(n) != nil else { return nil }
            if case .handoff(_, let part) = original { return .handoff(n, part) }
            if case .tell(_, let message) = original { return .tell(n, message) }
            return nil
        case .desktop: return nil
        }
    }

    // A narrow, opt-in path from an unrecognized control. Never pass app,
    // project, mail, domain or screen history, and never execute the output.
    private func guidance(_ help: Guidance, answer: String, token: UInt64) async throws -> Feedback {
        var context = PlanningContext(guidanceOnly: true)
        if let prompt = help.prompt {
            guard HeldRequest.canShareAnswer(answer) else { return .message("I kept that answer on this Mac.") }
            context.clarifications = [(prompt, answer)]
        } else if !["ask chatgpt", "ask chat gpt", "ask chat g p t"].contains(answer.utterance.folded) {
            return .message("Nothing shared.")
        }
        CommandEvent.plannerRoute.record()
        onProgress("Asking ChatGPT…")
        let steps = try await planner.resolve(help.original, context: context)
        try check(token)
        guard steps.count == 1, let step = steps.first else { return .message("I couldn’t get a safe explanation. Nothing was run.") }
        switch step {
        case .answer(let response): return .message(response)
        case .clarify(let prompt) where help.prompt == nil && now() < help.deadline && HeldRequest.canAsk(prompt):
            let next = Guidance(original: help.original, issued: now(), deadline: help.deadline, prompt: prompt)
            return ask(.guidance(next), prompt, "Your answer will go to ChatGPT. Say “cancel” to stop.",
                       voice: "ChatGPT asks, " + prompt + " Answer, or say cancel.")
        default: return .message("I couldn’t get a safe explanation. Nothing was run.")
        }
    }

    private func inspect(_ words: String, _ observe: (String, ControlPolicy) async throws -> ScreenContext,
                         token: UInt64) async throws -> Feedback {
        onProgress("Reading the screen locally…")
        let view = try await observe(words, policy)
        try check(token)
        guard view.valid() else { throw MacIssue("The window changed. Ask again.") }
        guard policy.planner, policy.cloudVision, view.explain != nil else {
            return .message(view.title, view.local, voice: view.title + ". " + view.local)
        }
        let prompt = "Share one screenshot with ChatGPT? \(view.title)"
        let warning = "Includes visible private information. Say “share screenshot” or “cancel”."
        return ask(.screen(view, now() + 45), prompt, warning + "\n" + view.local, voice: prompt + ". " + warning)
    }

    // Site-informed results never enter the action queue or general session history.
    private func advise(_ input: Advice, reply: String? = nil, token: UInt64) async throws -> Feedback {
        guard policy.planner, now() < input.deadline, activeSite(policy.scope) == input.site else {
            return .message("Site access expired or the page changed. Ask again with the page in front.")
        }
        var advice = input
        if let reply { advice.history.append((advice.prompt, reply)) }
        let context = PlanningContext(siteHost: advice.site.host, clarifications: advice.history)
        onProgress("Getting guidance from ChatGPT…")
        let steps = try await planner.resolve(advice.original, context: context)
        try check(token)
        guard steps.count == 1 else { throw MacIssue("I couldn’t verify the site guidance.") }
        switch steps[0] {
        case .answer(let text):
            advice.prompt = text
            if advice.history.count < 2 { followUp = advice }
            return .message(advice.site.host, text, voice: text)
        case .clarify(let text) where advice.history.count < 2 && text.utterance.folded != advice.prompt.utterance.folded:
            advice.prompt = text
            return ask(.siteDetail(advice), text)
        default: throw MacIssue("I couldn’t resolve that site question. Nothing was run.")
        }
    }

    private func answer(_ question: Question, words: String, token: UInt64, bounded: Bool) async throws -> Feedback {
        let number = Language.answerNumber(words)
        switch question {
        case .launchRetry: return .message("Nothing opened.")
        case .guidance: return .message("Nothing shared.")
        case .locate(let proposal, let shownLabel, let deadline):
            guard words.utterance.folded == "share screenshot", policy.planner, policy.cloudVision,
                  now() < deadline, let locate = proposal.locateAfterConsent else {
                interrupt()
                return .message("No image shared.")
            }
            let target = try await locate()
            try check(token)
            if let shownLabel, let point = target.point, todo.isEmpty {
                shown = (shownLabel, point, now() + 20)
            }
            desktop.highlight(target.point)
            if let review = target.review { return propose(review, .desktop(target)) }
            let result = try await target.perform()
            try check(token)
            if let name = target.app { memory.visited(name) }
            guard result.verified else { todo = []; return .unverified(result.text) }
            return try await advance(token, last: .message(result.text))
        case .screen(let view, let deadline):
            guard words.utterance.folded == "share screenshot", policy.planner, policy.cloudVision,
                  now() < deadline, view.valid(), let explain = view.explain else { return .message("No image shared.") }
            onProgress("Asking ChatGPT about the screenshot…")
            let text = try await explain()
            try check(token)
            return .message(view.title, text, voice: text)
        case .siteConsent(let advice):
            guard words.utterance.folded == "share domain" else { return .message("No site shared.") }
            return try await advise(advice, token: token)
        case .siteDetail(let advice):
            return try await advise(advice, reply: words, token: token)
        case let .assignments(project, count, tasks):
            let input = Language.short(words)
            let additions: [String]
            if let result = Language.splitAssignments(input, from: tasks.count + 1), result.prefix.isEmpty {
                additions = result.tasks
            } else if input.matches(#"^(?:(?:ask|tell|have) )?(?:the )?(?:first|second|third|fourth|fifth|sixth|seventh|eighth)\b"#) != nil {
                return gather(project, count: count, tasks: tasks)
            } else { additions = [words.utterance] }
            let all = tasks + additions
            guard all.count <= count, all.allSatisfy({ !$0.isEmpty && $0.count <= 6000 }),
                  Set(all.map(\.folded)).count == all.count else {
                return gather(project, count: count, tasks: tasks)
            }
            if all.count < count { return gather(project, count: count, tasks: all) }
            return try await chooseProject(project, tasks: all, token: token)
        case let .project(tasks, offered):
            let chosen = number.flatMap { n -> Project? in
                if n == -1 { return offered.last }
                return offered.indices.contains(n - 1) ? offered[n - 1] : nil
            }
            if let chosen { return try await launchReview(chosen, tasks: tasks, token: token) }
            let name = Language.short(words).replacing(#"^(?:use |in |under )?(?:the )?"#, with: "")
                .replacing(#" project$"#, with: "")
            return try await chooseProject(name, tasks: tasks, token: token)
        case let .message(hits):
            let selected = number.flatMap { n -> MailHit? in
                if n == -1 { return hits.last }
                return hits.indices.contains(n - 1) ? hits[n - 1] : nil
            } ?? (number == nil ? Language.choice(words, among: hits.map(\.display)).map { hits[$0] } : nil)
            guard let selected else { return askMail(hits) }
            return try await chooseMessage(selected, token: token)
        case .thread(let original):
            let match = Language.choice(words, among: memory.threads.map(\.instruction))
            guard let n = number ?? match.map({ $0 + 1 }),
                  memory.thread(n) != nil else { return askThread(original) }
            switch original {
            case .tell(_, let text): todo.insert(.tell(n, text), at: 0)
            case .status: todo.insert(.status(n), at: 0)
            case .handoff(_, let part): todo.insert(.handoff(n, part), at: 0)
            default: throw MacIssue("Please give the thread and request again.")
            }
        case let .paragraph(thread, options):
            guard let selected = memory.selected else { throw MacIssue("Choose an email first.") }
            let picked = number.flatMap { n -> Int? in
                if n == -1 { return options.last }
                return options.indices.contains(n - 1) ? options[n - 1] : nil
            }
            let choice: MailExcerpt
            if let picked { choice = .paragraph(picked + 1) }
            else if let filter = MailExcerpt.parse(words) { choice = filter }
            else { return askParagraph(thread, options: options, paragraphs: selected.paragraphs) }
            todo.insert(.handoff(thread, choice), at: 0)
        case let .rephrase(previous, prompt, history):
            if let fast = Language.direct(words) {
                CommandEvent.localRoute.record()
                todo = fast
            } else {
                guard policy.planner else { throw MacIssue("Please ask for a complete command.") }
                onProgress("Resolving your answer…")
                var context = memory.context
                context.clarifications = history + [(prompt, words)]
                CommandEvent.followUpPlan.record()
                let steps = try await planner.resolve(previous, context: context)
                try check(token)
                if bounded {
                    guard steps.count == 1, let step = steps.first else { throw MacIssue("Please give a new command.") }
                    switch step {
                    case .answer, .clarify: break
                    case .desktop(.open(let name)):
                        guard AppNames.normalized(words).folded == AppNames.normalized(name).folded,
                              let (target, _) = try? Desktop.target(name), case .app = target else {
                            throw MacIssue("Please name the app to open in a new command.")
                        }
                    default: throw MacIssue("Please give that action as a new command.")
                    }
                }
                if case let .clarify(next) = steps.first {
                    guard context.clarifications.count < 2,
                          next.utterance.folded != prompt.utterance.folded else {
                        CommandEvent.clarificationLimit.record()
                        interrupt()
                        return .failure("I couldn’t resolve that request. Nothing was run. Try naming the app and the specific action.")
                    }
                    return ask(.rephrase(previous, next, context.clarifications), next)
                }
                todo = steps
            }
            request = words
        }
        return try await advance(token)
    }

    private func activate(_ name: String, token: UInt64) async throws {
        try check(token)
        let setup = try await desktop.prepare(.open(name), policy: policy)
        try check(token)
        guard setup.review == nil else { throw MacIssue("Open \(name) before continuing.") }
        let outcome = try await setup.perform()
        try check(token)
        guard outcome.verified else { throw MacIssue(outcome.text) }
        memory.visited(name)
    }
    private func requireT3() throws {
        guard policy.allowT3 else { throw MacIssue("T3 commands are disabled in Settings.") }
        try policy.scope.require(AppNames.t3)
    }
    private func requireMail() throws {
        guard policy.allowMail else { throw MacIssue("Superhuman commands are disabled in Settings.") }
        try policy.scope.require(AppNames.mail)
    }
    private func gather(_ project: String, count: Int, tasks: [String]) -> Feedback {
        let next = tasks.count + 1
        return ask(.assignments(project, count, tasks), "What should thread \(next) of \(count) do?",
                   Self.numbered(tasks.map { $0.abbreviated(125) }))
    }
    private func chooseProject(_ requested: String, tasks: [String], token: UInt64) async throws -> Feedback {
        try requireT3()
        guard (1...8).contains(tasks.count), tasks.allSatisfy({ (1...6000).contains($0.trimmed.count) && $0 == $0.displaySafe }),
              Set(tasks.map(\.folded)).count == tasks.count else { throw MacIssue("Give each thread a different instruction.") }
        let projects = try await t3.projects()
        try check(token)
        guard !projects.isEmpty else { throw MacIssue("Add a project to T3 first.") }
        let name = requested.isEmpty ? memory.lastProject?.title ?? "" : requested
        switch ProjectChoice.resolve(name, in: projects) {
        case .found(let project): return try await launchReview(project, tasks: tasks, token: token)
        case .ambiguous(let possible):
            let list = Array(possible.prefix(6))
            let names = list.map(\.title)
            let spokenNames = Set(names.map(\.folded)).count < names.count ? list.map(\.localLabel) : names
            return ask(.project(tasks, list), "Which T3 project?", Self.numbered(list.map(\.localLabel)),
                       voice: "Which project? " + Self.numbered(spokenNames))
        case .missing:
            return ask(.project(tasks, []), name.isEmpty ? "Which T3 project?" : "I couldn’t find “\(name)”. Which project?")
        }
    }
    private func launchReview(_ project: Project, tasks: [String], token: UInt64) async throws -> Feedback {
        try requireT3()
        guard await subscription() else { throw MacIssue("Check your ChatGPT sign-in in Codex before starting T3 threads.") }
        try check(token)
        let title = "Start \(tasks.count == 1 ? "a thread" : "\(tasks.count) threads") in \(project.title)?"
        let details = (project.workspace.isEmpty ? "" : project.localLabel + "\n\n") + Self.numbered(tasks)
        let review = Review(kind: .launch, title: title,
                            details: details + "\n\nT3 will run these instructions with Codex in the project’s workspace.",
                            speech: title + " " + Self.numbered(tasks.map { $0.abbreviated(155) }))
        return propose(review, .launch(project, tasks))
    }
    static func numbered(_ items: [String]) -> String {
        items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }
    private func askMail(_ hits: [MailHit]) -> Feedback {
        let choices = Self.numbered(hits.map(\.display))
        return ask(.message(hits), "Which email?", choices,
                   voice: "Which email? " + Self.numbered(hits.prefix(4).map { $0.subject.abbreviated(60) }))
    }
    private func chooseMessage(_ hit: MailHit, token: UInt64) async throws -> Feedback {
        try requireMail()
        onProgress("Reading the selected email…")
        let message = try await mail.read(hit)
        try check(token)
        memory.selected = message
        memory.draft = nil
        let response = Feedback.message(message.subject, "\(message.from)\n\(MailMessage.latestText(message.body).abbreviated(520))",
                                        voice: "Found \(message.subject.abbreviated(100)) from \(message.from.abbreviated(60)).")
        return try await advance(token, last: response)
    }
    private func askThread(_ step: Step) -> Feedback {
        if memory.threads.isEmpty { todo = []; return .ask("Start a thread in this session first.") }
        return ask(.thread(step), "Which thread?", memory.threadList, voice: "Which thread? " + memory.threadList.abbreviated(350))
    }
    private func askParagraph(_ thread: Int, options: [Int], paragraphs: [String]) -> Feedback {
        let visible = Array(options.prefix(6))
        let lines = visible.enumerated().map { "\($0.offset + 1). " + paragraphs[$0.element].abbreviated(100) }
        let prompt = "Which part should I share with thread \(thread)?"
        return ask(.paragraph(thread, visible), prompt, lines.joined(separator: "\n"),
                   voice: prompt + " " + lines.joined(separator: " ").abbreviated(450))
    }
    private func guide(_ step: Step) -> Feedback {
        switch step {
        case .launch, .gather: return .message("In T3, select the project and choose New Thread for each assignment.")
        case .find: return .message("In Superhuman, press / to search for a sender or subject.")
        case .tell, .handoff: return .message("Open the intended T3 thread and review the context before submitting it.")
        case .reply, .send, .undoSend: return .message("Review the conversation and recipients in Superhuman.")
        default: return .message("Guide is on. Switch to Background to act.")
        }
    }

    private func advance(_ token: UInt64, last: Feedback = .message("Ready.")) async throws -> Feedback {
        var feedback = last
        while !todo.isEmpty {
            try check(token)
            let step = todo.removeFirst()
            if policy.guide {
                switch step {
                case .desktop, .answer, .clarify, .list: break
                default: todo = []; return guide(step)
                }
            }
            switch step {
            case let .desktop(action):
                onProgress(action.summary.abbreviated(80))
                let proposal = try await desktop.prepare(action, policy: policy)
                try check(token)
                if proposal.locateAfterConsent != nil {
                    guard expectedPoint == nil, policy.cloudVision, policy.planner else { throw MacIssue("Name the control again.") }
                    let prompt = "Share a screenshot of the \(proposal.app ?? "active") window with ChatGPT to find this control?"
                    let detail = "Includes visible private information. Say “share screenshot” or “cancel”."
                    let shownLabel: String? = if case .target(let label, true) = action { label } else { nil }
                    return ask(.locate(proposal, shownLabel, now() + 45), prompt, detail, voice: prompt + " " + detail)
                }
                if let expectedPoint {
                    guard proposal.point == expectedPoint else { throw MacIssue("The marked target moved. Name it again.") }
                    self.expectedPoint = nil
                }
                if case .target(let label, true) = action, let point = proposal.point, todo.isEmpty {
                    shown = (label, point, now() + 20)
                }
                desktop.highlight(proposal.point)
                if let review = proposal.review { return propose(review, .desktop(proposal)) }
                if case .playback(.play) = action, !policy.guide { memory.playAttempt = now() }
                else { memory.playAttempt = nil }
                let result = try await proposal.perform()
                try check(token)
                if let name = proposal.app { memory.visited(name) }
                guard result.verified else { todo = []; return .unverified(result.text) }
                if case .playback = action, !policy.guide { memory.lastPlayback = now() }
                feedback = .message(result.text)
                if !policy.guide {
                    switch action {
                    case .open, .openFullScreen, .fullScreen, .gamePage, .playback: feedback.speechDelay = 1.4
                    default: break
                    }
                }
            case let .launch(project, tasks):
                return try await chooseProject(project, tasks: tasks, token: token)
            case let .gather(project, count, tasks):
                try requireT3()
                guard (1...8).contains(count), tasks.count < count else { throw MacIssue("Ask for one to eight threads.") }
                return gather(project, count: count, tasks: tasks)
            case .find(var query):
                try requireMail()
                clearMailTargets()
                onProgress("Opening Superhuman…")
                try await activate("Superhuman", token: token)
                query.account = policy.account
                onProgress("Finding the email…")
                let hits = try await mail.search(query)
                try check(token)
                guard let first = hits.first else { todo = []; return .ask("No matches. Try a different sender or subject.") }
                if hits.count > 1 && !query.latest { return askMail(hits) }
                return try await chooseMessage(first, token: token)
            case .handoff(let index, _), .tell(let index, _), .status(let index):
                try requireT3()
                guard let reference = memory.thread(index) else { return askThread(step) }
                let ordinal = (memory.threads.firstIndex(of: reference) ?? 0) + 1
                let destination = "thread \(ordinal) in \(reference.project.title)"
                if case .status = step {
                    let summary = try await t3.status(reference)
                    try check(token)
                    feedback = .message("Thread \(ordinal) is \(summary.status).", reference.summary)
                    continue
                }
                let message: String
                let title: String
                let description: String
                var reviewed = step
                if case .tell(_, let text) = step {
                    message = text
                    title = "Send instructions to \(destination)?"
                    description = message.abbreviated(160)
                } else if case .handoff(_, let portion) = step {
                    try requireMail()
                    guard let selected = memory.selected else { todo = []; return .ask("Find an email in this session first.") }
                    let paragraphs = selected.paragraphs
                    guard !paragraphs.isEmpty else { throw MacIssue("There’s no message text to share.") }
                    if portion == .message {
                        message = selected.context()
                        title = "Share the email with \(destination)?"
                        description = selected.subject
                    } else {
                        let choices = portion.candidates(in: paragraphs, instruction: reference.instruction)
                        guard !choices.isEmpty else {
                            return ask(.paragraph(ordinal, Array(paragraphs.indices)),
                                       "I couldn’t match that part. Which paragraph should I share with \(destination)?",
                                       "Choose a number from 1 to \(paragraphs.count) or describe the topic.")
                        }
                        guard choices.count == 1, let picked = choices.first else {
                            return askParagraph(ordinal, options: choices, paragraphs: paragraphs)
                        }
                        let excerpt = paragraphs[picked]
                        message = selected.context(paragraph: excerpt)
                        title = "Share only paragraph \(picked + 1) with \(destination)?"
                        description = excerpt.abbreviated(240)
                        // Redirecting to another thread must not re-run relevance
                        // matching and silently switch to different content.
                        reviewed = .handoff(ordinal, .paragraph(picked + 1))
                    }
                } else { throw MacIssue("Please choose a message or give an instruction.") }
                guard !message.trimmed.isEmpty else { throw MacIssue("There’s nothing to share.") }
                guard await subscription() else { throw MacIssue("Check the ChatGPT sign-in in Codex before updating T3.") }
                try check(token)
                let state = try await t3.status(reference)
                try check(token)
                guard state.acceptsContext else { throw MacIssue("That thread is waiting for input or unavailable.") }
                let spoken = title + " " + reference.title.abbreviated(80) + ". " + description
                return propose(.init(kind: .share, title: title, details: "\(reference.title)\n\n\(message)", speech: spoken),
                               .share(reference, message, reviewed))
            case let .reply(instruction, compose):
                try requireMail()
                guard let selected = memory.selected else { todo = []; return .ask("Find the email to reply to first.") }
                let prior = memory.draft
                guard !selected.shared, !selected.hasDraft || prior != nil else {
                    throw MacIssue("This conversation is shared or already has a draft. Review it in Superhuman.")
                }
                let body: String
                if compose {
                    guard policy.planner else { throw MacIssue("Say “draft a reply saying” and the exact words, or turn on planning.") }
                    onProgress("Writing a reply…")
                    body = try await planner.compose(instruction, message: selected, tasks: memory.threads.map(\.instruction), previous: prior?.body)
                } else { body = instruction }
                try check(token)
                onProgress("Saving an unsent reply…")
                try ledger.reserve("draft/\(selected.hit.account)/\(selected.messageID)/\(body)", duration: 120)
                possibleEffect = "The draft may have been saved. Check Superhuman before repeating."
                let proof = try await mail.draft(selected, body: body, previous: prior)
                try check(token)
                possibleEffect = nil
                memory.draft = proof
                todo = []   // A composed draft never advances to a send.
                return .message("Draft saved · Unsent", proof.review,
                                voice: "Saved an unsent reply to \(proof.recipient). \(proof.body.abbreviated(350))")
            case .send:
                try requireMail()
                guard Language.isDirectSend(request), let draft = memory.draft else {
                    todo = []
                    return .message("There’s no reviewed reply to send.")
                }
                let review = Review(kind: .send, title: "Send this reply?", details: draft.review,
                    speech: "Send from \(draft.sender) to \(draft.recipient)? \(draft.subject). \(draft.body)")
                return propose(review, .send(draft))
            case .undoSend:
                try requireMail()
                guard let receipt = memory.sent, receipt.canUndo else { return .message("No recent send to undo.") }
                let undone = try await mail.undo(receipt)
                try check(token)
                if undone { memory.sent = nil }
                feedback = .message(undone ? "Superhuman cancelled the send." : "I couldn’t undo that send. Check the outbox.")
            case .readDraft:
                try requireMail()
                guard let draft = memory.draft else { return .message("There’s no draft in this session.") }
                feedback = .message("Unsent draft", draft.review, voice: draft.review)
            case .readMail:
                try requireMail()
                guard let selected = memory.selected else { return .message("No email is selected.") }
                let body = MailMessage.latestText(selected.body).abbreviated(1800)
                feedback = .message(selected.subject, body, voice: body)
            case .list:
                feedback = memory.threads.isEmpty ? .message("No threads in this session.") :
                    .message("Session threads", memory.threadList, voice: memory.threadList.abbreviated(500))
            case .clarify(let prompt): return ask(.rephrase(request, prompt, []), prompt)
            case .answer(let reply): feedback = .message(reply)
            }
        }
        return feedback
    }

    func approve(_ id: UUID, policy current: ControlPolicy) async -> Feedback {
        guard let approval, approval.id == id, let action = pending, now() < approval.deadline,
              current == policy, !current.guide else {
            if approval?.id == id { interrupt() }
            return .message("That review is no longer active.")
        }
        // Consume before the first await so a double tap, echoed voice or
        // stale button cannot commit twice.
        pending = nil
        self.approval = nil
        desktop.highlight(nil)
        version &+= 1
        let token = version
        do {
            try check(token)
            let result: Feedback
            switch action {
            case .launch(let project, let tasks):
                try requireT3()
                guard await subscription() else { throw MacIssue("ChatGPT sign-in changed. I stopped.") }
                try check(token)
                onProgress("Opening T3 Code…")
                try await activate("T3", token: token)
                let offset = memory.threads.count
                for (i, task) in tasks.enumerated() {
                    try check(token)
                    onProgress("Starting thread \(i + 1) of \(tasks.count)…")
                    try ledger.reserve("t3/\(project.id)/\(task.folded)", duration: 300)
                    possibleEffect = "A thread may have started. Check T3 before repeating."
                    do {
                        let ref = try await t3.start(project: project, instruction: task)
                        try check(token)
                        guard ref.project == project, !memory.threads.contains(where: { $0.id == ref.id }) else {
                            throw MacIssue("T3 returned a duplicate or different project.")
                        }
                        memory.lastProject = project
                        memory.threads.append(ref)
                        possibleEffect = nil
                    } catch {
                        if error is CancellationError { throw error }
                        throw MacIssue("Verified \(i) of \(tasks.count) thread requests. Check T3 before repeating. " +
                                       ((error as? MacIssue)?.message ?? ""))
                    }
                }
                result = .message("T3 received \(tasks.count == 1 ? "the instruction" : "\(tasks.count) instructions").",
                                  memory.threads.dropFirst(offset).enumerated().map { "\(offset + $0.offset + 1). \($0.element.title)" }.joined(separator: "\n"))
            case .share(let ref, let message, _):
                try requireT3()
                guard await subscription() else { throw MacIssue("ChatGPT sign-in changed. I stopped.") }
                try check(token)
                onProgress("Sending to the selected thread…")
                try ledger.reserve("context/\(ref.id)/\(message)", duration: 300)
                possibleEffect = "The thread may have received the message. Check T3 before repeating."
                result = .message(try await t3.tell(ref, message: message))
            case .send(let draft):
                try requireMail()
                guard memory.draft == draft else { throw MacIssue("The draft changed. I stopped.") }
                onProgress("Checking recipients and draft…")
                try ledger.reserve("send/\(draft.account)/\(draft.id)", duration: 86_400)
                memory.draft = nil
                possibleEffect = "The reply may already be queued. Check Superhuman’s outbox."
                let receipt = try await mail.send(draft)
                try check(token)
                memory.sent = receipt
                result = .message(receipt.summary)
            case .desktop(let proposal):
                let outcome = try await proposal.perform()
                try check(token)
                if let app = proposal.app { memory.visited(app) }
                guard outcome.verified else { todo = []; return .unverified(outcome.text) }
                result = .message(outcome.text)
            }
            try check(token)
            possibleEffect = nil
            return try await advance(token, last: result)
        } catch { return fail(error, version: token) }
    }
}

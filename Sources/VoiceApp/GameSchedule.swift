import Foundation

/// Only a numeric team ID leaves the Mac. Game links are constructed here,
/// never taken from model output or HTML.
struct NBAClub: Equatable, Sendable {
    let id: Int
    let name: String
    static let all: [NBAClub] = [
        "Hawks", "Celtics", "Pelicans", "Bulls", "Cavaliers", "Mavericks", "Nuggets", "Pistons",
        "Warriors", "Rockets", "Pacers", "Clippers", "Lakers", "Heat", "Bucks", "Timberwolves",
        "Nets", "Knicks", "Magic", "76ers", "Suns", "Trail Blazers", "Kings", "Spurs", "Thunder",
        "Jazz", "Wizards", "Raptors", "Grizzlies", "Hornets"
    ].enumerated().map { NBAClub(id: $0.offset + 1, name: $0.element) }

    static func named(_ words: String) -> NBAClub? {
        let name = words.folded.replacing(#"^(?:the |new york |los angeles |golden state |oklahoma city |san antonio |portland )+"#, with: "")
        let aliases = ["sixers": "76ers", "blazers": "trail blazers", "cavs": "cavaliers", "mavs": "mavericks"]
        return all.first { $0.name.folded == (aliases[name] ?? name) }
    }
}

struct GameQuery: Equatable {
    enum Kind { case tonight, tomorrow, yesterday, last, next, tonightAndYesterday }
    let club: NBAClub
    let kind: Kind
    static func parse(_ words: String, previous: NBAClub?) -> Self? {
        let s = words.folded
        // In conversational speech these questions often share one endpoint.
        if let parts = s.matches(#"^(.{2,92} (?:tonight|today))[?.!, ]+(?:and )?what was (?:the |their )?(?:final )?score (?:last night|yesterday)$"#),
           let first = parse(parts[1], previous: previous), first.kind == .tonight {
            return Self(club: first.club, kind: .tonightAndYesterday)
        }
        if let match = s.matches(#"^(?:(?:check|see|tell me) (?:if |whether )?)?(?:are |do |is )?(.{2,40}?) (?:are |is )?(?:play(?:ing)?|have a game)(?: on)? (today|tonight|tomorrow)$"#),
           let club = NBAClub.named(match[1]) {
            return GameQuery(club: club, kind: match[2] == "tomorrow" ? .tomorrow : .tonight)
        }
        if let match = s.matches(#"^(?:what(?:'s| is| was) |check |show me )?(?:the )?(.{2,40}?) (?:game )?score(?: (?:from )?(last night|yesterday))?$"#),
           let club = NBAClub.named(match[1]) {
            return GameQuery(club: club, kind: match[2].isEmpty ? .last : .yesterday)
        }
        if let match = s.matches(#"^(?:when (?:do|are) |when(?:'s| is) )?(.{2,40}?) (?:next game|play next|playing next)$"#),
           let club = NBAClub.named(match[1]) { return GameQuery(club: club, kind: .next) }
        guard let previous else { return nil }
        if let match = s.matches(#"^(?:and )?(?:(?:what was|what's|what is|show me|check) )?(?:the |their )?(?:final )?score(?: (?:from )?(last night|yesterday))?$"#) {
            return GameQuery(club: previous, kind: match[1].isEmpty ? .last : .yesterday)
        }
        if ["when do they play next", "who do they play next", "when's their next game"].contains(s) {
            return GameQuery(club: previous, kind: .next)
        }
        return nil
    }
}

struct GameSchedule: Sendable {
    struct Game: Sendable {
        let id: String
        let date: Date
        let rival: String
        let city: String
        let home: Bool
        let state: String
        let points: Int?
        let opponentPoints: Int?
        let timeKnown: Bool
        var final: Bool { state == "post" && points != nil && opponentPoints != nil }
        var page: URL? {
            guard id.matches(#"^[0-9]{5,15}\z"#) != nil else { return nil }
            return URL(string: "https://www.espn.com/nba/\(final ? "boxscore" : "game")/_/gameId/\(id)")
        }
    }

    let club: NBAClub
    let games: [Game]
    let checked: Date
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }
    static func date(_ iso: String) -> Date? {
        let format = ISO8601DateFormatter()
        return format.date(from: iso.replacing(#"T(\d\d:\d\d)Z$"#, with: "T$1:00Z"))
    }
    static func fetch(_ club: NBAClub) async throws -> GameSchedule {
        guard NBAClub.all.contains(club),
              let url = URL(string: "https://site.api.espn.com/apis/site/v2/sports/basketball/nba/teams/\(club.id)/schedule")
        else { throw MacIssue("I don’t recognize that basketball team.") }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url else {
            throw MacIssue("ESPN’s schedule isn’t available right now.")
        }
        return try decode(data, club: club, now: Date())
    }

    static func decode(_ data: Data, club: NBAClub, now: Date) throws -> Self {
        let unavailable = MacIssue("I couldn’t verify the \(club.name) schedule on ESPN.")
        guard data.count < 6_000_000, let json = try JSONSerialization.jsonObject(with: data) as? Object,
              json.object("team").string("id") == String(club.id),
              let updated = date(json.string("timestamp")), abs(updated.timeIntervalSince(now)) < 86_400 else { throw unavailable }
        let events = json.rows("events")
        var games = [Game]()
        for event in events {
            guard let match = event.rows("competitions").first, let start = date(event.string("date")),
                  event.string("id").matches(#"^[0-9]{5,15}\z"#) != nil else { throw unavailable }
            let teams = match.rows("competitors")
            guard teams.count == 2, let ours = teams.first(where: { $0.object("team").string("id") == String(club.id) }),
                  let other = teams.first(where: { $0.object("team").string("id") != String(club.id) })
            else { throw unavailable }
            let status = match.object("status").object("type")
            let opponent = other.object("team")
            let city = opponent.string("location")
            let name = opponent.string("shortDisplayName")
            guard !name.isEmpty, !city.isEmpty, name.count < 42, city.count < 42,
                  name == name.displaySafe, city == city.displaySafe else { throw unavailable }
            func score(_ row: Object) -> Int? {
                guard let n = Int(row.object("score").string("displayValue")), (0...300).contains(n) else { return nil }
                return n
            }
            let state = status.string("state")
            let normal = ["STATUS_SCHEDULED", "STATUS_FINAL"].contains(status.string("name")) || state == "in"
            let completed = status["completed"] as? Bool == true
            games.append(Game(id: event.string("id"), date: start, rival: name, city: city,
                              home: ours.string("homeAway") == "home",
                              state: normal || completed ? state : "unknown",
                              points: completed ? score(ours) : nil, opponentPoints: completed ? score(other) : nil,
                              timeKnown: match["timeValid"] as? Bool == true))
        }
        guard !games.isEmpty else { throw unavailable }
        return Self(club: club, games: games.sorted { $0.date < $1.date }, checked: now)
    }

    func game(on day: Date) -> Game? { games.first { Self.calendar.isDate($0.date, inSameDayAs: day) } }
    func next(after now: Date) -> Game? { games.first { $0.date > now && $0.state == "pre" } }
    static func formatted(_ date: Date, pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = calendar.timeZone
        f.dateFormat = pattern
        return f.string(from: date)
    }
    static func time(_ game: Game) -> String {
        guard game.timeKnown else { return "time to be announced" }
        return formatted(game.date, pattern: calendar.component(.minute, from: game.date) == 0 ? "h a" : "h:mm a")
    }
    static func day(_ game: Game, now: Date) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                          to: calendar.startOfDay(for: game.date)).day
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        default: return formatted(game.date, pattern: "EEE, MMM d")
        }
    }
    static func line(_ game: Game, now: Date) -> String {
        let opponent = game.home ? "vs. \(game.rival)" : game.city
        return day(game, now: now) + "  ·  " + opponent + (game.timeKnown ? " at \(time(game)) ET" : " · Time TBD")
    }
}

struct ScoreCard: Hashable {
    let team: String
    let rival: String
    let points: Int
    let opponentPoints: Int
    let next: String?
}

/// Session-only context carries a verified game through intervening Music commands.
/// No fetched website content is passed to the planner.
struct GameContext {
    let schedule: GameSchedule
    let selected: GameSchedule.Game?
    var reply: Feedback

    init(_ schedule: GameSchedule, kind: GameQuery.Kind, now: Date) {
        self.schedule = schedule
        let club = schedule.club.name
        let cal = GameSchedule.calendar
        let today = schedule.game(on: now)
        let next = schedule.next(after: now)
        let nextLine = next.map { GameSchedule.line($0, now: now) }
        let tomorrow = cal.date(byAdding: .day, value: 1, to: now)!
        let yesterday = cal.date(byAdding: .day, value: -1, to: now)!
        let nextVoice = next.map { game in
            let when = GameSchedule.day(game, now: now).lowercased()
            let at = game.timeKnown ? " at \(GameSchedule.time(game)) Eastern" : ", time to be announced"
            return "Next up, \(game.city), \(when)\(at)."
        }
        let game: GameSchedule.Game?
        switch kind {
        case .tonight: game = today
        case .tomorrow: game = schedule.game(on: tomorrow)
        case .next: game = next
        case .yesterday, .tonightAndYesterday: game = schedule.game(on: yesterday)
        case .last: game = schedule.games.last(where: { $0.final && $0.date <= now })
        }
        selected = game ?? (kind == .tonight || kind == .tomorrow ? next : nil)
        let opening: String
        if kind == .tonightAndYesterday {
            if let today {
                opening = "The \(club) have a game listed today against \(today.rival). "
            } else { opening = "The \(club) are off tonight. " }
        } else { opening = "" }
        guard let game else {
            let summary: String
            switch kind {
            case .tonight: summary = "The \(club) are off tonight."
            case .tomorrow: summary = "No \(club) game scheduled tomorrow."
            case .yesterday, .tonightAndYesterday: summary = "The \(club) didn’t play last night."
            case .last: summary = "No final score available."
            case .next: summary = "No upcoming game listed for the \(club)."
            }
            reply = .message(summary, nextLine ?? "", voice: [opening + summary, nextVoice].compactMap { $0 }.joined(separator: " "))
            return
        }
        if game.final, let own = game.points, let opponent = game.opponentPoints {
            let winner = own > opponent ? "beat" : "lost to"
            let day = GameSchedule.day(game, now: now)
            let when = day == "Yesterday" ? "last night" : day == "Today" ? "today" : "on " + day
            let who = opening.isEmpty ? "The \(club)" : "They"
            let result = opening + "\(who) \(winner) \(game.city) \(when), \(own) to \(opponent)."
            reply = .message("\(club) \(own), \(game.rival) \(opponent) · Final", nextLine ?? "",
                             voice: [result, nextVoice].compactMap { $0 }.joined(separator: " "))
            reply.score = ScoreCard(team: club, rival: game.rival, points: own, opponentPoints: opponent, next: nextLine)
        } else if game.state == "pre" && game.date > now {
            reply = .message("\(club) vs. \(game.rival)", GameSchedule.line(game, now: now),
                             voice: "The \(club) play \(game.city) " + GameSchedule.day(game, now: now).lowercased() +
                                (game.timeKnown ? " at \(GameSchedule.time(game)) Eastern." : ". Tipoff is still to be announced."))
        } else if game.state == "in" {
            reply = .message("The \(club) are playing the \(game.rival) now.")
        } else {
            reply = .unverified("The \(club) game is listed, but I can’t verify its status.")
        }
    }

    static func safari(_ text: String) -> Bool {
        text.matches(#"^(?:pull (?:it|that|the (?:game|box score)) up|pull up (?:it|that|the (?:game|box score))|open (?:it|that|the (?:game|box score))|show (?:me )?(?:it|that|the (?:game|box score))) in safari$"#) != nil
    }
}

/// Match the canonical page and the complete ID. A query or fragment does not
/// change the game, but a matching prefix on its own is insufficient.
enum GamePage {
    static func matches(expected: URL, actual: URL?) -> Bool {
        guard let actual, actual.scheme == "https", actual.host == "www.espn.com",
              actual.user == nil, actual.password == nil, actual.port == nil,
              expected.absoluteString.matches(#"^https://www\.espn\.com/nba/(?:boxscore|game)/_/gameId/[0-9]{5,15}\z"#) != nil
        else { return false }
        return actual.pathComponents == expected.pathComponents
    }

    static func permitsChange(bundle: String, sameWindow: Bool, expected: URL, actual: URL?) -> Bool {
        bundle == "com.apple.Safari" && sameWindow && matches(expected: expected, actual: actual)
    }
}

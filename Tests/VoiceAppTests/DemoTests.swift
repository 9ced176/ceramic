import AppKit
import Contacts
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized)
struct DemoTests {
    let today = GameSchedule.date("2026-04-15T22:30:00Z")!
    let team = NBAClub.named("Knicks")!
    let window = MessageWindow(messageID: "18", windowID: "4", address: "morgan@example.com", process: 7)
    func schedule() -> GameSchedule {
        GameSchedule(club: team, games: [
            .init(id: "123456", date: GameSchedule.date("2026-04-15T01:00Z")!, rival: "Celtics", city: "Boston",
                  home: false, state: "post", points: 118, opponentPoints: 109, timeKnown: true),
            .init(id: "234567", date: GameSchedule.date("2026-04-17T00:30Z")!, rival: "Hawks", city: "Atlanta",
                  home: false, state: "pre", points: nil, opponentPoints: nil, timeKnown: true)
        ], checked: today)
    }
    func prepare(_ h: Harness) {
        h.session.wallClock = { today }
        h.session.fetchGames = { club in
            #expect(club == team)
            return schedule()
        }
        h.session.composeMessage = { _, prior in
            if let prior { #expect(prior.window == window) }
            return window
        }
    }

    @Test func linkedRequestsStayLocalAndUnsent() async throws {
        let h = Harness()
        prepare(h)
        let tonight = await h.hear("Okay, can you uh check if the Knicks are playing tonight?")
        #expect(tonight.title.contains("off tonight"))
        let score = await h.hear("What was the score last night?")
        #expect(score.score == ScoreCard(team: "Knicks", rival: "Celtics", points: 118, opponentPoints: 109,
                                         next: "Tomorrow  ·  Atlanta at 8:30 PM ET"))
        for words in ["Okay, can you pull that up in Safari?", "Make that full screen.", "Open Apple Music.",
                      "Play some music.", "Pause it."] {
            let result = await h.hear(words)
            #expect(result.kind == .message)
        }
        #expect(h.screen.ran == [.gamePage(URL(string: "https://www.espn.com/nba/boxscore/_/gameId/123456")!),
                                 .fullScreen(true, game: schedule().games[0].page), .open("Apple Music"), .playback(.play), .playback(.pause)])
        #expect(try Desktop.target("Apple Music").1 == "com.apple.Music")
        for words in ["Yeah, that’s the one. Um, can you draft an email to Morgan and see if she wants to watch the game tomorrow?",
                      "Put the time in there too.", "And ask if I should order pizza.", "Put the time in there too."] {
            let result = await h.hear(words)
            #expect(result.kind == .message)
        }
        let letter = try #require(h.session.memory.letter)
        #expect(letter.contents.subject == "Knicks game tomorrow")
        #expect(letter.contents.body == "Hey Morgan,\n\nWant to watch the Knicks game tomorrow? Tipoff’s at 8:30 PM ET.\n\nShould I order pizza?")
        #expect(h.session.memory.recent.allSatisfy { !$0.contains("Morgan") && !$0.contains("pizza") })
        let send = await h.hear("Send it.")
        #expect(send.approval == nil && send.title.contains("unsent"))
        #expect(h.mail.sends.isEmpty && h.mail.replies.isEmpty && h.planner.requests.isEmpty)
        _ = await h.hear("Lock my screen.")
        #expect(h.screen.ran.last == .lockScreen && h.screen.ran.count == 6)
    }

    @Test func noGuessingAboutDaysOrPronouns() async throws {
        let h = Harness()
        prepare(h)
        #expect(GameQuery.parse("are the Knicks playing tomorrow", previous: nil)?.kind == .tomorrow)
        #expect(GameQuery.parse("play some music", previous: team) == nil)
        #expect(GameQuery.parse("don't check if the Knicks are playing tonight", previous: nil) == nil)
        #expect(GameQuery.parse("what was the score last night", previous: nil) == nil)
        _ = await h.hear("Are the Knicks playing tonight?")
        _ = await h.hear("Open Apple Music")
        _ = await h.hear("Pull that up in Safari")
        #expect(h.screen.ran == [.open("Apple Music")])
        let invalid = await h.hear("Draft an email to Morgan asking if they want to watch the game tonight")
        #expect(invalid.kind == .failure && h.session.memory.letter == nil)
        let next = await h.hear("Draft an email to Morgan asking if they want to watch the next game")
        #expect(next.kind == .message && h.session.memory.letter?.contents.subject == "Knicks game tomorrow")
        h.session.interrupt(clear: true)
        _ = await h.hear("Pause it.")
        #expect(h.screen.ran.count == 1 && h.session.memory.letter == nil && h.session.memory.game == nil)
    }

    @Test func restrictChangesToOneOwnedDraft() async throws {
        let h = Harness()
        prepare(h)
        var effects = 0
        h.session.composeMessage = { _, prior in
            if prior != nil { throw MacIssue("The draft changed.") }
            effects += 1
            return window
        }
        let request = "Draft an email to Morgan saying Are we still on for lunch?"
        h.policy.guide = true
        _ = await h.hear(request)
        h.policy.guide = false
        h.policy.scope = .app(id: "com.apple.Safari", name: "Safari")
        _ = await h.hear(request)
        h.policy.scope = .screen
        h.policy.allowMail = false
        _ = await h.hear(request)
        h.policy.allowMail = true
        _ = await h.hear(request, confidence: 0.41)
        #expect(effects == 0)
        try await h.draft()
        _ = await h.hear(request)
        #expect(effects == 1 && h.session.memory.draft == nil && h.session.memory.selected == nil)
        let revised = await h.hear("Ask if I should bring cookies.")
        #expect(revised.kind == .failure)
        #expect(h.session.memory.letter?.contents.body == "Are we still on for lunch?")
        _ = await h.hear("Send it.")
        #expect(h.mail.sends.isEmpty && h.session.approval == nil)
    }

    @Test func automationDeniedKeepsCopyableLocalEdits() async throws {
        let h = Harness()
        prepare(h)
        var calls = 0
        h.session.composeMessage = { _, _ in calls += 1; throw MacIssue("Mail unavailable") }
        let draft = await h.hear("Write an email to Morgan saying See you soon!")
        #expect(draft.copyableDraft == "See you soon!")
        let response = await h.hear("And ask if we should bring snacks.")
        #expect(response.copyableDraft == "See you soon!\n\nShould we bring snacks?")
        #expect(calls == 1 && h.planner.requests.isEmpty && h.mail.sends.isEmpty)
    }

    @Test func uniqueAddressRequiresOnePersonAndOneMailbox() {
        func person(_ last: String, _ emails: [String]) -> CNContact {
            let p = CNMutableContact()
            p.givenName = "Morgan"
            p.familyName = last
            p.emailAddresses = emails.map { CNLabeledValue(label: CNLabelHome, value: $0 as NSString) }
            return p
        }
        let contacts = [person("West", ["morgan@example.com"]), person("North", ["second@example.org"])]
        #expect(MailComposer.uniqueAddress("Morgan", among: contacts).isEmpty)
        #expect(MailComposer.uniqueAddress("Morgan West", among: contacts) == "morgan@example.com")
        #expect(MailComposer.uniqueAddress("Morgan", among: [person("West", ["a@example.com", "b@example.com"])]).isEmpty)
        #expect(MailComposer.uniqueAddress("Morgan", among: [person("West", ["m@example.com\ncopy"])]).isEmpty)
    }

    @Test func compileOnlyMailScriptAndRoundTripArgumentsLocally() throws {
        let script = try #require(NSAppleScript(source: MailComposer.scriptSource))
        var error: NSDictionary?
        let compiled = script.compileAndReturnError(&error)
        #expect(compiled, "\(error?.description ?? "")")
        let local = try #require(NSAppleScript(source: "on draftmessage(a,b,c,d,e,f)\nreturn {a,b,c,d,e,f}\nend draftmessage"))
        let text = "Hi “there”,\n\n\" & quoted form of data & \"\n🎶"
        let reply = local.executeAppleEvent(MailComposer.invocation(["1","2","","",text,""]), error: &error)
        #expect(error == nil)
        #expect(reply.atIndex(5)?.stringValue == text)
    }

    @Test func captionsHaveBoundedLatencyAndWidth() {
        var cadence = CaptionCadence()
        let ticks = [cadence.due(7010, now: 1), cadence.due(7040, now: 1.1),
                     cadence.due(11300, now: 1.15), cadence.due(11300, now: 1.4)]
        #expect(ticks == [false, true, false, true])
        #expect(CaptionStrip.width(for: "Pause it.", limit: 760) < 150)
        #expect(CaptionStrip.width(for: String(repeating: "A", count: 200), limit: 497) == 497)
        #expect(CaptionCadence.visible(String(repeating: "A ", count: 130)).count <= 118)
    }
}

extension DemoTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_GAME_CHECK"] == "1"))
    func verifyPublicSchedule() async throws {
        let live = try await GameSchedule.fetch(team)
        #expect(!live.games.isEmpty && live.club == team)
        #expect(live.games.allSatisfy { $0.page?.host == "www.espn.com" })
        print("ESPN schedules available · \(live.games.count) games · numeric team ID only")
    }

    @Test func twoQuestionsInOneBreath() async throws {
        let h = Harness()
        prepare(h)
        let result = await h.hear("Okay, can you uh check if the Knicks are playing tonight? What was the score last night?")
        #expect(result.voice.contains("off tonight") && result.voice.contains("beat Boston last night"))
        #expect(result.score?.points == 118)
        #expect(h.planner.requests.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_TEST_AUDIO"] != nil))
    func recordedConversation() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["CERAMIC_TEST_AUDIO"])
        for combined in [false, true] {
            let rig = AudioRig(folder: URL(fileURLWithPath: directory))
            defer { rig.model.shutdown() }
            rig.field = combined ? .text : .other
            prepare(rig.h)
            rig.model.settings.policy.planner = false
            rig.model.handle(.start(.doubleTap))
            if combined {
                try await rig.speak("opening") { rig.model.feedback?.score != nil }
                #expect(rig.model.feedback?.voice.contains("off tonight") == true)
            } else {
                try await rig.speak("V4-0") { rig.model.feedback?.title.contains("off tonight") == true }
                try await rig.speak("V4-1") { rig.model.feedback?.score != nil }
            }
            try await rig.speak("V4-2") { rig.h.screen.ran.count == 1 }
            try await rig.speak("Spoken-line") { rig.h.screen.ran.last == .fullScreen(true, game: schedule().games[0].page) }
            try await rig.speak("V4-3") { rig.h.screen.ran.last == .open("Apple Music") }
            try await rig.speak("V4-4") { rig.h.screen.ran.last == .playback(.play) }
            try await rig.speak("V4-5") { rig.h.screen.ran.last == .playback(.pause) }
            try await rig.speak("V4-6") { rig.h.session.memory.letter?.contents.subject == "Knicks game tomorrow" }
            try await rig.speak("V4-7") { rig.h.session.memory.letter?.contents.body.contains("8:30 PM ET") == true }
            try await rig.speak("V4-8") { rig.h.session.memory.letter?.contents.body.contains("Should I order pizza?") == true }
            try await rig.speak("asr-lock") { rig.h.screen.ran.last == .lockScreen }
            #expect(rig.h.screen.ran.count == 6 && rig.h.screen.ran.first == .gamePage(schedule().games[0].page!))
            #expect(rig.inserts.isEmpty && rig.h.mail.sends.isEmpty && rig.h.planner.requests.isEmpty)
            print("Recorded voice sequence, joined opening \(combined) · 6 simulated desktop effects · 3 draft stages · zero sends")
        }
    }
}

extension DemoTests {
    @Test func gameWindowRequiresExactAppPageAndWindow() async throws {
        let url = try #require(schedule().games.first?.page)
        #expect(GamePage.permitsChange(bundle: "com.apple.Safari", sameWindow: true, expected: url, actual: url))
        #expect(!GamePage.permitsChange(bundle: "com.apple.Music", sameWindow: true, expected: url, actual: url))
        #expect(!GamePage.permitsChange(bundle: "com.apple.Safari", sameWindow: false, expected: url, actual: url))
        for other in [url.absoluteString + "7", url.absoluteString + "/elsewhere",
                      url.absoluteString.replacingOccurrences(of: "www.espn.com", with: "www.espn.com.example.org"),
                      url.absoluteString.replacingOccurrences(of: "123456", with: "123457")] {
            #expect(!GamePage.matches(expected: url, actual: URL(string: other)))
        }
        #expect(Language.direct("Make this window full screen.") == [.desktop(.fullScreen(true))])
        let h = Harness()
        prepare(h)
        _ = await h.hear("What was the Knicks score last night?")
        _ = await h.hear("Pull that up in Safari.", confidence: 0.42)
        #expect(h.screen.ran.isEmpty)
        _ = await h.hear("Pull that up in Safari.")
        _ = await h.hear("Make that full screen.")
        #expect(h.screen.ran == [.gamePage(url), .fullScreen(true, game: url)])
        h.session.fetchGames = { _ in GameSchedule(club: team, games: [schedule().games[1]], checked: today) }
        h.session.interrupt(clear: true)
        _ = await h.hear("What was the Knicks score last night?")
        _ = await h.hear("Open the box score in Safari.")
        #expect(h.screen.ran.count == 2)
    }

    @Test func recentPlaybackDoesNotAuthorizeAnUnexpectedResume() async throws {
        let h = Harness()
        h.screen.verified = false
        _ = await h.hear("Play some music.")
        _ = await h.hear("Pause it.")
        _ = await h.hear("Resume it.")
        #expect(h.screen.ran == [.playback(.play), .playback(.pause)])
        h.screen.verified = true
        _ = await h.hear("Play some music.")
        _ = await h.hear("Pause it.", confidence: 0.4)
        #expect(h.screen.ran.count == 3)
        #expect(h.planner.requests.isEmpty)
        h.policy.planner = false
        _ = await h.hear("Play some music.")
        _ = await h.hear("Mmm, yeah.")
        _ = await h.hear("Pause it.")
        #expect(h.screen.ran.last == .playback(.pause))
        _ = await h.hear("Play some music.")
        _ = await h.hear("Open Safari.")
        _ = await h.hear("Pause it.")
        #expect(h.screen.ran.last == .open("Safari"))
    }

    @Test func speakAnAddressOrFullNameWithoutReplacingAnExistingRecipient() async throws {
        for response in ["Use Morgan West.", "Use morgan at example dot com.", "morgan@example.com"] {
            let h = Harness()
            prepare(h)
            var changes = [NewMessage.Recipient]()
            h.session.composeMessage = { edit, prior in
                var result = window
                if let recipient = edit.recipient {
                    #expect(prior?.window?.address == "" && prior?.contents.body == edit.body)
                    changes.append(recipient)
                } else { result = MessageWindow(messageID: "18", windowID: "4", address: "", process: 7) }
                return result
            }
            let first = await h.hear("Draft an email to Morgan saying Can you pick it up, please?")
            #expect(first.kind == .question)
            let initial = h.session.memory.letter?.contents.body
            #expect(initial == "Can you pick it up, please?")
            _ = await h.hear("Use Morgan or Taylor.")
            _ = await h.hear("Use two at example dot com and three at example dot org.")
            _ = await h.hear(response, confidence: 0.4)
            #expect(changes.isEmpty)
            _ = await h.hear(response)
            #expect(changes == [response == "Use Morgan West." ? .fullName("Morgan West") : .address("morgan@example.com")])
            #expect(h.session.memory.letter?.window?.address == "morgan@example.com")
            #expect(h.session.memory.letter?.contents.body == initial)
            #expect(h.mail.sends.isEmpty && h.planner.requests.isEmpty)
        }
    }

    @Test func cancelledOrUnresolvedRecipientStaysBlank() async {
        let h = Harness()
        prepare(h)
        var calls = 0
        h.session.composeMessage = { edit, prior in
            calls += 1
            if prior != nil { throw DraftError.unresolvedAddress }
            return MessageWindow(messageID: "1", windowID: "2", address: "", process: 7)
        }
        _ = await h.hear("Draft an email to Morgan saying Hi.")
        let missed = await h.hear("Use Morgan North.")
        #expect(missed.kind == .question && h.session.memory.letter?.window?.address == "")
        _ = await h.hear("Cancel.")
        _ = await h.hear("Use morgan at example dot com.")
        #expect(calls == 2 && h.session.memory.letter?.window?.address == "")
        #expect(h.planner.requests.isEmpty && h.mail.sends.isEmpty)
    }

    @Test func failedDraftCannotTargetOlderMailOrLeakToPlanner() async throws {
        let h = Harness()
        prepare(h)
        try await h.draft()
        let unsupported = "Write an email to Morgan asking if they want lunch."
        _ = await h.hear(unsupported)
        #expect(h.session.memory.draft == nil && h.session.memory.selected == nil && !h.planner.requests.contains(unsupported))
        _ = await h.hear("Write an email to Taylor saying Good afternoon.")
        #expect(h.session.memory.letter != nil)
        _ = await h.hear("Draft an email to Morgan asking if she wants to watch the game tomorrow.")
        #expect(h.session.memory.letter == nil)
        h.planner.steps = [.clarify("Which one?")]
        _ = await h.hear("Could you organize the plan?")
        let before = h.planner.requests.count
        _ = await h.hear(unsupported)
        #expect(h.planner.requests.count == before && h.mail.sends.isEmpty)
        #expect(AppNames.requiresNamedControl("com.apple.mail"))
        #expect(throws: MacIssue.self) { try ControlPolicy(allowMail: false).requireIntegration(for: "com.apple.mail") }
    }

    @Test func privateFocusNeverExposesDraft() async throws {
        let h = Harness()
        prepare(h)
        h.session.composeMessage = { _, _ in throw DraftError.privateFocus }
        let result = await h.hear("Draft an email to Morgan saying This is private.")
        #expect(result.kind == .failure && result.detail.isEmpty && result.copyableDraft == nil)
        #expect(h.session.memory.letter == nil)
        let rig = AudioRig(folder: FileManager.default.temporaryDirectory)
        defer { rig.model.shutdown() }
        rig.h.session.composeMessage = { _, _ in
            rig.protected = true
            throw MacIssue("Unavailable")
        }
        rig.model.submit("Draft an email to Morgan saying This is private.")
        try await rig.settle({ !rig.model.busy }, "privacy check")
        #expect(rig.model.feedback?.title == "Stopped for privacy.")
        #expect(rig.model.feedback?.copyableDraft == nil && rig.h.session.memory.letter == nil)
    }
}

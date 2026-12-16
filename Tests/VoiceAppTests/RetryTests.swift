import Foundation
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct RetryTests {
    // Run the two failed synthetic phrases through a real conversation with the
    // same decoder, a simulated T3 window and a desktop with no matching app.
    @Test(.enabled(if: AudioLoopTests.folder != nil && FileManager.default.fileExists(atPath: "/Applications/Grok Bot.app")))
    func recoverWithoutRestartingOrGuessing() async throws {
        let sessions = ResponseWindowTests()
        let audio = DoubleTapIntentTests()
        for miss in ["Open the grot bottle.", "Open the Grogba tab."] {
            for commandMode in [true, false] {
                let r = sessions.rig()
                defer { r.model.shutdown() }
                r.model.handle(.start(.doubleTap))
                if commandMode { try await sessions.input(r, "Command mode") }
                let stream = r.model.streamVersion
                r.h.screen.fail = true
                try await sessions.input(r, miss, confidence: 0.75)
                #expect(r.model.capturing && r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty && r.inserts.isEmpty)
                if !commandMode {
                    try #require(r.model.feedback?.kind == .question)
                    try await audio.say("Cancel.", in: r) { r.model.feedback?.title == "Cancelled." }
                } else {
                    #expect(r.model.feedback?.kind == .failure)
                }
                r.h.screen.fail = false
                try await audio.say("Open Grok Bot.", in: r) { r.h.screen.ran.count == 1 && !r.model.busy }
                #expect(r.h.screen.ran == [.open("Grok Bot")] && r.h.planner.requests.isEmpty && r.inserts.isEmpty)
                #expect(r.model.capturing && r.model.streamVersion == stream && r.startCount == 1)
                try await audio.say("Stop listening.", in: r) { !r.model.capturing }
            }
        }
    }
}

extension RetryTests {
    @Test(.enabled(if: AudioLoopTests.folder != nil && FileManager.default.fileExists(atPath: "/Applications/Grok Bot.app")))
    func repeatJustTheLaunch() async throws {
        let sessions = ResponseWindowTests()
        let audio = DoubleTapIntentTests()
        for miss in ["Open the grot bottle.", "Open the Grogba tab."] {
            let r = sessions.rig()
            defer { r.model.shutdown() }
            r.model.handle(.start(.doubleTap))
            let stream = r.model.streamVersion
            try await sessions.input(r, miss, confidence: 0.75)
            try #require(r.model.feedback?.title == "Which app should I open?")
            #expect(r.h.screen.prepared.isEmpty && r.h.screen.ran.isEmpty && r.h.planner.requests.isEmpty)
            try await audio.say("Open Grok Bot.", in: r) { r.h.screen.ran.count == 1 && !r.model.busy }
            #expect(r.h.screen.prepared == [.open("Grok Bot")] && r.h.screen.ran == [.open("Grok Bot")])
            #expect(r.h.planner.requests.isEmpty && r.inserts.isEmpty && r.model.doubleTap.commands)
            #expect(r.model.capturing && stream == r.model.streamVersion && r.startCount == 1)
            try await sessions.input(r, "Quit Safari")
            try #require(r.model.approval?.review.kind == .quit)
            try await sessions.input(r, "Cancel")
            #expect(r.h.screen.ran.count == 1 && r.model.capturing)
            try await sessions.input(r, "Stop listening")
            #expect(!r.model.capturing)
        }
    }

    @Test func launchRetryRequiresACompleteSafeReplacement() async throws {
        let sessions = ResponseWindowTests()
        for variation in ["unknown", "appChanged", "ownerChanged", "editor", "low", "stale", "restricted", "protected", "error"] {
            let r = sessions.rig()
            defer { r.model.shutdown() }
            if variation == "restricted" { r.model.settings.policy.scope = .app(id: AppNames.t3, name: "T3 Code") }
            r.model.handle(.start(.doubleTap))
            let issuedBeforeQuestion = Timebase.now - 1
            try await sessions.input(r, "Open the grot bottle.")
            try #require(r.model.feedback?.title == "Which app should I open?")
            switch variation {
            case "unknown":
                for text in ["Open the Grogba tab", "Open Safari and send this", "Open Downloads",
                             "Confirm quit 93", "Quit Safari", "Safari", "Open Safari full screen", "Help me connect to Tail Remote"] {
                    try await sessions.input(r, text)
                    #expect(r.h.screen.prepared.isEmpty && r.h.planner.requests.isEmpty && r.inserts.isEmpty)
                }
                try await sessions.input(r, "Cancel")
                #expect(r.model.capturing && r.model.feedback?.title == "Cancelled.")
                continue
            case "appChanged": r.testAppID = "other.example"
            case "ownerChanged": r.owner = ProcessIdentity(pid: 10, startSec: 1230, startUsec: 24)
            case "editor": r.field = .text
            case "protected": r.protected = true
            case "error": r.h.screen.fail = true
            default: break
            }
            try await r.model.routeDoubleTap(.init(text: "Open Safari", confidence: variation == "low" ? 0.51 : 0.96),
                began: variation == "stale" ? issuedBeforeQuestion : Timebase.now, id: r.model.streamVersion, split: false)
            try await sessions.wait(r)
            #expect(r.h.screen.prepared.isEmpty && r.h.screen.ran.isEmpty && r.inserts.isEmpty && r.h.planner.requests.isEmpty)
            #expect(r.model.capturing == (variation != "protected"))
            if variation == "error" { #expect(r.model.feedback?.kind == .failure && r.model.doubleTap.commands) }
        }
    }
    @Test func ordinaryAmbiguousDictationNeverChangesIntoAnAppRequest() async throws {
        let sessions = ResponseWindowTests()
        for text in ["Open the package", "Open the door for me", "Open enrollment starts today", "Can you send me the report?", "Open the grot bottle."] {
            let r = sessions.rig()
            defer { r.model.shutdown() }
            if text.hasSuffix("bottle.") { r.field = .text }
            r.model.handle(.start(.doubleTap))
            try await sessions.input(r, text)
            try #require(r.model.feedback?.title == "Dictation or command?")
            try await sessions.input(r, "Open Safari")
            #expect(r.h.screen.prepared.isEmpty && r.h.planner.requests.isEmpty && r.inserts.isEmpty)
            if r.field == .text {
                try await sessions.input(r, "dictation")
                #expect(r.model.doubleTap.writing && r.model.doubleTap.draft == text)
            }
        }
    }
}

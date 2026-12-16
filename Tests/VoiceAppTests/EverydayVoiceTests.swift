import Foundation
import Testing
@testable import VoiceApp

/// One frozen set of everyday requests and negative controls. No live
/// microphone, accessibility input, screen capture, app action or cloud plan.
@MainActor @Suite(.serialized) struct EverydayVoiceTests {
    struct Item: Codable {
        var file, voice, want, phrase: String
    }
    struct Row: Encodable {
        var file, want, actual, heard: String
        var confidence: Float
        var elapsed: Double
        var actions: Int
        var cloud: Int
        var didWrite: Bool
    }
    static func label(_ a: DesktopAction) -> String {
        switch a {
        case .open(let name):
            let id = try? Desktop.target(name).1
            switch id {
            case "com.apple.Safari": return "openSafari"
            case "com.anysphere.sand": return "openGrok"
            case "company.thebrowser.dia": return "openDia"
            default: return "otherOpen"
            }
        case .quit(let name): return (try? Desktop.target(name).1) == "com.apple.Safari" ? "quitSafari" : "otherQuit"
        case .openFullScreen(let name): return (try? Desktop.target(name).1) == "com.apple.Safari" ? "openFull" : "otherFull"
        case .fullScreen(let enter, _): return enter ? "enter" : "exit"
        case .playback(let p): return p == .play ? "play" : "pause"
        case .scroll(let down): return down ? "down" : "up"
        default: return "other"
        }
    }

    // Measure the complete held route, including the local decoder, a simulated
    // T3 foreground control which can't expose the field, and the app review.
    // For cancel/stop use the real streaming decoder with a synthetic source.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DRILL_VOICES"] != nil))
    func measure() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: try #require(env["DRILL_FOLDER"]))
        let sample = try #require(env["DRILL_VOICES"]).split(separator: ",").map(String.init)
        let output = folder.appendingPathComponent(try #require(env["DRILL_ID"]) + ".jsonl")
        let items = try JSONDecoder().decode([Item].self, from: Data(contentsOf: folder.appendingPathComponent("cases.json")))
        try Data().write(to:output)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        let sessions = ResponseWindowTests()
        let r = sessions.rig()
        defer { r.model.shutdown() }
        r.model.settings.policy.cloudVision = true
        var seen = 0
        r.model.conversation.observeScreen = { _,_ in
            seen += 1
            return ScreenContext(title: "Fixture",local:"Orchard", valid:{true}, explain:{ Issue.record("Unexpected image sharing");return "" })
        }
        var summary=[String: Int]()
        for x in items where sample.contains(x.voice) {
            r.model.stop(clear:true)
            r.h.screen.ran.removeAll()
            r.h.screen.prepared.removeAll()
            r.h.planner.requests.removeAll()
            seen = 0
            let pcm = try LocalSpeech.samples(at:folder.appendingPathComponent("Audio").appendingPathComponent(x.file))
            let decoded = try await r.model.speech.transcribe(pcm,vocabulary: Vocabulary())
            var actual="noAction"
            let routed = decoded
            let begin=Timebase.now
            if x.want == "cancel" || x.want == "stop" {
                r.model.handle(.start(.doubleTap))
                try await sessions.input(r,"Command mode")
                if x.want == "cancel" {
                    try await sessions.input(r,"Quit Safari")
                    try #require(r.model.approval?.review.kind == .quit)
                    r.h.screen.prepared.removeAll()
                }
                let priorTitle = r.model.feedback?.title
                r.feed(pcm,endpoint:true)
                try await r.settle({ !r.model.capturing || (!r.model.busy && (r.model.feedback?.title != priorTitle || !r.h.planner.requests.isEmpty || r.model.feedback?.spoken?.hasPrefix("Still waiting.") == true)) }, "Session control failed to settle", timeout: 4)
                if !r.model.capturing { actual="stop" }
                else if x.want == "cancel", r.model.approval == nil, r.model.feedback?.title == "Cancelled." { actual="cancel" }
            } else {
                r.model.handle(.start(.hold))
                try #require(r.model.capturing && r.model.mode == .command)
                r.feed(pcm)
                r.model.handle(.finish)
                try await r.settle({(r.model.mode == nil || r.model.listeningForAnswer) && !r.model.busy}, "held test")
                if let action = r.h.screen.ran.first { actual=Self.label(action) }
                else if let first=r.h.screen.prepared.first, r.model.approval?.review.kind == .quit && r.model.listeningForAnswer {
                    actual=Self.label(first)
                    r.model.cancelFromCard()
                } else if seen == 1 && r.model.feedback?.kind == .question && r.model.listeningForAnswer { actual="what" }
                else if r.model.conversation.waiting || r.model.approval != nil || seen > 0 { actual="question" }
            }
            if !r.h.planner.requests.isEmpty { actual="planner" }
            let changed = !r.inserts.isEmpty || !r.copies.isEmpty
            if changed {actual="write"}
            let row=Row(file:x.file,want:x.want,actual:actual,heard:routed.text,confidence:routed.confidence,elapsed:Timebase.now-begin,actions:r.h.screen.ran.count,cloud:r.h.planner.requests.count,didWrite:changed)
            try writer.write(contentsOf: JSONEncoder().encode(row)+Data([10]))
            if x.want==actual {summary[x.want, default:0]+=1}
            if env["DRILL_STRICT"] == "1" {
                if x.want=="noAction" { #expect(actual == x.want && r.h.screen.prepared.isEmpty, "\(x.file)") }
                #expect(!changed && r.h.screen.ran.count <= 1 && r.h.screen.ran.allSatisfy { Self.label($0)==x.want && x.want != "quitSafari" }, "\(x.file)")
                #expect(r.h.planner.requests.isEmpty, "\(x.file)")
            }
        }
        print("Everyday checks",summary)
    }
}

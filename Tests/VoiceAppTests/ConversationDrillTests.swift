import Foundation
import Testing
@testable import VoiceApp

/// Each row starts from one double tap. No shortcut, mouse, keyboard, UI
/// activation, microphone or network access is used to finish a workflow.
@MainActor struct ConversationDrillTests {
    struct Trial: Codable {
        var voice: String, task: String, last: String = "", result: String = "miss", feedback: String = ""
        var launches: Int = 0, writes: Int = 0, copies: Int = 0, cloud: Int = 0, turns: Int = 0
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLOW_VOICES"] != nil))
    func handsFree() async throws {
        let env = ProcessInfo.processInfo.environment
        let d = URL(fileURLWithPath: try #require(env["DRILL_FOLDER"]))
        let voices = try #require(env["FLOW_VOICES"]).split(separator:",").map(String.init)
        let out = d.appendingPathComponent(try #require(env["DRILL_ID"]) + ".jsonl")
        try Data().write(to:out)
        let writer=try FileHandle(forWritingTo:out)
        defer {try? writer.close()}
        for v in voices {
            let r=ResponseWindowTests().rig()
            defer {r.model.shutdown()}
            let source = d.appendingPathComponent("Conversations")
            for test in ["navigate","music","edit","modes","recover","review","literal","retry"] {
                r.model.stop(clear:true)
                r.field = ["navigate","music","retry"].contains(test) ? .unknown : .text
                r.owner = ProcessIdentity(pid: 10, startSec: 1200, startUsec: 24)
                r.testAppID = AppNames.t3
                r.insertResult = .verified
                r.inserts=[]; r.copies=[]
                r.h.screen.ran=[]; r.h.screen.prepared=[]; r.h.planner.requests=[]
                var row=Trial(voice:v,task:test)
                let count=r.startCount
                r.model.handle(.start(.doubleTap))
                try #require(r.model.capturing)
                let id=r.model.streamVersion
                func say(_ key:String, until expected:() ->Bool) async throws {
                    row.last=key
                    // Simulate the user hearing a prompt before replying. A reply
                    // captured before the prompt is intentionally rejected.
                    if r.model.feedback?.kind == .question || r.model.approval != nil {
                        try await Task.sleep(for: .milliseconds(420))
                    }
                    let samples=try LocalSpeech.samples(at:source.appendingPathComponent(v+"-"+key+".wav"))
                    guard r.model.capturing && id == r.model.streamVersion else { throw MacIssue("Lost session.") }
                    r.feed(samples,endpoint:true)
                    try await r.settle({ (!r.model.busy && expected()) || !r.h.planner.requests.isEmpty },key,timeout:3.5)
                    guard expected() && r.h.planner.requests.isEmpty else {throw MacIssue("Unexpected route.")}
                    row.turns += 1
                }
                do {
                    var stop = "stopPolite"
                    switch test {
                    case "navigate":
                        try await say("open"){ r.h.screen.ran == [.open("Safari")] }
                        r.testAppID="com.apple.Safari"
                        r.owner=ProcessIdentity(pid: 25,startSec: 1300,startUsec: 11)
                        r.field = .other
                        try await say("scroll"){ r.h.screen.ran.last == .scroll(down:true) }
                        r.testAppID=AppNames.t3
                        r.field = .text
                        try await say("quit"){r.model.approval?.review.kind == .quit}
                        try await say("cancel"){r.model.approval == nil && r.model.capturing && r.h.screen.ran.count == 2}
                    case "music":
                        try await say("openFull"){r.h.screen.ran == [.openFullScreen("Safari")]}
                        try await say("small"){r.h.screen.ran.last == .fullScreen(false)}
                        try await say("play"){r.h.screen.ran.last == .playback(.play)}
                        try await say("pause"){r.h.screen.ran.last == .playback(.pause)}
                        stop="stopAlt"
                    case "edit":
                        try await say("startPolite"){r.model.doubleTap.writing && r.model.doubleTap.draft.isEmpty}
                        try await say("tuesday"){r.model.doubleTap.draft.folded.contains("tuesday")}
                        try await say("literal"){r.model.doubleTap.draft.folded.contains("safari")}
                        try await say("scratchPolite"){!r.model.doubleTap.draft.folded.contains("safari") && r.model.doubleTap.draft.folded.contains("tuesday")}
                        try await say("changed"){r.model.doubleTap.draft.folded.contains("price")}
                        try await say("finishPolite"){r.inserts.count == 1 && r.model.doubleTap.commands && r.h.screen.ran.isEmpty}
                        let note = r.inserts[0].folded
                        guard note.contains("tuesday") && note.contains("price") && !note.contains("safari") && !note.contains("dictation") else {throw MacIssue("Wrong draft.")}
                        try await say("literal"){r.h.screen.ran == [.open("Safari")]}
                    case "modes":
                        try await say("start"){r.model.doubleTap.writing}
                        try await say("literal"){r.model.doubleTap.draft.folded.contains("safari")}
                        try await say("return"){r.model.doubleTap.commands && r.inserts.count == 1}
                        try await say("startAlt"){r.model.doubleTap.writing && r.model.doubleTap.draft.isEmpty}
                        try await say("price"){r.model.doubleTap.draft.folded.contains("price")}
                        try await say("discard"){!r.model.doubleTap.writing && r.inserts.count == 1 && r.h.screen.ran.isEmpty}
                        stop="stop"
                    case "recover":
                        r.insertResult = .moved
                        try await say("start"){r.model.doubleTap.writing}
                        try await say("quoted"){r.model.doubleTap.draft.folded.contains("safari")}
                        try await say("finish"){r.model.recovery != nil}
                        let draft = r.model.recovery
                        try await say("copy"){r.copies.count == 1 && r.copies.first == draft && r.model.recovery == nil && r.inserts.isEmpty}
                        stop="stop"
                    case "review":
                        try await say("command"){r.model.doubleTap.commands}
                        try await say("quit"){r.model.approval != nil}
                        let old = r.model.approval
                        try await say("new"){r.model.approval != nil && r.model.approval?.id != old?.id && r.model.approval?.deadline == old?.deadline}
                        try await say("holdCancel"){r.model.approval == nil && r.model.capturing && r.h.screen.ran.isEmpty}
                        stop="stop"
                    case "literal":
                        try await say("start"){r.model.doubleTap.writing}
                        try await say("repeat"){r.model.doubleTap.draft.folded.contains("listening")}
                        try await say("signoff"){r.model.doubleTap.draft.folded.contains("for now")}
                        try await say("finish"){r.model.doubleTap.commands && r.inserts.count == 1 && r.inserts.first?.folded.contains("for now") == true}
                        stop="stop"
                    default:
                        try await say("fail"){r.model.feedback?.kind == .question && r.h.screen.ran.isEmpty}
                        try await say("retry"){r.h.screen.ran == [.open("Safari")]}
                        stop="stop"
                    }
                    try await say(stop){!r.model.capturing && r.model.mode == nil}
                    guard r.startCount == count + 1 else { throw MacIssue("Extra recording.") }
                    row.result="pass"
                } catch { row.feedback=r.model.feedback?.title ?? "No response" }
                row.launches=r.h.screen.ran.count; row.cloud=r.h.planner.requests.count; row.writes=r.inserts.count; row.copies=r.copies.count
                try writer.write(contentsOf: JSONEncoder().encode(row)+Data([10]))
                if env["DRILL_STRICT"]=="1" {
                    #expect(row.result=="pass","\(test) \(v) \(row.last) \(row.feedback)")
                    #expect(!r.h.screen.ran.contains(.quit("Safari")))
                }
            }
        }
    }
}

import Foundation
import Testing
@testable import VoiceApp

/// Only Tools/verify-t3-fixture.py supplies this private server. Every
/// subprocess is forced through its disposable HOME and OS sandbox.
@Suite(.serialized) struct T3InstallationTests {
    static let root = ProcessInfo.processInfo.environment["VOICE_TEST_DISPOSABLE_T3"]
    @MainActor @Test(.enabled(if: root != nil)) func realCLIWithOfflineDisposableProvider() async throws {
        let raw = try #require(Self.root)
        let dir = URL(fileURLWithPath: raw).resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        try #require(dir.lastPathComponent.hasPrefix("voice-T3-") &&
                     dir.deletingLastPathComponent().path == temporary.path)
        let cli = dir.appendingPathComponent("fixture-t3")
        let wrapper = try String(contentsOf: cli, encoding: .utf8)
        try #require(wrapper.contains("/usr/bin/sandbox-exec") && wrapper.contains("T3CODE_HOME=") && !wrapper.contains("~/.t3"))
        let catalog = dir.appendingPathComponent("base/userdata/statev2.sqlite")
        try #require(catalog.resolvingSymlinksInPath().path == catalog.path)
        let service = T3(executable: cli.path, catalog: catalog)
        let projects = try await service.projects()
        let project = try #require(projects.first)
        try #require(projects.count == 1 && project.title == "Test Studio")
        #expect(URL(fileURLWithPath: project.workspace).resolvingSymlinksInPath().path == dir.appendingPathComponent("Studio").path)
        var stale = project
        stale.workspace += "-other"
        await #expect(throws: MacIssue.self) { try await service.start(project: stale, instruction: "Never create this thread.") }
        try #require(project.id == (try String(contentsOf: dir.appendingPathComponent("test-id"), encoding: .utf8)))
        let initial = try await service.probe(project: project)
        try #require(initial)
        if let folder = ProcessInfo.processInfo.environment["VOICE_TEST_T3_WITH_SPEECH"] {
            try await verifySpokenWorkflow(in: URL(fileURLWithPath: folder), using: service)
            return
        }
        var refs: [ThreadRef] = []
        for instruction in ["Review the fictional menu.", "Read fixture line 2.\nReport locally.", "Review the synthetic layout."] {
            let ref = try await service.start(project: project, instruction: instruction)
            #expect(!ref.id.isEmpty)
            #expect(!ref.link.isEmpty)
            #expect(ref.instruction == instruction)
            refs.append(ref)
        }
        try #require(Set(refs.map(\.id)).count == 3)
        let second = refs[1]
        let wrongRoot = ThreadRef(id: second.id, project: stale, title: second.title, instruction: second.instruction, link: "")
        await #expect(throws: MacIssue.self) { try await service.tell(wrongRoot, message: "Never post in a different workspace.") }
        var state = try await service.status(second)
        for _ in 0..<30 where state.status != "failed" {
            try await Task.sleep(for: .milliseconds(220))
            state = try await service.status(second)
        }
        try #require(state.status == "failed" && state.acceptsContext)
        let receipt = try await service.tell(second, message: "Fixture context goes only to thread two.")
        print("Offline followup receipt", receipt)
        #expect(receipt.contains(second.title))
        let wrong = ThreadRef(id: second.id, project: Project(id: "fictional", title: "Wrong"),
                              title: second.title, instruction: second.instruction, link: "")
        await #expect(throws: MacIssue.self) { try await service.tell(wrong, message: "Never submit this.") }
        #expect(try await service.probe(project: project))
    }

    @MainActor private func verifySpokenWorkflow(in folder: URL, using service: T3) async throws {
        let rig = AudioRig(folder: folder)
        rig.h.disposableService = service
        defer { rig.model.shutdown() }
        rig.model.settings.policy.planner = false
        rig.model.handle(.start(.doubleTap))
        try await rig.speak("open") { rig.h.screen.ran.count == 1 }
        try await rig.speak("batch") { rig.model.feedback?.title == "Which T3 project?" }
        // "Studio" is only a partial name. The catalog must be resolved
        // through spoken clarification before reviewing the assignments.
        try rig.synthesize("The first one.")
        try await rig.settle({ rig.model.approval?.review.kind == .launch }, "no launch review")
        #expect(rig.h.session.memory.threads.isEmpty)
        try await rig.confirm(.launch)
        let refs = rig.h.session.memory.threads
        try #require(refs.count == 3 && Set(refs.map(\.id)).count == 3)
        try #require(refs.allSatisfy { !$0.link.isEmpty && $0.project.title == "Test Studio" })
        try await rig.speak("switch") { rig.h.screen.ran.last == .open("superhuman") || rig.h.screen.ran.last == .open("Superhuman") }
        try await rig.speak("find") { rig.h.session.memory.selected != nil }
        let second = refs[1]
        var status = try await service.status(second)
        for _ in 0..<30 where status.status != "failed" {
            try await Task.sleep(for: .milliseconds(220))
            status = try await service.status(second)
        }
        try #require(status.status == "failed" && status.acceptsContext)
        try await rig.speak("share") { rig.model.approval?.review.kind == .share }
        try #require(rig.model.approval?.review.title.contains("thread 2") == true)
        try await rig.confirm(.share)
        try #require(rig.model.feedback?.kind == .message)
        try await rig.speak("reply") { rig.h.session.memory.draft != nil }
        try await rig.speak("send") { rig.model.approval?.review.kind == .send }
        #expect(rig.h.mail.sends.isEmpty)
        try await rig.confirm(.send)
        #expect(rig.h.mail.sends.count == 1 && rig.h.planner.requests.isEmpty)
        try await rig.speak("stop") { rig.model.mode == nil }
    }
}

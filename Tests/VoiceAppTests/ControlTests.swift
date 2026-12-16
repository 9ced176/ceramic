import AppKit
import Foundation
import DesktopIPC
import Testing
@testable import VoiceApp

@Suite struct ControlTests {
    @Test func exactUnambiguousEnabledTargetsOnly() {
        let preview = ControlLabel(names: ["Preview"], enabled: true)
        let other = ControlLabel(names: ["Préview", "Send form"], enabled: true)
        #expect(ControlLabel.match("preview", candidates: [preview], complete: true) == .exact(0))
        #expect(ControlLabel.match("preview", candidates: [preview, other], complete: true) == .ambiguous)
        #expect(ControlLabel.match("view", candidates: [preview], complete: true) == .none)
        #expect(ControlLabel.match("preview", candidates: [preview], complete: false) == .incomplete)
        #expect(ControlLabel.match("Preview", candidates: [.init(names: ["Preview"], enabled: false)], complete: true) == .disabled)
        #expect(preview.safeWithoutReview && !other.safeWithoutReview)
        #expect(!ControlLabel(names: ["Cancel"], enabled: true).safeWithoutReview)
        for input in ["Send", "Confirm payment", "Publish", "Send message", "delete", "Pay now", "Run task",
                      "Start a new thread", "Buy", "approve", "Schedule transfer", "Merge", "Submit"] {
            #expect(ControlLabel.highImpact(input))
            #expect(DesktopAction.remote(DeskRequest(action: "click", target: input)) == nil)
        }
    }
    @Test func windowChoiceNeverGuessesTheFrontWindow() {
        let first = CGRect(x: -1220, y: 490, width: 800, height: 600)
        let second = first.offsetBy(dx: 300, dy: -400)
        #expect(WindowChoice.select([first], focused: nil) == 0)
        #expect(WindowChoice.select([first, second], focused: nil) == nil)
        #expect(WindowChoice.select([first, second], focused: second.offsetBy(dx: 0.4, dy: -0.2)) == 1)
        #expect(WindowChoice.select([first, first], focused: first) == nil)
        #expect(WindowChoice.select([first], focused: second) == nil)
        #expect(WindowChoice.select([], focused: first) == nil)
    }

    private func frame(_ image: CGImage, window: UInt32 = 19, x: Double = -800, start: Int = 12) -> VisualFrame {
        let display = DisplayGeometry(id: 4, x: x, y: -80, widthPt: Double(image.width) / 2,
                                      heightPt: Double(image.height) / 2, scale: 2)
        let map = Mapping(shotW: image.width, shotH: image.height, display: display)
        let bounds = CGRect(x: x, y: -80, width: display.widthPt, height: display.heightPt)
        return VisualFrame(image: image, mapping: map, windowID: window,
                           process: ProcessIdentity(pid: 123, startSec: start, startUsec: 12),
                           windowBounds: bounds, wholeDisplay: false)
    }
    @Test func localPatchesAreBoundToProcessWindowAndCoordinates() throws {
        let ctx = try #require(CGContext(data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        ctx.setFillColor(gray: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 240))
        let original = try #require(ctx.makeImage())
        let left = frame(original)
        let p = CGPoint(x: 200, y: 120)
        let global = left.global(p)
        #expect(left.mapping.toShot(global.x, global.y)?.x == 200)
        #expect(left.mapping.toShot(global.x, global.y)?.y == 120)
        #expect(left.matches(frame(original), near: p))
        #expect(!left.matches(frame(original, window: 20), near: p))
        #expect(!left.matches(frame(original, x: -781), near: p))
        #expect(!left.matches(frame(original, start: 19), near: p))
        ctx.setFillColor(gray: 0.05, alpha: 1)
        ctx.fill(CGRect(x: 199, y: 112, width: 12, height: 24))
        let changed = frame(try #require(ctx.makeImage()))
        #expect(!left.matches(changed, near: p))
        #expect(left.matches(changed, near: CGPoint(x: 20, y: 90)))
        #expect(!VisualFrame.samePixels([], []))
        #expect(!VisualFrame.samePixels([0], [255]))
    }

    @Test func visionReadsOnlyTheSyntheticFixture() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Controls.png")
        let image = try #require(NSBitmapImageRep(data: Data(contentsOf: url))?.cgImage)
        let panel = frame(image)
        let matches = try await panel.visibleLabels(matching: "Preview")
        #expect(matches.count == 1)
        #expect(matches.first?.intersects(CGRect(x: 278, y: 587, width: 122, height: 30)) == true)
        let absent = try await panel.visibleLabels(matching: "Definitely absent control")
        #expect(absent.isEmpty)
    }

    @Test func onlySignedInSubscriptionModelsAndAllowedTransitions() throws {
        #expect(throws: MacIssue.self) { try SubscriptionModels(available: ["not-a-model"]) }
        let models = try SubscriptionModels(available: ["other", "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6-luna"])
        #expect(models.name(for: .routine) == "gpt-6-luna")
        #expect(models.name(for: .complex) == "gpt-6.2-sol")
        #expect(!CodexSession.changedProvider(["method": "account/updated",
                                             "params": ["authMode": "chatgpt", "reason": "workspaceRoutingReady"]]))
        for mode in ["apikey", "headers", "chatgptAuthTokens", "unknown", ""] {
            #expect(CodexSession.changedProvider(["method": "account/updated",
                                                 "params": ["authMode": mode, "reason": "workspaceRoutingReady"]]))
        }
        #expect(CodexSession.changedProvider(["method": "model/rerouted"]))
        #expect(CodexSession.changedProvider(["method": "account/updated", "params": ["authMode": "chatgpt"]]))
        #expect(!ChatGPTPlan.classify(exitCode: 0, output: "Logged in using an API key").usable)
        let env = InstalledTools.environment(for: "/usr/bin/false")
        #expect(env.keys.allSatisfy { !$0.hasSuffix("API_KEY") && !$0.contains("TOKEN") })
    }
    @Test func refuseUnknownOrWaitingT3States() {
        let steady: Object = ["archived": false, "pendingRequestCount": 0, "status": "running"]
        #expect(T3.checkedStatus(steady).acceptsContext)
        for change: Object in [["archived": true], ["pendingRequestCount": 1], ["pendingApprovalCount": 1],
                               ["waitingForInput": true], ["status": "waiting"], ["status": "preparing"],
                               ["status": "interrupted"], ["status": ""], ["status": "not-a-real-state"]] {
            #expect(!T3.checkedStatus(steady.merging(change) { _, new in new }).acceptsContext)
        }
        #expect(!T3.checkedStatus(["archived": false, "status": "idle"]).acceptsContext)
        #expect(!T3.validID("--project") && !T3.validID("a\n--json") && !T3.validID("../path"))
        #expect(T3.validID("synthetic:thread:1-2-3"))
    }

    @Test func rejectPlannerActionsOutsideTheSchema() throws {
        func item(_ op: String, target: String = "", detail: String = "", tasks: [String] = []) -> Object {
            ["op": op, "target": target, "detail": detail, "tasks": tasks, "index": 0, "latest": false]
        }
        let open = item("open", target: "Notes")
        #expect(try Planner.decode(["steps": [open]], request: "Open Notes") == [.desktop(.open("Notes"))])
        for invalid in [item("send"), item("undoSend"), item("shell"), item("shortcut", target: "cmd+return"),
                        item("open", target: "file:///anything"), item("open", target: "../app"),
                        item("click", target: "send\u{202e}ok"), item("insert", detail: "other content"),
                        item("threads", tasks: ["Review", "review"]), ["op": "open", "target": "Notes"]] {
            #expect(throws: MacIssue.self) { try Planner.decode(["steps": [invalid]], request: "Open Notes") }
        }
        #expect(throws: MacIssue.self) { try Planner.decode(["steps": Array(repeating: open, count: 7)], request: "Open Notes") }
        let repeated = item("threads", target: "Studio", tasks: ["first", "second"])
        #expect(throws: MacIssue.self) { try Planner.decode(["steps": [repeated, repeated]], request: "Start threads") }
        let mismatch = try Planner.decode(["steps": [repeated]], request: "Start three threads")
        guard case .clarify = mismatch.first else { Issue.record("Mismatched task count must clarify"); return }
        let unsolicited = try Planner.decode(["steps": [item("draft", detail: "write a message")]], request: "Find mail")
        guard case .clarify = unsolicited.first else { Issue.record("Unrequested draft"); return }
        let negative = try Planner.decode(["steps": [open]], request: "Don't open Notes")
        guard case .clarify = negative.first else { Issue.record("Negation must prevent work"); return }
    }

    @Test func desktopProtocolHasNoArbitraryKeysScriptsOrMessages() {
        for (action, target) in [("script", "anything"), ("send", "email"), ("open", "a/b"), ("open", "app:test"),
                                 ("click", "Other\nSend"), ("click", "\u{202e}bad"), ("shortcut", "Return"),
                                 ("insert", String(repeating: "a", count: 2001)), ("scroll", "other"), ("space", "3")] {
            #expect(DesktopAction.remote(DeskRequest(action: action, target: target)) == nil)
        }
        #expect(DesktopAction.remote(DeskRequest(action: "show", target: "Send")) == .target("Send", pointOnly: true))
        #expect(DesktopAction.remote(DeskRequest(action: "insert", target: "Send\nDelete")) == .insert("Send\nDelete"))
        #expect(DeskRequest(action: "status").valid && !DeskRequest(action: "status", target: "x").valid)
        var policy = ControlPolicy()
        policy.allowMail = false
        policy.allowT3 = false
        #expect(throws: MacIssue.self) { try policy.requireIntegration(for: AppNames.mail) }
        #expect(throws: MacIssue.self) { try policy.requireIntegration(for: AppNames.t3) }
    }

    @Test func wireHandlesLargePayloadsAndTightensDirectoryPermissions() throws {
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let payload = DeskRequest(action: "insert", target: String(repeating: "👍🏽", count: 1100))
        try #require(payload.valid)
        let reader = DispatchGroup()
        var received: DeskRequest?
        reader.enter()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
            received = try? Wire.read(DeskRequest.self, from: fds[1], seconds: 3)
            reader.leave()
        }
        try Wire.send(payload, to: fds[0], seconds: 3)
        try #require(reader.wait(timeout: .now() + 3) == .success)
        #expect(received == payload)

        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ceramic-ipc-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("DesktopVoice", isDirectory: true)
        let leaf = root.appendingPathComponent("Models/abc/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try Wire.ensurePrivateDirectory(root)
        var st = stat()
        try #require(lstat(root.path, &st) == 0)
        #expect(st.st_mode & 0o077 == 0)

        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        #expect(throws: DeskError.self) { try Wire.ensurePrivateDirectory(link) }

        let sock = "/tmp/ceramic-ipc-\(getpid())-\(UInt32.random(in: 0...99999)).sock"
        _ = unlink(sock)
        let server = Darwin.socket(AF_UNIX, SOCK_STREAM, 0), client = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(server >= 0 && client >= 0)
        defer { close(server); close(client); _ = unlink(sock) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = sock.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in bytes.withUnsafeBytes { dest.copyMemory(from: $0) } }
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0 && Darwin.listen(server, 2) == 0)
        let connected = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(connected == 0)
        let peer = Darwin.accept(server, nil, nil)
        try #require(peer >= 0)
        defer { close(peer) }
        let selfExec = try #require(Bundle.main.executableURL)
        try Wire.verify(peer, expected: selfExec)
        #expect(throws: DeskError.self) { try Wire.verify(peer, expected: URL(fileURLWithPath: "/usr/bin/true")) }
    }
}

@MainActor @Suite(.serialized) struct DesktopReviewTests {
    private func setup(_ h: Harness) -> MacModel {
        let model = MacModel(isolated: true, workflow: h.session, screen: h.screen)
        model.permissions = AccessState(mic: false, accessibility: true, keys: true, screen: true)
        model.start()
        model.settings.policy.cloudVision = true
        return model
    }
    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
    @Test func twoPhysicalApprovalsAndNoOutboundData() async throws {
        let h = Harness(liveTime: true), ticket = DeskTicket()
        let app = setup(h)
        defer { app.shutdown() }
        app.accept(DeskRequest(action: "click", target: "Private test button"), ticket: ticket)
        let one = try #require(app.approval)
        #expect(!one.voiceAllowed && one.review.kind == .request && ticket.open)
        #expect(app.external?.policy.cloudVision == false && app.external?.policy.planner == false)
        app.submit(one.phrase, began: Timebase.now, spoken: true)
        #expect(h.screen.prepared.isEmpty && app.approval == one)
        app.approve(one.id)
        try await waitFor { app.approval != nil && app.approval?.id != one.id }
        let two = try #require(app.approval)
        #expect(!two.voiceAllowed && two.review.kind == .click)
        #expect(h.screen.prepared.count == 1 && h.screen.ran.isEmpty)
        app.approve(one.id)
        #expect(h.screen.ran.isEmpty)
        app.approve(two.id)
        try await waitFor { !ticket.open }
        let result = try #require(ticket.response)
        #expect(result.accepted && result.verified && !result.text.contains("Private"))
        #expect(h.screen.ran.count == 1 && app.external == nil)
        app.approve(two.id)
        #expect(h.screen.ran.count == 1)
    }
    @Test func concurrentRequestsDisconnectAndEmergencyCannotExecute() throws {
        let h = Harness()
        let app = setup(h)
        defer { app.shutdown() }
        for reason in 0...3 {
            let ticket = DeskTicket()
            app.accept(DeskRequest(action: "open", target: "Notes"), ticket: ticket)
            let review = try #require(app.approval)
            let another = DeskTicket()
            app.accept(DeskRequest(action: "open", target: "Finder"), ticket: another)
            #expect(another.response?.accepted == false)
            switch reason {
            case 0: app.disconnected(ticket)
            case 1: app.handle(.emergency)
            case 2: app.settings.policy.guide.toggle()
            default: app.cancelTurn()
            }
            app.approve(review.id)
            #expect(!ticket.open && ticket.response?.accepted == false)
            #expect(app.approval == nil && app.external == nil)
            #expect(h.screen.prepared.isEmpty && h.screen.ran.isEmpty)
        }
    }
    @Test func guideIsReadOnlyAndDisabledAccessBlocksRequests() async throws {
        let h = Harness(), ticket = DeskTicket()
        let app = setup(h)
        defer { app.shutdown() }
        app.settings.policy.guide = true
        app.accept(DeskRequest(action: "show", target: "Private fixture"), ticket: ticket)
        app.approve(try #require(app.approval).id)
        try await waitFor { !ticket.open }
        #expect(ticket.response?.text == "Guide shown on the Mac." && h.screen.ran.isEmpty)
        app.settings.externalControl = false
        let denied = DeskTicket()
        app.accept(DeskRequest(action: "open", target: "Finder"), ticket: denied)
        #expect(denied.response?.accepted == false && app.approval == nil)
    }
}

@MainActor @Suite struct AppLaunchTests {
    @Test func keepLaunchPhrasesSeparateFromContent() {
        #expect(Language.direct("Could you open Safari on my computer?") == [.desktop(.open("Safari"))])
        #expect(Language.direct("Switch to Notes on this Mac.") == [.desktop(.open("Notes"))])
        #expect(Desktop.directSteps("Open DEA.", spoken: false) == [.desktop(.open("DEA"))])
        #expect(Desktop.directSteps("Type Open DEA on my computer.", spoken: true) == [.desktop(.insert("Open DEA on my computer."))])
        #expect(Desktop.directSteps("Don't open Deer.", spoken: true) == Language.direct("Don't open Deer."))
        #expect(Desktop.directSteps("Open Deer and send a message.", spoken: true) == nil)
        #expect(Desktop.directSteps("Open Deer Park", spoken: true) == [.desktop(.open("Deer Park"))])
        #expect(AppNames.normalized("the Dia browser") == "Dia")
        #expect(AppNames.normalized("D.I.A.") == "Dia")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOICE_TEST_DIA"] != nil))
    func spokenBrowserRequestsResolveLocally() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["VOICE_TEST_DIA"])
        let rig = AudioRig(folder: URL(fileURLWithPath: directory))
        defer { rig.model.shutdown() }
        let (target, id) = try Desktop.target("Dia")
        #expect(id == "company.thebrowser.dia")
        #expect(target == .app(path: "/Applications/Dia.app"))
        let desktop = Desktop(dexter: rig.model.dexter, planner: rig.h.planner)
        var restricted = ControlPolicy()
        restricted.scope = .app(id: "com.apple.Safari", name: "Safari")
        await #expect(throws: MacIssue.self) { try await desktop.prepare(.open("Dia"), policy: restricted) }
        for voice in ["Samantha", "Daniel", "Karen"] {
            for i in 1...6 {
                let url = rig.folder.appendingPathComponent("\(voice)-\(i).aiff")
                let samples = try LocalSpeech.samples(at: url)
                let count = rig.h.screen.ran.count
                rig.field = i.isMultiple(of: 2) ? .text : .other
                rig.model.handle(.start(i.isMultiple(of: 2) ? .explicitCommand : .hold))
                try #require(rig.model.mode == .command)
                rig.feed(samples)
                rig.model.handle(.finish)
                try await rig.settle({ !rig.model.busy && rig.model.mode == nil }, "Command did not settle")
                try #require(rig.h.screen.ran.count == count + 1, "\(voice) \(i) was not executed")
                let action = try #require(rig.h.screen.ran.last)
                guard case .open(let name) = action else { Issue.record("Expected app launch"); continue }
                #expect(try Desktop.target(name).1 == id, "\(voice) \(i) resolved to \(name)")
            }
        }
        #expect(rig.h.screen.ran.count == 18)
        let sample = try LocalSpeech.samples(at: rig.folder.appendingPathComponent("Samantha-1.aiff"))
        rig.model.handle(.start(.doubleTap))
        try #require(rig.model.mode == .assistant)
        rig.feed(sample, endpoint: true)
        try await rig.settle({ rig.h.screen.ran.count == 19 }, "Continuous Dia request did not settle")
        #expect(rig.h.screen.ran.last == .open("Dia"))
        rig.model.handle(.emergency)
        // Only the explicit foreground test may activate a real application.
        if ProcessInfo.processInfo.environment["VOICE_TEST_ACTIVATE_DIA"] == "1" {
            let previous = NSWorkspace.shared.frontmostApplication
            let proposal = try await desktop.prepare(.open("Dia"), policy: ControlPolicy())
            let outcome = try await proposal.perform()
            #expect(outcome.verified)
            let front = NSWorkspace.shared.frontmostApplication
            #expect(front?.bundleIdentifier == id)
            if front?.bundleIdentifier == id, previous?.bundleIdentifier != id {
                _ = previous?.activate()
            }
        }
        #expect(rig.inserts.isEmpty)
        #expect(rig.h.planner.requests.isEmpty)
        #expect(await rig.model.dexter.livePID() == nil)
    }
}

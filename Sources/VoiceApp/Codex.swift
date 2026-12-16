import Foundation

enum PlanSize {
    case routine, complex
    var commandEffort: String { self == .complex ? "medium" : "low" }
}
struct SubscriptionModels: Equatable {
    let routine: String
    let complex: String

    init(available: Set<String>) throws {
        let routine = ["gpt-6-luna", "gpt-5.6-luna", "gpt-6.2-sol", "gpt-6.1-sol"].first(where: available.contains)
        let complex = ["gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-luna"].first(where: available.contains)
        guard let routine, let complex else { throw MacIssue("Codex didn’t report a supported Luna or Sol model.") }
        self.routine = routine
        self.complex = complex
    }
    func name(for size: PlanSize) -> String { size == .complex ? complex : routine }
    var display: String { [routine, complex].map { $0.replacingOccurrences(of: "gpt-", with: "").capitalized }.joined(separator: " · ") }
}

enum MailMethod: String, CaseIterable {
    case accounts = "list_accounts", search = "list_threads", read = "get_thread"
    case drafts = "list_drafts", draft = "create_or_update_draft", inspect = "get_draft", status = "get_draft_send_status"
    case send = "send_draft", undo = "undo_send"
    var tool: String { "superhuman_mail." + rawValue }
}

protocol MailConnection {
    func call(_ method: MailMethod, _ arguments: Object) throws -> Object
}

/// Separate, short-lived app-servers. Only the planning process can issue a
/// turn. It has no MCP tools, apps or shell. Only the mail process can call
/// the Superhuman connector. It never issues a turn or runs model output.
final class CodexSession: MailConnection {
    enum Use { case planning, mail }
    private let role: Use
    private var stop: StopToken
    private let process: PrivateProcess
    private let sandbox: URL
    private var disabled = Set<String>()
    private var serial = 0
    private(set) var models: SubscriptionModels!
    private var mailThread: String?
    private var toolNames = Set<String>()
    var hasMailTools: Bool { MailMethod.allCases.allSatisfy { toolNames.contains($0.tool) } }
    static let mailConnector = "asdk_app_69a21e4058dc8191a6220fa911310d7b"
    static let disable = """
    shell_tool unified_exec plugins browser_use browser_use_external computer_use in_app_browser
    image_generation view_image multi_agent multi_agent_v2 memories hooks goals sleep_tool
    web_search_request web_search_cached standalone_web_search skill_mcp_dependency_install
    request_permissions_tool chronicle mcp_connection_sharing fast_mode js_repl
    """.split(whereSeparator: \.isWhitespace).map(String.init)

    static func signIn(_ stop: StopToken) throws -> ChatGPTPlan.SignIn {
        guard let path = InstalledTools.codex else { return .missing }
        let result = try PrivateProcess.run(path, args: ["login", "status"], label: "Codex", combined: true, stop: stop)
        return ChatGPTPlan.classify(exitCode: result.0, output: String(decoding: result.1, as: UTF8.self))
    }
    static func launch(_ role: Use, cli: String, directory: URL, stop: StopToken) throws -> ([String], Set<String>) {
        let result = try PrivateProcess.run(cli, args: ["features", "list"], label: "Codex", cwd: directory, stop: stop)
        let features = Set(String(decoding: result.1, as: UTF8.self).split(separator: "\n")
            .compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) })
        guard result.0 == 0, features.isSuperset(of: ["shell_tool", "plugins", "apps"]) else {
            throw MacIssue("This version of Codex can’t isolate the planner.")
        }
        let excluded = disable + (role == .planning ? ["apps"] : [])
        var flags = excluded.filter(features.contains).flatMap { ["--disable", $0] }
        if role == .mail { flags += ["--enable", "apps"] }
        let list = try PrivateProcess.run(cli, args: flags + ["mcp", "list", "--json"], label: "Codex", cwd: directory, stop: stop)
        guard list.0 == 0, let servers = try JSONSerialization.jsonObject(with: list.1) as? [Object] else {
            throw MacIssue("Couldn’t verify the Codex tool settings.")
        }
        var names = Set<String>()
        flags += ["-c", "web_search=\"disabled\"", "-c", "model_provider=\"openai\"",
                  "-c", "analytics.enabled=false", "-c", "history.persistence=\"none\""]
        for server in servers {
            let name = server.string("name")
            if role == .mail, name == "codex_apps" { continue }
            guard name.matches(#"^[A-Za-z0-9_-]+\z"#) != nil else { throw MacIssue("Cannot isolate one of the Codex integrations.") }
            flags += ["-c", "mcp_servers.\(name).enabled=false"]
            names.insert(name)
        }
        return (["app-server"] + flags, names)
    }

    init(_ role: Use, stop: StopToken) throws {
        self.role = role
        self.stop = stop
        guard let path = InstalledTools.codex else { throw MacIssue(ChatGPTPlan.SignIn.missing.summary) }
        let signIn = try Self.signIn(stop)
        guard signIn.usable else { throw MacIssue(signIn.summary) }
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("voice-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let launch: ([String], Set<String>)
        do {
            launch = try Self.launch(role, cli: path, directory: sandbox, stop: stop)
            process = try PrivateProcess(path, launch.0, directory: sandbox, env: InstalledTools.environment(for: path), label: "Codex")
        } catch {
            try? FileManager.default.removeItem(at: sandbox)
            throw error
        }
        disabled = launch.1
        _ = try request("initialize", ["clientInfo": ["name": "desktop_voice", "version": "1.0.0"],
                                      "capabilities": ["experimentalApi": true]])
        try process.write(["method": "initialized", "params": Object()], until: Timebase.now + 5, stop: stop)
        try requireSubscription()
        var available = Set<String>(), seen = Set<String>()
        var cursor = ""
        repeat {
            var params: Object = ["limit": 100, "modelProvider": "openai"]
            if !cursor.isEmpty { params["cursor"] = cursor }
            let page = try request("model/list", params)
            available.formUnion(page.rows("data").map { $0.string("id") })
            cursor = page.string("nextCursor")
            guard !available.isEmpty, available.count < 1000, seen.insert(cursor).inserted, seen.count <= 10 else { throw MacIssue("Cannot read the Codex model list.") }
        } while !cursor.isEmpty
        models = try SubscriptionModels(available: available)
    }
    deinit {
        process.close()
        try? FileManager.default.removeItem(at: sandbox)
    }

    private func requireSubscription() throws {
        let account = try request("account/read", ["refreshToken": false])
        guard account.object("account").string("type") == "chatgpt" else {
            throw MacIssue("Sign in with ChatGPT in Codex. API keys are disabled.")
        }
    }
    private func receive(until: Double) throws -> Object {
        let message = try process.line(until: until, stop: stop)
        if message["id"] != nil && message["method"] != nil {
            // Never approve shell, file, MCP, account or permission requests.
            throw MacIssue("Codex requested an unexpected tool or sign-in. Request stopped.")
        }
        if message["error"] != nil {
            throw MacIssue("Codex could not complete the request. Check your sign-in or usage limit.")
        }
        if Self.changedProvider(message) {
            throw MacIssue("The Codex account or model changed. I stopped without a fallback.")
        }
        if ["item/started", "item/completed"].contains(message.string("method")),
           !["userMessage", "agentMessage", "reasoning", "plan", "contextCompaction"]
            .contains(message.object("params").object("item").string("type")) {
            throw MacIssue("The planner tried to use another tool. Request stopped.")
        }
        return message
    }
    static func changedProvider(_ message: Object) -> Bool {
        if message.string("method") == "model/rerouted" { return true }
        guard message.string("method") == "account/updated" else { return false }
        let params = message.object("params")
        // The installed app-server reports the conclusion of its initial
        // workspace lookup as an update for the same authenticated owner.
        return params.string("authMode") != "chatgpt" || params.string("reason") != "workspaceRoutingReady"
    }
    private func request(_ method: String, _ arguments: Object, timeout: Double = 25) throws -> Object {
        let deadline = Timebase.now + timeout
        serial += 1
        try process.write(["id": serial, "method": method, "params": arguments], until: deadline, stop: stop)
        while Timebase.now < deadline {
            let reply = try receive(until: deadline)
            if let id = reply["id"] as? Int, id == serial { return reply.object("result") }
        }
        throw MacIssue("Codex timed out. Check before retrying.")
    }

    private func start(model: String, instructions: String) throws -> String {
        let started = try request("thread/start", [
            "ephemeral": true, "approvalPolicy": "never", "sandbox": "read-only",
            "serviceName": "desktop_voice", "modelProvider": "openai", "model": model,
            "allowProviderModelFallback": false, "serviceTier": NSNull(), "cwd": sandbox.path,
            "baseInstructions": instructions, "developerInstructions": "No tools or file access. Only answer the user's structured request.",
            "config": ["web_search": "disabled"]
        ])
        let id = started.object("thread").string("id")
        guard !id.isEmpty, started.string("modelProvider") == "openai", started.string("model") == model,
              started.string("approvalPolicy") == "never", started.object("sandbox").string("type") == "readOnly",
              started.object("sandbox")["networkAccess"] as? Bool == false, ["", "default"].contains(started.string("serviceTier"))
        else { throw MacIssue("Codex didn’t confirm a read-only ChatGPT session at standard speed.") }
        var cursor = ""
        var pages = 0
        repeat {
            var params: Object = ["threadId": id, "detail": "toolsAndAuthOnly", "limit": 50]
            if role == .mail { params["serverName"] = "codex_apps"; params["connectorId"] = Self.mailConnector }
            if !cursor.isEmpty { params["cursor"] = cursor }
            let page = try request("mcpServerStatus/list", params)
            guard let servers = page["data"] as? [Object], pages < 20 else { throw MacIssue("Cannot verify the Codex tools.") }
            pages += 1
            for entry in servers {
                let name = entry.string("name")
                let tools = entry.object("tools")
                if role == .mail && name == "codex_apps" {
                    for (key, value) in tools {
                        guard let tool = value as? Object, tool.string("name") == key,
                              tool.object("_meta").string("connector_id") == Self.mailConnector else { continue }
                        toolNames.insert(key)
                    }
                } else if !disabled.contains(name) || !tools.isEmpty {
                    throw MacIssue("Codex still has an active integration. Planning is disabled.")
                }
            }
            cursor = page.string("nextCursor")
        } while !cursor.isEmpty
        return id
    }

    func call(_ method: MailMethod, _ arguments: Object) throws -> Object {
        guard role == .mail else { throw MacIssue("Mail access is separated from planning.") }
        if mailThread == nil { mailThread = try start(model: models.routine, instructions: "No inference.") }
        guard let mailThread, toolNames.contains(method.tool) else {
            throw MacIssue("Connect Superhuman Mail in Codex, then check the connection again.")
        }
        let result = try request("mcpServer/tool/call", ["threadId": mailThread, "server": "codex_apps",
                                                         "tool": method.tool, "arguments": arguments], timeout: 60)
        guard result["isError"] as? Bool != true, let content = result["structuredContent"] as? Object else {
            throw MacIssue("Superhuman couldn’t verify the result. Check the app before repeating that request.")
        }
        return content
    }

    // Prepare only the tool-disabled process, never an inference. Each
    // request still starts its own ephemeral thread and checks the account.
    func bindPlanningRequest(_ token: StopToken) throws {
        guard role == .planning else { throw MacIssue("Invalid planning connection.") }
        try token.check()
        stop = token
        try requireSubscription()
    }

    func plan(_ prompt: String, instructions: String, schema: Object, size: PlanSize, effort: String,
              jpeg: Data? = nil) throws -> Object {
        guard role == .planning else { throw MacIssue("The mail connection cannot run a model.") }
        let model = models.name(for: size)
        let id = try start(model: model, instructions: instructions)
        try requireSubscription()
        var input: [Object] = [["type": "text", "text": prompt]]
        if let jpeg {
            guard jpeg.count < 2_000_000 else { throw MacIssue("The image is too large to send.") }
            input.append(["type": "image", "url": "data:image/jpeg;base64," + jpeg.base64EncodedString()])
        }
        let started = try request("turn/start", [
            "threadId": id, "input": input, "outputSchema": schema,
            "serviceTierForTurn": "default", "effort": effort
        ])
        let turnID = started.object("turn").string("id")
        let deadline = Timebase.now + 65
        var finalMessage = ""
        while Timebase.now < deadline {
            let event = try receive(until: deadline)
            let params = event.object("params")
            guard params.string("threadId") == id else { continue }
            switch event.string("method") {
            case "item/completed":
                let item = params.object("item")
                if item.string("type") == "agentMessage", item.string("phase") != "commentary" {
                    finalMessage = item.string("text")
                }
            case "turn/completed":
                let turn = params.object("turn")
                guard !turnID.isEmpty, turn.string("id") == turnID, turn.string("status") == "completed",
                      !finalMessage.isEmpty, finalMessage.utf8.count <= 64_000,
                      let output = try? Object.decode(Data(finalMessage.utf8)) else {
                    throw MacIssue("Codex didn’t finish a usable plan. Check your ChatGPT usage and try a shorter request.")
                }
                return output
            case "model/rerouted", "error", "account/updated":
                throw MacIssue("ChatGPT planning stopped. No paid fallback was used.")
            default: break
            }
        }
        throw MacIssue("Planning timed out.")
    }
}

final class Codex: @unchecked Sendable {
    let planning = DispatchQueue(label: "mac.voice.planning", qos: .userInitiated)
    let connector = DispatchQueue(label: "mac.voice.mail", qos: .userInitiated)
    // All access to prepared is serialized on planning. A process is consumed
    // once, before it sees any user data. Never reuse a thread or a response.
    private var prepared: (session: CodexSession, expires: Double)?

    func preparePlanning() {
        planning.async { [weak self] in
            guard let self, self.prepared == nil else { return }
            let token = StopToken()
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { token.cancel() }
            guard let session = try? CodexSession(.planning, stop: token) else { return }
            let expires = Timebase.now + 30
            self.prepared = (session, expires)
            self.planning.asyncAfter(deadline: .now() + 30) { [weak self] in
                if self?.prepared?.expires == expires { self?.prepared = nil }
            }
        }
    }

    func discardPlanning() {
        planning.async { [weak self] in self?.prepared = nil }
    }

    func takePlanner(_ token: StopToken) throws -> CodexSession {
        dispatchPrecondition(condition: .onQueue(planning))
        defer { prepared = nil }
        if let ready = prepared, ready.expires > Timebase.now {
            try ready.session.bindPlanningRequest(token)
            return ready.session
        }
        return try CodexSession(.planning, stop: token)
    }

    func status() async -> ChatGPTPlan.SignIn {
        (try? await planning.work { try CodexSession.signIn($0) }) ?? .unknown
    }
    func models() async throws -> SubscriptionModels {
        try await planning.work { try CodexSession(.planning, stop: $0).models! }
    }
    func mail<T>(_ action: @escaping (MailConnection) throws -> T) async throws -> T {
        try await connector.work { token in try action(CodexSession(.mail, stop: token)) }
    }
    func plan(_ prompt: String, instructions: String, schema: Object,
              size: PlanSize, effort: String = "low", jpeg: Data? = nil) async throws -> Object {
        try await planning.work { token in
            try self.takePlanner(token).plan(prompt, instructions: instructions, schema: schema, size: size, effort: effort, jpeg: jpeg)
        }
    }
}

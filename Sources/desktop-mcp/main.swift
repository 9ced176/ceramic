import Foundation
import DesktopIPC

// Stdio MCP only. This executable cannot post events, observe a desktop,
// read a message or start the app. The app owns every review and commit.
private typealias JSON = [String: Any]

private final class Pending: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var stopped: Bool { lock.withLock { cancelled } }
    func stop() { lock.withLock { cancelled = true } }
}

private final class StdioServer: @unchecked Sendable {
    private let writeLock = NSLock()
    private let lock = NSLock()
    private let work = DispatchGroup()
    private var calls = [String: Pending]()
    private var initialized = false
    private let probe: Int32?
    init(probe: Int32?) { self.probe = probe }
    static let tools: [JSON] = [
        ["name": "desktop_status",
         "description": "Check whether the running app can receive desktop requests. No screenshot, UI contents or app launch.",
         "inputSchema": ["type": "object", "properties": JSON(), "additionalProperties": false] as JSON,
         "annotations": ["readOnlyHint": true, "openWorldHint": false]],
        ["name": "desktop_action",
         "description": """
         Request a single desktop action. The user must allow it in the menu bar on their Mac. \
         Use open for an app, show or click for a visible control, scroll for up/down, space for left/right, \
         insert for literal text, or shortcut for new tab, next tab, previous tab, new window, find, zoom in, zoom out, \
         reset zoom, back, forward, address bar, top or bottom. No raw keys, scripts, screenshots, mail sends or T3 launches. \
         An unverified result must never be retried automatically.
         """,
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["action", "target"],
                         "properties": ["action": ["type": "string", "enum": DeskRequest.actions] as JSON,
                                        "target": ["type": "string", "minLength": 1, "maxLength": 2000] as JSON]] as JSON,
         "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": false, "openWorldHint": true]]
    ]
    func write(_ message: JSON) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        writeLock.withLock { try? FileHandle.standardOutput.write(contentsOf: data + [10]) }
    }
    func error(_ id: Any, _ number: Int, _ text: String) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": number, "message": text] as JSON])
    }
    func result(_ id: Any, _ value: JSON) {
        write(["jsonrpc": "2.0", "id": id, "result": value])
    }
    func response(_ id: Any, _ reply: DeskResponse) {
        result(id, ["content": [["type": "text", "text": reply.text]], "isError": !reply.accepted,
                    "structuredContent": ["message": reply.text, "accepted": reply.accepted, "verified": reply.verified] as JSON])
    }

    private func call(_ id: Any, _ params: JSON) {
        let args = params["arguments"] as? JSON ?? [:]
        let request: DeskRequest
        switch params["name"] as? String {
        case "desktop_status" where args.isEmpty: request = DeskRequest(action: "status")
        case "desktop_action" where Set(args.keys) == ["action", "target"]:
            guard let action = args["action"] as? String, let target = args["target"] as? String,
                  DeskRequest.actions.contains(action) else { error(id, -32602, "Invalid action"); return }
            request = DeskRequest(action: action, target: target)
        default: error(id, -32602, "Unknown tool or invalid fields"); return
        }
        guard request.valid else { error(id, -32602, "Invalid desktop request"); return }
        let key = String(reflecting: id)
        let pending = Pending()
        guard lock.withLock({
            guard calls[key] == nil, calls.count < 4 else { return false }
            calls[key] = pending
            return true
        }) else { error(id, -32600, "Duplicate request or busy"); return }
        DispatchQueue.global(qos: .userInitiated).async(group: work) { [self] in
            defer { _ = lock.withLock { calls.removeValue(forKey: key) } }
            do {
                let value = try DeskClient.call(request, probe: probe, cancelled: { pending.stopped })
                if !pending.stopped { response(id, value) }
            } catch DeskError.cancelled {
                return
            } catch DeskError.denied {
                response(id, DeskResponse("The helper and running app do not match. Check the installed app."))
            } catch {
                response(id, DeskResponse("Desktop control is unavailable. Check the app and the result before continuing."))
            }
        }
    }

    private func receive(_ data: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? JSON else {
            error(NSNull(), -32700, "Invalid JSON"); return
        }
        guard message["jsonrpc"] as? String == "2.0", let method = message["method"] as? String else {
            error(NSNull(), -32600, "Invalid request"); return
        }
        let params = message["params"] as? JSON ?? [:]
        if method == "notifications/cancelled", let id = params["requestId"] {
            lock.withLock { calls[String(reflecting: id)]?.stop() }
            return
        }
        guard let id = message["id"], id is String || id is NSNumber else { return }
        switch method {
        case "initialize":
            initialized = true
            let requested = params["protocolVersion"] as? String ?? ""
            let supported = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            result(id, ["protocolVersion": supported.contains(requested) ? requested : supported[0],
                        "capabilities": ["tools": ["listChanged": false]],
                        "serverInfo": ["name": "desktop_control", "version": "1.0.0"]])
        case "ping": result(id, [:])
        case "tools/list" where initialized: result(id, ["tools": Self.tools])
        case "tools/call" where initialized: call(id, params)
        default: error(id, -32601, "Unknown method")
        }
    }

    func run() {
        var input = Data()
        while true {
            let part = FileHandle.standardInput.availableData
            if part.isEmpty { break }
            input.append(part)
            while let end = input.firstIndex(of: 10) {
                guard end - input.startIndex <= 65_536 else { return }
                let line = Data(input[..<end])
                input.removeSubrange(...end)
                if !line.isEmpty { autoreleasepool { receive(line) } }
            }
            if input.count > 65_536 { return }
        }
        if work.wait(timeout: .now() + 0.5) == .timedOut {
            lock.withLock { calls.values.forEach { $0.stop() } }
            _ = work.wait(timeout: .now() + 0.25)
        }
    }
}

let args = CommandLine.arguments
let probe = args.count == 3 && args[1] == "--probe-pid" ? Int32(args[2]) : nil
if args.count != 1 && probe == nil { exit(64) }
signal(SIGPIPE, SIG_IGN)
StdioServer(probe: probe).run()

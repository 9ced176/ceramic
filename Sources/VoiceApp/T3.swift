import Foundation
import SQLite3

struct Project: Equatable, Sendable {
    let id: String
    let title: String
    var workspace = ""

    /// Local review only. Do not put workspace paths in planner context.
    var localLabel: String {
        guard !workspace.isEmpty else { return title }
        return title + " · " + (workspace as NSString).abbreviatingWithTildeInPath
    }
}

struct ThreadRef: Equatable, Sendable {
    let id: String
    let project: Project
    let title: String
    let instruction: String
    let link: String
    var summary: String { "\(project.title) · \(title)" }
}

struct ThreadStatus: Equatable, Sendable {
    let status: String
    let waiting: Bool
    let archived: Bool
    var acceptsContext: Bool {
        !waiting && !archived && ["running", "active", "working", "idle", "ready", "complete", "completed",
                                   "finished", "failed", "succeeded", "settled"].contains(status.folded)
    }
}

protocol ThreadService {
    func projects() async throws -> [Project]
    func start(project: Project, instruction: String) async throws -> ThreadRef
    func tell(_ ref: ThreadRef, message: String) async throws -> String
    func status(_ ref: ThreadRef) async throws -> ThreadStatus
}

enum ProjectChoice: Equatable {
    case found(Project), ambiguous([Project]), missing
    static func resolve(_ request: String, in projects: [Project]) -> ProjectChoice {
        let name = key(request)
        guard !name.isEmpty else { return .missing }
        let exact = projects.filter { key($0.title) == name }
        if exact.count == 1 { return .found(exact[0]) }
        if exact.count > 1 { return .ambiguous(exact) }
        // A partial match can be offered to the user but can never be acted on.
        let possible = projects.filter { key($0.title).contains(name) }
        return possible.isEmpty ? .missing : .ambiguous(possible)
    }
    private static func key(_ value: String) -> String {
        value.folded.replacing(#"[^\p{L}\p{N}]"#, with: "")
    }
}

/// T3's CLI accepts project IDs but has no "project list". Only the local
/// catalog projection is read, with SQLite read-only and a fixed query.
/// Every mutation goes through the installed CLI and is checked by ID.
final class T3: ThreadService, @unchecked Sendable {
    private let queue = DispatchQueue(label: "mac.voice.t3", qos: .userInitiated)
    private let executable: String?
    private let catalog: URL
    init(executable: String? = InstalledTools.t3, catalog: URL = URL(fileURLWithPath: InstalledTools.home)
        .appendingPathComponent(".t3/userdata/statev2.sqlite")) {
        self.executable = executable
        self.catalog = catalog
    }
    static func validID(_ id: String) -> Bool {
        (1...384).contains(id.count) && id.matches(#"^[A-Za-z0-9][A-Za-z0-9.:%_-]*\z"#) != nil
    }

    private func readProjects() throws -> [Project] {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(catalog.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db = handle else {
            sqlite3_close(handle)
            throw MacIssue("Open T3 Code once to make its projects available.")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)
        var query: OpaquePointer?
        let sql = "SELECT project_id, title, workspace_root FROM projection_projects WHERE deleted_at IS NULL AND archived_at IS NULL ORDER BY title COLLATE NOCASE, workspace_root"
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { throw MacIssue("Couldn’t read the T3 project catalog.") }
        defer { sqlite3_finalize(query) }
        var result: [Project] = []
        while true {
            let state = sqlite3_step(query)
            if state == SQLITE_DONE { return result }
            guard state == SQLITE_ROW else { throw MacIssue("T3’s project catalog is busy. Try again.") }
            guard let raw = sqlite3_column_text(query, 0), let title = sqlite3_column_text(query, 1),
                  let root = sqlite3_column_text(query, 2) else { continue }
            let id = String(cString: raw)
            let name = String(cString: title).trimmed, path = String(cString: root)
            if Self.validID(id), !name.isEmpty, path.hasPrefix("/"), name == name.displaySafe, path == path.displaySafe,
               !path.contains("\n"), !name.contains("\n") {
                result.append(Project(id: id, title: name, workspace: path))
            }
        }
    }
    func projects() async throws -> [Project] {
        try await queue.work { _ in try self.readProjects() }
    }
    private func command(_ args: [String], text: String? = nil, stop: StopToken) throws -> Data {
        guard let path = executable, ChatGPTPlan.trustedExecutable(path) else {
            throw MacIssue("Couldn’t find T3’s command line tool. Open T3 Code once.")
        }
        let result = try PrivateProcess.run(path, args: ["thread"] + args, label: "T3 Code", stdin: text,
                                             timeout: 22, stop: stop)
        guard result.0 == 0 else { throw MacIssue("T3 didn’t confirm the request. Check the thread before trying again.") }
        return result.1
    }
    /// A server-side negative lookup tests the CLI and daemon without
    /// retrieving any real thread title, task, message, or identifier.
    func connected() async throws -> Bool {
        try await queue.work { stop in
            guard let path = self.executable, ChatGPTPlan.trustedExecutable(path) else { return false }
            let id = UUID().uuidString
            let result = try PrivateProcess.run(path, args: ["thread", "show", "--messages", "0", "--json", id],
                                                label: "T3 Code", combined: true, stop: stop)
            return result.0 != 0 && String(decoding: result.1, as: UTF8.self).contains("Thread \(id) is no longer available")
        }
    }
    func probe(project: Project) async throws -> Bool {
        try await queue.work { token in
            guard Self.validID(project.id) else { return false }
            let data = try self.command(["list", "--project", project.id, "--json"], stop: token)
            guard let list = try JSONSerialization.jsonObject(with: data) as? [Object] else { return false }
            return list.allSatisfy { $0.string("projectId") == project.id && Self.validID($0.string("threadId")) }
        }
    }
    private func show(_ ref: ThreadRef, messages: Int, stop: StopToken) throws -> Object {
        guard Self.validID(ref.id), Self.validID(ref.project.id) else { throw MacIssue("Invalid T3 thread reference.") }
        guard try readProjects().contains(ref.project) else { throw MacIssue("The T3 project or workspace changed. I stopped.") }
        let value = try Object.decode(command(["show", "--json", "--messages", String(messages), ref.id], stop: stop))
        let thread = value.object("thread")
        guard thread.string("threadId") == ref.id, thread.string("projectId") == ref.project.id,
              thread.string("providerInstanceId") == "codex" else {
            throw MacIssue("That thread changed projects or providers. I stopped.")
        }
        return value
    }
    private func verified(_ ref: ThreadRef, runID: String, body: String, stop: StopToken) throws -> Object {
        guard !runID.isEmpty else { throw MacIssue("T3 didn’t return a run. Check the thread before repeating.") }
        // A lagging projection warrants another read, never another write.
        for attempt in 0...2 {
            if attempt > 0 { usleep(240_000) }
            let state = try show(ref, messages: 8, stop: stop)
            if state.rows("messages").contains(where: {
                $0.string("role") == "user" && $0.string("runId") == runID && $0.string("text").trimmed == body.trimmed
            }) { return state.object("thread") }
        }
        throw MacIssue("T3 accepted the request but I couldn’t check the message. I won’t repeat it.")
    }
    func start(project: Project, instruction: String) async throws -> ThreadRef {
        try await queue.work { token in
            guard try self.readProjects().contains(project), !instruction.trimmed.isEmpty, instruction.count <= 6000 else {
                throw MacIssue("That T3 project or instruction is no longer available.")
            }
            let title = String(instruction.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(72))
            let data = try self.command(["start", "--json", "--provider", "codex", "--model", "gpt-6.2-sol",
                                         "--title", title, project.id, "-"], text: instruction, stop: token)
            let receipt = try Object.decode(data)
            guard receipt.string("projectId") == project.id else { throw MacIssue("T3 returned a different project. Check T3.") }
            let ref = ThreadRef(id: receipt.string("threadId"), project: project, title: title, instruction: instruction, link: "")
            let thread = try self.verified(ref, runID: receipt.string("runId"), body: instruction, stop: token)
            return ThreadRef(id: ref.id, project: project, title: title, instruction: instruction, link: thread.string("link"))
        }
    }
    static func checkedStatus(_ thread: Object) -> ThreadStatus {
        let pending = (thread["pendingRequestCount"] as? Int ?? 1) != 0 ||
            ["pendingApprovalCount", "unresolvedRequestCount"].contains { (thread[$0] as? Int ?? 0) != 0 } ||
            ["waitingForInput", "waitingForApproval", "hasPendingRequest"].contains { thread[$0] as? Bool == true }
        return ThreadStatus(status: thread.string("status"), waiting: pending, archived: thread["archived"] as? Bool != false)
    }
    func status(_ ref: ThreadRef) async throws -> ThreadStatus {
        try await queue.work { token in
            try Self.checkedStatus(self.show(ref, messages: 0, stop: token).object("thread"))
        }
    }
    func tell(_ ref: ThreadRef, message: String) async throws -> String {
        try await queue.work { token in
            let current = try self.show(ref, messages: 0, stop: token).object("thread")
            guard Self.checkedStatus(current).acceptsContext, !message.trimmed.isEmpty, message.count <= 12_000 else {
                throw MacIssue("That thread is waiting for input or unavailable. I won’t answer a pending question.")
            }
            let data = try self.command(["send", "--json", ref.id, "-"], text: message, stop: token)
            let receipt = try Object.decode(data)
            guard receipt.string("threadId") == ref.id, !receipt.string("messageId").isEmpty else {
                throw MacIssue("No T3 receipt. Check the thread before repeating.")
            }
            if receipt.string("delivery") == "queued" { return "Queued in \(ref.title.utterance)." }
            _ = try self.verified(ref, runID: receipt.string("runId"), body: message, stop: token)
            return "Added to \(ref.title.utterance)."
        }
    }
}

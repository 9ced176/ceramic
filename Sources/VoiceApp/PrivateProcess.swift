import Darwin
import Foundation

/// Cooperative cancellation reaches blocking local tools, including a helper
/// that has stopped answering. No process group signals or shared daemons.
final class StopToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.withLock { stopped = true } }
    func check() throws {
        if lock.withLock({ stopped }) { throw CancellationError() }
    }
}

extension DispatchQueue {
    func work<T>(_ operation: @escaping (StopToken) throws -> T) async throws -> T {
        let token = StopToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                async {
                    do {
                        try token.check()
                        let value = try operation(token)
                        try token.check()
                        continuation.resume(returning: value)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { token.cancel() }
    }
}

enum InstalledTools {
    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }
    static var nodeBins: [String] {
        let root = home + "/.nvm/versions/node"
        return ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).map { root + "/" + $0 + "/bin" }
    }
    static var codex: String? {
        guard let found = ChatGPTPlan.bins(home, nodeBins).map({ $0 + "/codex" })
            .first(where: ChatGPTPlan.trustedExecutable) else { return nil }
        // Prefer the native executable inside the official npm package. No
        // login shell, npm, node version manager or development PATH needed.
        let package = URL(fileURLWithPath: found).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent()
        let vendor = package.appendingPathComponent("node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin")
        for path in ["bin/codex", "codex/codex"] {
            let native = vendor.appendingPathComponent(path).path
            if ChatGPTPlan.trustedExecutable(native) { return native }
        }
        return found
    }
    static var t3: String? {
        [home + "/.t3/bin/t3", home + "/.local/bin/t3", "/opt/homebrew/bin/t3", "/usr/local/bin/t3"]
            .first { ChatGPTPlan.trustedExecutable($0) }
    }
    static func environment(for path: String) -> [String: String] {
        var values = ["PATH": ([URL(fileURLWithPath: path).deletingLastPathComponent().path] + ChatGPTPlan.bins(home, nodeBins)).joined(separator: ":")]
        values["HOME"] = home
        values["TMPDIR"] = NSTemporaryDirectory()
        values["USER"] = NSUserName()
        values["LANG"] = "en_US.UTF-8"
        return values
    }
}

/// A line-oriented child with bounded reads, deadlines and back pressure.
/// Calls are serialized by the owner's queue, never on the UI or audio thread.
final class PrivateProcess {
    private let child = Process()
    private let input = Pipe(), output = Pipe()
    private let name: String
    private var pending = Data()
    private var closed = false
    private var inputClosed = false
    private let cap: Int
    var running: Bool { !closed && child.isRunning }
    var pid: Int32 { child.processIdentifier }

    init(_ tool: String, _ arguments: [String], directory: URL, env: [String: String],
         label: String, combineErrors: Bool = false, cap: Int = 16_777_216) throws {
        self.name = label
        self.cap = cap
        child.executableURL = URL(fileURLWithPath: tool)
        child.currentDirectoryURL = directory
        child.arguments = arguments
        child.environment = env
        child.standardInput = input
        child.standardOutput = output
        child.standardError = combineErrors ? output as Any : FileHandle.nullDevice
        do { try child.run() } catch { throw MacIssue("Couldn’t start \(label). Check its installation.") }
        let fd = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }
    func finishInput() {
        if !inputClosed { try? input.fileHandleForWriting.close(); inputClosed = true }
    }
    func close() {
        guard !closed else { return }
        closed = true
        finishInput()
        try? output.fileHandleForReading.close()
        let process = child
        if process.isRunning {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) {
                if process.isRunning { process.terminate() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }
    deinit { close() }

    private func ready(_ fd: Int32, _ event: Int32, _ until: Double, _ stop: StopToken) throws {
        var fdInfo = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            try stop.check()
            guard Timebase.now < until else { throw MacIssue("\(name) timed out. Check before retrying.") }
            let code = poll(&fdInfo, 1, 75)
            if code > 0 { return }
            if code < 0 && errno != EINTR { throw MacIssue("Lost the connection to \(name).") }
        }
    }
    func send(_ data: Data, until: Double, stop: StopToken) throws {
        guard !closed, !inputClosed, data.count <= cap else { throw MacIssue("\(name) can’t accept that input.") }
        let fd = input.fileHandleForWriting.fileDescriptor
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var position = 0
            while position < bytes.count {
                try ready(fd, POLLOUT, until, stop)
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: position), min(16384, bytes.count - position))
                if count > 0 { position += count }
                else if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                else { throw MacIssue("\(name) stopped reading.") }
            }
        }
    }
    func write(_ object: Object, until: Double, stop: StopToken) throws {
        try send(object.json() + [10], until: until, stop: stop)
    }
    private func more(until: Double, stop: StopToken) throws -> Bool {
        let fd = output.fileHandleForReading.fileDescriptor
        try ready(fd, POLLIN, until, stop)
        var bytes = [UInt8](repeating: 0, count: 32_768)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count == 0 { return false }
        if count < 0 {
            if errno == EINTR { return true }
            throw MacIssue("Couldn’t read the response from \(name).")
        }
        guard pending.count + count <= cap else { throw MacIssue("\(name) returned too much data.") }
        pending.append(contentsOf: bytes.prefix(count))
        return true
    }
    func line(until: Double, stop: StopToken) throws -> Object {
        var scanned = 0
        while true {
            try stop.check()
            if let end = pending.dropFirst(scanned).firstIndex(of: 10) {
                let data = Data(pending[..<end])
                pending.removeSubrange(...end)
                guard let object = try? Object.decode(data) else { throw MacIssue("\(name) returned an invalid response.") }
                return object
            }
            scanned = pending.count
            guard try more(until: until, stop: stop) else { throw MacIssue("\(name) exited unexpectedly.") }
        }
    }
    static func run(_ path: String, args: [String], label: String, stdin: String? = nil, cwd: URL? = nil,
                    timeout: Double = 15, combined: Bool = false, stop: StopToken) throws -> (Int32, Data) {
        try stop.check()
        let directory = cwd ?? URL(fileURLWithPath: NSHomeDirectory())
        let child = try PrivateProcess(path, args, directory: directory, env: InstalledTools.environment(for: path),
                                       label: label, combineErrors: combined)
        defer { child.close() }
        let deadline = Timebase.now + timeout
        if let stdin { try child.send(Data(stdin.utf8), until: deadline, stop: stop) }
        child.finishInput()
        while try child.more(until: deadline, stop: stop) {}
        while child.running {
            try stop.check()
            if Timebase.now >= deadline { throw MacIssue("\(label) didn’t finish. Check before retrying.") }
            usleep(2_000)
        }
        return (child.child.terminationStatus, child.pending)
    }
}

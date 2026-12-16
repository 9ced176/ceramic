import Darwin
import Foundation
import Security

/// A local, one-request connection between the bundled stdio helper and
/// the app. No HTTP listener, port, token file, discovery or background app.
package struct DeskRequest: Codable, Equatable {
    package let action: String
    package let target: String
    package init(action: String, target: String = "") { self.action = action; self.target = target }
    package static let actions = ["open", "show", "click", "scroll", "shortcut", "insert", "space"]
    package var valid: Bool {
        if action == "status" { return target.isEmpty }
        guard Self.actions.contains(action), (1...(action == "insert" ? 2000 : 180)).contains(target.count),
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return target.unicodeScalars.allSatisfy {
            !$0.properties.isBidiControl && (!CharacterSet.controlCharacters.contains($0) || (action == "insert" && $0 == "\n"))
        }
    }
}

package struct DeskResponse: Codable {
    package let text: String
    package let accepted: Bool
    package let verified: Bool
    package init(_ text: String, accepted: Bool = false, verified: Bool = false) {
        self.text = text
        self.accepted = accepted
        self.verified = verified
    }
}

package enum DeskError: Error { case unavailable, invalid, timeout, denied, cancelled, occupied }

package enum Wire {
    static let flags = SecCSFlags(rawValue: 0)
    package static func ensurePrivateDirectory(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        guard lstat(root.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFDIR else { throw DeskError.denied }
        if st.st_mode & 0o077 != 0 {
            guard chmod(root.path, 0o700) == 0,
                  lstat(root.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFDIR,
                  st.st_mode & 0o077 == 0 else { throw DeskError.denied }
        }
    }
    static func endpoint(probe: Int32?) throws -> String {
        if let probe {
            // An isolated launch must never claim or delete the live app's endpoint.
            return FileManager.default.temporaryDirectory.appendingPathComponent("voice-check-\(probe).sock").path
        }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DesktopVoice", isDirectory: true)
        try ensurePrivateDirectory(root)
        return root.appendingPathComponent("desktop.sock").path
    }
    static func address(_ path: String, _ run: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw DeskError.invalid }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { dest in
            bytes.withUnsafeBytes { dest.copyMemory(from: $0) }
        }
        return withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { run($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
    static func socket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DeskError.unavailable }
        configure(fd)
        return fd
    }
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    /// Match the running peer to the executable in this very bundle.
    /// Comparing the loaded code directory hash also rejects a stale build.
    package static func verify(_ fd: Int32, expected: URL) throws {
        var uid: uid_t = 0, gid: gid_t = 0
        var token = audit_token_t()
        var n = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &n) == 0,
              Int(n) == MemoryLayout<audit_token_t>.size else { throw DeskError.denied }
        var guest: SecCode?, onDisk: SecStaticCode?, loaded: SecStaticCode?
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        let attr = [kSecGuestAttributeAudit as String: tokenData as CFData] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attr, flags, &guest) == errSecSuccess, let guest,
              SecCodeCheckValidity(guest, flags, nil) == errSecSuccess,
              SecCodeCopyStaticCode(guest, flags, &loaded) == errSecSuccess, let loaded,
              SecStaticCodeCreateWithPath(expected as CFURL, flags, &onDisk) == errSecSuccess, let onDisk else { throw DeskError.denied }
        func info(_ code: SecStaticCode) -> (String, Data)? {
            var value: CFDictionary?
            guard SecCodeCopySigningInformation(code, flags, &value) == errSecSuccess, let map = value as? [String: Any],
                  let url = map[kSecCodeInfoMainExecutable as String] as? URL, let hash = map[kSecCodeInfoUnique as String] as? Data,
                  !hash.isEmpty else { return nil }
            return (url.resolvingSymlinksInPath().path, hash)
        }
        guard let a = info(loaded), let b = info(onDisk), a.0 == expected.resolvingSymlinksInPath().path,
              a.1 == b.1 else { throw DeskError.denied }
    }
    package static func send<T: Encodable>(_ message: T, to fd: Int32, seconds: Double = 3) throws {
        let data = try JSONEncoder().encode(message) + [10]
        guard data.count <= 32_768 else { throw DeskError.invalid }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        try data.withUnsafeBytes { bytes in
            var at = 0
            while at < data.count {
                let sent = Darwin.send(fd, bytes.baseAddress!.advanced(by: at), data.count - at, MSG_DONTWAIT)
                if sent > 0 { at += sent; continue }
                if sent < 0 && errno == EINTR { continue }
                if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    guard remaining > 0 else { throw DeskError.timeout }
                    var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let status = poll(&item, 1, Int32(min(remaining * 1000, 120)))
                    if status >= 0 || errno == EINTR { continue }
                }
                throw DeskError.unavailable
            }
        }
    }
    package static func read<T: Decodable>(_ type: T.Type, from fd: Int32, seconds: Double, cancelled: () -> Bool = { false }) throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while ProcessInfo.processInfo.systemUptime < deadline {
            if cancelled() { throw DeskError.cancelled }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let status = poll(&item, 1, 120)
            if status == 0 || status < 0 && errno == EINTR { continue }
            guard status > 0 else { throw DeskError.unavailable }
            let received = Darwin.recv(fd, &buf, buf.count, MSG_DONTWAIT)
            if received < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            guard received > 0, data.count + received <= 32_768 else { throw DeskError.invalid }
            data.append(contentsOf: buf.prefix(received))
            if let i = data.firstIndex(of: 10) {
                guard i == data.endIndex - 1 else { throw DeskError.invalid }
                return try JSONDecoder().decode(type, from: data[..<i])
            }
        }
        throw DeskError.timeout
    }
}

package enum DeskClient {
    package static func call(_ request: DeskRequest, probe: Int32? = nil,
                             cancelled: () -> Bool = { false }) throws -> DeskResponse {
        guard request.valid, let executable = Bundle.main.executableURL else { throw DeskError.invalid }
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        guard let app = Bundle(url: contents.deletingLastPathComponent())?.executableURL,
              app.deletingLastPathComponent().standardizedFileURL == contents.appendingPathComponent("MacOS", isDirectory: true).standardizedFileURL
        else { throw DeskError.invalid }
        let path = try Wire.endpoint(probe: probe)
        let fd = try Wire.socket()
        defer { close(fd) }
        guard try Wire.address(path, { Darwin.connect(fd, $0, $1) }) == 0 else { throw DeskError.unavailable }
        try Wire.verify(fd, expected: app)
        try Wire.send(request, to: fd)
        return try Wire.read(DeskResponse.self, from: fd, seconds: request.action == "status" ? 5 : 210, cancelled: cancelled)
    }
}

package final class DeskTicket: @unchecked Sendable {
    package init() {}
    private let lock = NSLock()
    private var finished = false
    private var answer: DeskResponse?
    package var open: Bool { lock.withLock { !finished } }
    package var response: DeskResponse? { lock.withLock { answer } }
    package func resolve(_ result: DeskResponse) {
        lock.withLock {
            if finished { return }
            finished = true
            answer = result
        }
    }
    fileprivate func wait(_ fd: Int32) -> DeskResponse? {
        let until = ProcessInfo.processInfo.systemUptime + 205
        while ProcessInfo.processInfo.systemUptime < until {
            if let result = lock.withLock({ answer }) { return result }
            var fds = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&fds, 1, 100)
            if result != 0 && !(result < 0 && errno == EINTR) { break }
        }
        lock.withLock { finished = true }
        return nil
    }
}

package final class DeskListener: @unchecked Sendable {
    package typealias Handler = @MainActor (DeskRequest, DeskTicket) -> Void
    private let source: DispatchSourceRead
    private let path: String
    private let fd: Int32
    private let queue = DispatchQueue(label: "mac.voice.requests", qos: .userInitiated)
    private let permits = DispatchSemaphore(value: 6)
    private let helper: URL
    private let handler: Handler
    private let disconnect: @MainActor (DeskTicket) -> Void
    package init(probe: Int32? = nil, handler: @escaping Handler,
                 disconnected: @escaping @MainActor (DeskTicket) -> Void) throws {
        self.handler = handler
        self.disconnect = disconnected
        self.helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/desktop-mcp")
        let path = try Wire.endpoint(probe: probe)
        self.path = path
        let socket = try Wire.socket()
        self.fd = socket
        do {
            var st = stat()
            if lstat(path, &st) == 0 {
                guard st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFSOCK else { throw DeskError.denied }
                let test = try Wire.socket()
                defer { close(test) }
                guard try Wire.address(path, { Darwin.connect(test, $0, $1) }) != 0, errno == ECONNREFUSED else {
                    throw DeskError.occupied
                }
                guard unlink(path) == 0 else { throw DeskError.denied }
            }
            guard try Wire.address(path, { Darwin.bind(socket, $0, $1) }) == 0,
                  chmod(path, 0o600) == 0, Darwin.listen(socket, 6) == 0 else { throw DeskError.unavailable }
            _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
        } catch { close(socket); throw error }
        source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        source.setEventHandler { [weak self] in self?.accept() }
        source.setCancelHandler { close(socket) }
        source.resume()
    }
    private func accept() {
        let connection = Darwin.accept(fd, nil, nil)
        guard connection >= 0 else { return }
        guard permits.wait(timeout: .now()) == .success else { close(connection); return }
        Wire.configure(connection)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { close(connection); permits.signal() }
            do {
                try Wire.verify(connection, expected: helper)
                let request = try Wire.read(DeskRequest.self, from: connection, seconds: 3)
                guard request.valid else { throw DeskError.invalid }
                let ticket = DeskTicket()
                DispatchQueue.main.async { [handler] in if ticket.open { handler(request, ticket) } }
                if let result = ticket.wait(connection) { try Wire.send(result, to: connection) }
                else { DispatchQueue.main.async { [disconnect] in disconnect(ticket) } }
            } catch { return }
        }
    }
    package func stop() {
        if !source.isCancelled {
            source.cancel()
            _ = unlink(path)
        }
    }
    deinit { stop() }
}

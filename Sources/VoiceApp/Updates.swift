import AppKit

/// Sparkle runs as a separate, unprivileged child so the locally signed
/// voice process retains hardened runtime and library validation.
@MainActor final class Updates {
    private let model: MacModel
    private let defaults: UserDefaults
    private var process: Process?
    private var input: Pipe?
    private var pending: Task<Void, Never>?
    private var waitingForIdle = false
    private(set) var status = ""
    var beta: Bool {
        get { defaults.bool(forKey: "CeramicBeta") }
        set { defaults.set(newValue, forKey: "CeramicBeta"); configure() }
    }
    var daily: Bool {
        get { !defaults.bool(forKey: "CeramicDisableChecks") }
        set { defaults.set(!newValue, forKey: "CeramicDisableChecks"); configure() }
    }
    var automatic: Bool {
        get { daily && defaults.bool(forKey: "CeramicInstallIdle") }
        set { defaults.set(newValue, forKey: "CeramicInstallIdle"); configure() }
    }
    init(_ model: MacModel, defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
    }
    static func disableSigPipe(_ handle: FileHandle) {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
    func start() {
        guard process == nil, !model.isolated else { return }
        let child = Process(), commands = Pipe(), events = Pipe()
        Self.disableSigPipe(commands.fileHandleForWriting)
        child.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CeramicUpdater")
        child.standardInput = commands
        child.standardOutput = events
        do { try child.run() }
        catch { status = "Updater unavailable"; return }
        process = child
        input = commands
        configure()
        Task { [weak self] in
            do {
                for try await event in events.fileHandleForReading.bytes.lines {
                    guard let self, self.process === child else { return }
                    self.handle(event)
                }
            } catch {}
            if let self, self.process === child {
                self.stop()
                self.status = "Updater unavailable · Retry"
            }
        }
    }
    func stop() {
        pending?.cancel()
        pending = nil
        waitingForIdle = false
        model.restartingForUpdate = false
        try? input?.fileHandleForWriting.close()
        input = nil
        process = nil
    }
    private func send(_ command: String) {
        guard let input else { return }
        do { try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8)) }
        catch { stop(); status = "Updater unavailable · Retry" }
    }
    private func configure() {
        if !automatic && waitingForIdle {
            pending?.cancel()
            pending = nil
            waitingForIdle = false
            if status == "Waiting for Ceramic to be idle" { status = "" }
        }
        send("settings \(beta ? 1 : 0) \(automatic ? 1 : 0) \(daily ? 1 : 0)")
    }
    func check() {
        start()
        if process != nil { send("check") }
    }
    func handle(_ event: String) {
        switch event {
        case "ready": status = ""
        case "feed": status = "Checked for updates"
        case "available": status = "Update available"
        case "error":
            pending?.cancel()
            pending = nil
            waitingForIdle = false
            model.restartingForUpdate = false
            status = "Update failed · Check again"
        case "idle", "restart":
            pending?.cancel()
            waitingForIdle = event == "idle"
            status = "Waiting for Ceramic to be idle"
            pending = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let unattended = event == "idle"
                    let quiet = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) >= 60 &&
                        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) >= 60
                    if self.model.canRestartForUpdate && (!unattended || (self.automatic && quiet && !NSApp.isActive)) {
                        self.waitingForIdle = false
                        self.model.restartingForUpdate = true
                        self.status = "Installing update…"
                        self.send("install")
                        do { try await Task.sleep(for: .seconds(60)) } catch { return }
                        self.model.restartingForUpdate = false
                        self.status = "Check for updates again"
                        return
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        default: break
        }
    }
}

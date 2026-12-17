import AppKit
import Foundation

final class Dexter: @unchecked Sendable {
    enum State: String { case ready = "Ready", loading = "Loading…", warm = "Warm", missing = "Missing files", failed = "Check model" }
    let assets: Assets
    let idleSeconds: Double
    private let queue = DispatchQueue(label: "mac.voice.point", qos: .userInitiated)
    private var worker: PrivateProcess?
    private var idle: DispatchWorkItem?
    private var generation = 0
    var onState: (@MainActor (State) -> Void)?
    init(assets: Assets = .bundled, idleSeconds: Double = 180) { self.assets = assets; self.idleSeconds = idleSeconds }

    private func status(_ state: State) {
        DispatchQueue.main.async { [weak self] in self?.onState?(state) }
    }
    private func prepare(_ stop: StopToken) throws -> PrivateProcess {
        idle?.cancel()
        guard assets.hasDexter else { status(.missing); throw MacIssue("Dexter’s local files are missing.") }
        if let worker, worker.running { return worker }
        status(.loading)
        var env = ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(),
                   "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        env["HF_HOME"] = NSTemporaryDirectory() + "/voice-offline"
        let next = try PrivateProcess(assets.python.path, ["-B", "-I", "-u", assets.worker.path, assets.visionWeights.path],
                                      directory: assets.dexter, env: env, label: "Dexter")
        guard try next.line(until: Timebase.now + 90, stop: stop)["ready"] as? Bool == true else {
            next.close()
            throw MacIssue("Dexter couldn’t load its checkpoint.")
        }
        self.worker = next
        status(.warm)
        return next
    }
    private func reset() {
        generation += 1
        idle?.cancel()
        idle = nil
        worker?.close()
        worker = nil
        status(assets.hasDexter ? .ready : .missing)
    }
    private func scheduleIdle() {
        generation += 1
        let id = generation
        let expiry = DispatchWorkItem { [weak self] in
            if let self, id == self.generation { self.reset() }
        }
        idle = expiry
        queue.asyncAfter(deadline: .now() + idleSeconds, execute: expiry)
    }
    func unload() { queue.async { [weak self] in self?.reset() } }
    func livePID() async -> Int32? { try? await queue.work { _ in self.worker?.pid } }
    func warm() async throws {
        try await queue.work { stop in
            do {
                _ = try self.prepare(stop)
                self.scheduleIdle()
            } catch {
                self.reset()
                if !(error is CancellationError) { self.status(.failed) }
                throw error
            }
        }
    }
    func locate(label: String, in frame: VisualFrame) async throws -> CGPoint? {
        try await locate("Click the \(label).", jpeg: frame.jpeg(), width: frame.width, height: frame.height)
    }
    func locate(_ prompt: String, jpeg: Data, width: Int, height: Int) async throws -> CGPoint? {
        guard (1...512).contains(prompt.count), !jpeg.isEmpty, jpeg.count < 11_000_000,
              width > 1, height > 1 else { throw MacIssue("Invalid image or pointer instruction.") }
        return try await queue.work { stop -> CGPoint? in
            do {
                let worker = try self.prepare(stop)
                let deadline = Timebase.now + 18
                try worker.write(["jpeg": jpeg.base64EncodedString(), "instruction": prompt], until: deadline, stop: stop)
                let response = try worker.line(until: deadline, stop: stop)
                self.scheduleIdle()
                if ["unavailable", "outside", "unexpected gesture", "invalid", "no target"].contains(response.string("error")) {
                    return nil
                }
                guard let x = response["x"] as? Int, let y = response["y"] as? Int,
                      (0..<width).contains(x), (0..<height).contains(y) else {
                    throw MacIssue("Dexter did not return a valid point.")
                }
                return CGPoint(x: x, y: y)
            } catch {
                self.reset()
                if !(error is CancellationError) { self.status(.failed) }
                throw error
            }
        }
    }
}

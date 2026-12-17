import Foundation
import CryptoKit

struct ModelFile: Decodable, Sendable {
    let path: String
    let size: Int64
    let sha: String
    let url: URL

    var visual: Bool { path.hasPrefix("Deixis/") }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func verify(_ file: URL) throws -> Bool {
        guard (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(size) else { return false }
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var hash = SHA256()
        while let data = try stream.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == sha
    }

    func install(in folder: URL) async throws {
        guard url.scheme == "https", url.host == "huggingface.co", !path.hasPrefix("/"),
              !path.split(separator: "/").contains("..") else { throw MacIssue("Invalid model location.") }
        let file = folder.appendingPathComponent(path)
        if try verify(file) { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let (tmp, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
              try verify(tmp) else { throw MacIssue("Model verification failed. Please retry.") }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: tmp)
        } else { try FileManager.default.moveItem(at: tmp, to: file) }
    }
}

extension Assets {
    static let manifest = Bundle.main.url(forResource: "Models", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
    static let files = manifest.flatMap { try? JSONDecoder().decode([ModelFile].self, from: $0) } ?? []
    static let store = manifest.map {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopVoice/Models/" + ModelFile.digest($0).prefix(16))
    }
    var modelRoot: URL { root == Assets.bundled.root ? Self.store ?? root : root }
    // Never mix two copies of a model. Fall back to the checked download
    // directory only for a package without a complete embedded speech set.
    private static let embeddedVoice = completeGroup(at: bundled.root, visual: false)
    var speechRoot: URL { root != Self.bundled.root || Self.embeddedVoice ? root : modelRoot }
    var visionWeights: URL { modelRoot.appendingPathComponent("Deixis/weights") }
    func complete(visual: Bool) -> Bool {
        guard modelRoot != root else { return true }
        if !visual && Self.embeddedVoice { return true }
        return Self.completeGroup(at: modelRoot, visual: visual)
    }
    /// Dexter was replaced by Deixis and can no longer be used. Once Deixis is
    /// installed, remove only Dexter's folder from earlier model inventories.
    static func removeReplacedModel(store: URL) {
        let files = FileManager.default
        let folders = (try? files.contentsOfDirectory(at: store.deletingLastPathComponent(),
                                                      includingPropertiesForKeys: nil)) ?? []
        func isFolder(_ url: URL) -> Bool {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
        for folder in folders where folder.lastPathComponent != store.lastPathComponent
            && folder.lastPathComponent.matches("^[0-9a-f]{16}$") != nil && isFolder(folder) {
            let old = folder.appendingPathComponent("Dexter", isDirectory: true)
            guard isFolder(old) else { continue }
            try? files.removeItem(at: old)
            // Speech files from an older version can share this folder.
            if (try? files.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? files.removeItem(at: folder) }
        }
    }
    func removeReplacedModel() {
        guard root == Self.bundled.root, let store = Self.store, hasDeixis else { return }
        DispatchQueue.global(qos: .utility).async { Self.removeReplacedModel(store: store) }
    }
    private static func completeGroup(at modelRoot: URL, visual: Bool) -> Bool {
        let group = Self.files.filter { $0.visual == visual }
        return !group.isEmpty && group.allSatisfy { item in
            let file = modelRoot.appendingPathComponent(item.path)
            return (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(item.size)
        }
    }
}

extension MacModel {
    func downloadModels(visual: Bool) {
        guard !visual || Assets.supportsDeixis else { downloadStatus = "Deixis requires macOS 27."; return }
        guard !isolated, !busy, mode == nil, modelDownload == nil, let store = Assets.store else { return }
        let files = Assets.files.filter { $0.visual == visual }
        modelDownload = Task {
            defer { modelDownload = nil }
            do {
                for (index, item) in files.enumerated() {
                    try Task.checkCancellation()
                    downloadStatus = "Downloading \(visual ? "vision" : "speech") file \(index + 1) of \(files.count)…"
                    try await item.install(in: store)
                }
                guard assets.complete(visual: visual) else { throw MacIssue("Some model files are missing.") }
                if visual {
                    deixisState = .ready
                    assets.removeReplacedModel()
                }
                downloadStatus = visual ? "Vision is ready." : "Speech is ready."
            } catch {
                downloadStatus = Task.isCancelled ? "Download stopped. Retry to resume." : error.localizedDescription
            }
        }
    }
}

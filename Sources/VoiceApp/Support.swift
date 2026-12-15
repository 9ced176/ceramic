import Foundation

struct MacIssue: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var utterance: String {
        trimmed.trimmingCharacters(in: CharacterSet(charactersIn: " .?!…")).trimmed
    }
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    func matches(_ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            guard let range = Range(match.range(at: index), in: self) else { return "" }
            return String(self[range]).trimmed
        }
    }
    func replacing(_ pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return self }
        return regex.stringByReplacingMatches(in: self, range: NSRange(startIndex..., in: self), withTemplate: template)
    }
    /// Keep layout and wording in a preview, but never allow invisible direction overrides.
    var displaySafe: String {
        String(unicodeScalars.filter { value in
            !value.properties.isBidiControl && (!CharacterSet.controlCharacters.contains(value) || value == "\n" || value == "\t")
        })
    }
    func abbreviated(_ count: Int) -> String { self.count <= count ? self : String(prefix(count)) + "…" }
}

struct Assets: Sendable {
    let root: URL
    static let bundled = Assets(root: (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
        .appendingPathComponent("Assets", isDirectory: true))
    var voice: URL { speechRoot.appendingPathComponent("ultra", isDirectory: true) }
    var vad: URL { speechRoot.appendingPathComponent("vad/silero-vad-unified-256ms-v6.2.1.mlmodelc", isDirectory: true) }
    var dexter: URL { root.appendingPathComponent("Dexter", isDirectory: true) }
    var python: URL { dexter.appendingPathComponent("bin/python3.13") }
    var worker: URL { dexter.appendingPathComponent("point.py") }
    var testPanel: URL { root.appendingPathComponent("Controls.png") }
    var hasVoice: Bool {
        complete(visual: false) && [vad, voice.appendingPathComponent("Encoder.mlmodelc"), voice.appendingPathComponent("Decoder.mlmodelc"),
         voice.appendingPathComponent("JointDecisionv3.mlmodelc"), voice.appendingPathComponent("Preprocessor.mlmodelc")]
            .allSatisfy { FileManager.default.isReadableFile(atPath: $0.appendingPathComponent("weights/weight.bin").path) }
            && FileManager.default.isReadableFile(atPath: voice.appendingPathComponent("parakeet_v3_vocab.json").path)
    }
    // Bundled MLX and Metal wheels are built for macOS 27.
    static var supportsDexter: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 }
    var hasDexter: Bool {
        Self.supportsDexter && FileManager.default.isExecutableFile(atPath: python.path) &&
        FileManager.default.isReadableFile(atPath: worker.path) &&
        FileManager.default.isReadableFile(atPath: visionWeights.appendingPathComponent("pretrained_model/model.safetensors").path) && complete(visual: true)
    }
}

typealias Object = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func string(_ field: String) -> String { self[field] as? String ?? "" }
    func object(_ field: String) -> Object { self[field] as? Object ?? [:] }
    func rows(_ field: String) -> [Object] { self[field] as? [Object] ?? [] }
    func strings(_ field: String) -> [String] { self[field] as? [String] ?? [] }
    func json() throws -> Data { try JSONSerialization.data(withJSONObject: self, options: [.sortedKeys, .withoutEscapingSlashes]) }
    static func decode(_ data: Data) throws -> Object {
        guard let decoded = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw MacIssue("The app returned an unexpected response.")
        }
        return decoded
    }
}

enum Timebase {
    static var now: Double { ProcessInfo.processInfo.systemUptime }
}

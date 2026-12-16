import AppKit
import AVFoundation

struct Preferences: Codable, Equatable {
    var enabled = true
    var keys = Bindings()
    var policy = ControlPolicy()
    var vocabulary = Vocabulary.defaults
    // Missing keys preserve compatibility with existing installations.
    var adaptSpelling: Bool?
    var corrections: [String]?
    var adapts: Bool { adaptSpelling ?? true }

    mutating func remember(_ spelling: String) {
        guard adapts, SpellingEdit.isWord(spelling) else { return }
        let key = spelling.folded
        guard !Vocabulary(vocabulary).entries.contains(where: {
            $0.heard.folded == key || $0.spelling.folded == key
        }) else { return }
        let remaining = (corrections ?? []).filter { $0.folded != key }
        corrections = Array(([spelling] + remaining).prefix(64))
    }
    var polish = true
    var punctuation = true
    var speak = true
    var listenForAnswers: Bool?
    var spokenAnswers: Bool {
        get { listenForAnswers ?? true }
        set { listenForAnswers = newValue }
    }
    var voice = ""
    var externalControl = true
    var introduced = false
    static let key = "preferences.v1"
    static func read(_ storage: UserDefaults?) -> Self {
        guard let data = storage?.data(forKey: key), var value = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        if !value.keys.valid { value.keys = Bindings() }
        if !value.policy.planner { value.policy.cloudVision = false }
        return value
    }
    func save(_ storage: UserDefaults?) {
        if let data = try? JSONEncoder().encode(self) { storage?.set(data, forKey: Self.key) }
    }
    func dictation(using apps: [String]) -> DictationFormat {
        let hints = adapts ? Vocabulary(vocabulary, learned: corrections ?? [], applications: apps) : Vocabulary(vocabulary)
        return DictationFormat(vocabulary: hints, polish: polish, spokenPunctuation: punctuation)
    }
}

enum Access: String, CaseIterable, Identifiable {
    case mic = "Microphone", accessibility = "Accessibility", keys = "Input Monitoring", screen = "Screen Recording"
    var id: Self { self }
    var pane: String {
        switch self {
        case .mic: "Privacy_Microphone"
        case .accessibility: "Privacy_Accessibility"
        case .keys: "Privacy_ListenEvent"
        case .screen: "Privacy_ScreenCapture"
        }
    }
    var icon: String {
        switch self {
        case .mic: "mic"
        case .accessibility: "accessibility"
        case .keys: "keyboard"
        case .screen: "macwindow"
        }
    }
    var detail: String {
        switch self {
        case .mic: "Listen while a voice mode is on."
        case .accessibility: "Allow \(AppIdentity.name) to control this Mac."
        case .keys: "Listen for shortcuts and the emergency stop."
        case .screen: "Optional for finding controls with Dexter."
        }
    }
}

struct AccessState: Equatable {
    var mic = false
    var accessibility = false
    var keys = false
    var screen = false
    var ready: Bool { mic && accessibility && keys }
    func granted(_ permission: Access) -> Bool {
        switch permission {
        case .mic: mic
        case .accessibility: accessibility
        case .keys: keys
        case .screen: screen
        }
    }
}

/// Side-effecting services injected at the boundaries. The diagnostic launch
/// never needs to sample the active desktop or connect to an input device.
@MainActor
struct VoiceIO {
    var focus: () -> FocusSnapshot
    var protected: () -> Bool
    var start: () throws -> AsyncStream<MicInput.Packet>
    var stop: () -> Void
    var insert: (FocusSnapshot, String) async throws -> FocusSnapshot.Result
    var copyLocally: (String) -> Bool = { _ in false }
    static func live() -> Self {
        let mic = MicInput()
        return Self(focus: { .current(prepareElectron: true) }, protected: { FocusSnapshot.isProtectedNow() },
                    start: { try mic.start() }, stop: { mic.stop() }, insert: { try await $0.insert($1, localDictation: true) },
                    copyLocally: { text in
                        let board = NSPasteboard.general
                        board.prepareForNewContents(with: .currentHostOnly)
                        return board.setString(text, forType: .string)
                    })
    }
    static var isolated: Self {
        Self(focus: { .init(kind: .unknown) }, protected: { true },
             start: { throw MacIssue("Microphone disabled in this check.") }, stop: {}, insert: { _, _ in .unsupported })
    }
}

@MainActor
final class SignalLevel: ObservableObject {
    @Published var value: Double = 0
    private var last: Double = 0
    func feed(_ chunk: [Float]) {
        let now = Timebase.now
        guard now - last > 0.045, !chunk.isEmpty else { return }
        last = now
        let rms = sqrt(Double(chunk.reduce(Float(0)) { $0 + $1 * $1 }) / Double(chunk.count))
        value = min(1, max(value * 0.64, pow(min(1, rms * 9), 0.63)))
    }
}

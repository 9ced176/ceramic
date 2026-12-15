import AVFoundation
import FluidAudio
import Foundation

/// Grow a recording in bounded pieces. Long holds settle the previous part
/// at a pause. A preview never writes to an editor or becomes a final result.
struct Recording {
    static let rate = 16_000
    static let maximum = rate * 60 * 45
    private var buffer: [Float] = []
    private(set) var sampleCount = 0
    private var nextLook = rate * 3
    private var nextBreak = rate * 50
    private var pieces: [String] = []
    private var reuse = BatchWindowReuseContext(maximumEntries: 24)
    var elapsed: Double { Double(sampleCount) / Double(Self.rate) }
    var full: Bool { sampleCount >= Self.maximum }

    /// RMS in 20 ms bins. Cut only inside a quiet interval, long after the
    /// beginning of a part and with a little recorded silence on each side.
    static func breakPoint(in pcm: [Float], forced: Bool = false) -> Int? {
        let window = rate / 50, tail = pcm.count - window
        let lower = max(0, tail - rate * (forced ? 12 : 3))
        guard tail - lower >= rate / 2 else { return nil }
        var quiet = 0
        var lowest = Float.infinity, best = tail
        for i in stride(from: tail, through: lower, by: -window) {
            let energy = pcm[i..<(i + window)].reduce(Float(0)) { $0 + $1 * $1 } / Float(window)
            if energy < lowest { lowest = energy; best = i + window / 2 }
            quiet = energy < 0.000035 ? quiet + 1 : 0
            if quiet >= 21 { return i + 10 * window }
        }
        return forced ? best : nil
    }
    mutating func append(_ samples: [Float], speech: LocalSpeech, format: DictationFormat, writing: Bool) async throws -> String? {
        buffer.append(contentsOf: samples)
        sampleCount += samples.count
        guard writing else { return nil }
        if buffer.count >= nextBreak {
            nextBreak += Self.rate
            if let split = Self.breakPoint(in: buffer, forced: buffer.count > Self.rate * 155) {
                let result = try await speech.transcribe(Array(buffer[..<split]), vocabulary: format.vocabulary,
                                                         punctuation: format.spokenPunctuation, reuse: reuse)
                if !result.text.isEmpty { pieces.append(result.text) }
                buffer.removeFirst(split)
                reuse = BatchWindowReuseContext(maximumEntries: 24)
                nextLook = Self.rate * 3
                nextBreak = Self.rate * 50
                return String(pieces.last?.suffix(94) ?? "")
            }
        }
        if buffer.count >= nextLook {
            nextLook += Self.rate * (buffer.count < Self.rate * 18 ? 5 : 10)
            let preview = try await speech.transcribe(buffer, vocabulary: format.vocabulary,
                                                      punctuation: format.spokenPunctuation, reuse: reuse)
            return String(preview.text.suffix(94))
        }
        return nil
    }

    func finish(speech: LocalSpeech, format: DictationFormat, writing: Bool) async throws -> LocalSpeech.Transcript {
        let final = try await speech.transcribe(buffer, vocabulary: writing ? format.vocabulary : Vocabulary(),
                                                punctuation: writing && format.spokenPunctuation, reuse: reuse)
        guard writing else { return final }
        let raw = (pieces + [final.text]).filter { !$0.isEmpty }.joined(separator: " ")
        return .init(text: format.format(raw), confidence: final.confidence)
    }
}

/// Don't treat the system voice, or a command embedded in an email read
/// aloud, as new input. A person can interrupt a reply with “stop” or
/// “cancel”. A fresh utterance is required for all other commands.
struct EchoGate {
    static let tail = 0.55
    static let onsetLookback = 0.256
    private var talkingSince: Double?
    private var mutedThrough: Double = -.infinity
    mutating func start(at t: Double) { talkingSince = t }
    mutating func finish(at t: Double) {
        guard talkingSince != nil else { return }
        talkingSince = nil
        mutedThrough = t + Self.tail
    }
    func overlaps(_ time: Double) -> Bool { talkingSince != nil || time <= mutedThrough }
    static func accept(_ text: String, overlapped: Bool) -> Bool {
        !overlapped || Language.cancel(text) || Language.stop(text)
    }
}

/// Use an installed macOS synthesis voice. Speech ends immediately on
/// cancellation. A delayed delegate callback must belong to this utterance.
@MainActor
final class SpokenReply: NSObject, AVSpeechSynthesizerDelegate {
    private var synth: AVSpeechSynthesizer?
    private var active: AVSpeechUtterance?
    private var ready: Task<Void, Never>?
    private var gate = EchoGate()
    var onChange: (Bool) -> Void = { _ in }
    var speaking: Bool { active != nil }
    func overlaps(_ time: Double) -> Bool { gate.overlaps(time) }

    static var installed: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.hasPrefix("en-") && !$0.voiceTraits.contains(.isPersonalVoice) &&
                !$0.voiceTraits.contains(.isNoveltyVoice) && $0.identifier.hasPrefix("com.apple.")
        }.sorted { a, b in
            if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
            if a.language != b.language { return a.language == "en-US" || (b.language != "en-US" && a.language < b.language) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    static func utterance(_ text: String, voice: String) -> AVSpeechUtterance? {
        guard !text.trimmed.isEmpty else { return nil }
        let voices = installed
        guard let selection = voices.first(where: { $0.identifier == voice }) ??
                voices.first(where: { $0.language == "en-US" }) ?? voices.first else { return nil }
        let line = AVSpeechUtterance(string: text.displaySafe.abbreviated(2200))
        line.voice = selection
        line.rate = 0.53
        return line
    }
    func play(_ text: String, voice: String) {
        cancel()
        guard let line = Self.utterance(text, voice: voice) else { return }
        if synth == nil { synth = AVSpeechSynthesizer(); synth?.delegate = self }
        active = line
        gate.start(at: Timebase.now)
        onChange(true)
        synth?.speak(line)
    }
    func cancel() {
        ready?.cancel()
        ready = nil
        guard active != nil else { onChange(false); return }
        active = nil
        gate.finish(at: Timebase.now)
        synth?.stopSpeaking(at: .immediate)
        onChange(false)
    }
    private func finish(_ item: AVSpeechUtterance) {
        guard item === active else { return }
        active = nil
        gate.finish(at: Timebase.now)
        // Keep the orb in its speaking state until the microphone can actually
        // accept a new turn. Otherwise the first answer can be lost to echo.
        ready = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(EchoGate.tail + EchoGate.onsetLookback)) } catch { return }
            guard let self, self.active == nil else { return }
            self.ready = nil
            self.onChange(false)
        }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in self?.finish(utterance) }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in self?.finish(utterance) }
    }
}

import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// There is intentionally no network or command interface in this type.
/// Even FluidAudio's convenience "load" API can fetch missing files. Construct
/// the models explicitly so a missing asset is a local, recoverable error.
actor LocalSpeech {
    let assets: Assets
    private var recognizer: AsrManager?
    private var detector: VadManager?
    private var activeVocabulary: [String] = []
    private var releaseTask: Task<Void, Never>?
    private var decoding = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(assets: Assets = .bundled) { self.assets = assets }

    private func load(_ url: URL, _ units: MLComputeUnits) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try MLModel(contentsOf: url, configuration: configuration)
    }
    func voiceDetector() throws -> VadManager {
        if let detector { return detector }
        guard assets.hasVoice else { throw MacIssue("Download speech in Settings → Models.") }
        let model = try load(assets.vad, .cpuOnly)
        let detector = VadManager(config: VadConfig(defaultThreshold: 0.60, computeUnits: .cpuOnly), vadModel: model)
        self.detector = detector
        return detector
    }

    func warm() throws {
        postponeRelease()
        guard recognizer == nil else { return }
        guard assets.hasVoice else { throw MacIssue("Download speech in Settings → Models.") }
        let directory = assets.voice
        let vocabulary = try JSONDecoder().decode([Int: String].self,
            from: Data(contentsOf: directory.appendingPathComponent("parakeet_v3_vocab.json")))
        guard vocabulary.count >= 8192 else { throw MacIssue("The local vocabulary is incomplete.") }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let models = try AsrModels(
            encoder: load(directory.appendingPathComponent("Encoder.mlmodelc"), .cpuAndNeuralEngine),
            preprocessor: load(directory.appendingPathComponent("Preprocessor.mlmodelc"), .cpuOnly),
            decoder: load(directory.appendingPathComponent("Decoder.mlmodelc"), .cpuAndNeuralEngine),
            joint: load(directory.appendingPathComponent("JointDecisionv3.mlmodelc"), .cpuAndNeuralEngine),
            configuration: configuration, vocabulary: vocabulary, version: .ultra)
        recognizer = AsrManager(models: models)
    }
    private func postponeRelease() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            await self?.unload()
        }
    }
    func unload() {
        guard !decoding else { postponeRelease(); return }
        recognizer = nil
        detector = nil
        activeVocabulary = []
        releaseTask?.cancel()
        releaseTask = nil
    }

    struct Transcript: Sendable {
        var text: String
        var confidence: Float
    }

    /// Only one decode can own this vocabulary and decoder at a time,
    /// including while another actor method is suspended on an await.
    func transcribe(_ samples: [Float], vocabulary: Vocabulary, punctuation: Bool = false,
                    reuse: BatchWindowReuseContext? = nil) async throws -> Transcript {
        guard samples.count >= 1_920, samples.contains(where: { abs($0) > 0.002 }) else {
            return Transcript(text: "", confidence: 0)
        }
        if decoding { await withCheckedContinuation { waiters.append($0) } }
        decoding = true
        defer {
            if waiters.isEmpty { decoding = false } else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        try warm()
        guard let recognizer else { throw MacIssue("Speech is unavailable.") }
        let terms = punctuation ? Array(Set(vocabulary.terms + DictationFormat.punctuationTerms)).sorted() : vocabulary.terms
        if terms != activeVocabulary {
            activeVocabulary = terms
            await recognizer.setCustomVocabulary(activeVocabulary.map { CustomVocabularyTerm(text: $0) })
        }
        var state = try TdtDecoderState(decoderLayers: AsrModelVersion.ultra.decoderLayers)
        let padded = samples.count < 8000 ? samples + [Float](repeating: 0, count: 8000 - samples.count) : samples
        let result = try await recognizer.transcribe(padded, decoderState: &state, reuse: reuse)
        try Task.checkCancellation()
        return Transcript(text: result.text.trimmed, confidence: result.confidence)
    }

    /// The first phoneme in "end" can be heard as "and" after a long
    /// silence. Repeat this tiny command with less surrounding silence.
    /// The second pass can only end listening. It can never reinterpret
    /// ordinary prose, confirm a review, or create a desktop action.
    func checkSessionEnd(_ original: Transcript, in samples: [Float]) async throws -> Transcript {
        guard original.confidence >= 0.6, Language.possibleSessionEnd(original.text), samples.count <= 64_000,
              let first = samples.firstIndex(where: { abs($0) > 0.002 }),
              let last = samples.lastIndex(where: { abs($0) > 0.002 }) else { return original }
        let start = max(0, first - 32)
        let end = min(samples.count, last + 3_200)
        guard start > 0 || end < samples.count else { return original }
        let check = try await transcribe(Array(samples[start..<end]), vocabulary: Vocabulary())
        guard check.confidence >= 0.65, Language.explicitEnd(check.text),
              check.text.utterance.folded.split(separator:" ").last == original.text.utterance.folded.split(separator:" ").last else {
            return original
        }
        return check
    }

    nonisolated static func samples(at url: URL) throws -> [Float] {
        try AudioConverter(resamplerQuality: .best).resampleAudioFile(url)
    }
}

/// Feed 16 kHz PCM in order. Retain only the leading quarter second until
/// speech starts, and end a turn after a real pause, not every quiet phoneme.
struct Endpointer {
    enum Output {
        case began
        case utterance([Float])
        case tooLong
    }
    private let model: VadManager
    private var state = VadStreamState.initial()
    private var buffer: [Float] = []
    private var lead: [Float] = []
    private var sentence: [Float] = []
    // Expose a bounded view of the current phrase for display only. Endpointing
    // and the final recognition pass always use the original samples.
    var phraseSamples: Int { sentence.count }
    var captionSamples: [Float] { Array(sentence.suffix(CaptionCadence.window)) }
    private var overlong = false
    private let limit = 16_000 * 90
    init(model: VadManager) { self.model = model }

    // Continuous prose can outlast the assistant command limit. Retain
    // every sample and keep the detector running across bounded decodes.
    mutating func takeLongPhrase() -> [Float]? {
        guard sentence.count >= 60 * Recording.rate else { return nil }
        let cut = Recording.breakPoint(in: sentence, forced: true) ?? sentence.count
        let part = Array(sentence.prefix(cut))
        sentence.removeFirst(cut)
        return part
    }
    func remainder() -> [Float] { sentence.isEmpty ? [] : sentence + buffer }

    mutating func feed(_ samples: [Float]) async throws -> [Output] {
        buffer.append(contentsOf: samples)
        var events: [Output] = []
        var index = 0
        while buffer.count - index >= VadManager.chunkSize {
            try Task.checkCancellation()
            let next = index + VadManager.chunkSize
            let chunk = Array(buffer[index..<next])
            index = next
            let response = try await model.processStreamingChunk(chunk, state: state,
                config: VadSegmentationConfig(minSilenceDuration: 0.49, speechPadding: 0.12))
            state = response.state
            if response.event?.kind == .speechStart {
                events.append(.began)
                sentence = lead
                lead = []
            }
            if state.triggered || response.event?.kind == .speechEnd {
                if !overlong { sentence.append(contentsOf: chunk) }
                if sentence.count > limit {
                    events.append(.tooLong)
                    overlong = true
                    sentence = []
                }
                if response.event?.kind == .speechEnd {
                    if !overlong { events.append(.utterance(sentence)) }
                    sentence = []
                    overlong = false
                }
            } else { lead = chunk }
        }
        buffer.removeFirst(index)
        return events
    }
}

/// The input tap owns one continuous resampler, so a buffer boundary at
/// 44.1/48 kHz does not cut out part of a word. No files or speech services.
final class MicResampler {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat
    init(_ format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw MacIssue("No microphone is available. Check Sound settings.")
        }
        self.target = target
        self.converter = converter
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter.downmix = true
    }
    func convert(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        guard buffer.format == converter.inputFormat else { return nil }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard status != .error, error == nil, let floats = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: floats[0], count: Int(output.frameLength)))
    }
}

final class CaptureHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    func failed() { lock.withLock { valid = false } }
    var intact: Bool { lock.withLock { valid } }
}

final class MicInput {
    enum Packet { case samples([Float], endingAt: Double = Timebase.now, health: CaptureHealth? = nil), unavailable }
    private var headset: BluetoothInput?
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<Packet>.Continuation?
    private var changed: NSObjectProtocol?

    func start() throws -> AsyncStream<Packet> {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw MacIssue("Allow Microphone in Settings first.")
        }
        stop()
        if let (device, uid) = try MicrophoneDevice.selectedHeadset() {
            let input = BluetoothInput(device: device)
            let stream = try input.start(uid: uid)
            headset = input
            return stream
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let converter = try MicResampler(format)
        let health = CaptureHealth()
        let (stream, sink) = AsyncStream<Packet>.makeStream(bufferingPolicy: .bufferingOldest(2048))
        continuation = sink
        self.engine = engine
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            let now = Timebase.now
            guard let pcm = converter.convert(buffer) else { health.failed(); sink.yield(.unavailable); sink.finish(); return }
            if !pcm.isEmpty, case .dropped = sink.yield(.samples(pcm, endingAt: now, health: health)) {
                // Dropping a negation could invert a command. Discard this
                // recording rather than silently splicing the audio.
                health.failed()
                sink.finish()
            }
        }
        do { try engine.start() } catch { stop(); throw MacIssue("Couldn’t start the microphone. Check Sound settings.") }
        changed = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                         queue: nil) { _ in health.failed(); sink.yield(.unavailable); sink.finish() }
        return stream
    }
    func stop() {
        headset?.stop()
        headset = nil
        if let changed { NotificationCenter.default.removeObserver(changed) }
        changed = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        continuation?.finish()
        continuation = nil
    }
    deinit { stop() }
}

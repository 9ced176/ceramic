import AppKit
import AVFoundation
import Foundation

/// Synthesize a fixed phrase into memory, never into the speakers. Confirm
/// the selected system voice produces usable samples and the echo gate
/// rejects that same utterance after a real offline decode.
final class FeedbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: MicResampler?
    private var samples = [Float]()
    private var finished = false
    private var error = false
    private func collect(_ buffer: AVAudioBuffer) {
        lock.withLock {
            guard !finished, let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else {
                finished = true
                return
            }
            if converter == nil { converter = try? MicResampler(buffer.format) }
            guard let chunk = converter?.convert(buffer), samples.count < 16_000 * 18 else {
                error = true; finished = true; return
            }
            samples.append(contentsOf: chunk)
        }
    }
    @MainActor static func check(_ speech: LocalSpeech) async throws {
        guard let line = SpokenReply.utterance("Please review the meeting schedule.", voice: ""),
              let voice = line.voice else { throw MacIssue("No local English voice is available.") }
        let probe = FeedbackProbe()
        let synth = AVSpeechSynthesizer()
        let start = Timebase.now
        synth.write(line) { buffer in probe.collect(buffer) }
        while Timebase.now - start < 20 && !probe.lock.withLock({ probe.finished }) {
            try await Task.sleep(for: .milliseconds(30))
        }
        let pcm = probe.lock.withLock { probe.finished && !probe.error ? probe.samples : [] }
        let elapsed = Timebase.now - start
        withExtendedLifetime(synth) {}
        guard pcm.count > 8_000 else { throw MacIssue("The local voice did not produce audio.") }
        let heard = try await speech.transcribe(pcm, vocabulary: Vocabulary())
        guard heard.text.folded.contains("meeting schedule"), !EchoGate.accept(heard.text, overlapped: true)
        else { throw MacIssue("The test reply was unclear or passed the echo gate.") }
        print(String(format: "Local voice %@ · %.2f seconds of speech in %.3f s · loopback and echo rejection verified",
                     voice.name, Double(pcm.count) / 16_000, elapsed))
    }
}

enum DexterProbe {
    /// The sole inputs are the bundled synthetic controls and an offscreen
    /// composite. No Screen Recording permission or event posting required.
    static func check(_ dexter: Dexter, full: Bool, log: (String) -> Void = { _ in }) async throws -> String {
        let fail = MacIssue("The sample panel is unavailable.")
        guard let image = NSBitmapImageRep(data: try Data(contentsOf: dexter.assets.testPanel))?.cgImage,
              image.width == 1280, image.height == 800 else { throw fail }
        let start = Timebase.now
        try await dexter.warm()
        log(String(format: "Dexter load %.3f s", Timebase.now - start))
        let initial = try jpeg(image)
        var durations: [Double] = []
        func test(_ instruction: String, data: Data, wide: Bool, expected: CGRect?) async throws {
            let t = Timebase.now
            let found = try await dexter.locate(instruction, jpeg: data, width: wide ? 3440 : 1280, height: wide ? 1440 : 800)
            let elapsed = Timebase.now - t
            durations.append(elapsed)
            let match = found.map { expected?.contains($0) == true } ?? (expected == nil)
            let location = found.map { "\(Int($0.x)),\(Int($0.y))" } ?? "no point"
            log(String(format: "%.3f s ", elapsed) + instruction + " → " + location + (match ? " ✓" : " ✗"))
            guard match else { throw MacIssue("Couldn’t verify \(instruction) on the sample panel.") }
        }
        try await test("Click the \"Preview\" button.", data: initial, wide: false, expected: CGRect(x: 278, y: 587, width: 122, height: 30))
        if full {
            guard let ctx = CGContext(data: nil, width: 3440, height: 1440, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw fail }
            ctx.setFillColor(red: 244 / 255, green: 246 / 255, blue: 249 / 255, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 3440, height: 1440))
            ctx.draw(image, in: CGRect(x: 1080, y: 320, width: 1280, height: 800))
            guard let wide = ctx.makeImage() else { throw fail }
            let wideData = try jpeg(wide)
            for (i, name) in ["Operating expenses", "Property photos", "Rent roll", "Tenant notes", "Cash flow"].enumerated() {
                try await test("Click the checkbox next to \"\(name)\".", data: wideData, wide: true,
                               expected: CGRect(x: 1364, y: 626 + i * 46, width: 15, height: 15))
            }
            try await test("Click the button labelled 'Foobar nowhere nonexistent'.", data: initial, wide: false, expected: nil)
        }
        let median = durations.sorted()[durations.count / 2]
        return (full ? "6 targets and 1 missing control verified" : "Sample button found") +
            " · \(Int((median * 1000).rounded())) ms"
    }
    private static func jpeg(_ image: CGImage) throws -> Data {
        guard let result = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.80])
        else { throw MacIssue("Couldn’t prepare the sample panel.") }
        return result
    }
}

enum IntegrationProbe {
    /// Never list addresses or open an actual conversation during a check.
    static func check(_ codex: Codex, t3: Bool, mail: Bool) async -> String {
        var results: [String] = []
        if t3 {
            do {
                let catalog = T3()
                let ok = try await catalog.connected()
                results.append(ok ? "T3 connected" : "T3 unavailable")
            } catch { results.append("T3 unavailable") }
        }
        if mail {
            do {
                let ok = try await codex.mail { api in
                    let id = UUID().uuidString.lowercased()
                    let payload = try api.call(.search, ["from": ["voice-\(id)@invalid.example"],
                                                         "subject_contains": "Mailbox connection test \(id)", "limit": 1])
                    guard let results = payload["threads"] as? [Object], results.isEmpty else { return false }
                    return (api as? CodexSession)?.hasMailTools == true
                }
                results.append(ok ? "Superhuman connected" : "Check Superhuman tools")
            } catch { results.append("Superhuman unavailable") }
        }
        return results.isEmpty ? "Both integrations are off." : results.joined(separator: " · ")
    }
}

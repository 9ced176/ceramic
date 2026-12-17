import CoreGraphics
import Foundation
import Testing
import Vision
@testable import VoiceApp

@Suite struct LabelReaderTests {
    private typealias Line = LabelReader.Line
    private func line(_ text: String, _ y: CGFloat, x: CGFloat = 10) -> Line {
        Line(text: text, box: CGRect(x: x, y: y, width: 60, height: 12))
    }
    private func image() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        return try #require(context.makeImage())
    }

    @Test func mergingKeepsDuplicatesAmbiguous() {
        let merged = LabelReader.merge([line("Open", 10), line("Open", 20)], [line("open", 11), line("Open", 80), line("0pen", 10)])
        #expect(merged.filter { $0.text.folded == "open" }.count == 3)
        #expect(merged.count == 4)
        #expect(LabelReader.merge([], [line("Open", 10)]).count == 1)
    }

    @Test func slowPreparationFallsBackToFastThenUpgrades() throws {
        let gate = DispatchSemaphore(value: 0)
        let target = try image()
        let reader = LabelReader(patience: 0.05) { picture, level in
            if level == .fast { return [Line(text: "fast", box: .zero)] }
            // Only the built-in sample may be used to prepare the model.
            if picture !== target { gate.wait() }
            return [Line(text: "accurate", box: .zero)]
        }
        let begin = Date()
        #expect(try reader.lines(in: target).map(\.text) == ["fast"])
        #expect(Date().timeIntervalSince(begin) < 2)
        gate.signal()
        var texts: [String] = []
        for _ in 0..<40 where !texts.contains("accurate") { texts = try reader.lines(in: target).map(\.text) }
        #expect(texts == ["accurate", "fast"])
    }

    @Test func failedPreparationStillReadsAndRetries() throws {
        let lock = NSLock()
        var attempts = 0
        let reader = LabelReader(patience: 1) { _, level in
            if level == .fast { return [Line(text: "fast", box: .zero)] }
            lock.withLock { attempts += 1 }
            throw MacIssue("Unavailable")
        }
        let picture = try image()
        for _ in 0..<2 { #expect(try reader.lines(in: picture).map(\.text) == ["fast"]) }
        #expect(lock.withLock { attempts } == 2)
    }
}

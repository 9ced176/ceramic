import CoreGraphics
import CoreText
import Foundation
import Vision

/// On-device text recognition for visual targets. Vision's accurate model reads
/// small interface text that the fast one misses, but macOS prepares it on first
/// use after an install or system update, which can take over 20 seconds. Until
/// it is ready, use the fast model so a command never waits for that work.
final class LabelReader: @unchecked Sendable {
    struct Line {
        let text: String
        /// Pixels from the top left of the image.
        let box: CGRect
    }
    typealias Recognize = (CGImage, VNRequestTextRecognitionLevel) throws -> [Line]
    static let shared = LabelReader()

    private enum State { case idle, preparing, ready }
    private let condition = NSCondition()
    private var state = State.idle
    private let patience: TimeInterval
    private let recognize: Recognize

    init(patience: TimeInterval = 0.8, recognize: @escaping Recognize = LabelReader.vision) {
        self.patience = patience
        self.recognize = recognize
    }

    /// Blocking. Call from a background queue.
    func lines(in image: CGImage) throws -> [Line] {
        prepare()
        let fast = try recognize(image, .fast)
        guard waitUntilReady(), let accurate = try? recognize(image, .accurate) else { return fast }
        return Self.merge(accurate, fast)
    }

    /// Keep every accurate line, so close duplicates stay ambiguous. Add a fast
    /// line unless it is the same text in the same place.
    static func merge(_ accurate: [Line], _ fast: [Line]) -> [Line] {
        accurate + fast.filter { line in
            !accurate.contains { $0.text.folded == line.text.folded
                && $0.box.contains(CGPoint(x: line.box.midX, y: line.box.midY)) }
        }
    }

    private func prepare() {
        let start = condition.withLock { () -> Bool in
            guard state == .idle else { return false }
            state = .preparing
            return true
        }
        guard start else { return }
        // Prepare with a sample image. The user's screen is never kept for this.
        DispatchQueue.global(qos: .utility).async { [self] in
            let done = Self.sample.map { (try? recognize($0, .accurate)) != nil } ?? false
            condition.withLock {
                state = done ? .ready : .idle
                condition.broadcast()
            }
        }
    }

    private func waitUntilReady() -> Bool {
        let limit = Date(timeIntervalSinceNow: patience)
        return condition.withLock {
            while state == .preparing, condition.wait(until: limit) {}
            return state == .ready
        }
    }

    private static let sample: CGImage? = {
        guard let context = CGContext(data: nil, width: 320, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 80))
        let font = CTFontCreateUIFontForLanguage(.system, 26, nil)
        let text = NSAttributedString(string: "Search Preview", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        context.textPosition = CGPoint(x: 30, y: 30)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return context.makeImage()
    }()

    static func vision(_ image: CGImage, _ level: VNRequestTextRecognitionLevel) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let width = CGFloat(image.width), height = CGFloat(image.height)
        return (request.results ?? []).compactMap { line in
            guard let text = line.topCandidates(1).first?.string else { return nil }
            let r = line.boundingBox
            return Line(text: text, box: CGRect(x: r.minX * width, y: (1 - r.maxY) * height,
                                                width: r.width * width, height: r.height * height))
        }
    }
}

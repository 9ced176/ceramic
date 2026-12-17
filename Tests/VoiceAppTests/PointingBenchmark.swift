import AppKit
import Foundation
import Testing
@testable import VoiceApp

/// Measures Ceramic's own label reading, Deixis and target choice on public
/// screenshots. Run it with Tools/benchmark-pointing.py, which also scores it.
@Suite struct PointingBenchmark {
    private static func setting(_ name: String) -> String? {
        ProcessInfo.processInfo.environment["CERAMIC_POINTING_" + name]
    }
    private static let input = setting("CASES")

    /// Match a window capture, which is at most 1920 pixels on its long edge.
    private func frame(_ path: String) throws -> VisualFrame {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let source = try #require(NSBitmapImageRep(data: data)?.cgImage)
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: Double(source.width) / 2,
                                      heightPt: Double(source.height) / 2, scale: 2)
        let size = Mapping.frameSize(widthPt: display.widthPt, heightPt: display.heightPt, scale: 2, maxEdge: 1920)
        let context = try #require(CGContext(data: nil, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: size.0, height: size.1))
        return VisualFrame(image: try #require(context.makeImage()),
                           mapping: Mapping(shotW: size.0, shotH: size.1, display: display), windowID: 1,
                           process: ProcessIdentity(pid: 1, startSec: 1, startUsec: 1),
                           windowBounds: CGRect(x: 0, y: 0, width: display.widthPt, height: display.heightPt), wholeDisplay: false)
    }

    @Test(.enabled(if: input != nil)) func measure() async throws {
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: try #require(Self.input))))
        let items = try #require(cases as? [Object])
        let output = URL(fileURLWithPath: try #require(Self.setting("OUTPUT")))
        let pause = Double(Self.setting("PAUSE") ?? "") ?? 0
        // Without a model folder, use supplied points or measure reading alone.
        let deixis = Self.setting("ASSETS").map { Deixis(assets: Assets(root: URL(fileURLWithPath: $0))) }
        if let deixis {
            try #require(deixis.assets.hasDeixis, "Deixis’s files are incomplete.")
            try await deixis.warm()
        }
        // Let macOS prepare the accurate text model first, so every case uses it.
        let first = try frame(try #require(items.first).string("path"))
        _ = try LabelReader(patience: 120).lines(in: first.image)
        _ = try LabelReader.shared.lines(in: first.image)

        var rows: [Object] = []
        var path = "", shot = first
        for (index, item) in items.enumerated() {
            if item.string("path") != path {
                path = item.string("path")
                shot = try frame(path)
            }
            let scale = Double(shot.width) / (item["width"] as? Double ?? Double(shot.width))
            func original(_ point: CGPoint) -> [Double] { [point.x / scale, point.y / scale] }
            let label = item.string("text")
            var row: Object = ["id": item.string("id")]

            let begin = Timebase.now
            let labels = try await shot.visibleLabels(matching: label)
            row["read"] = Timebase.now - begin
            row["labels"] = labels.count

            var pointer: CGPoint?
            if let deixis {
                let start = Timebase.now
                pointer = try await deixis.locate(label: label, in: shot)
                let spent = Timebase.now - start
                row["point"] = spent
                try await Task.sleep(for: .seconds(spent * pause))
            } else if let given = item["pointer"] as? [Double], given.count == 2 {
                pointer = CGPoint(x: given[0] * scale, y: given[1] * scale)
            }
            if let pointer { row["pointer"] = original(pointer) }
            // Desktop.target stops here when several labels match.
            if labels.count == 1 {
                row["target"] = original(shot.mapping.target(label: labels[0], pointer: pointer, appID: "benchmark").point)
            } else if labels.isEmpty, let pointer {
                row["target"] = original(pointer)
            }
            rows.append(row)
            if (index + 1) % 25 == 0 || index + 1 == items.count {
                print("benchmark \(index + 1) of \(items.count)")
                fflush(stdout)
            }
        }
        deixis?.unload()
        try JSONSerialization.data(withJSONObject: rows).write(to: output, options: .atomic)
    }
}

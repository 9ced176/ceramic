import AppKit
import SwiftUI
import Vision
import Testing
@testable import VoiceApp

@MainActor @Suite(.serialized) struct ScreenshotTests {
    private func renderedWords(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").folded
    }

    @Test func overlaysUseNormalWindowSharing() {
        for panel in [OrbWindow.makePanel(), CommandPanel.make()] {
            #expect(panel.sharingType == .readOnly)
            #expect(!panel.isOpaque && panel.styleMask.contains(.nonactivatingPanel))
            panel.close()
        }
    }

    /// Exercise the real card from a synthetic voice stream with no screen,
    /// window server capture, focus change, microphone or system clipboard.
    @Test func renderAnswerCards() async throws {
        let rig = ResponseWindowTests().rig()
        let model = rig.model
        defer { model.shutdown() }
        try await ResponseWindowTests().start(rig)
        try #require(model.listeningForAnswer)
        for label in ["quit", "speaking", "answer", "narrow"] {
            model.speaking = label == "speaking"
            if label == "answer" {
                model.feedback = .ask("Ask ChatGPT for help?", "Say “ask ChatGPT” to share just your request and one answer.")
            } else {
                let review = Review(kind: .quit, title: "Quit Safari?", details: "Save prompts will stay open for you.")
                model.feedback = .review(Approval(review, number: 84))
            }
            let width: CGFloat = label == "narrow" ? 354 : 700
            let view = OrbView(model: model, fixedTime: 0.06, availableWidth: width)
                .environment(\.colorScheme, .dark)
                .background(Color(red: 0.10, green: 0.18, blue: 0.28))
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            try #require(size.width <= width + 40 && size.height < 330 && size.height > 100)
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            let words = try renderedWords(image)
            print("Synthetic approval UI", label, size, words)
            if label == "answer" {
                #expect(words.contains("chatgpt") && words.contains("cancel"))
            } else {
                #expect(words.contains("safari") && words.contains("cancel") && !words.contains("hold"))
                #expect(words.contains(label == "speaking" ? "finish" : "listening"))
            }
            if let target = ProcessInfo.processInfo.environment["CERAMIC_UI_ARTIFACTS"] {
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: target).appendingPathComponent("card-" + label + ".png"))
            }
        }
    }

    /// Opt-in macOS integration test. Never capture a display, an arbitrary region,
    /// the running app or a user window. The command receives only the number of
    /// one nonactivating test panel, below the desktop and one pixel inside its edge.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_CAPTURE_TEST"] == "1"))
    func capturesOnlyFixtureWindows() async throws {
        try #require(CGPreflightScreenCaptureAccess())
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.min(by: { $0.frame.minY < $1.frame.minY }))
        let model = MacModel(isolated: true)
        defer { model.shutdown() }
        model.capturing = true
        model.mode = .assistant
        model.level.value = 0.45
        model.preview = "Synthetic Ceramic caption"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for label in ["orb", "caption", "command", "quit", "answer"] {
            if label == "quit" {
                let review = Review(kind: .quit, title: "Quit Safari?", details: "Save prompts will stay open for you.")
                model.feedback = .review(Approval(review, number: 84))
            }
            if label == "answer" {
                model.feedback = .ask("Ask ChatGPT for help?", "Say “ask ChatGPT” to share just your request and one answer.")
            }
            model.preview = label == "caption" ? "Synthetic Ceramic caption" : ""
            let panel = label == "command" ? CommandPanel.make() : OrbWindow.makePanel()
            panel.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            let host: NSView
            if label == "command" {
                host = NSHostingView(rootView: CommandBar(send: {_ in}, dismiss: {}))
            } else {
                host = NSHostingView(rootView: OrbView(model: model, fixedTime: 0.06))
            }
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.contentView = host
            defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
            let size = host.fittingSize
            try #require(size.width >= 60 && size.width < 790 && size.height >= 40 && size.height < 300)
            let rect = NSRect(x: screen.frame.midX - size.width/2, y: screen.frame.minY - size.height + 1,
                              width: size.width, height: size.height)
            func hidden() -> Bool { !NSScreen.screens.contains(where: { $0.frame.intersection(panel.frame).height > 1.1 }) }
            panel.setFrame(rect, display: true)
            try #require(hidden())
            panel.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(360))
            let id = panel.windowNumber
            try #require(id > 0 && hidden())
            let info = try #require((CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(id)) as? [[String:Any]])?.first)
            try #require(info[kCGWindowOwnerPID as String] as? Int == Int(getpid()))
            try #require(info[kCGWindowSharingState as String] as? Int == Int(NSWindow.SharingType.readOnly.rawValue))
            let path = folder.appendingPathComponent(label + ".png")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l\(id)", path.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            let bitmap = try #require(NSBitmapImageRep(data: Data(contentsOf: path)))
            #expect(bitmap.pixelsWide >= Int(size.width) && bitmap.pixelsHigh >= Int(size.height))
            let image = try #require(bitmap.cgImage)
            if label == "orb" {
                #expect((bitmap.colorAt(x: bitmap.pixelsWide/2, y: bitmap.pixelsHigh/2)?.alphaComponent ?? 0) > 0.3)
            } else {
                let visible = try await ScreenContext.recognize(image)
                let text = ScreenContext.excerpt(visible).folded
                if label == "quit" || label == "answer" {
                    let visibleText = try renderedWords(image)
                    if label == "quit" {
                        #expect(visibleText.contains("safari") && visibleText.contains("cancel") &&
                                visibleText.contains("listening") && !visibleText.contains("hold"))
                    } else {
                        #expect(visibleText.contains("chatgpt") && visibleText.contains("cancel"))
                    }
                    if let target = ProcessInfo.processInfo.environment["CERAMIC_UI_ARTIFACTS"] {
                        try Data(contentsOf: path).write(to: URL(fileURLWithPath: target).appendingPathComponent(label + ".png"))
                    }
                } else { #expect(text.contains(label == "command" ? "command" : "ceramic")) }
            }
            print("Verified only synthetic \(label) panel · \(image.width) x \(image.height)")
        }
    }
}

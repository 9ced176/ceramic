import AppKit
import Foundation
import ScreenCaptureKit
import Vision

struct ControlLabel: Equatable {
    let names: [String]
    let enabled: Bool
    var safeWithoutReview: Bool {
        let words = names.joined(separator: " ").folded
        let safe = ["search", "find", "zoom in", "zoom out", "preview", "next page", "previous page",
                    "sidebar", "show sidebar", "hide sidebar", "help", "back", "forward"]
        return !Self.highImpact(words) && !names.isEmpty && names.allSatisfy { safe.contains($0.folded) }
    }
    static func highImpact(_ value: String) -> Bool {
        value.folded.matches(#"\b(send|submit|publish|pay|buy|purchase|post|order|delete|erase|remove|discard|share|invite|commit|push|merge|sign|subscribe|run|execute|confirm|approve|allow|transfer|install|grant|authorize|reply|forward email|return|enter|dispatch|queue|start (?:a )?(?:new )?(?:thread|task|turn|session)|stop (?:task|turn|session))\b"#) != nil
    }
    enum Match: Equatable { case exact(Int), ambiguous, disabled, incomplete, none }
    static func match(_ phrase: String, candidates: [Self], complete: Bool) -> Match {
        let indices = candidates.indices.filter { i in candidates[i].names.contains { $0.folded == phrase.folded } }
        if indices.count > 1 { return .ambiguous }
        guard complete else { return .incomplete }
        guard let i = indices.first else { return .none }
        return candidates[i].enabled ? .exact(i) : .disabled
    }
}

/// ScreenCaptureKit may return a different order from Accessibility. Never
/// use the order to choose between windows when uploading or clicking.
enum WindowChoice {
    static func select(_ windows: [CGRect], focused: CGRect?) -> Int? {
        guard let focused else { return windows.count == 1 ? 0 : nil }
        let matches = windows.indices.filter { i in
            let frame = windows[i]
            return abs(frame.minX - focused.minX) <= 1 && abs(frame.minY - focused.minY) <= 1 &&
                abs(frame.maxX - focused.maxX) <= 1 && abs(frame.maxY - focused.maxY) <= 1
        }
        return matches.count == 1 ? matches.first : nil
    }
}

extension AXNode {
    var windowWithFocus: AXNode? {
        if let raw = attr(kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() {
            return AXNode(raw as! AXUIElement)
        }
        if let window = focused?.owningWindow { return window }
        let visible = windows
        return visible.count == 1 ? visible.first : nil
    }
    /// A hit test may return a glyph or static-text child of the button.
    var associatedLabel: String {
        var node: AXNode? = self
        var names = [String]()
        for _ in 0..<5 {
            guard let item = node, !item.sensitive, !item.isText,
                  !["AXApplication", "AXWindow", "AXWebArea", "AXScrollArea"].contains(item.role) else { break }
            for value in [item.title, item.label] where !value.isEmpty && !names.contains(value) {
                names.append(value)
            }
            if item.isPressable { break }
            node = item.parent
        }
        return names.joined(separator: " ").displaySafe
    }
}

extension Mapping {
    // OCR and the target are in image pixels. On a Retina mirrored Home
    // Screen, an icon can be just above its unique caption in Mac points.
    func agreesWithLabel(_ text: CGRect, at point: CGPoint, appID: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.insetBy(dx: -28, dy: -18).contains(point) { return true }
        guard appID == "com.apple.ScreenContinuity", display.heightPt > 0, shotH > 0,
              point.x >= text.minX, point.x <= text.maxX, point.y < text.minY else { return false }
        let gap = (text.minY - point.y) * display.heightPt / Double(shotH)
        return gap <= 18
    }
}

struct VisualFrame {
    let image: CGImage
    let mapping: Mapping
    let windowID: CGWindowID
    let process: ProcessIdentity
    let windowBounds: CGRect
    let wholeDisplay: Bool
    var width: Int { image.width }
    var height: Int { image.height }

    func jpeg() throws -> Data {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.80])
        else { throw MacIssue("Couldn’t prepare the image.") }
        return data
    }
    func global(_ point: CGPoint) -> CGPoint {
        let value = mapping.toGlobal(point.x, point.y)
        return CGPoint(x: value.x, y: value.y)
    }
    func patch(near point: CGPoint) -> [UInt8] {
        let region = CGRect(x: point.x - 50, y: point.y - 25, width: 100, height: 50)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard let crop = image.cropping(to: region) else { return [] }
        var data = [UInt8](repeating: 0, count: 60 * 30)
        let ok = data.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(data: p.baseAddress, width: 60, height: 30, bitsPerComponent: 8, bytesPerRow: 60,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 60, height: 30))
            return true
        }
        return ok ? data : []
    }
    static func samePixels(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        let changed = zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 14 ? 1 : 0) }
        return changed <= a.count / 100
    }
    func matches(_ other: VisualFrame, near point: CGPoint) -> Bool {
        process == other.process && mapping == other.mapping && windowID == other.windowID
            && windowBounds == other.windowBounds && wholeDisplay == other.wholeDisplay
            && Self.samePixels(patch(near: point), other.patch(near: point))
    }

    /// Check for duplicate visible labels and obvious disagreement before an
    /// inference-only click. The Vision recognition request runs on device.
    func visibleLabels(matching phrase: String) async throws -> [CGRect] {
        let name = phrase.folded
        guard name.count >= 2 else { return [] }
        return try await DispatchQueue.global(qos: .userInitiated).work { stop in
            let ocr = VNRecognizeTextRequest()
            ocr.recognitionLevel = .fast
            ocr.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: self.image).perform([ocr])
            try stop.check()
            return (ocr.results ?? []).compactMap { line -> CGRect? in
                guard let text = line.topCandidates(1).first?.string, text.folded == name else { return nil }
                let r = line.boundingBox
                return CGRect(x: r.minX * CGFloat(self.width), y: (1 - r.maxY) * CGFloat(self.height),
                              width: r.width * CGFloat(self.width), height: r.height * CGFloat(self.height))
            }
        }
    }
}

@MainActor
enum Sight {
    /// One snapshot on explicit visual work. No SCStream or background capture.
    static func frame(for app: NSRunningApplication, identity: ProcessIdentity, wholeDisplay: Bool) async throws -> VisualFrame {
        guard CGPreflightScreenCaptureAccess() else {
            throw MacIssue("Allow Screen Recording for visual targeting in Settings.")
        }
        try guardTarget(app, identity)
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let windows = content.windows.filter {
            $0.owningApplication?.processID == identity.pid && $0.windowLayer == 0 && $0.isOnScreen &&
            $0.frame.width >= 40 && $0.frame.height >= 30
        }
        let front = AXNode.application(pid: identity.pid).windowWithFocus?.frame
        guard let index = WindowChoice.select(windows.map(\.frame), focused: front) else {
            throw MacIssue("I couldn’t identify a single active window. Bring the right window forward.")
        }
        let window = windows[index]
        let filter: SCContentFilter
        let target: DisplayGeometry
        let display = content.displays.max {
            let a = $0.frame.intersection(window.frame), b = $1.frame.intersection(window.frame)
            return a.width * a.height < b.width * b.height
        }
        guard let display, !display.frame.intersection(window.frame).isEmpty else {
            throw MacIssue("The app window is on a different desktop.")
        }
        if wholeDisplay {
            let excluded = content.applications.filter {
                Self.excludedFromWholeDisplay(pid: $0.processID, bundleID: $0.bundleIdentifier)
            }
            filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            target = Displays.geometry(for: display.displayID)
        } else {
            filter = SCContentFilter(desktopIndependentWindow: window)
            target = DisplayGeometry(id: display.displayID, x: window.frame.minX, y: window.frame.minY,
                widthPt: window.frame.width, heightPt: window.frame.height, scale: Double(filter.pointPixelScale))
        }
        let config = SCStreamConfiguration()
        let size = Mapping.frameSize(widthPt: target.widthPt, heightPt: target.heightPt,
                                     scale: target.scale, maxEdge: wholeDisplay ? 3440 : 1920)
        config.width = size.0
        config.height = size.1
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.capturesAudio = false
        try guardTarget(app, identity)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try guardTarget(app, identity)
        guard image.width == size.0, image.height == size.1 else { throw MacIssue("The screen scale changed. Try again.") }
        let mapping = Mapping(shotW: image.width, shotH: image.height, display: target)
        return .init(image: image, mapping: mapping, windowID: window.windowID,
                     process: identity, windowBounds: window.frame, wholeDisplay: wholeDisplay)
    }

    static func excludedFromWholeDisplay(pid: pid_t, bundleID: String?, selfPID: pid_t = getpid()) -> Bool {
        pid == selfPID || bundleID.map(FocusSnapshot.restrictedOwner) == true
    }

    static func guardTarget(_ app: NSRunningApplication, _ id: ProcessIdentity) throws {
        try Task.checkCancellation()
        guard !app.isTerminated, Apps.frontmost?.processIdentifier == id.pid, ProcessIdentity.of(id.pid) == id,
              app.processIdentifier == id.pid, app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            throw MacIssue("The active app changed. I stopped.")
        }
        guard !FocusSnapshot.isProtectedNow() else { throw MacIssue("I can’t control a secure field.") }
    }
}

@MainActor
final class PointerHalo {
    private var panel: NSPanel?
    func show(_ point: CGPoint?) {
        panel?.orderOut(nil)
        panel = nil
        guard let point else { return }
        let p = Displays.toAppKit(point)
        let frame = NSRect(x: p.x - 20, y: p.y - 20, width: 40, height: 40)
        let marker = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        marker.isOpaque = false
        marker.level = .statusBar
        marker.ignoresMouseEvents = true
        marker.backgroundColor = .clear
        marker.hidesOnDeactivate = false
        marker.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        marker.contentView = HaloView(frame: CGRect(origin: .zero, size: frame.size))
        marker.orderFrontRegardless()
        panel = marker
    }
    private final class HaloView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4))
            NSColor.black.withAlphaComponent(0.4).setStroke()
            path.lineWidth = 6
            path.stroke()
            NSColor.white.setStroke()
            path.lineWidth = 4
            path.stroke()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 2.5
            path.stroke()
        }
    }
}

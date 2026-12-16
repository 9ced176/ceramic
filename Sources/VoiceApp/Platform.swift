import AppKit
import ServiceManagement
import Carbon

enum AppIdentity {
    static let name = Bundle.main.infoDictionary?["CFBundleName"] as? String ?? ProcessInfo.processInfo.processName
}

struct LaunchAtLogin {
    private var service: SMAppService { .mainApp }
    var isOn: Bool { [.enabled, .requiresApproval].contains(service.status) }
    var note: String? {
        service.status == .requiresApproval ? "Allow \(AppIdentity.name) under General → Login Items in System Settings." : nil
    }
    func set(_ requested: Bool) -> Bool {
        do {
            if requested { try service.register() } else { try service.unregister() }
            return isOn == requested
        } catch { return false }
    }
}

enum ChatGPTPlan {
    enum SignIn: String {
        case chatgpt, unknown, missing, unchecked
        var usable: Bool { self == .chatgpt }
        var summary: String {
            switch self {
            case .chatgpt: return "Connected through Codex"
            case .missing: return "Install Codex to use ChatGPT for planning."
            case .unchecked: return "Checking your Codex sign-in…"
            case .unknown: return "Sign in to Codex with ChatGPT. API keys are disabled."
            }
        }
    }
    static func classify(exitCode: Int32, output: String) -> SignIn {
        let lines = output.lowercased().split(whereSeparator: \.isNewline).map { String($0).trimmed }
        return exitCode == 0 && lines.contains("logged in using chatgpt") && !output.lowercased().contains("api key") ? .chatgpt : .unknown
    }
    static func trustedExecutable(_ path: String) -> Bool {
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return false }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        for var item in [target, URL(fileURLWithPath: path).deletingLastPathComponent()] {
            while item.path != "/" {
                var info = stat()
                guard stat(item.path, &info) == 0, [getuid(), 0].contains(info.st_uid),
                      info.st_mode & 0o022 == 0 else { return false }
                if item == target && info.st_mode & S_IFMT != S_IFREG { return false }
                item.deleteLastPathComponent()
            }
        }
        return true
    }
    static func bins(_ home: String, _ versions: [String]) -> [String] {
        [home + "/.npm-global/bin", home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] + versions.sorted(by: >)
    }
}
enum OrbLayout {
    static func frame(screen: CGRect, visible: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?, content: CGSize) -> CGRect {
        let center = left.flatMap { l in right.map { (l.maxX + $0.minX) / 2 } } ?? screen.midX
        let origin = max(visible.minX, min(center - content.width / 2, visible.maxX - content.width))
        let top = min(visible.maxY, screen.maxY - safeTop) - 4
        return CGRect(x: origin.rounded(), y: max(visible.minY, top - content.height), width: content.width, height: content.height)
    }
}

enum OpenTarget: Equatable {
    case folder(String), app(path: String)
    private static func appRoots(_ home: String) -> [String] {
        ["/Applications", "/System/Applications", "/System/Applications/Utilities", home + "/Applications"]
    }

    static func resemblesGrokBot(_ heard: String) -> Bool {
        heard.folded.matches(#"^(?:(?:grok|grock|groc|grog|grot|grag|rock)[ -]?bot|groc[ -]?(?:dot|got))(?: app)?$"#) != nil
    }

    /// Limit speech repairs to one verified local bundle. Never convert an exact
    /// app name (even a duplicate or broken app) into a different launch.
    static func spokenGrokBot(_ heard: String, home: String, list: (String) -> [String],
                              identifier: (String) -> String?) -> Bool {
        guard resemblesGrokBot(heard), heard.folded != "grok bot" else { return false }
        let names = Set([heard.folded, heard.folded.replacing(#" app$"#, with: "")])
        var matches = [String]()
        for root in appRoots(home) {
            for file in list(root) where file.folded.hasSuffix(".app") {
                let name = String(file.folded.dropLast(4))
                if names.contains(name), name != "grok bot" { return false }
                if name == "grok bot" { matches.append(root + "/" + file) }
            }
        }
        return matches.count == 1 && identifier(matches[0]) == "com.anysphere.sand"
    }

    static func resolve(_ name: String, home: String, isFolder: (String) -> Bool, list: (String) -> [String]) -> Self? {
        guard !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else { return nil }
        for folder in ["Desktop","Downloads","Documents","Pictures","Movies","Music","Applications"] where folder.folded == name.folded {
            let path = folder == "Applications" ? "/Applications" : home + "/" + folder
            return isFolder(path) ? .folder(path) : nil
        }
        let matches = appRoots(home).flatMap { base in
            list(base).filter { $0.folded == name.folded + ".app" }.map { base + "/" + $0 }
        }
        guard matches.count == 1, isFolder(matches[0]) else { return nil }
        return .app(path: matches[0])
    }
}

struct ProcessIdentity: Equatable, Sendable {
    let pid: pid_t
    let startSec, startUsec: Int
    static func of(_ pid: pid_t) -> Self? {
        var record = proc_bsdinfo()
        let bytes = Int32(MemoryLayout.size(ofValue: record))
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &record, bytes) == bytes else { return nil }
        return .init(pid: pid, startSec: Int(record.pbi_start_tvsec), startUsec: Int(record.pbi_start_tvusec))
    }
}

struct DisplayGeometry: Equatable {
    let id: CGDirectDisplayID
    let x, y, widthPt, heightPt, scale: Double
}
struct Mapping: Equatable {
    let shotW, shotH: Int
    let display: DisplayGeometry
    func toGlobal(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: display.x + display.widthPt * x / Double(shotW), y: display.y + display.heightPt * y / Double(shotH))
    }
    func toShot(_ x: Double, _ y: Double) -> CGPoint? {
        let point = CGPoint(x: (x - display.x) * Double(shotW) / display.widthPt, y: (y - display.y) * Double(shotH) / display.heightPt)
        return CGRect(x: 0, y: 0, width: shotW, height: shotH).contains(point) ? point : nil
    }
    static func frameSize(widthPt: Double, heightPt: Double, scale: Double, maxEdge: Int) -> (Int, Int) {
        let ratio = min(scale, Double(maxEdge) / max(widthPt, heightPt))
        return (max(1, Int((ratio * widthPt).rounded())), max(1, Int((ratio * heightPt).rounded())))
    }
}
enum Displays {
    static func geometry(for id: CGDirectDisplayID) -> DisplayGeometry {
        let area = CGDisplayBounds(id)
        return DisplayGeometry(id: id, x: area.minX, y: area.minY, widthPt: area.width, heightPt: area.height,
                               scale: Double(CGDisplayModeFor(id)) / max(1,area.width))
    }
    private static func CGDisplayModeFor(_ id: CGDirectDisplayID) -> Int {
        CGDisplayCopyDisplayMode(id)?.pixelWidth ?? CGDisplayPixelsWide(id)
    }
    static func toAppKit(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y) }
    static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }
}

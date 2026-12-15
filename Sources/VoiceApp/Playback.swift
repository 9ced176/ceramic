import AppKit

/// Only complete playback requests are native commands. Track searches and
/// other requests stay out of the fallback used for unidentified editors.
enum Playback: String {
    case play = "Play", pause = "Pause"

    static func parse(_ phrase: String) -> Playback? {
        var tokens = ArraySlice(phrase.split(separator: " ").map(String.init))
        guard let verb = tokens.popFirst() else { return nil }
        let request: Playback
        switch verb {
        case "put" where tokens.first == "on": tokens.removeFirst(); request = .play
        case "start", "play", "resume": request = .play
        case "stop", "pause": request = .pause
        default: return nil
        }
        if tokens.first == "me" { tokens.removeFirst() }
        if let article = tokens.first, ["my","some","the"].contains(article) { tokens.removeFirst() }
        if tokens.first == "apple" { tokens.removeFirst() }
        guard tokens.popFirst() == "music" else { return nil }
        if let route = tokens.popFirst() {
            guard ["using","in","on"].contains(route), tokens == ["music"] || tokens == ["apple","music"] else { return nil }
        }
        return request
    }

    enum Decision { case satisfied, press, wait }
    func decide(_ available: String?, attempted: Bool) -> Decision {
        guard let available, let button = Self(rawValue: available) else { return .wait }
        if button != self { return .satisfied }
        return attempted ? .wait : .press
    }

    @MainActor func proposal(_ policy: ControlPolicy) throws -> DesktopProposal {
        let music = "com.apple.Music"
        try policy.scope.require(music)
        return DesktopProposal {
            try Task.checkCancellation()
            if policy.guide { return Outcome("Choose Controls → \(rawValue) in Music.") }
            let player: NSRunningApplication
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: music).first {
                player = running
            } else {
                guard self == .play else { return Outcome("Music isn’t open.", verified: false) }
                let background = NSWorkspace.OpenConfiguration()
                background.activates = false
                player = try await NSWorkspace.shared.openApplication(
                    at: URL(fileURLWithPath: "/System/Applications/Music.app"), configuration: background)
            }
            guard player.bundleIdentifier == music, !player.isTerminated else { throw MacIssue("Music is unavailable.") }
            let root = AXNode.application(pid: player.processIdentifier)
            AXUIElementSetMessagingTimeout(root.element, 0.2)
            var issued = false
            let until = Timebase.now + 3.6
            while !player.isTerminated && Timebase.now < until {
                try Task.checkCancellation()
                let item = root.playbackMenuItem
                switch decide(item?.enabled == true ? item?.title : nil, attempted: issued) {
                case .satisfied: return Outcome(self == .play ? "Music is playing." : "Music is paused.")
                case .press:
                    guard !FocusSnapshot.isProtectedNow(), let item, item.title == rawValue else {
                        throw MacIssue("Playback controls changed. I stopped.")
                    }
                    // A timeout can still mean the toggle fired. Read back only.
                    issued = true
                    _ = item.perform(kAXPressAction)
                case .wait: break
                }
                try await Task.sleep(for: .milliseconds(120))
            }
            return Outcome("Check playback in Music. I couldn’t verify it.", verified: false)
        }
    }
}

private extension AXNode {
    var playbackMenuItem: AXNode? {
        guard let raw = attr(kAXMenuBarAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let bar = AXNode(raw as! AXUIElement)
        let controls = bar.children.first { $0.title == "Controls" }
        return controls?.children.first?.children.first { Playback(rawValue: $0.title) != nil }
    }
}

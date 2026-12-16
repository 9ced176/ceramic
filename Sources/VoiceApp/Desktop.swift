import AppKit
import Foundation

/// Maps a voice request to exactly one verifiable operation. Long-lived
/// consent is never attached to a coordinate. A preview holds a process,
/// window, element or local image patch and is checked again at commit.
@MainActor
final class Desktop: DesktopService {
    let dexter: Dexter
    let planner: PlanningService
    private let halo = PointerHalo()
    private var gameWindow: (page: URL, owner: ProcessIdentity, window: AXUIElement)?

    private static func document(_ window: AXNode) -> URL? {
        if let address = window.string(kAXDocumentAttribute), let url = URL(string: address), url.scheme == "https" {
            return url
        }
        return ActiveSite.document(in: window)
    }
    init(dexter: Dexter, planner: PlanningService) { self.dexter = dexter; self.planner = planner }
    func highlight(_ point: CGPoint?) { halo.show(point) }

    // Only correct a complete, spoken app request. An installed exact match wins.
    // Never rewrite dictation, inserted text, typed commands or planner output.
    static func directSteps(_ words: String, spoken: Bool) -> [Step]? {
        let steps = Language.direct(words)
        guard spoken else { return steps }
        if let action = spokenShortcut(words, original: steps) { return [.desktop(action)] }
        return repairedName(words, steps: steps)
    }

    private static func repairedName(_ words: String, steps: [Step]?) -> [Step]? {
        let heard: String
        if let steps, steps.count == 1, case .desktop(.open(let name)) = steps[0] {
            heard = AppNames.normalized(name)
            if OpenTarget.spokenGrokBot(heard, home: InstalledTools.home, list: { path in
                (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            }, identifier: { Bundle(path: $0)?.bundleIdentifier }) {
                CommandEvent.appAlias.record()
                return [.desktop(.open("Grok Bot"))]
            }
            guard ["dea", "deer", "dee ah", "dea browser", "deer browser", "dee ah browser"].contains(heard.folded)
            else { return steps }
        } else if Language.short(words).folded == "opendr" {
            heard = "OpenDR"
        } else { return steps }
        guard installedTarget(heard) == nil, (try? target("Dia").1) == AppNames.dia else { return steps }
        CommandEvent.appAlias.record()
        return [.desktop(.open("Dia"))]
    }

    /// The normalizer is limited to local, complete requests. Its output
    /// cannot represent typing, lock, consent, a send or an arbitrary click.
    private static func spokenShortcut(_ words: String, original: [Step]?) -> DesktopAction? {
        guard let input = SpokenRequest(words) else { return nil }
        let text = input.body
        if let local = input.simpleAction { return local }
        if let parts = text.matches(#"^(?:open(?: up)?|launch|bring up) ([\p{L}\p{N} '().-]{1,64}?)(?: in |,? (?:and (?:then )?|then )(?:(?:make|put) (?:it|that|the window) (?:in |into )?|go (?:into )?|enter )?)full[ -]?screen(?: mode)?$"#),
           let name = resolvedLaunchName(parts[1]) {
            return .openFullScreen(name)
        }
        // Only a whole, resolved name may use an alternative expression.
        // Quit always proceeds through AppQuit's normal, fresh review.
        if let parts = text.matches(#"^(?:quit|quid) (.+)$"#),
           let parsed = Language.direct("Quit " + parts[1]), parsed.count == 1,
           case .desktop(.quit(let name)) = parsed[0],
           let (target, _) = try? target(name), case .app = target { return .quit(name) }
        guard let rawName = input.launchName else { return nil }
        // Exact names and aliases take precedence over grammatical suffixes.
        if let original, original.count == 1, case .desktop(.open(let name)) = original[0],
           (try? target(name)) != nil { return nil }
        guard let name = resolvedLaunchName(rawName) else { return nil }
        return .open(name)
    }

    private static func resolvedLaunchName(_ name: String) -> String? {
        guard name.matches(#"\b(?:and|or|then|after|before|except|if|unless|instead|while|full[ -]?screen)\b"#) == nil else { return nil }
        // A literal app whose name ends in "app" must still win.
        var options = [name]
        if name.folded.hasSuffix(" app") { options.append(String(name.dropLast(4))) }
        for candidate in options {
            let phrase = "Open " + candidate
            guard let steps = repairedName(phrase, steps: Language.direct(phrase)), steps.count == 1,
                  case .desktop(.open(let app)) = steps[0],
                  let (resolved, _) = try? target(app), case .app = resolved else { continue }
            return AppNames.normalized(app)
        }
        return nil
    }

    // Queued and unrecognized-focus shortcuts are local only. Fresh,
    // explicitly reviewed requests are handled separately in HeldRequest.
    static func limitedCommand(_ words: String) -> DesktopAction? {
        guard let list = directSteps(words, spoken: true), list.count == 1,
              case let .desktop(request) = list[0] else { return nil }
        switch request {
        case .playback, .scroll, .shortcut(.back), .shortcut(.forward): return request
        case .space:
            // A bare direction can be prose in an unrecognized editor.
            guard Language.short(words).folded.matches(#"\b(?:desktop|space)\b"#) != nil else { return nil }
            return request
        case .open(let name):
            guard let (target, _) = try? target(name) else { return nil }
            if case .folder = target, AppNames.normalized(name).folded != "downloads" { return nil }
            return request
        default: return nil
        }
    }

    private static func installedTarget(_ name: String) -> OpenTarget? {
        OpenTarget.resolve(name, home: InstalledTools.home, isFolder: { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }, list: { path in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] })
    }

    static func target(_ raw: String) throws -> (OpenTarget, String) {
        let name = AppNames.normalized(raw)
        guard name.count <= 96, !name.contains("/"), !name.contains(":"), !name.contains("~"), !name.contains("\n")
        else { throw MacIssue("Use an installed app name or a standard Finder folder.") }
        let workspace = NSWorkspace.shared
        let appID = ["Music": "com.apple.Music", "Dia": AppNames.dia, "T3 Code (Beta)": AppNames.t3, "Superhuman": AppNames.mail, "Finder": "com.apple.finder",
                     "Safari": "com.apple.Safari", "Chrome": "com.google.Chrome",
                     "System Settings": "com.apple.systempreferences"][name]
        if let appID, let url = workspace.urlForApplication(withBundleIdentifier: appID) {
            return (.app(path: url.path), appID)
        }
        guard let target = installedTarget(name)
        else {
            CommandEvent.targetMissing.record()
            throw MacIssue("I couldn’t find an app or folder called \(name).")
        }
        switch target {
        case .folder: return (target, "com.apple.finder")
        case .app(let path):
            guard let id = Bundle(path: path)?.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                  !FocusSnapshot.restrictedOwner(id)
            else { throw MacIssue("I can’t open that application.") }
            return (target, id)
        }
    }

    private func open(_ name: String, policy: ControlPolicy, fullScreen: Bool = false) throws -> DesktopProposal {
        CommandEvent.openRequested.record()
        let (target, identifier) = try Self.target(name)
        try policy.scope.require(identifier)
        try policy.requireIntegration(for: identifier)
        let display = AppNames.normalized(name)
        if fullScreen, case .folder = target { throw MacIssue("Name an application to open full screen.") }
        if policy.guide {
            return DesktopProposal { Outcome("Open \(display) from Spotlight with ⌘Space." +
                (fullScreen ? " Then use the green window button." : "")) }
        }
        return DesktopProposal(app: display) {
            try Task.checkCancellation()
            let workspace = NSWorkspace.shared
            var launched: ProcessIdentity?
            switch target {
            case .app(let path):
                let url = URL(fileURLWithPath: path)
                guard Bundle(url: url)?.bundleIdentifier == identifier else { throw MacIssue("The app changed. I stopped.") }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.createsNewApplicationInstance = false
                CommandEvent.launchRequested.record()
                let app = try await workspace.openApplication(at: url, configuration: config)
                guard app.bundleIdentifier == identifier else { throw MacIssue("I couldn’t verify the application.") }
                if fullScreen { launched = ProcessIdentity.of(app.processIdentifier) }
            case .folder(let path):
                guard workspace.open(URL(fileURLWithPath: path, isDirectory: true)) else { throw MacIssue("Finder didn’t open that folder.") }
            }
            for _ in 0..<32 {
                try await Task.sleep(for: .milliseconds(80))
                if let active = Apps.frontmost, active.bundleIdentifier == identifier {
                    if case .folder(let path) = target {
                        let root = AXNode.application(pid: active.processIdentifier)
                        let folder = URL(fileURLWithPath: path).lastPathComponent
                        guard root.allWindows.contains(where: { $0.title.folded == folder.folded }) else { continue }
                    }
                    if fullScreen {
                        guard let launched, ProcessIdentity.of(active.processIdentifier) == launched else {
                            throw MacIssue("The app changed. I left its windows alone.")
                        }
                        try Sight.guardTarget(active, launched)
                        guard AXNode.application(pid: launched.pid).windowWithFocus != nil else { continue }
                        let proposal = try self.fullScreenProposal(active, launched, enter: true, game: nil)
                        CommandEvent.foregroundVerified.record()
                        return try await proposal.perform()
                    }
                    CommandEvent.foregroundVerified.record()
                    return Outcome("\(display) is open.")
                }
            }
            CommandEvent.foregroundUnverified.record()
            return Outcome("I asked macOS to open \(display), but couldn’t verify its window.", verified: false)
        }
    }

    private func space(_ right: Bool, policy: ControlPolicy) throws -> DesktopProposal {
        guard policy.scope == .screen else { throw MacIssue("Switching desktops requires Whole Screen.") }
        let label = right ? "right" : "left"
        if policy.guide { return DesktopProposal { Outcome("Press Control and the \(label) arrow.") } }
        return DesktopProposal {
            let center = NSWorkspace.shared.notificationCenter
            var changed = false
            let observer = center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
                changed = true
            }
            defer { center.removeObserver(observer) }
            try Task.checkCancellation()
            guard CGPreflightPostEventAccess(), !FocusSnapshot.isProtectedNow() else { throw MacIssue("Allow Accessibility to switch desktops.") }
            guard FocusSnapshot.neutralModifiers else { throw MacIssue("Release the modifier keys before switching desktops.") }
            guard let arrow = Shortcut("control+" + label) else { throw MacIssue("Unknown direction.") }
            try LocalInput.send(arrow, to: nil)
            for _ in 0..<24 {
                try await Task.sleep(for: .milliseconds(70))
                if changed { return Outcome("Moved one desktop \(label).") }
            }
            return Outcome("I couldn’t verify a Space change. Check Mission Control shortcuts.", verified: false)
        }
    }

    private struct Witness: Equatable {
        var windows: [String]
        var focus: String
        var selected: String
        var scroll: String
        init(app: AXNode, control: AXNode? = nil) {
            windows = app.windows.prefix(8).map(\.title)
            let f = app.focused
            focus = [f?.role ?? "", f?.identifier ?? "", f?.title ?? ""].joined(separator: "/")
            selected = control.map { $0.isSecure ? "" : $0.value ?? "" } ?? ""
            var n = f
            var scroll = ""
            for _ in 0..<6 {
                guard let item = n else { break }
                if item.role == "AXScrollArea" {
                    scroll = item.children.first { $0.role == "AXScrollBar" }?.value ?? ""
                    break
                }
                n = item.parent
            }
            self.scroll = scroll
        }
    }

    private static func evidence(_ then: Witness, app: NSRunningApplication, id: ProcessIdentity,
                                 control: AXNode? = nil, summary: String) async throws -> Outcome {
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(80))
            if app.isTerminated || Apps.frontmost?.processIdentifier != id.pid { break }
            let now = Witness(app: AXNode.application(pid: id.pid), control: control)
            if then != now { return Outcome(summary + " The interface changed.") }
        }
        return Outcome(summary + " I couldn’t verify the result.", verified: false)
    }

    private func fullScreenProposal(_ app: NSRunningApplication, _ identity: ProcessIdentity,
                                    enter: Bool, game: URL?) throws -> DesktopProposal {
        guard let identifier = app.bundleIdentifier else { throw MacIssue("I couldn’t identify the active app.") }
        let appName = app.localizedName ?? identifier
        let root = AXNode.application(pid: identity.pid)
        guard let window = root.windowWithFocus else { throw MacIssue("Bring the window forward first.") }
        return DesktopProposal(app: appName) {
            try Task.checkCancellation()
            try Sight.guardTarget(app, identity)
            if let game {
                guard let tab = self.gameWindow, tab.page == game, tab.owner == identity,
                      GamePage.permitsChange(bundle: identifier, sameWindow: CFEqual(tab.window, window.element),
                                             expected: game, actual: Self.document(window)) else {
                    throw MacIssue("I couldn’t verify the game tab. Bring it forward, then say “enter full screen”.")
                }
            }
            guard let current = root.windowWithFocus, CFEqual(current.element, window.element),
                  let actual = window.attr("AXFullScreen") as? Bool else {
                throw MacIssue("I couldn’t check this window’s full-screen state.")
            }
            let result = enter ? "\(appName) is full screen." : "\(appName) left full screen."
            if actual == enter { return Outcome(result) }
            guard window.isSettable("AXFullScreen"),
                  window.set("AXFullScreen", enter ? kCFBooleanTrue : kCFBooleanFalse) else {
                throw MacIssue("This window didn’t accept the full-screen change.")
            }
            for _ in 0..<24 {
                try await Task.sleep(for: .milliseconds(80))
                if window.attr("AXFullScreen") as? Bool == enter { return Outcome(result) }
            }
            return Outcome("Check the window. I couldn’t verify the change.", verified: false)
        }
    }

    func prepare(_ action: DesktopAction, policy: ControlPolicy) async throws -> DesktopProposal {
        try Task.checkCancellation()
        if case .gamePage(let url) = action {
            gameWindow = nil
            try policy.scope.require("com.apple.Safari")
            guard url.absoluteString.matches(#"^https://www\.espn\.com/nba/(?:boxscore|game)/_/gameId/[0-9]{5,15}\z"#) != nil,
                  let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
                throw MacIssue("I can’t open that game in Safari.")
            }
            if policy.guide { return DesktopProposal { Outcome("Open \(url.absoluteString) in Safari.") } }
            return DesktopProposal(app: "Safari") {
                try Task.checkCancellation()
                guard !FocusSnapshot.isProtectedNow() else { throw MacIssue("Stopped for privacy.") }
                let browser = try await NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: .init())
                guard browser.bundleIdentifier == "com.apple.Safari" else { throw MacIssue("Safari didn’t open.") }
                for _ in 0..<35 {
                    try await Task.sleep(for: .milliseconds(90))
                    if browser.isActive, let window = AXNode.application(pid: browser.processIdentifier).windowWithFocus {
                        if GamePage.matches(expected: url, actual: Self.document(window)),
                           let identity = ProcessIdentity.of(browser.processIdentifier), browser.isActive {
                            self.gameWindow = (url, identity, window.element)
                            return Outcome("Opened the game in Safari.")
                        }
                    }
                }
                return Outcome("I sent the game to Safari. Check that the page loaded.", verified: false)
            }
        }
        if case .quit(let name) = action { return try AppQuit.live(name, policy) }
        if case .lockScreen = action { return try ScreenLock().proposal(policy) }
        if case .playback(let request) = action { return try request.proposal(policy) }
        if case .open(let name) = action { return try open(name, policy: policy) }
        if case .openFullScreen(let name) = action { return try open(name, policy: policy, fullScreen: true) }
        if case .space(let right) = action { return try space(right, policy: policy) }
        guard AXIsProcessTrusted(), let app = Apps.frontmost, let identifier = app.bundleIdentifier,
              let identity = ProcessIdentity.of(app.processIdentifier) else { throw MacIssue("Allow Accessibility in Settings.") }
        try policy.scope.require(identifier)
        try policy.requireIntegration(for: identifier)
        try Sight.guardTarget(app, identity)
        let appName = app.localizedName ?? identifier
        let root = AXNode.application(pid: identity.pid)
        switch action {
        case .fullScreen(let enter, let game):
            if policy.guide { return DesktopProposal { Outcome("Use the green window button in \(appName).") } }
            return try fullScreenProposal(app, identity, enter: enter, game: game)
        case .target(let name, let pointOnly):
            return try await target(name, app: app, identity: identity, policy: policy, pointOnly: policy.guide || pointOnly)
        case .remoteText(let text):
            if policy.guide { return DesktopProposal { Outcome("Focus the remote text field, then type there.") } }
            return try await remoteTyping(text, app: app, identity: identity)
        case .navigation(let name):
            guard let key = Shortcut(name.replacingOccurrences(of: " ", with: "+")) else { throw MacIssue("Unknown key.") }
            if policy.guide { return DesktopProposal { Outcome("Press " + key.display) } }
            guard let window = root.windowWithFocus else { throw MacIssue("Bring a window forward.") }
            let review = name == "escape" ? Review(kind: .shortcut, title: "Press Escape in \(appName)?", details: key.display) : nil
            return DesktopProposal(review: review, app: appName) {
                try Sight.guardTarget(app, identity)
                guard let current = root.windowWithFocus, CFEqual(current.element, window.element),
                      FocusSnapshot.neutralModifiers else { throw MacIssue("The window or modifiers changed.") }
                let before = Witness(app: root)
                try LocalInput.send(key, to: identity.pid)
                return try await Self.evidence(before, app: app, id: identity, summary: "Pressed " + key.display + ".")
            }
        case .insert(let text):
            if policy.guide { return DesktopProposal { Outcome("Click the text field, then dictate your text.") } }
            let focus = FocusSnapshot.current(prepareElectron: true)
            guard focus.kind == .text else { throw MacIssue("Click a writable text field first.") }
            return DesktopProposal(review: Review(kind: .insert, title: "Insert text in \(appName)?", details: text),
                                   app: appName) {
                try Sight.guardTarget(app, identity)
                switch try await focus.insert(text) {
                case .verified: return Outcome("Inserted.")
                case .unverified: return Outcome("I couldn’t verify the edit. Check the field.", verified: false)
                default: throw MacIssue("The field changed or does not support safe insertion.")
                }
            }
        case .shortcut(let key):
            if policy.guide { return DesktopProposal { Outcome("Use \(Shortcut(key.combo)?.display ?? key.combo) in \(appName).") } }
            guard let keys = Shortcut(key.combo) else { throw MacIssue("Invalid shortcut.") }
            let recognized = ["com.apple.Safari", "com.google.Chrome", "com.apple.finder", "org.mozilla.firefox",
                              "company.thebrowser.Browser", "com.apple.Preview", "com.apple.TextEdit"]
            let review = recognized.contains(identifier) && ![.newWindow, .back, .forward].contains(key) ? nil :
                Review(kind: .shortcut, title: "Use \(key.rawValue) in \(appName)?", details: Shortcut(key.combo)?.display ?? key.combo)
            return DesktopProposal(review: review, app: appName) {
                let proof = Witness(app: root)
                try Sight.guardTarget(app, identity)
                guard FocusSnapshot.neutralModifiers else { throw MacIssue("Release the modifier keys first.") }
                try LocalInput.send(keys, to: identity.pid)
                return try await Self.evidence(proof, app: app, id: identity, summary: "Used \(key.rawValue) in \(appName).")
            }
        case .scroll(let down):
            if policy.guide { return DesktopProposal { Outcome("Scroll " + (down ? "down" : "up") + " in \(appName).") } }
            return DesktopProposal(app: appName) {
                guard let window = root.windowWithFocus, let bounds = window.frame else {
                    throw MacIssue("I couldn’t verify the scroll area.")
                }
                let pointer = Displays.pointer
                let p = bounds.contains(pointer) ? pointer : CGPoint(x: bounds.midX, y: bounds.midY)
                guard Apps.pidAt(p, excluding: [getpid()]) == identity.pid else {
                    throw MacIssue("The scroll area is covered.")
                }
                let proof = Witness(app: root)
                try Sight.guardTarget(app, identity)
                guard FocusSnapshot.neutralModifiers else { throw MacIssue("Release the modifier keys first.") }
                try LocalInput.point(p, in: identity.pid, scroll: down)
                return try await Self.evidence(proof, app: app, id: identity, summary: "Scrolled in \(appName).")
            }
        default: throw MacIssue("Unknown desktop action.")
        }
    }

    nonisolated private static func controls(_ app: NSRunningApplication, id: ProcessIdentity, stop: StopToken) throws
        -> ([ControlLabel], [AXNode], Bool) {
        let root = AXNode.application(pid: id.pid)
        AXUIElementSetMessagingTimeout(root.element, 0.18)
        guard let window = root.windowWithFocus else { return ([], [], false) }
        let deadline = Timebase.now + 0.85
        var stack = [window], candidates = [ControlLabel](), nodes = [AXNode]()
        var visited = 0
        while !stack.isEmpty && visited < 1600 && Timebase.now < deadline {
            let n = stack.removeLast()
            visited += 1
            try stop.check()
            if n.sensitive { continue }
            if AXNode.pressRoles.contains(n.role) {
                guard let frame = n.frame, frame.width > 1, frame.height > 1 else { continue }
                let labels = [n.title, n.label].map(\.trimmed).filter { !$0.isEmpty }
                if !labels.isEmpty {
                    candidates.append(.init(names: labels, enabled: n.enabled))
                    nodes.append(n)
                }
            } else if !n.isText { stack.append(contentsOf: n.children.reversed()) }
        }
        return (candidates, nodes, stack.isEmpty)
    }

    private func target(_ requested: String, app: NSRunningApplication, identity: ProcessIdentity,
                        policy: ControlPolicy, pointOnly: Bool) async throws -> DesktopProposal {
        let appName = app.localizedName ?? "the active app"
        let identifier = app.bundleIdentifier ?? ""
        let choice = TargetChoice(requested)
        let label = choice.label
        guard (1...200).contains(label.count), !label.contains("\n") else { throw MacIssue("Describe a single visible control.") }
        if !pointOnly && AppNames.requiresNamedControl(identifier) && ControlLabel.highImpact(label) {
            throw MacIssue("Use the direct voice command to send mail or start work in T3.")
        }
        if choice.pointer || choice.grid != nil {
            guard !AppNames.requiresNamedControl(identifier) else { throw MacIssue("Name the control in this app.") }
            let pointer = Displays.pointer
            let frame = try await Sight.frame(for: app, identity: identity, wholeDisplay: false)
            let location: CGPoint
            if let grid = choice.grid {
                guard let center = TargetChoice.center(grid, in: frame.windowBounds) else {
                    throw MacIssue("Say “click grid five” using one to nine, left to right, top to bottom.")
                }
                location = center
            } else { location = pointer }
            guard let point = frame.mapping.toShot(location.x, location.y),
                  Apps.window(location, excluding: [getpid()])?.1 == frame.windowID else {
                throw MacIssue("The pointer isn’t over the active window. Name a control instead.")
            }
            return try marked(frame, point: point, label: label, method: choice.pointer ? "Pointer" : "Window grid", app: app, identity: identity, pointOnly: pointOnly)
        }
        if FocusSnapshot.electronApps.contains(identifier) { _ = FocusSnapshot.current(prepareElectron: true) }
        let (candidates, nodes, complete) = try await DispatchQueue.global(qos: .userInitiated).work { stop in
            try Self.controls(app, id: identity, stop: stop)
        }
        try Sight.guardTarget(app, identity)
        var match = ControlLabel.match(label, candidates: candidates, complete: complete)
        if let ordinal = choice.index, complete {
            let hits = candidates.indices.filter { i in candidates[i].names.contains { $0.folded == label.folded } }
            if !hits.isEmpty {
                let frames = hits.compactMap { nodes[$0].frame }
                guard frames.count == hits.count, let i = TargetChoice.ordered(frames, index: ordinal) else {
                    throw MacIssue("I couldn’t identify that numbered control.")
                }
                match = candidates[hits[i]].enabled ? .exact(hits[i]) : .disabled
            }
        }
        switch match {
        case .ambiguous: throw MacIssue("More than one control says “\(label)”. Say “click the second \(label)” or describe its location.")
        case .disabled: throw MacIssue("“\(label)” is disabled.")
        case .exact(let index):
            let node = nodes[index]
            guard let snapshot = node.stamp else { throw MacIssue("That control disappeared.") }
            let point = snapshot.center
            if pointOnly { return DesktopProposal(point: point, app: appName) { Outcome("Here’s \(label).") } }
            if AppNames.requiresNamedControl(identifier), candidates[index].names.contains(where: ControlLabel.highImpact) {
                throw MacIssue("Use the direct voice command for this action.")
            }
            let review = choice.index == nil && candidates[index].safeWithoutReview ? nil :
                Review(kind: .click, title: "Click “\(label)” in \(appName)?", details: candidates[index].names.joined(separator: " · "))
            return DesktopProposal(review: review, point: point, app: appName) {
                try Sight.guardTarget(app, identity)
                let witness = Witness(app: AXNode.application(pid: identity.pid), control: node)
                guard snapshot.pid == identity.pid, node.enabled, !node.insideProtectedControl, FocusSnapshot.neutralModifiers,
                      [node.title, node.label].map(\.trimmed).filter({ !$0.isEmpty }) == candidates[index].names,
                      Apps.pidAt(point, excluding: [getpid()]) == identity.pid,
                      node.stamp == snapshot,
                      node.actions.contains(kAXPressAction) else { throw MacIssue("That control changed. I stopped.") }
                try Sight.guardTarget(app, identity)
                guard node.perform(kAXPressAction) else { throw MacIssue("I couldn’t verify the press. I won’t repeat it.") }
                return try await Self.evidence(witness, app: app, id: identity, control: node, summary: "Pressed \(label).")
            }
        case .incomplete:
            if candidates.contains(where: { $0.names.map(\.folded).contains(label.folded) }) {
                throw MacIssue("I couldn’t check for duplicate controls. Describe the location.")
            }
        case .none: break
        }
        guard policy.dexter || (policy.cloudVision && policy.planner) else {
            throw MacIssue("I can’t find that control in Accessibility. Enable Dexter to use visual targeting.")
        }
        let frame = try await Sight.frame(for: app, identity: identity, wholeDisplay: false)
        let labels = try await frame.visibleLabels(matching: label)
        if let ordinal = choice.index {
            guard let i = TargetChoice.ordered(labels, index: ordinal) else { throw MacIssue("I couldn’t verify that numbered label.") }
            let point = CGPoint(x: labels[i].midX, y: labels[i].midY)
            return try marked(frame, point: point, label: requested, method: "On-device text recognition",
                              app: app, identity: identity, pointOnly: pointOnly)
        }
        guard labels.count <= 1 else { throw MacIssue("I see multiple matches. Describe the row or location.") }
        var point: CGPoint?
        var method = "Dexter"
        if policy.dexter && dexter.assets.hasDexter {
            do {
                point = try await dexter.locate("Click the \(label).", jpeg: frame.jpeg(), width: frame.width, height: frame.height)
            } catch {
                try Task.checkCancellation()
                if labels.isEmpty && (!policy.cloudVision || !policy.planner) { throw error }
            }
        }
        if point == nil, let labelBox = labels.first {
            point = CGPoint(x: labelBox.midX, y: labelBox.midY)
            method = "On-device text recognition"
        }
        if point == nil, policy.cloudVision, policy.planner {
            // Even with Whole Screen selected, never upload the full desktop.
            return DesktopProposal(app: appName, locateAfterConsent: { [self] in
                try Sight.guardTarget(app, identity)
                guard let point = try await planner.locate(label, jpeg: frame.jpeg(), width: frame.width, height: frame.height)
                else { throw MacIssue("I couldn’t identify that control.") }
                return try marked(frame, point: point, label: label, method: "ChatGPT vision", app: app,
                                  identity: identity, pointOnly: pointOnly)
            }, perform: { throw MacIssue("Image sharing needs consent.") })
        }
        let safeScene = frame
        guard let point, safeScene.windowBounds.contains(safeScene.global(point)) else {
            throw MacIssue("I couldn’t identify “\(label)”. Try describing its position.")
        }
        if let text = labels.first, !safeScene.mapping.agreesWithLabel(text, at: point, appID: identifier) {
            throw MacIssue("The label and pointer disagree. I didn’t click.")
        }
        return try marked(safeScene, point: point, label: label, method: method, app: app, identity: identity, pointOnly: pointOnly)
    }

    private func marked(_ safeScene: VisualFrame, point: CGPoint, label: String, method: String,
                        app: NSRunningApplication, identity: ProcessIdentity, pointOnly: Bool) throws -> DesktopProposal {
        let appName = app.localizedName ?? "the active app"
        let identifier = app.bundleIdentifier ?? ""
        try Sight.guardTarget(app, identity)
        let global = safeScene.global(point)
        guard safeScene.windowBounds.contains(global), Apps.window(global, excluding: [getpid()])?.1 == safeScene.windowID
        else { throw MacIssue("That spot is outside the active window or covered.") }
        let axHit = AXNode.application(pid: identity.pid).element(at: global)
        if axHit?.insideProtectedControl == true { throw MacIssue("That control is protected.") }
        if pointOnly { return DesktopProposal(point: global, app: appName) { Outcome("Here’s the likely location of \(label).") } }
        let hitLabel = axHit?.associatedLabel ?? ""
        if AppNames.requiresNamedControl(identifier), ControlLabel.highImpact(hitLabel) {
            throw MacIssue("Use the direct voice command for this action.")
        }
        let review = Review(kind: .click, title: "Click the marked spot in \(appName)?",
                            details: "\(method) located “\(label)”.\n" + (hitLabel.isEmpty ? "Check the ring before confirming." : hitLabel.abbreviated(180)))
        return DesktopProposal(review: review, point: global, app: appName) {
            let fresh = try await Sight.frame(for: app, identity: identity, wholeDisplay: safeScene.wholeDisplay)
            let current = AXNode.application(pid: identity.pid).element(at: global)
            guard safeScene.matches(fresh, near: point), Apps.pidAt(global, excluding: [getpid()]) == identity.pid,
                  Apps.window(global, excluding: [getpid()])?.1 == safeScene.windowID,
                  current?.insideProtectedControl != true, (current?.associatedLabel ?? "") == hitLabel,
                  FocusSnapshot.neutralModifiers else {
                throw MacIssue("The marked area moved or is covered. I didn’t click.")
            }
            try Sight.guardTarget(app, identity)
            try LocalInput.point(global, in: identity.pid)
            try await Task.sleep(for: .milliseconds(300))
            guard let result = try? await Sight.frame(for: app, identity: identity, wholeDisplay: fresh.wholeDisplay),
                  !fresh.matches(result, near: point) else {
                return Outcome("Clicked once. I couldn’t verify the result.", verified: false)
            }
            return Outcome("Clicked once. The marked area changed.")
        }
    }
}

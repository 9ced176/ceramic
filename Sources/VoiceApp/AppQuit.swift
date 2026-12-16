import AppKit

@MainActor
struct AppQuit {
    let name: String
    let identifier: String
    let current: () -> Bool
    let request: () -> Bool
    let terminated: () -> Bool
    var protected: () -> Bool = { FocusSnapshot.isProtectedNow() }
    var pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }

    static func live(_ name: String, _ policy: ControlPolicy) throws -> DesktopProposal {
        let (target, id) = try Desktop.target(name)
        guard case .app(let path) = target else { throw MacIssue("Name one running application.") }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        func matches() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
        }
        let apps = matches()
        guard apps.count == 1, let app = apps.first, app.activationPolicy == .regular,
              let identity = ProcessIdentity.of(app.processIdentifier) else {
            throw MacIssue("I couldn’t identify one running copy of \(name).")
        }
        return try AppQuit(name: app.localizedName ?? name, identifier: id, current: {
            matches().count == 1 && !app.isTerminated && app.bundleURL?.resolvingSymlinksInPath() == url &&
                ProcessIdentity.of(app.processIdentifier) == identity
        }, request: { app.terminate() }, terminated: { app.isTerminated }).proposal(policy)
    }

    func proposal(_ policy: ControlPolicy) throws -> DesktopProposal {
        try policy.scope.require(identifier)
        try policy.requireIntegration(for: identifier)
        guard !["com.apple.finder", "com.apple.dock", "com.apple.systemuiserver"].contains(identifier.lowercased()),
              identifier != Bundle.main.bundleIdentifier, !FocusSnapshot.restrictedOwner(identifier),
              current() else { throw MacIssue("I can’t safely identify that app to quit.") }
        if policy.guide { return DesktopProposal { Outcome("In \(name), press Command Q to quit.") } }
        let review = Review(kind: .quit, title: "Quit \(name)?", details: "Save prompts will stay open for you.")
        return DesktopProposal(review: review, app: name) {
            try Task.checkCancellation()
            guard !protected(), current() else { throw MacIssue("The target changed or input is protected. I stopped.") }
            if request() {
                for _ in 0..<30 {
                    if terminated() { return Outcome("Quit \(name).") }
                    try await pause()
                }
            }
            return Outcome("I couldn’t verify that \(name) quit. Check for a save prompt.", verified: false)
        }
    }
}

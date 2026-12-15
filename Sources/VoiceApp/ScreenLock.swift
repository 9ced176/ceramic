import AppKit
import Combine

/// A local, whole-session command. Posting the shortcut alone does not prove
/// that macOS locked, and a delayed notification must never trigger a retry.
@MainActor
struct ScreenLock {
    static let didLock = Notification.Name("com.apple.screenIsLocked")
    var notifications: NotificationCenter = DistributedNotificationCenter.default()
    var canPost: () -> Bool = { CGPreflightPostEventAccess() }
    var protectedInput: () -> Bool = { FocusSnapshot.isProtectedNow() }
    var neutralModifiers: () -> Bool = { FocusSnapshot.neutralModifiers }
    var send: (Shortcut) throws -> Void = { try LocalInput.send($0, to: nil) }

    func proposal(_ policy: ControlPolicy) throws -> DesktopProposal {
        guard policy.scope == .screen else { throw MacIssue("Locking your Mac requires Whole Screen.") }
        if policy.guide {
            return DesktopProposal { Outcome("Press Control + Command + Q to lock your Mac.") }
        }
        return DesktopProposal {
            try Task.checkCancellation()
            guard canPost() else { throw MacIssue("Allow Accessibility to lock your Mac.") }
            guard !protectedInput() else { throw MacIssue("Stopped for privacy.") }
            guard neutralModifiers() else { throw MacIssue("Release the modifier keys before locking your Mac.") }
            guard let shortcut = Shortcut("control+cmd+q") else { throw MacIssue("Lock Screen is unavailable.") }

            var locked = false
            let observation = notifications.publisher(for: Self.didLock).receive(on: DispatchQueue.main)
                .sink { _ in locked = true }
            defer { observation.cancel() }
            try Task.checkCancellation()
            try send(shortcut)
            // The normal lock handler also stops the microphone and cancels
            // this turn. If the Mac stays awake, never announce success.
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(75))
                if locked { return Outcome("Screen locked.") }
            }
            return Outcome("I couldn’t verify the lock. Press Control + Command + Q to lock your Mac.", verified: false)
        }
    }
}

import AppKit
import Foundation
import DesktopIPC

@MainActor
final class RemoteRequest {
    let ticket: DeskTicket
    let policy: ControlPolicy
    let action: DesktopAction
    let origin: pid_t?
    var proposal: DesktopProposal?
    var pass: Approval
    var task: Task<Void, Never>?

    init(ticket: DeskTicket, policy: ControlPolicy, action: DesktopAction, origin: pid_t?, pass: Approval) {
        self.ticket = ticket
        self.policy = policy
        self.action = action
        self.origin = origin
        self.pass = pass
    }
    func decline() {
        task?.cancel()
        ticket.resolve(DeskResponse("Desktop request stopped. Check before continuing."))
    }
}

extension DesktopAction {
    static func remote(_ request: DeskRequest) -> Self? {
        guard request.valid else { return nil }
        let value = request.target
        switch request.action {
        case "open" where !value.contains("/") && !value.contains(":"): return .open(value)
        case "show": return .target(value, pointOnly: true)
        case "click" where !ControlLabel.highImpact(value): return .target(value, pointOnly: false)
        case "scroll" where ["up", "down"].contains(value): return .scroll(down: value == "down")
        case "space" where ["left", "right"].contains(value): return .space(right: value == "right")
        case "insert": return .insert(value)
        case "shortcut": return ShortcutAction(rawValue: value).map(Self.shortcut)
        default: return nil
        }
    }
}

extension MacModel {
    func accept(_ request: DeskRequest, ticket: DeskTicket) {
        guard ticket.open else { return }
        if request.action == "status", request.valid {
            let state = canRequest ? (showing || external != nil ? "Busy" : "Ready for local review") : "Desktop requests unavailable"
            ticket.resolve(DeskResponse("Desktop control · " + state, accepted: true, verified: true))
            return
        }
        guard canRequest, external == nil, !showing, !conversation.waiting, !speaking,
              let action = DesktopAction.remote(request) else {
            ticket.resolve(DeskResponse("\(AppIdentity.name) is busy, access is off, or that action is unsupported."))
            return
        }
        // Never accept text instructions from a planner via this bridge.
        // Only the typed action schema above can reach the native executor.
        var policy = settings.policy
        policy.planner = false
        policy.cloudVision = false
        let app = isolated ? nil : Apps.frontmost
        let whereText = app?.localizedName.map { "Active app · " + $0 + "\n" } ?? ""
        let context = policy.guide ? "Guide only" : "One action"
        let review = Review(kind: .request, title: "Allow a desktop request?",
                            details: "T3 desktop helper · " + context + " · " + policy.scope.title + "\n" + whereText + "\n" + action.summary)
        let pass = Approval(review, voiceAllowed: false)
        external = RemoteRequest(ticket: ticket, policy: policy, action: action, origin: app?.processIdentifier, pass: pass)
        show(.review(pass))
    }

    func disconnected(_ ticket: DeskTicket) {
        if external?.ticket === ticket { cancelTurn() }
    }

    func approveExternal(_ id: UUID) {
        guard let request = external, request.pass.id == id else { return }
        guard request.ticket.open, request.pass.deadline > Timebase.now, canRequest,
              isolated || (Apps.frontmost?.processIdentifier == request.origin && !FocusSnapshot.isProtectedNow()) else {
            cancelTurn()
            show(.failure("The desktop request changed or expired."))
            return
        }
        hideResult()
        desktop.highlight(nil)
        working = "Checking the T3 request…"
        request.task = Task { [weak self, weak request] in
            guard let self, let request, request.ticket.open, self.external === request else { return }
            do {
                let proposal: DesktopProposal
                if let prepared = request.proposal { proposal = prepared }
                else {
                    proposal = try await self.desktop.prepare(request.action, policy: request.policy)
                    try Task.checkCancellation()
                    guard self.external === request && request.ticket.open else { return }
                    self.desktop.highlight(proposal.point)
                    if let review = proposal.review {
                        request.pass = Approval(review, voiceAllowed: false)
                        request.proposal = proposal
                        self.working = nil
                        self.show(.review(request.pass))
                        return
                    }
                }
                try Task.checkCancellation()
                guard request.ticket.open, self.external === request else { return }
                let outcome = try await proposal.perform()
                try Task.checkCancellation()
                guard self.external === request else { return }
                self.working = nil
                self.external = nil
                // Outbound replies are fixed receipts, never arbitrary AX,
                // screenshot, connector, clipboard or focus contents.
                let guided: Bool
                if case .target(_, true) = request.action { guided = true } else { guided = request.policy.guide }
                let text = guided ? "Guide shown on the Mac." :
                    (outcome.verified ? "\(AppIdentity.name) observed the action’s effect." : "Action attempted once. Result unverified. Do not repeat.")
                request.ticket.resolve(DeskResponse(text, accepted: true, verified: outcome.verified))
                self.show(outcome.verified ? .message(outcome.text) : .unverified(outcome.text))
            } catch {
                guard self.external === request, !Task.isCancelled else { return }
                self.cancelTurn()
                self.show(.failure((error as? MacIssue)?.message ?? "Couldn’t complete the T3 request."))
            }
        }
    }
}

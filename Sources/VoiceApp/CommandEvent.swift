import Foundation
import OSLog

/// Only fixed event names reach the macOS log. Never pass user-provided data.
enum CommandEvent: String {
    case commandStarted, conversationStarted, focusChanged, rejectedInput, noSpeech, echoFiltered
    case routinePlan, complexPlan, followUpPlan, clarificationLimit
    case localRoute, plannerRoute, appAlias, openRequested, targetMissing
    case launchRequested, foregroundVerified, foregroundUnverified
    case directInsertion, pasteInsertion, pasteBlocked, textVerified, editUncertain, fieldMoved, noWriter, localCopy
    case failed, clarification, unverified, responded

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "local.desktop.voice", category: "command")
    func record() {
        Self.logger.notice("\(rawValue, privacy: .public)")
    }
}

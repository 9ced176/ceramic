import AppKit
import Contacts
import Carbon

/// The only Mail automation here is creation or revision of an unsent message.
/// Parameters are Apple event descriptors, never AppleScript source or shell text.
@MainActor
enum MailComposer {
    static let bundleID = AppNames.appleMail
    static let scriptSource = """
    on matchesText(actualText, proposedText)
        considering case, diacriticals, punctuation, white space
            return actualText is proposedText or actualText is (proposedText & linefeed) or actualText is (proposedText & return)
        end considering
    end matchesText

    on draftmessage(originalID, originalWindow, originalText, mailTitle, mailText, mailAddress, oldAddress, oldSender)
        with timeout of 5 seconds
            tell application id "com.apple.mail"
                if originalID is "" then
                    set existingWindows to id of every window
                    set theDraft to make new outgoing message with properties {subject:mailTitle, content:mailText, visible:false}
                    if mailAddress is not "" then
                        make new to recipient at end of to recipients of theDraft with properties {address:mailAddress}
                    end if
                    set visible of theDraft to true
                    activate
                    repeat 20 times
                        if frontmost and (count of windows) > 0 then
                            if (id of front window) is not in existingWindows then exit repeat
                        end if
                        delay 0.05
                    end repeat
                    if not frontmost or (count of windows) is 0 then return {}
                    if (id of front window) is in existingWindows then return {}
                    set addedWindows to 0
                    repeat with windowID in (id of every window)
                        if (contents of windowID) is not in existingWindows then set addedWindows to addedWindows + 1
                    end repeat
                    if addedWindows is not 1 then return {}
                else
                    if not frontmost or (count of windows) is 0 then return {}
                    if (id of front window as text) is not originalWindow then return {}
                    set theDraft to outgoing message id (originalID as integer)
                    if not (visible of theDraft) then return {}
                    if (id of theDraft as text) is not originalID then return {}
                    if (count of cc recipients of theDraft) is not 0 then return {}
                    if (count of bcc recipients of theDraft) is not 0 then return {}
                    if (sender of theDraft as text) is not oldSender then return {}
                    if oldAddress is "" then
                        if (count of to recipients of theDraft) is not 0 then return {}
                    else
                        if (count of to recipients of theDraft) is not 1 then return {}
                        if oldAddress is not mailAddress then return {}
                        if (address of first to recipient of theDraft as text) is not oldAddress then return {}
                    end if
                    considering case, diacriticals, punctuation, white space
                        if (subject of theDraft as text) is not mailTitle then return {}
                    end considering
                    if (count of attachments of content of theDraft) > 0 then return {}
                    if mailText is not originalText then
                        if message signature of theDraft is not missing value then return {}
                        if (count of attribute runs of content of theDraft) > 1 then return {}
                    end if
                    if not (my matchesText(content of theDraft as text, originalText)) then return {}
                    if not frontmost or (id of front window as text) is not originalWindow then return {}
                    if oldAddress is "" and mailAddress is not "" then
                        if mailText is not originalText then return {}
                        make new to recipient at end of to recipients of theDraft with properties {address:mailAddress}
                    else
                        set content of theDraft to mailText
                    end if
                end if
                if not (visible of theDraft) or (count of windows) is 0 then return {}
                if (subject of theDraft as text) is not mailTitle then return {}
                if not (my matchesText(content of theDraft as text, mailText)) then return {}
                if mailAddress is not "" then
                    if (count of to recipients of theDraft) is not 1 then return {}
                    if (address of first to recipient of theDraft as text) is not mailAddress then return {}
                end if
                return {(id of theDraft as text), (id of front window as text), (sender of theDraft as text)}
            end tell
        end timeout
    end draftmessage
    """

    static func invocation(_ parameters: [String]) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "draftmessage"), forKeyword: AEKeyword(keyASSubroutineName))
        let values = NSAppleEventDescriptor.list()
        for (i, parameter) in parameters.enumerated() {
            values.insert(NSAppleEventDescriptor(string: parameter), at: i + 1)
        }
        event.setParam(values, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    nonisolated static func uniqueAddress(_ name: String, among people: [CNContact]) -> String {
        let matches = people.filter { person in
            let full = (person.givenName + " " + person.familyName).trimmed
            return [person.givenName.folded, full.folded].contains(name.folded)
        }
        guard matches.count == 1, let addresses = matches.first?.emailAddresses, addresses.count == 1,
              let address = addresses.first?.value as String?, NewMessage.validAddress(address)
        else { return "" }
        return address
    }

    private nonisolated static func lookup(_ name: String) async -> String {
        let store = CNContactStore()
        do {
            if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
                _ = try await store.requestAccess(for: .contacts)
            }
            // A limited book can hide another matching name, so do not guess.
            guard CNContactStore.authorizationStatus(for: .contacts) == .authorized, !Task.isCancelled else { return "" }
            let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
            let people = try store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: name),
                                                  keysToFetch: keys)
            return uniqueAddress(name, among: people)
        } catch { return "" }
    }

    static func write(_ contents: NewMessage, prior: UnsentLetter?) async throws -> MessageWindow {
        let previous = prior?.window
        let changed = MacIssue("The draft or Mail window changed. Check it before editing again.")
        let fallback = MacIssue("I couldn’t verify a draft in Mail. Here’s a copy.")
        let address: String
        if let previous {
            guard let app = Apps.frontmost, app.bundleIdentifier == bundleID,
                  app.processIdentifier == previous.process, prior?.contents.subject == contents.subject else { throw changed }
            if let choice = contents.recipient, prior?.contents.recipient != choice {
                guard previous.address.isEmpty, contents.body == prior?.contents.body else { throw changed }
                switch choice {
                case .address(let value):
                    guard NewMessage.validAddress(value) else { throw DraftError.unresolvedAddress }
                    address = value
                case .fullName(let value): address = await lookup(value)
                }
                guard !address.isEmpty else { throw DraftError.unresolvedAddress }
            } else { address = previous.address }
        } else {
            guard prior == nil else { throw changed }
            address = await lookup(contents.name)
        }
        try Task.checkCancellation()
        guard !FocusSnapshot.isProtectedNow() else { throw DraftError.privateFocus }
        guard let script = NSAppleScript(source: scriptSource) else { throw fallback }
        let request = invocation([previous?.messageID ?? "", previous?.windowID ?? "", prior?.contents.body ?? "",
                                  contents.subject, contents.body, address, previous?.address ?? "", previous?.sender ?? ""])
        var error: NSDictionary?
        let reply = script.executeAppleEvent(request, error: &error)
        guard !FocusSnapshot.isProtectedNow() else { throw DraftError.privateFocus }
        if error?[NSAppleScript.errorNumber] as? Int == -1743 {
            throw MacIssue("Allow Ceramic to control Mail in Privacy & Security → Automation, or copy the draft.")
        }
        guard error == nil, reply.numberOfItems == 3,
              let sender = reply.atIndex(3)?.stringValue, !sender.isEmpty,
              let id = reply.atIndex(1)?.stringValue, Int(id) != nil,
              let window = reply.atIndex(2)?.stringValue, Int(window) != nil,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
              previous == nil || (previous?.messageID == id && previous?.windowID == window &&
                                  previous?.process == app.processIdentifier)
        else { throw previous == nil ? fallback : changed }
        return MessageWindow(messageID: id, windowID: window, address: address, process: app.processIdentifier, sender: sender)
    }
}

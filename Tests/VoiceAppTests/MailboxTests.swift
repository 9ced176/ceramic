import Foundation
import Testing
@testable import VoiceApp

/// Mirrors the connector's structured JSON. This double has no network
/// implementation. Track writes separately from verification reads.
private final class SyntheticConnector: MailConnection {
    var methods = [MailMethod]()
    var arguments = [Object]()
    var account: String = "demo@example.com"
    var isPrimary = true
    var returned: Object?
    var hasDraft = false
    var drafts: [Object] = []
    var shared = false
    var autoDraft = false
    var missingThread = false
    var newer = false
    var externalEdit: Object = [:]
    var body = ""
    var state = "idle"
    var sender = "Morgan <morgan@example.com>"
    var incompleteSend = false
    var sendCount: Int { methods.filter { $0 == .send }.count }
    var draftCount: Int { methods.filter { $0 == .draft }.count }

    func call(_ method: MailMethod, _ args: Object) throws -> Object {
        methods.append(method)
        arguments.append(args)
        let tid = "fictional-inbox-1"
        switch method {
        case .accounts:
            return ["accounts": [["accountEmail": account, "isPrimary": isPrimary] as Object,
                                  ["accountEmail": "second@example.com", "isPrimary": false] as Object]]
        case .search:
            if let returned { return returned }
            let item: Object = ["thread_id": tid, "subject": "Design review", "last_message_at": "2026-04-11",
                                "participants": ["demo@example.com", sender]]
            return ["threads": [item, item]]
        case .read:
            func item(_ who: String, _ id: String, _ day: String, _ text: String, labels: [String] = []) -> Object {
                ["thread_id": tid, "from": who, "message_id": id, "sent_at": "2026-04-" + day + "T12:22:11Z",
                 "body": text, "subject": "Design review", "labels": labels]
            }
            return ["thread_id": missingThread ? "changed" : tid, "has_draft": hasDraft,
                    "last_message_id": newer ? "newer" : "correct", "shared": shared, "user_is_participant": true,
                    "messages": [item(sender, "correct", "12", "Tuesday?\nOn Monday I wrote:\nSecret notes"),
                                 item(sender, "previous", "01", "Superseded"),
                                 item(account, "outgoing", "13", "My own message", labels: ["SENT"]),
                                 item("Other <other@example.com>", "different", "14", "Not Morgan"),
                                 item(sender, "draft", "16", "Never use this", labels: ["DRAFT"])]]
        case .drafts: return ["drafts": drafts]
        case .draft:
            body = args.string("body")
            hasDraft = true
            return ["draft": ["draft_id": "reply-1", "thread_id": tid]]
        case .inspect:
            let proof: Object = ["from": account, "acting_email": account, "to": [sender], "cc": [], "bcc": [], "attachments": [],
                                "draft_id": "reply-1", "thread_id": tid, "subject": "Re: Design review", "body": body,
                                "action": "reply", "in_reply_to_message_id": "correct", "is_auto_draft": autoDraft, "updated_at": "2026-04-12"]
            return proof.merging(externalEdit) { _, new in new }
        case .status: return ["draft_id": "reply-1", "state": state]
        case .send:
            if incompleteSend { return ["status": "pending"] }
            return ["success": true, "conflict": false, "thread_id": tid, "message_id": "test-outgoing", "status": "pending",
                    "undo_token": "test-only", "sent_at": "", "undo_expires_at": "2089-01-01T01:00:00Z"]
        case .undo: return ["success": true]
        }
    }
    func selected() throws -> MailMessage {
        let list = try Mailbox.search(.init(sender: "Morgan", subject: "Design"), using: self)
        let hit = try #require(list.first)
        return try Mailbox.read(hit, using: self)
    }
    func proof(_ body: String = "Tuesday is good.") throws -> DraftProof {
        try Mailbox.draft(selected(), body: body, previous: nil, using: self)
    }
}

@Suite struct MailboxTests {
    @Test func addressValidationExcludesListsSpoofsAndInjectedHeaders() {
        #expect(Mailbox.email("Morgan <MORGAN@example.com>") == "morgan@example.com")
        for bad in ["a@example.com,b@example.com", "Morgan <a@example.com> <b@example.com>", "a@example.com\nBcc: someone@example.com",
                    "a@example.com\u{202E}", "missing", "Alice@example.com <eve@example.com>", "user@example"] {
            #expect(Mailbox.email(bad) == nil)
        }
    }
    @Test func choosePrimaryOrExplicitMailboxAndNarrowResults() throws {
        let api = SyntheticConnector()
        let list = try Mailbox.search(.init(sender: "Morgan", subject: "design"), using: api)
        #expect(list.count == 1)
        #expect(list[0].account == api.account)
        #expect(api.arguments.last?.strings("from") == ["Morgan"])
        #expect(api.arguments.last?.string("subject_contains") == "design")
        #expect(api.arguments.last?.string("acting_email") == "demo@example.com")
        api.isPrimary = false
        #expect(throws: MacIssue.self) { try Mailbox.search(.init(sender: "Morgan"), using: api) }
        #expect(throws: MacIssue.self) { try Mailbox.search(.init(sender: "Morgan", account: "unknown@example.com"), using: api) }
        let proxy = try Mailbox.search(.init(subject: "design", account: "second@example.com"), using: api)
        #expect(proxy.first?.account == "second@example.com")
        #expect(throws: MacIssue.self) { try Mailbox.search(.init(), using: api) }
        #expect(api.sendCount + api.draftCount == 0)
    }
    @Test func fallbackSearchNeverDropsBothFilters() throws {
        let api = SyntheticConnector()
        api.returned = ["threads": [Object]()]
        let results = try Mailbox.search(.init(sender: "Morgan Hale", subject: "the review"), using: api)
        #expect(results.isEmpty)
        #expect(api.arguments.last?.string("body_contains") == "review")
        #expect(api.arguments.last?.strings("from") == ["Morgan"])
        #expect(api.arguments.dropFirst().allSatisfy { !$0.strings("from").isEmpty && $0.string("acting_email") == api.account })
        #expect(api.methods.count <= 5)
    }
    @Test func readIsBoundToTheSenderAndLatestInboundMessage() throws {
        let api = SyntheticConnector()
        let selection = try api.selected()
        #expect(selection.messageID == "correct")
        let params = try #require(api.arguments.last)
        #expect(params["include_comments"] as? Bool == false)
        #expect(params["include_drafts"] as? Bool == false)
        #expect(selection.context().contains("Tuesday?"))
        #expect(!selection.context().contains("Secret notes"))
        #expect(!selection.context().contains("Superseded"))
        #expect(!selection.context().contains("Never use this"))
        api.missingThread = true
        #expect(throws: MacIssue.self) { try api.selected() }
        api.missingThread = false
        api.sender = "Different <other@example.com>"
        #expect(throws: MacIssue.self) { try api.selected() }
    }
    @Test func aBodySearchNeverHandsOffUnrelatedOrQuotedMessages() throws {
        let api = SyntheticConnector()
        var hit = try api.selected().hit
        hit.requestedTopic = "Tuesday"
        #expect(try Mailbox.read(hit, using: api).messageID == "correct")
        for missing in ["Secret notes", "My own message", "Not Morgan", "Never use this"] {
            hit.requestedTopic = missing
            #expect(throws: MacIssue.self) { try Mailbox.read(hit, using: api) }
        }
    }
    @Test func escapedLiteralAndRevisionReadBackBeforeSend() throws {
        let api = SyntheticConnector()
        let mail = try api.selected()
        let desired = "See <b>terms</b> & the \"layout\".\nTuesday?"
        let draft = try Mailbox.draft(mail, body: desired, previous: nil, using: api)
        let first = try #require(api.methods.firstIndex(of: .draft))
        let params = api.arguments[first]
        #expect(params.string("type") == "reply")
        #expect(params.string("message_id") == mail.messageID)
        #expect(params.string("thread_id") == mail.hit.threadID)
        #expect(params.string("from") == api.account && params.strings("to") == ["morgan@example.com"])
        #expect(params["instructions"] == nil)
        #expect(params.string("body").contains("&lt;b&gt;"))
        #expect(draft.body == desired)
        let next = try Mailbox.draft(mail, body: "Friday instead.", previous: draft, using: api)
        #expect(next.id == draft.id)
        #expect(api.arguments[try #require(api.methods.lastIndex(of: .draft))].string("draft_id") == draft.id)
        #expect(api.sendCount == 0)
        let receipt = try Mailbox.send(next, using: api)
        #expect(receipt.canUndo && receipt.summary.contains("Queued"))
        #expect(api.sendCount == 1)
        #expect(api.methods.suffix(4) == [.read, .status, .inspect, .send])
        #expect(api.arguments.last?["undo_timeout"] as? Int == 1)
        #expect(api.arguments.last?.string("draft_id") == next.id)
    }
    @Test func draftCannotOverwriteUnrelatedWork() throws {
        for condition in ["shared", "shownDraft", "newDraft", "newMessage"] {
            let api = SyntheticConnector()
            let original = try api.selected()
            switch condition {
            case "shared": api.shared = true
            case "shownDraft": api.hasDraft = true
            case "newDraft": api.drafts = [["draft_id": "someone-else"]]
            default: api.newer = true
            }
            #expect(throws: MacIssue.self) { try Mailbox.draft(original, body: "Please change it.", previous: nil, using: api) }
            #expect(api.draftCount == 0 && api.sendCount == 0)
        }
    }
    @Test func everyChangeAfterReviewFailsClosed() throws {
        let edits: [Object] = [
            ["to": ["other@example.com"]], ["to": ["morgan@example.com", "other@example.com"]],
            ["from": "other@example.com"], ["cc": ["copy@example.com"]], ["bcc": ["blind@example.com"]],
            ["attachments": [["name": "new.png"]]], ["acting_email": "other@example.com"], ["body": "<div>Changed</div>"],
            ["body": "<img src=\"https://invalid.example/\">"], ["body": "<a href=\"https://invalid.example/\">Text</a>"],
            ["body": "<div style=\"background-image:url(https://invalid.example/p)\">Tuesday is good.</div>"],
            ["body": "<svg><image href=\"https://invalid.example/\"/></svg>"],
            ["body": "<link rel=\"stylesheet\" href=\"https://invalid.example/\">Tuesday is good."],
            ["body": "<div onmouseover=\"alert(1)\">Tuesday is good.</div>"],
            ["scheduled_for": "tomorrow"], ["in_reply_to_message_id": "different"], ["quoted_content": "new history"],
            ["updated_at": "changed"], ["action": "forward"], ["draft_id": "different"], ["thread_id": "different"]]
        for edit in edits {
            let api = SyntheticConnector()
            let proof = try api.proof()
            api.externalEdit = edit
            #expect(throws: MacIssue.self) { try Mailbox.send(proof, using: api) }
            #expect(api.sendCount == 0)
        }
        for condition in ["shared", "auto", "new", "pending", "closed", "unknown"] {
            let api = SyntheticConnector()
            let proof = try api.proof()
            switch condition {
            case "shared": api.shared = true
            case "auto": api.autoDraft = true
            case "new": api.newer = true
            default: api.state = condition
            }
            #expect(throws: MacIssue.self) { try Mailbox.send(proof, using: api) }
            #expect(api.sendCount == 0)
        }
    }
    @Test func uncertainSendNeverRetries() throws {
        let api = SyntheticConnector()
        let proof = try api.proof()
        api.incompleteSend = true
        #expect(throws: MacIssue.self) { try Mailbox.send(proof, using: api) }
        #expect(api.sendCount == 1)
    }
}

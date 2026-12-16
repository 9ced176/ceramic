import AppKit
import Foundation
import Testing
@testable import VoiceApp

final class SyntheticPlanner: PlanningService {
    var steps = [Step]()
    var requests: [String] = []
    var contexts: [PlanningContext] = []
    var compositions: [String] = []
    var composeResult = "I’m reviewing the layout and writing a short guide."
    var pause = false
    func resolve(_ request: String, context: PlanningContext) async throws -> [Step] {
        requests.append(request)
        contexts.append(context)
        if pause { try await Task.sleep(for: .seconds(12)) }
        return steps
    }
    func compose(_ request: String, message: MailMessage, tasks: [String], previous: String?) async throws -> String {
        compositions.append(request)
        return composeResult
    }
    func locate(_ request: String, jpeg: Data, width: Int, height: Int) async throws -> CGPoint? {
        throw MacIssue("No vision access in this test.")
    }
}

@MainActor
final class SyntheticDesktop: DesktopService {
    var prepared = [DesktopAction]()
    var ran = [DesktopAction]()
    var points = [CGPoint?]()
    var verified = true
    var stale = false
    var clicksNeedReview = true
    var needsImage = false
    var imageCount = 0
    var fail = false
    func prepare(_ action: DesktopAction, policy: ControlPolicy) async throws -> DesktopProposal {
        if fail { throw MacIssue("Synthetic app unavailable.") }
        if needsImage {
            return DesktopProposal(app: "Fixture", locateAfterConsent: {
                self.imageCount += 1
                self.needsImage = false
                return try await self.prepare(action, policy: policy)
            }, perform: { throw MacIssue("Missing consent") })
        }
        prepared.append(action)
        let review: Review?
        if case .target(_, false) = action, !policy.guide && clicksNeedReview {
            review = Review(kind: .click, title: "Click once?", details: action.summary)
        } else if case .quit = action, !policy.guide {
            review = Review(kind: .quit, title: "Quit?", details: action.summary)
        } else if case .remoteText(let text) = action {
            review = Review(kind: .insert, title: "Type remotely?", details: text)
        } else { review = nil }
        let point: CGPoint?
        if case .target = action { point = CGPoint(x: 10, y: 20) } else { point = nil }
        return DesktopProposal(review: review, point: point, app: "Fixture") {
            try Task.checkCancellation()
            if self.stale { throw MacIssue("Target changed.") }
            if !policy.guide { self.ran.append(action) }
            return Outcome("Executed synthetic " + action.summary, verified: self.verified)
        }
    }
    func highlight(_ point: CGPoint?) { points.append(point) }
}

final class SyntheticT3: ThreadService {
    static let project = Project(id: "test-studio", title: "Studio")
    var catalog = [project]
    var started = [ThreadRef]()
    var messages = [(ThreadRef, String)]()
    var queries = 0
    var failAt: Int?
    var waiting = false
    var hang = false
    func projects() async throws -> [Project] {
        queries += 1
        return catalog
    }
    func start(project: Project, instruction: String) async throws -> ThreadRef {
        if failAt == started.count { throw MacIssue("Fixture receipt missing.") }
        let ref = ThreadRef(id: "fixture-\(started.count + 1)", project: project, title: instruction,
                            instruction: instruction, link: "")
        started.append(ref)
        if hang { try await Task.sleep(for: .seconds(12)) }
        return ref
    }
    func tell(_ ref: ThreadRef, message: String) async throws -> String {
        guard !waiting else { throw MacIssue("Thread is waiting.") }
        messages.append((ref, message))
        return "Queued in thread."
    }
    func status(_ ref: ThreadRef) async throws -> ThreadStatus {
        ThreadStatus(status: "running", waiting: waiting, archived: false)
    }
}

final class SyntheticMail: MailService {
    static let hit = MailHit(account: "demo@example.com", threadID: "fictional-inbox-1", subject: "Design review",
                             participants: ["Morgan <morgan@example.com>"], when: "2026-04-14", senderFilter: "Morgan")
    var hits = [hit]
    var queries: [MailQuery] = []
    var reads: [String] = []
    var replies: [DraftProof] = []
    var sends: [DraftProof] = []
    var undos = 0
    var rejectSend = false
    var text = "Review the layout by Tuesday.\n\nOn Monday Pat wrote:\nprivate old text"
    func search(_ query: MailQuery) async throws -> [MailHit] {
        queries.append(query)
        return hits
    }
    func read(_ hit: MailHit) async throws -> MailMessage {
        reads.append(hit.threadID)
        return MailMessage(hit: hit, messageID: "inbound", from: "Morgan <morgan@example.com>", subject: hit.subject,
                           body: text, hasDraft: false, shared: false)
    }
    func draft(_ message: MailMessage, body: String, previous: DraftProof?) async throws -> DraftProof {
        let proof = DraftProof(id: previous?.id ?? "draft-\(replies.count)", thread: message.hit.threadID,
                               account: message.hit.account, sender: message.hit.account, recipient: message.from,
                               subject: message.subject, body: body, notice: "", fingerprint: Data(body.utf8))
        replies.append(proof)
        return proof
    }
    func send(_ proof: DraftProof) async throws -> SendReceipt {
        if rejectSend { throw MacIssue("Changed draft.") }
        sends.append(proof)
        return SendReceipt(summary: "Queued.", account: proof.account, messageID: "outbound", undoToken: "one-use")
    }
    func undo(_ receipt: SendReceipt) async throws -> Bool { undos += 1; return true }
}

@MainActor
final class Harness {
    let planner = SyntheticPlanner()
    let t3 = SyntheticT3()
    var disposableService: ThreadService?
    let mail = SyntheticMail()
    let screen = SyntheticDesktop()
    let ledger = Receipts()
    var now = 150.0
    var subscription = true
    var policy = ControlPolicy()
    var site: ActiveSite?
    var siteReads = 0
    var liveTime: Bool
    static let batch = ["Review the menu", "Check the layout", "Write a short guide"]
    init(liveTime: Bool = false) { self.liveTime = liveTime }
    lazy var session = Conversation(planner: planner, desktop: screen, mail: mail, t3: disposableService ?? t3, ledger: ledger,
                                     now: { [unowned self] in liveTime ? Timebase.now : now },
                                     activeSite: { [unowned self] scope in
                                         guard scope.permits(AppNames.dia) else { return nil }
                                         siteReads += 1
                                         return site
                                     },
                                     subscription: { [unowned self] in subscription })
    func hear(_ text: String, confidence: Float = 1) async -> Feedback {
        now += 0.6
        return await session.hear(text, policy: policy, voiceBegan: now - 0.2, confidence: confidence)
    }
    func confirm() async throws -> Feedback {
        let approval = try #require(session.approval)
        return await hear(approval.phrase)
    }
    func launch() async throws {
        planner.steps = [.launch(project: "Studio", tasks: Self.batch)]
        let review = await hear("Start three threads in the Studio project and review each assignment.")
        try #require(review.approval?.review.kind == .launch)
        let response = try await confirm()
        try #require(response.kind == .message && t3.started.count == 3)
        planner.steps = []
    }
    func draft() async throws {
        let found = await hear("Find the latest email from Morgan about the design review.")
        try #require(found.kind == .message)
        let draft = await hear("Draft a reply saying Tuesday works for me.")
        try #require(draft.kind == .message && !mail.replies.isEmpty)
    }
}

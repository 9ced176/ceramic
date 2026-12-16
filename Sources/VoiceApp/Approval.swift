import Foundation
import CryptoKit

struct Review: Equatable {
    enum Kind: String {
        case quit, launch, share, send, click, insert, shortcut, request, save
    }
    let kind: Kind
    let title: String
    let details: String
    var speech: String? = nil
    var spokenSummary: String { speech ?? title }
}

/// The capability to proceed lives only in memory, bound to a particular
/// review. Neither a planner nor a connector can generate an approval event.
struct Approval: Equatable, Identifiable {
    let id = UUID()
    let review: Review
    let number: Int
    let issued: Double
    let deadline: Double
    let voiceAllowed: Bool

    init(_ review: Review, now: Double = Timebase.now, number: Int = Int.random(in: 21...99),
         voiceAllowed: Bool = true, expiresBy: Double = .infinity) {
        self.review = review
        self.number = number
        self.issued = now
        deadline = min(now + 90, expiresBy)
        self.voiceAllowed = voiceAllowed
    }
    var phrase: String { "Confirm \(review.kind.rawValue) \(number)" }
    var buttonLabel: String {
        switch review.kind {
        case .send: return "Send reply"
        case .quit:
            let label = review.title.utterance
            return label.hasPrefix("Quit ") && label.count <= 28 ? label : "Quit app"
        default: return "Allow once"
        }
    }
    var instruction: String {
        voiceAllowed ? "Say “\(phrase)” or cancel." : "Review this request in the menu bar."
    }
    var spoken: String {
        guard voiceAllowed else { return "An app is asking to control your Mac. Review it in the menu bar." }
        // Deliberately do not synthesize an exact accepting phrase.
        let summary = review.spokenSummary
        let preface = summary.count <= 860 ? summary :
            review.title.abbreviated(150) + " Review the complete text on screen before confirming."
        return preface + " " + spokenChallenge
    }
    var spokenChallenge: String { "Say confirm \(review.kind.rawValue), followed by the number \(number)." }

    func accepts(_ spoken: String, began: Double, now: Double, confidence: Float) -> Bool {
        guard voiceAllowed, began >= issued, now >= began, now < deadline, confidence >= 0.6 else { return false }
        let clean = spoken.utterance.folded.replacing(#"[,.\-]"#, with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let lead = "confirm " + review.kind.rawValue + " "
        guard clean.hasPrefix(lead) else { return false }
        let code = String(clean.dropFirst(lead.count))
        let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
        let words = tens[number / 10] + (number % 10 == 0 ? "" : " " + Language.numbers[number % 10])
        return [String(number), words, "\(number / 10) \(number % 10)",
                Language.numbers[number / 10] + " " + Language.numbers[number % 10]].contains(code)
    }
}

/// Write-ahead deduplication. The journal holds salted hashes and expiry times,
/// never task text, message identifiers, audio or credentials. An unknown
/// write outcome is as important to remember as a successful one.
@MainActor
final class Receipts {
    private let storage: UserDefaults?
    private let key = "actionReceipts.v1"
    private var entries: [String: Double]
    private let salt: String

    init(storage: UserDefaults? = nil) {
        self.storage = storage
        salt = storage?.string(forKey: "receiptSalt") ?? UUID().uuidString
        storage?.set(salt, forKey: "receiptSalt")
        entries = storage?.dictionary(forKey: key) as? [String: Double] ?? [:]
    }
    func reserve(_ action: String, duration: Double, now: Double = Date().timeIntervalSince1970) throws {
        entries = entries.filter { $0.value > now }
        let id = Data(SHA256.hash(data: Data((salt + action).utf8))).base64EncodedString()
        guard entries[id] == nil else { throw MacIssue("That action was already requested. Check its result before repeating it.") }
        entries[id] = now + duration
        storage?.set(entries, forKey: key)
    }
}

struct Outcome: Equatable {
    let text: String
    var verified: Bool = true
    init(_ text: String, verified: Bool = true) { self.text = text; self.verified = verified }
}

struct DesktopProposal {
    var review: Review? = nil
    var point: CGPoint? = nil
    var app: String? = nil
    var locateAfterConsent: (@MainActor () async throws -> DesktopProposal)? = nil
    var perform: @MainActor () async throws -> Outcome
}

@MainActor
protocol DesktopService: AnyObject {
    func prepare(_ action: DesktopAction, policy: ControlPolicy) async throws -> DesktopProposal
    func highlight(_ point: CGPoint?)
}

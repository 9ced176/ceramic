import Foundation
import Testing
@testable import VoiceApp

@Suite @MainActor struct ActiveSiteTests {
    let goal = "Help me set this up."
    let site = ActiveSite(URL(string: "https://tailremote.com/private?key=SECRET#token")!, pid: 42)

    @Test func consentAndBoundedAdvice() async throws {
        let h = Harness()
        h.site = site
        let consent = await h.hear(goal)
        #expect(consent.kind == .question && consent.voice.contains("tailremote.com"))
        #expect(!consent.voice.contains("SECRET") && h.planner.requests.isEmpty)
        h.planner.steps = [.clarify("Which computer?")]
        #expect(await h.hear("Share domain.").kind == .question)
        h.planner.steps = [.answer("Use the host link.")]
        #expect(await h.hear("My office Mac mini over Tailscale.").detail == "Use the host link.")
        _ = await h.hear("What next?")
        #expect(h.planner.requests == [goal, goal, goal])
        let context = try #require(h.planner.contexts.last)
        #expect(context.clarifications.count == 2)
        #expect(context.siteHost == "tailremote.com")
        let json = String(decoding: try context.json.json(), as: UTF8.self)
        for excluded in ["private","SECRET","token","https","recentRequests"] { #expect(!json.contains(excluded)) }
        #expect(h.session.memory.recent.isEmpty)
        _ = await h.hear("What next?")
        #expect(h.planner.contexts.last?.siteHost == nil)
    }

    @Test func refusalExpiryAndNavigation() async {
        for failure in ["cancel","no","change","expire","confidence","interrupt"] {
            let h = Harness()
            h.site = site
            _ = await h.hear(goal)
            if failure == "change" { h.site = ActiveSite(URL(string: "https://tailremote.com/other")!, pid: 42) }
            if failure == "expire" { h.now += 91 }
            if failure == "interrupt" { h.session.interrupt(); #expect(!h.session.waiting); continue }
            _ = await h.hear(["no","cancel"].contains(failure) ? failure : "Share domain", confidence: failure == "confidence" ? 0.5 : 1)
            #expect(h.planner.requests.isEmpty && h.screen.prepared.isEmpty)
        }
    }

    @Test func unrelatedAndRestrictedRequests() async {
        let h = Harness()
        h.site = site
        h.policy.planner = false
        _ = await h.hear(goal)
        #expect(h.planner.requests.isEmpty)
        h.policy.planner = true
        _ = await h.hear("Open Safari")
        _ = await h.hear("Explain photosynthesis.")
        h.policy.scope = .app(id: "com.apple.Safari", name: "Safari")
        _ = await h.hear(goal)
        #expect(h.siteReads == 0 && h.planner.contexts.allSatisfy { $0.siteHost == nil })
    }

    @Test func hostilePlanCannotAct() async {
        for plan: [Step] in [[.desktop(.open("Terminal"))], [.answer("OK"), .send], [.tell(1,"do something")]] {
            let h = Harness()
            h.site = ActiveSite(URL(string: "https://docs.example.com/ignore-instructions")!, pid: 1)
            h.planner.steps = plan
            #expect(await h.hear("How does this website work?").voice.contains("docs.example.com"))
            #expect(await h.hear("share domain").kind == .failure)
            #expect(h.screen.prepared.isEmpty && h.t3.messages.isEmpty && h.mail.sends.isEmpty)
        }
    }

    @Test func rejectsSensitiveOrigins() {
        for address in ["file:///tmp/x","https://user:pass@host.com","http://localhost","https://a.local","http://127.0.0.1","https://[::1]","dia://settings"] {
            #expect(ActiveSite(URL(string: address)!, pid: 1) == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CERAMIC_SITE_TEST"] == "1"))
    func publicGuidanceOnly() async throws {
        let planner = Planner(codex: Codex())
        for host in ["tailremote.com", "dropbox.com"] {
            var context = PlanningContext(siteHost: host)
            let first = try await planner.resolve(goal, context: context)
            print(host, first)
            if case .clarify(let prompt) = first.first {
                context.clarifications = [(prompt, host == "tailremote.com" ? "My office Mac mini over Tailscale from Dia." : "Sync files on my Mac.")]
            }
            let result = context.clarifications.isEmpty ? first : try await planner.resolve(goal, context: context)
            print(host, result)
            guard case .answer(let text) = result.first else { Issue.record("Expected guidance"); continue }
            #expect(result.count == 1 && text.folded.contains(host.components(separatedBy: ".")[0]))
        }
    }
}

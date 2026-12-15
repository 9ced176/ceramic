import AppKit

/// A local navigation stamp. Only the reviewed hostname can enter a prompt.
struct ActiveSite: Equatable {
    let pid: pid_t
    let navigation: Int
    let host: String

    init?(_ url: URL, pid: pid_t) {
        guard ["http", "https"].contains(url.scheme?.lowercased()), url.user == nil, url.password == nil,
              let name = url.host?.lowercased(), name.utf8.count <= 80,
              name.matches(#"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,24}$"#) != nil,
              !["local","internal","localhost","lan","home","arpa","invalid","onion"].contains(name.components(separatedBy: ".").last),
              !name.contains("xn--") else { return nil }
        host = name
        self.pid = pid
        navigation = url.absoluteString.hashValue
    }

    static func relevant(_ words: String) -> Bool {
        words.matches(#"\b(?:this|that|here|this site|the (?:current )?(?:webpage|website|page|site|tab))\b"#) != nil &&
        words.matches(#"\b(?:help|setup|set|install|configure|connect|use|work|does|how|what|why|where|explain|guide|walk|troubleshoot|understand|summarize)\b"#) != nil
    }

    @MainActor static func read(_ scope: Scope) -> Self? {
        guard let app = Apps.frontmost, let id = app.bundleIdentifier, scope.permits(id),
              [AppNames.dia, "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac", "company.thebrowser.Browser"].contains(id)
        else { return nil }
        let root = AXNode.application(pid: app.processIdentifier)
        AXUIElementSetMessagingTimeout(root.element, 0.08)
        guard let window = root.focusedWindow else { return nil }
        guard let url = document(in: window),
              Apps.frontmost?.processIdentifier == app.processIdentifier else { return nil }
        return Self(url, pid: app.processIdentifier)
    }

    @MainActor static func document(in window: AXNode) -> URL? {
        // Dia exposes Window > ScrollArea > WebArea. Never descend into a
        // document, sidebar list, tab strip or field. Reject split views.
        var areas = [AXNode]()
        var budget = 80
        let deadline = Timebase.now + 0.25
        func visit(_ node: AXNode, _ depth: Int) -> Bool {
            budget -= 1
            guard budget >= 0, Timebase.now < deadline else { return false }
            AXUIElementSetMessagingTimeout(node.element, 0.08)
            let role = node.role
            if role == "AXWebArea" { areas.append(node); return areas.count == 1 }
            guard ["AXWindow","AXGroup","AXScrollArea","AXSplitGroup"].contains(role) else { return true }
            guard depth < 10 else { return false }
            return node.children.allSatisfy { visit($0, depth + 1) }
        }
        guard visit(window, 0), areas.count == 1 else { return nil }
        return areas.first?.attr("AXURL") as? URL
    }
}

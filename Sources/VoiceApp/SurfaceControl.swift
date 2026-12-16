import AppKit

struct TargetChoice {
    let label: String
    let index: Int?
    var pointer: Bool { index == nil && ["that","here","there","this","under the pointer","under the cursor"].contains(label.folded) }
    var grid: [Int]? {
        guard label.folded.hasPrefix("grid ") else { return nil }
        let parts = label.folded.dropFirst(5).split(separator: " ")
        let numbers = parts.compactMap { Language.number(String($0)) }
        guard !numbers.isEmpty else { return nil }
        guard numbers.count == parts.count, (1...4).contains(numbers.count),
              numbers.allSatisfy({ (1...9).contains($0) }) else { return [] }
        return numbers
    }
    static func center(_ grid: [Int], in bounds: CGRect) -> CGPoint? {
        guard !grid.isEmpty, !bounds.isEmpty else { return nil }
        var box = bounds
        for n in grid {
            guard (1...9).contains(n) else { return nil }
            let w = box.width / 3, h = box.height / 3
            box = CGRect(x: box.minX + CGFloat((n-1)%3)*w, y: box.minY + CGFloat((n-1)/3)*h, width: w, height: h)
        }
        return CGPoint(x: box.midX, y: box.midY)
    }
    init(_ name: String) {
        if let match = name.matches(#"^(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth) (.+)$"#),
           let n = Language.number(match[1]) {
            label = match[2]
            index = n - 1
        } else { label = name; index = nil }
    }
    static func ordered(_ frames: [CGRect], index: Int) -> Int? {
        guard frames.indices.contains(index), frames.allSatisfy({ !$0.isEmpty }) else { return nil }
        let order = frames.indices.sorted { a,b in
            let x = frames[a], y = frames[b]
            return x.minY == y.minY ? x.minX < y.minX : x.minY < y.minY
        }
        let selected = order[index]
        guard !frames.indices.contains(where: { $0 != selected && frames[$0].contains(CGPoint(x: frames[selected].midX, y: frames[selected].midY)) })
        else { return nil }
        return selected
    }
}

enum RemoteKeys {
    // Explicit, printable US-key events only. Never paste, press Return or
    // convert a planner response into a remote keyboard sequence.
    static func sequence(_ text: String) -> [Shortcut]? {
        guard (1...120).contains(text.utf8.count) else { return nil }
        let keys = text.compactMap { c -> Shortcut? in
            guard c.isASCII, c.isLetter || c.isNumber || " .,-/'".contains(c),
                  let key = Shortcut(c == " " ? "space" : String(c)) else { return nil }
            return Shortcut(keyCode: key.keyCode, modifiers: c.isUppercase ? [.shift] : [])
        }
        return keys.count == text.count ? keys : nil
    }
}

extension Desktop {
    func remoteTyping(_ text: String, app: NSRunningApplication, identity: ProcessIdentity) async throws -> DesktopProposal {
        let root = AXNode.application(pid: identity.pid)
        let id = app.bundleIdentifier ?? ""
        guard !FocusSnapshot.terminals.contains(id), ![AppNames.t3, AppNames.mail].contains(id),
              let window = root.windowWithFocus, let focus = root.focused, !focus.insideProtectedControl,
              !focus.isText, !focus.inTerminal, focus.attr("AXEditable") as? Bool != true,
              let keys = RemoteKeys.sequence(text) else {
            throw MacIssue("Focus a remote canvas. Use short plain text, or say “type” for a local field.")
        }
        let frame = try await Sight.frame(for: app, identity: identity, wholeDisplay: false)
        let center = CGPoint(x: frame.width / 2, y: frame.height / 2)
        let name = app.localizedName ?? id
        let review = Review(kind: .insert, title: "Send keystrokes to \(name)?",
                            details: text + "\nCheck the remote field. Ceramic can’t detect remote passwords. US keyboard only.")
        return DesktopProposal(review: review, app: name) {
            let fresh = try await Sight.frame(for: app, identity: identity, wholeDisplay: false)
            guard frame.matches(fresh, near: center), let current = root.focused, CFEqual(current.element, focus.element),
                  let active = root.windowWithFocus, CFEqual(active.element, window.element),
                  !current.insideProtectedControl, !current.isText, current.attr("AXEditable") as? Bool != true,
                  Apps.window(frame.global(center), excluding: [getpid()])?.1 == frame.windowID,
                  FocusSnapshot.neutralModifiers, !CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
            else { throw MacIssue("Focus or the remote window changed. Nothing typed.") }
            for key in keys {
                try Sight.guardTarget(app, identity)
                guard let current = root.focused, CFEqual(current.element, focus.element), FocusSnapshot.neutralModifiers else {
                    throw MacIssue("Focus changed. Check for partial typing.")
                }
                try LocalInput.send(key, to: identity.pid)
            }
            return Outcome("Sent keystrokes once. Check the remote field.", verified: false)
        }
    }
}

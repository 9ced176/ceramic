import AppKit

enum LocalInput {
    static let signature: Int64 = 0x564F494345
    static func deliver(_ events: [CGEvent?], to pid: pid_t?) throws {
        guard CGPreflightPostEventAccess(), events.allSatisfy({ $0 != nil }) else { throw MacIssue("Cannot post input.") }
        if let pid, Apps.frontmost?.processIdentifier != pid { throw MacIssue("The active app changed.") }
        for event in events.compactMap({ $0 }) {
            event.setIntegerValueField(.eventSourceUserData, value: signature)
            if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
        }
    }
    static func send(_ key: Shortcut, to pid: pid_t?) throws {
        let pair = [true,false].map { down -> CGEvent? in
            let e = CGEvent(keyboardEventSource: nil, virtualKey: key.keyCode, keyDown: down)
            e?.flags = key.flags
            return e
        }
        try deliver(pair, to: pid)
    }
    static func point(_ p: CGPoint, in pid: pid_t, scroll: Bool? = nil) throws {
        guard let (owner,window) = Apps.window(p, excluding: [getpid()]), owner == pid else { throw MacIssue("Window changed.") }
        if let scroll {
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: scroll ? -400 : 400, wheel2: 0, wheel3: 0)
            e?.location = p
            try deliver([e], to: pid)
        } else {
            let pair = [CGEventType.leftMouseDown, .leftMouseUp].map { type -> CGEvent? in
                let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                e?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
                e?.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
                return e
            }
            try deliver(pair, to: pid)
        }
    }
}

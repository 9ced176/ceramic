import AppKit

struct AXNode {
    let element: AXUIElement
    init(_ ref: AXUIElement) { element = ref }
    static func application(pid: pid_t) -> Self { .init(AXUIElementCreateApplication(pid)) }
    static let pressRoles: Set<String> = ["AXButton","AXCheckBox","AXLink","AXRadioButton","AXMenuItem","AXPopUpButton","AXMenuButton","AXDisclosureTriangle","AXTab","AXSwitch"]
    func attr(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }
    func string(_ key: String) -> String? { attr(key) as? String }
    private func related(_ key: String) -> Self? {
        guard let ref = attr(key), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return Self(ref as! AXUIElement)
    }
    func isSettable(_ key: String) -> Bool {
        var allowed = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, key as CFString, &allowed) == .success && allowed.boolValue
    }
    @discardableResult func set(_ key: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, key as CFString, value) == .success
    }
    var role: String { string(kAXRoleAttribute) ?? "" }
    var subrole: String { string(kAXSubroleAttribute) ?? "" }
    var label: String { string(kAXDescriptionAttribute) ?? string(kAXHelpAttribute) ?? "" }
    var title: String { string(kAXTitleAttribute) ?? "" }
    var identifier: String { string(kAXIdentifierAttribute) ?? "" }
    var enabled: Bool { (attr(kAXEnabledAttribute) as? Bool) ?? !role.isEmpty }
    var isSecure: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    var isText: Bool { ["AXTextField","AXTextArea","AXComboBox","AXSearchField"].contains(role) }
    var isPressable: Bool { actions.contains(kAXPressAction) }
    var value: String? {
        guard !sensitive, let raw = attr(kAXValueAttribute) else { return nil }
        return raw as? String ?? (raw as? NSNumber)?.stringValue
    }
    var pid: pid_t {
        var result: pid_t = -1
        return AXUIElementGetPid(element, &result) == .success ? result : -1
    }
    var parent: Self? { related(kAXParentAttribute) }
    var focused: Self? { related(kAXFocusedUIElementAttribute) }
    var focusedWindow: Self? { related(kAXFocusedWindowAttribute) }
    private func nodes(_ key: String) -> [Self] { (attr(key) as? [AXUIElement] ?? []).map(Self.init) }
    var children: [Self] { nodes(kAXChildrenAttribute) }
    var allWindows: [Self] { nodes(kAXWindowsAttribute) }
    var windows: [Self] { allWindows.filter { $0.attr(kAXMinimizedAttribute) as? Bool != true } }
    var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }
    func perform(_ action: String) -> Bool { AXUIElementPerformAction(element, action as CFString) == .success }
    var frame: CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let pos = attr(kAXPositionAttribute), let dim = attr(kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(dim) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue, .cgPoint, &origin), AXValueGetValue(dim as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
    func element(at p: CGPoint) -> Self? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(p.x), Float(p.y), &hit) == .success else { return nil }
        return hit.map(Self.init)
    }
    struct Stamp: Equatable {
        let pid: pid_t
        let bounds: CGRect
        let description: [String]
        var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
    }
    var stamp: Stamp? {
        guard enabled, !insideProtectedControl, let frame else { return nil }
        return Stamp(pid: pid, bounds: frame, description: [role, subrole, title, label, identifier])
    }
}

enum Apps {
    static var frontmost: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }
    static func window(_ point: CGPoint, excluding: Set<pid_t>) -> (pid_t, CGWindowID)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] else { return nil }
        for item in list {
            guard let pid = item[kCGWindowOwnerPID as String] as? pid_t, !excluding.contains(pid),
                  let id = item[kCGWindowNumber as String] as? CGWindowID,
                  let box = item[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: box), frame.contains(point),
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            return (pid,id)
        }
        return nil
    }
    static func pidAt(_ p: CGPoint, excluding: Set<pid_t>) -> pid_t? { window(p, excluding: excluding)?.0 }
}

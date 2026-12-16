import AppKit
import Carbon

struct Shortcut: Codable, Hashable {
    enum Modifier: String, Codable, Comparable, CaseIterable {
        case control, option, shift, command
        var rank: Int { Self.allCases.firstIndex(of: self)! }
        static func <(lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
        var symbol: String { ["⌃","⌥","⇧","⌘"][rank] }
        var mask: CGEventFlags { [.maskControl,.maskAlternate,.maskShift,.maskCommand][rank] }
        var carbon: UInt32 { UInt32([controlKey,optionKey,shiftKey,cmdKey][rank]) }
    }
    static let escapeKeyCode: UInt16 = 53
    static let names: [UInt16:String] = {
        var result: [UInt16:String] = [36:"Return",48:"Tab",49:"Space",51:"Delete",53:"Escape",123:"Left",124:"Right",125:"Down",126:"Up"]
        for (offset, sequence) in [(0,"ASDFHGZXCV"), (11,"BQWERYT123465=97-80]OU[IP"), (37,"LJ'K;"), (43,",/NM.")] {
            for (index, char) in sequence.enumerated() { result[UInt16(offset + index)] = String(char) }
        }
        return result
    }()
    let keyCode: UInt16
    let modifiers: Set<Modifier>
    var display: String { modifiers.sorted().map(\.symbol).joined() + (Self.names[keyCode] ?? "Key \(keyCode)") }
    var carbonModifiers: UInt32 { modifiers.reduce(0) { $0 | $1.carbon } }
    var flags: CGEventFlags { modifiers.reduce([]) { $0.union($1.mask) } }
    static func modifiers(fromFlags raw: UInt64) -> Set<Modifier> {
        Set(Modifier.allCases.filter { $0.mask.rawValue & raw != 0 })
    }
    init(keyCode: UInt16, modifiers: Set<Modifier>) { self.keyCode = keyCode; self.modifiers = modifiers }
    init?(_ text: String) {
        var parts = text.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.popLast(), let code = Self.names.first(where: { $0.value.lowercased() == key })?.key else { return nil }
        var mods = Set<Modifier>()
        for part in parts {
            guard let mod = Modifier(rawValue: ["cmd":"command","ctrl":"control","alt":"option"][part] ?? part) else { return nil }
            mods.insert(mod)
        }
        self.init(keyCode: code, modifiers: mods)
    }
}
enum ShortcutRules {
    struct Issue { let message: String; let blocking = true }
    static func allowed(_ key: Shortcut) -> Bool {
        (0...127).contains(key.keyCode) &&
        !key.modifiers.isDisjoint(with: [.command,.option,.control]) &&
        ![53,54,55,56,57,58,59,60,61,62,63].contains(key.keyCode) &&
        !["⌘Q","⌘W","⌘C","⌘V","⌘X","⌘Tab","⌘Space","⌃⌘Q"].contains(key.display)
    }
    static func conflict(_ key: Shortcut, others: [Shortcut]) -> Issue? {
        if others.contains(key) { return Issue(message: "Already assigned to another action.") }
        return allowed(key) ? nil : Issue(message: "Choose an unused shortcut with Control, Option or Command.")
    }
}

final class Hotkey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let identifier: EventHotKeyID
    private let onPress, onRelease: () -> Void
    var registered: Bool { ref != nil && handler != nil }
    init(id: UInt32, keyCode: UInt32, modifiers: UInt32, down: @escaping () -> Void, up: @escaping () -> Void) {
        identifier = EventHotKeyID(signature: 0x564F4943, id: id)
        onPress = down
        onRelease = up
        let queue = GetApplicationEventTarget()
        var watch = [kEventHotKeyPressed, kEventHotKeyReleased].map { EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0)) }
        let status = InstallEventHandler(queue, { _, message, context in
            guard let context, let message else { return OSStatus(eventNotHandledErr) }
            let token = Unmanaged<Hotkey>.fromOpaque(context).takeUnretainedValue()
            return token.handle(message)
        }, 2, &watch, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status == noErr { RegisterEventHotKey(keyCode, modifiers, identifier, queue, 0, &ref) }
    }
    private func handle(_ message: EventRef) -> OSStatus {
        var value = EventHotKeyID()
        guard GetEventParameter(message, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                MemoryLayout<EventHotKeyID>.size, nil, &value) == noErr,
              value.signature == identifier.signature, value.id == identifier.id else { return OSStatus(eventNotHandledErr) }
        let run = GetEventKind(message) == kEventHotKeyPressed ? onPress : onRelease
        run()
        return noErr
    }
    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

import AppKit
import Carbon

struct Bindings: Codable, Equatable {
    var modifiers: Set<Shortcut.Modifier> = [.control, .option]
    var primary: Shortcut?
    var command = Shortcut("control+option+c")!
    var lock = Shortcut("control+option+d")!
    var box = Shortcut("control+option+k")!
    var label: String { primary?.display ?? modifiers.sorted().map(\.symbol).joined() }
    var all: [Shortcut] { [primary, command, lock, box].compactMap { $0 } }
    var valid: Bool {
        modifiers.count == 2 && Set(all).count == all.count &&
            all.allSatisfy { ShortcutRules.allowed($0) && (0...127).contains($0.keyCode) }
    }
}

/// Only a clean press and release counts. A shortcut that happens to include
/// Ctrl+Option (or a modifier click) invalidates both the hold and tap history.
struct VoiceGesture: Equatable {
    enum Event: Equatable { case begin, end, abandon, assistant }
    static let holdDelay = 0.17
    static let doubleInterval = 0.43
    private(set) var started: Double?
    private var firstTap: Double?
    private(set) var holding = false

    mutating func down(at time: Double) {
        guard started == nil else { return }
        started = time
        if let tap = firstTap, time - tap > Self.doubleInterval { firstTap = nil }
    }
    mutating func fire(at time: Double) -> Event? {
        guard let started, time - started >= Self.holdDelay, !holding else { return nil }
        holding = true
        firstTap = nil
        return .begin
    }
    mutating func up(at time: Double) -> Event? {
        guard let start = started else { return nil }
        started = nil
        if holding {
            holding = false
            return .end
        }
        guard time - start < Self.holdDelay + 0.035, time >= start else { firstTap = nil; return nil }
        if let previous = firstTap, (0...Self.doubleInterval).contains(start - previous) {
            firstTap = nil
            return .assistant
        }
        firstTap = time
        return nil
    }
    mutating func invalidate() -> Event? {
        let wasActive = holding
        self = Self()
        return wasActive ? .abandon : nil
    }
}

enum KeyAction: Equatable {
    case start(SpokenGesture), finish, abandon, toggleLock, commandBox, cancel, emergency, takeover, lostTap
}

/// All keyboard callbacks run on the main run loop. The event tap is
/// listen-only. Key characters are never translated, recorded or forwarded.
@MainActor
final class VoiceKeys {
    var action: (KeyAction) -> Void = { _ in }
    var busy: () -> Bool = { false }
    var active: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } == true }
    private var hotkeys: [Hotkey] = []
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var gesture = VoiceGesture()
    private var escapeAt: Double?
    private var holdTimer: Task<Void, Never>?
    private var bindings = Bindings()
    private var blockChord = false
    private var overrideDown = false
    private var generation = 0

    func stop() {
        generation &+= 1
        holdTimer?.cancel()
        holdTimer = nil
        gesture = VoiceGesture()
        escapeAt = nil
        blockChord = false
        overrideDown = false
        hotkeys.removeAll()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        tap = nil
    }
    deinit {
        holdTimer?.cancel()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
    /// Returns shortcuts held by another application. Never steal them.
    func start(_ bindings: Bindings) -> [String] {
        stop()
        self.bindings = bindings
        guard AXIsProcessTrusted() || CGPreflightListenEventAccess() else { return [] }
        // Skip mouse movement completely. At rest this watches only chord
        // edges, Esc and events that disqualify a pending modifier press.
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = types.reduce(0 as CGEventMask) { $0 | (1 << $1.rawValue) }
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon {
                let me = Unmanaged<VoiceKeys>.fromOpaque(refcon).takeUnretainedValue()
                MainActor.assumeIsolated { me.observe(type, event) }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: callback, userInfo: ref) else { return [] }
        tap = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        var failures = [String]()
        func hook(_ number: UInt32, _ key: Shortcut, press: @escaping (VoiceKeys) -> Void,
                  release: @escaping (VoiceKeys) -> Void = { _ in }) {
            let hotkey = Hotkey(id: 100 + number, keyCode: UInt32(key.keyCode), modifiers: key.carbonModifiers,
                down: { [weak self] in if let self { press(self) } },
                up: { [weak self] in if let self { release(self) } })
            if hotkey.registered { hotkeys.append(hotkey) } else { failures.append(key.display) }
        }
        if let key = bindings.primary {
            hook(1, key, press: { $0.down(Timebase.now) }, release: { $0.up(Timebase.now) })
        }
        hook(2, bindings.command, press: { owner in
            guard !owner.overrideDown else { return }
            owner.invalidate()
            owner.overrideDown = true
            owner.emit(.start(.explicitCommand))
        }, release: { owner in
            if owner.overrideDown { owner.overrideDown = false; owner.emit(.finish) }
        })
        hook(3, bindings.lock, press: { owner in owner.invalidate(); owner.emit(.toggleLock) })
        hook(4, bindings.box, press: { owner in owner.invalidate(); owner.emit(.commandBox) })
        return failures
    }
    private func emit(_ signal: KeyAction) {
        // Never query AX, open the microphone, or block the event-tap callback.
        let value = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == value else { return }
            self.action(signal)
        }
    }
    private func down(_ time: Double) {
        guard gesture.started == nil, !overrideDown else { return }
        gesture.down(at: time)
        holdTimer?.cancel()
        holdTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(Int(VoiceGesture.holdDelay * 1000) + 1)) } catch { return }
            guard let self, self.gesture.fire(at: Timebase.now) == .begin else { return }
            self.emit(.start(.hold))
        }
    }
    private func up(_ time: Double) {
        holdTimer?.cancel()
        switch gesture.up(at: time) {
        case .end: emit(.finish)
        case .assistant: emit(.start(.doubleTap))
        default: break
        }
    }
    private func invalidate() {
        holdTimer?.cancel()
        if gesture.invalidate() == .abandon { emit(.abandon) }
    }

    private func observe(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            invalidate()
            overrideDown = false
            emit(.lostTap)
            return
        }
        let now = Timebase.now
        guard event.getIntegerValueField(.eventSourceUserData) != LocalInput.signature else { return }
        let keys = bindings.modifiers
        if type == .flagsChanged {
            guard bindings.primary == nil else { return }
            let flags = Shortcut.modifiers(fromFlags: event.flags.rawValue)
            if flags.isDisjoint(with: keys) { blockChord = false }
            if !flags.subtracting(keys).isEmpty {
                blockChord = true
                invalidate()
            } else if flags == keys && !blockChord {
                down(now)
            } else { up(now) }
            return
        }
        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return }
        if type == .keyDown {
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let press = Shortcut(keyCode: code, modifiers: Shortcut.modifiers(fromFlags: event.flags.rawValue))
            if let primary = bindings.primary, press == primary { return }
            invalidate()
            if !press.modifiers.isDisjoint(with: keys) { blockChord = true }
            if bindings.all.contains(press) { return }
            if code == Shortcut.escapeKeyCode {
                let emergency = escapeAt.map { now - $0 < 1 } ?? false
                escapeAt = emergency ? nil : now
                emit(emergency ? .emergency : .cancel)
                return
            }
        } else {
            if gesture.started != nil { blockChord = true }
            invalidate()
        }
        escapeAt = nil
        if busy() { emit(.takeover) }
    }
}

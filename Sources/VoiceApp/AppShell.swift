import AppKit
import Combine
import DesktopIPC
import SwiftUI

final class CommandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func make() -> CommandPanel {
        let panel = CommandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.title = "Type a command"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .readOnly
        panel.isReleasedWhenClosed = false
        return panel
    }
}

struct CommandBar: View {
    var send: (String) -> Void
    var dismiss: () -> Void
    @FocusState private var editing: Bool
    @State private var text = ""
    var body: some View {
        HStack(spacing: 14) {
            GlassOrb(time: 1.55, level: 0.45, appearance: .assistant).frame(width: 30, height: 30).accessibilityHidden(true)
            TextField("Type a command…", text: $text)
                .textFieldStyle(.plain).font(.system(size: 17)).disableAutocorrection(true)
                .accessibilityLabel("Command").focused($editing)
                .onSubmit { if !text.trimmed.isEmpty { send(text) } }
            Button { send(text) } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 25))
                    .foregroundStyle(text.trimmed.isEmpty ? Color.secondary : Color.accentColor)
            }.buttonStyle(.plain).disabled(text.trimmed.isEmpty).accessibilityLabel("Run command")
        }
        .padding(.horizontal, 17).frame(width: 546, height: 68)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.primary.opacity(0.13), lineWidth: 0.8))
        .onAppear { editing = true }
        .onExitCommand(perform: dismiss)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private(set) var model: MacModel
    private lazy var updates = Updates(model)
    private var orb: OrbWindow?
    private var command: CommandPanel?
    private var settings: NSWindow?
    private var item: NSStatusItem?
    private var listener: DeskListener?
    private var observation = Set<AnyCancellable>()
    private let diagnostic: Diagnostics.Mode?
    private let started = Timebase.now
    private var lastRunning: Bool?
    private var lastState: String?
    private var ipcFailed = false

    init(diagnostic: Diagnostics.Mode?) {
        self.diagnostic = diagnostic
        self.model = MacModel(storage: diagnostic == nil ? .standard : nil, isolated: diagnostic != nil)
        super.init()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        model.openSetup = { [weak self] in self?.showSettings(.setup) }
        model.openCommand = { [weak self] in self?.showCommand() }
        model.closeCommand = { [weak self] in self?.dismissCommand() }
        if let diagnostic {
            model.start()
            Task {
                do {
                    if case .launch = diagnostic { try beginIPC(probe: getpid()) }
                    try await Diagnostics.run(diagnostic, app: self, since: started)
                    shutdown()
                    fflush(stdout)
                    exit(0)
                } catch {
                    shutdown()
                    let summary = (error as? MacIssue)?.message ?? String(describing: error)
                    FileHandle.standardError.write(Data(("Diagnostic failed. " + summary + "\n").utf8))
                    exit(1)
                }
            }
            return
        }
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
               $0.processIdentifier != getpid() && !$0.isTerminated
           }) {
            NSApp.terminate(nil)
            return
        }
        let firstLaunch = UserDefaults.standard.data(forKey: Preferences.key) == nil
        model.start()
        do { try beginIPC(probe: nil) } catch { ipcFailed = true }
        orb = OrbWindow(model)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.button?.setAccessibilityLabel(AppIdentity.name)
        updateIcon()
        item.menu = makeMenu()
        model.objectWillChange.debounce(for: .milliseconds(25), scheduler: DispatchQueue.main).sink { [weak self] in
            self?.updateIcon()
        }.store(in: &observation)
        makeEditMenu()
        updates.start()
        if !model.settings.introduced && (firstLaunch || !model.permissions.ready || !model.assets.hasVoice || !model.keyConflicts.isEmpty) {
            DispatchQueue.main.async { [weak self] in self?.showSettings(.setup) }
        }
    }
    private func makeEditMenu() {
        let root = NSMenu(title: AppIdentity.name)
        func section(_ title: String, commands: [(String, String, String)]) {
            let branch = NSMenu(title: title)
            root.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = branch
            commands.forEach { label, key, selector in
                branch.addItem(NSMenuItem(title: label, action: Selector(selector), keyEquivalent: key))
            }
        }
        section(AppIdentity.name, commands: [("Quit " + AppIdentity.name, "q", "terminate:")])
        section("Edit", commands: [("Undo","z","undo:"), ("Redo","Z","redo:"), ("Cut","x","cut:"),
                                   ("Copy","c","copy:"), ("Paste","v","paste:"), ("Select All","a","selectAll:")])
        section("Window", commands: [("Close","w","performClose:")])
        NSApp.mainMenu = root
    }
    private func beginIPC(probe: pid_t?) throws {
        listener = try DeskListener(probe: probe, handler: { [weak model] request, ticket in
            model?.accept(request, ticket: ticket)
        }, disconnected: { [weak model] ticket in model?.disconnected(ticket) })
    }
    private func shutdown() {
        if diagnostic == nil { updates.stop() }
        observation.removeAll()
        model.shutdown()
        listener?.stop()
        listener = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }
    func applicationWillTerminate(_ notification: Notification) { shutdown() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if diagnostic == nil { showSettings(.setup) }
        return false
    }
    private func updateIcon() {
        let running = model.capturing || model.busy || model.approval != nil
        if lastRunning != running {
            item?.button?.image = StatusIcon.image(running: running)
            lastRunning = running
        }
        if lastState != model.shortStatus {
            item?.button?.toolTip = AppIdentity.name + " · " + model.shortStatus
            item?.button?.appearsDisabled = !model.settings.enabled
            lastState = model.shortStatus
        }
    }
    func makeMenu() -> NSMenu {
        let menu = NSMenu(title: AppIdentity.name)
        menu.autoenablesItems = false
        menu.delegate = self
        menuNeedsUpdate(menu)
        return menu
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let model = self.model
        let enabled = model.settings.enabled
        let header = NSMenuItem()
        header.view = MenuHeader(label: model.shortStatus, on: enabled) { [weak model] in model?.settings.enabled.toggle() }
        menu.addItem(header)
        func add(_ title: String, to parent: NSMenu, key: String = "", enabled: Bool = true, picked: Bool = false,
                 perform: @escaping () -> Void = {}) {
            let item = MenuCommand(title, key: key, perform: perform)
            item.state = picked ? .on : .off
            item.isEnabled = enabled
            parent.addItem(item)
        }
        func group(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let child = NSMenu(title: title)
            child.autoenablesItems = false
            item.submenu = child
            menu.addItem(item)
            return child
        }
        menu.addItem(.separator())
        if model.showing {
            if model.mode == .locked { add("Finish Dictation", to: menu) { model.finishRecording() } }
            add("Stop current task", to: menu) { model.stop(clear: true) }
        } else if enabled {
            if !model.permissions.ready {
                add("Finish Setup…", to: menu) { [weak self] in self?.showSettings(.setup) }
            } else {
                add("Start Conversation", to: menu) { model.handle(.start(.doubleTap)) }
                add("Lock Dictation", to: menu) {
                    DispatchQueue.main.async { model.handle(.toggleLock) }
                }
            }
            add("Type a Command…", to: menu, enabled: model.permissions.keys && model.permissions.accessibility) { [weak self] in
                self?.showCommand()
            }
        }
        if enabled || model.showing { menu.addItem(.separator()) }
        let policy = model.settings.policy
        let modeMenu = group("Mode · " + (policy.guide ? "Guide" : "Background"))
        add("Background", to: modeMenu, picked: !policy.guide) { model.settings.policy.guide = false }
        add("Guide", to: modeMenu, picked: policy.guide) { model.settings.policy.guide = true }
        let scope = group("Control · " + policy.scope.title)
        add("Whole Screen", to: scope, picked: policy.scope == .screen) { model.settings.policy.scope = .screen }
        scope.addItem(.separator())
        for app in AppChoice.available(model) {
            add(app.name, to: scope, picked: policy.scope == app.scope) { model.settings.policy.scope = app.scope }
        }
        let dexter = group("Dexter · " + model.dexterLabel)
        add("Use Dexter", to: dexter, enabled: Assets.supportsDexter, picked: policy.dexter) { model.settings.policy.dexter.toggle() }
        add("Test on a Sample…", to: dexter, enabled: model.assets.hasDexter && policy.dexter && !model.testingDexter && model.mode == nil) { [weak self] in
            self?.showSettings(.control)
            model.checkDexter()
        }
        if model.dexterState == .warm { add("Unload Now", to: dexter) { model.dexter.unload() } }
        if ipcFailed { add("T3 Desktop Unavailable", to: menu, enabled: false) }
        menu.addItem(.separator())
        add("Speak Replies", to: menu, picked: model.settings.speak) { model.settings.speak.toggle() }
        add(SectionName.examples.rawValue + "…", to: menu, enabled: model.canOpenSettings) { [weak self] in self?.showSettings(.examples) }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Development"
        let software = group("Software Updates")
        add("Ceramic · Build " + version, to: software, enabled: false)
        if !updates.status.isEmpty { add(updates.status, to: software, enabled: false) }
        add("Check for Updates…", to: software, enabled: model.canRestartForUpdate) { [weak self] in self?.updates.check() }
        software.addItem(.separator())
        add("Check Daily", to: software, picked: updates.daily) { [weak self] in self?.updates.daily.toggle() }
        add("Install When Idle", to: software, enabled: updates.daily, picked: updates.automatic) { [weak self] in self?.updates.automatic.toggle() }
        software.addItem(.separator())
        add("Stable", to: software, picked: !updates.beta) { [weak self] in self?.updates.beta = false }
        add("Beta", to: software, picked: updates.beta) { [weak self] in self?.updates.beta = true }
        add("Settings…", to: menu, key: ",", enabled: model.canOpenSettings) { [weak self] in self?.showSettings(.setup) }
        add("Quit \(AppIdentity.name)", to: menu, key: "q") { NSApp.terminate(nil) }
    }

    func showSettings(_ pane: SectionName) {
        guard diagnostic == nil, model.prepareForSettings() else { return }
        dismissCommand()
        let window = SettingsSurface.present(model: model, pane: pane, in: settings)
        window.delegate = self
        settings = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func showCommand() {
        guard diagnostic == nil, model.canReceive, model.mode == nil, !model.busy, model.external == nil else { return }
        if command != nil { dismissCommand(); return }
        guard model.permissions.keys, model.permissions.accessibility else { showSettings(.setup); return }
        guard !FocusSnapshot.isProtectedNow() else { model.show(.failure("Command entry is off in password fields.")); return }
        let panel = CommandPanel.make()
        panel.delegate = self
        let view = NSHostingView(rootView: CommandBar(send: { [weak self] text in
            guard let self else { return }
            self.dismissCommand()
            DispatchQueue.main.async { [weak self] in self?.model.submit(text) }
        }, dismiss: { [weak self] in self?.dismissCommand() }))
        panel.contentView = view
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 800)
        let size = view.fittingSize
        panel.setFrame(NSRect(x: bounds.midX - size.width / 2, y: bounds.midY + bounds.height * 0.12,
                              width: size.width, height: size.height), display: true)
        command = panel
        model.commandEntryOpen = true
        panel.makeKeyAndOrderFront(nil)
    }
    private func dismissCommand() {
        let panel = command
        command = nil
        model.commandEntryOpen = false
        panel?.orderOut(nil)
        panel?.close()
    }
    func windowDidResignKey(_ notification: Notification) {
        if let panel = notification.object as? CommandPanel, panel === command { dismissCommand() }
    }
    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, closing === settings {
            settings = nil
            model.closeHelp()
            model.recordingShortcut(false)
        }
    }
}

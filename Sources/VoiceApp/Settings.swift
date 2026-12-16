import AppKit
import AVFoundation
import SwiftUI

enum SectionName: String, CaseIterable, Identifiable {
    case setup = "Getting started", dictation = "Dictation", shortcuts = "Shortcuts", control = "Assistant", connections = "Connections"
    case examples = "Commands", models = "Models"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .setup: "house"
        case .dictation: "text.cursor"
        case .shortcuts: "keyboard"
        case .control: "waveform"
        case .connections: "square.stack.3d.up"
        case .examples: "text.bubble"
        case .models: "arrow.down.circle"
        }
    }
}

struct AppChoice: Identifiable {
    let id: String
    let name: String
    var scope: Scope { .app(id: id, name: name) }
    @MainActor
    static func available(_ model: MacModel) -> [AppChoice] {
        var apps: [String: String] = [:]
        if !model.isolated {
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
                guard let bundle = app.bundleIdentifier, let name = app.localizedName, bundle != Bundle.main.bundleIdentifier else { continue }
                apps[bundle] = name
            }
        } else { apps = ["com.apple.finder": "Finder", AppNames.t3: "T3 Code", AppNames.mail: "Superhuman"] }
        if case .app(let id, let name) = model.settings.policy.scope { apps[id] = name }
        return apps.map { AppChoice(id: $0.key, name: $0.value) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

private struct KeyLabel: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 13, weight: .medium, design: .rounded))
            .padding(.vertical, 3).padding(.horizontal, 7)
            .background(.background.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.13), lineWidth: 0.7))
            .fixedSize()
    }
}

struct SettingsSurface: View {
    @ObservedObject var model: MacModel
    @State var pane: SectionName
    var close: () -> Void
    @State private var choices: [AppChoice] = []
    @State private var showWorkExamples = false
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @Environment(\.colorScheme) private var scheme
    static let size = CGSize(width: 766, height: 559)

    @MainActor
    static func present(model: MacModel, pane: SectionName, in existing: NSWindow? = nil) -> NSWindow {
        let window = existing ?? NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                                          backing: .buffered, defer: true)
        if existing == nil {
            window.title = "\(AppIdentity.name) Settings"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.center()
        }
        let content = SettingsSurface(model: model, pane: pane) { [weak window] in window?.close() }
        // The surface already reserves space for the traffic lights. Exclude the
        // title bar from the host's size calculation as well as SwiftUI layout.
        let host = NSHostingView(rootView: content)
        host.safeAreaRegions = []
        window.contentView = host
        return window
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(pane == .setup ? (model.permissions.ready ? "Using \(AppIdentity.name)" : "Set up \(AppIdentity.name)") : pane.rawValue)
                    .font(.system(size: 22, weight: .semibold))
                    .padding(.horizontal, 26).padding(.top, 30).padding(.bottom, 10)
                switch pane {
                case .setup: setup
                case .dictation: dictation
                case .shortcuts: shortcuts
                case .control: assistant
                case .connections: connections
                case .examples: examples
                case .models: models
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .onAppear { activatePane() }
        .onChange(of: pane) { _, _ in activatePane() }
        .onDisappear { model.closeHelp() }
        .task(id: pane) {
            guard !model.isolated, pane == .setup else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(1550)) } catch { return }
                model.refreshPermissions()
                if model.permissions.ready && model.permissions.screen { return }
            }
        }
    }

    private func activatePane() {
        if pane == .control {
            choices = AppChoice.available(model)
            if !model.isolated { voices = SpokenReply.installed }
        }
        if pane == .dictation { model.refreshHints() }
        if pane == .connections { model.refreshAccount() }
        if pane == .setup { model.checkLogin(); model.refreshPermissions() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                GlassOrb(time: 1.55, level: 0.37, appearance: .assistant).frame(width: 28, height: 28).accessibilityHidden(true)
                Text(AppIdentity.name).font(.system(size: 19, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.65)
            }.padding(.horizontal, 9).padding(.bottom, 18).padding(.top, 40)
            ForEach(SectionName.allCases) { item in
                let selected = item == pane
                Button { pane = item } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.symbol).frame(width: 19)
                            .foregroundStyle(selected ? Color.white : Color.secondary)
                        Text(item.rawValue).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .padding(.horizontal, 10).frame(height: 32)
                    .contentShape(Rectangle())
                    .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
            Divider().padding(.bottom, 8)
            Toggle(isOn: $model.settings.enabled) {
                Text(model.settings.enabled ? "Enabled" : "Disabled")
            }.toggleStyle(.switch).controlSize(.small).padding(.horizontal, 8)
        }
        .padding(.horizontal, 11).padding(.bottom, 20)
        .frame(width: 186).background(.thinMaterial)
    }

    private var models: some View {
        Form {
            Section {
                ForEach([false, true], id: \.self) { visual in
                    let installed = visual ? model.assets.hasDexter : model.assets.hasVoice
                    HStack {
                        VStack(alignment: .leading) {
                            Text(visual ? "Dexter vision · Optional" : "Parakeet speech")
                            Text(visual ? "4.1 GB · Find controls in images" : "603 MB · Dictation and voice commands")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if visual && !Assets.supportsDexter {
                            Text("Requires macOS 27").foregroundStyle(.secondary)
                        } else if installed { Label("Installed", systemImage: "checkmark.circle") }
                        else {
                            Button("Download") { model.downloadModels(visual: visual) }
                                .disabled(model.modelDownload != nil || model.busy || model.mode != nil)
                        }
                    }
                }
                if !model.downloadStatus.isEmpty {
                    HStack {
                        if model.modelDownload != nil { ProgressView().controlSize(.small) }
                        Text(model.downloadStatus).textSelection(.enabled)
                        Spacer()
                        if model.modelDownload != nil { Button("Cancel") { model.modelDownload?.cancel() } }
                    }
                }
            } footer: {
                Text("Speech is included with Ceramic. Optional vision files download from Hugging Face, are verified before use and stay on this Mac across updates.")
            }
        }.formStyle(.grouped)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hold \(model.settings.keys.label) in a text field to dictate, or elsewhere for a command. Double-tap \(model.settings.keys.label) to dictate or give commands.")
                .font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(Access.allCases.filter { $0 != .keys || (model.permissions.accessibility && !model.permissions.keys) }) { permission in
                    let allowed = model.permissions.granted(permission)
                    HStack(spacing: 12) {
                        Image(systemName: permission.icon).font(.system(size: 17)).frame(width: 24)
                            .foregroundStyle(Color.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(permission.rawValue).fontWeight(.medium)
                            Text(permission.detail).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if allowed {
                            Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                                .labelStyle(StatusLabelStyle()).font(.system(size: 12))
                        } else {
                            Button("Allow…") { model.request(permission) }.accessibilityLabel("Allow " + permission.rawValue)
                        }
                    }.frame(minHeight: 55)
                    if permission != .screen { Divider().padding(.leading, 36) }
                }
            }
            .padding(.horizontal, 15).padding(.vertical, 4).groupSurface()
            HStack(spacing: 12) {
                Image(systemName: model.codexStatus.usable ? "checkmark.circle.fill" : "person.crop.circle")
                    .foregroundStyle(model.codexStatus.usable ? Color.green : Color.secondary)
                Text(model.codexStatus.usable ? "ChatGPT connected through Codex" : model.codexStatus.summary)
                    .lineLimit(2)
                Spacer()
                Button("Connections…") { pane = .connections }.buttonStyle(.link)
            }.font(.system(size: 12)).padding(.horizontal, 4)
            HStack(spacing: 13) {
                Image(systemName: "lock.shield").font(.system(size: 19)).foregroundStyle(.secondary)
                Text("Dictation stays on this Mac. Assistant requests can use your ChatGPT plan. Screen images stay local unless you enable cloud vision.")
                    .font(.system(size: 12)).lineSpacing(2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 4)
            if !model.assets.hasVoice && !model.isolated {
                Button("Download speech to get started…") { pane = .models }
            } else if !model.keyConflicts.isEmpty {
                Button("Resolve a shortcut conflict…") { pane = .shortcuts }.buttonStyle(.link)
            } else if model.settings.enabled && model.permissions.ready &&
                        model.settings.policy.scope == .screen {
                PracticeField(shortcut: model.settings.keys.label)
                    .frame(height: 58)
                    .background(.background, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.13)))
                    .privacySensitive()
            }
            Spacer(minLength: 0)
            HStack {
                Toggle("Open at login", isOn: Binding(get: { model.startsAtLogin }, set: model.setLogin))
                Spacer()
                Button("Try commands…") { pane = .examples }
                Button("Shortcuts…") { pane = .shortcuts }
                Button("Done") {
                    model.settings.introduced = true
                    close()
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            if let note = model.loginNote { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 26).padding(.bottom, 23)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var examples: some View {
        let work = ["Open T3.", "Start three threads in the Studio project.", "Switch to Superhuman.",
                    "Find the latest email from Morgan about the design review.",
                    "Give the second thread just the relevant context.", "Draft a reply saying Tuesday works for me.", "Send it."]
        let conversation = ["Are the Knicks playing tonight?", "What was the Knicks score?", "Pull that up in Safari.",
                            "Make that full screen.", "Open Apple Music.", "Play some music.", "Pause it.",
                            "Draft an email to Morgan asking if they want to watch the next game.",
                            "Put the time in there too.", "And ask if I should order pizza?"]
        let lines = showWorkExamples ? work : conversation
        return VStack(alignment: .leading, spacing: 12) {
            Picker("Examples", selection: $showWorkExamples) {
                Text("Try a conversation").tag(false)
                Text("T3 and Superhuman").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            Text("Double-tap \(model.settings.keys.label) and say one line at a time. Wait for replies to finish. Say “stop listening” to end or press Esc twice.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(lines, id: \.self) { line in
                            Text("“" + line + "”").frame(minHeight: 28)
                            if line != lines.last { Divider() }
                        }
                    }.padding(.horizontal, 13).padding(.vertical, 4).groupSurface()
                    if showWorkExamples {
                        Text("Use your own project and sender. Give each thread its own instruction. To approve, say the exact phrase shown. Say “undo send” during the one-minute delay.")
                        Text("“Show me the Preview button.”   “Scroll down.”   “Next tab.”")
                    } else {
                        Text("Scores come from ESPN. Use a team with upcoming games and a contact you know. Music needs a playable queue. Apple Mail drafts stay unsent.")
                        Text("In a text field, say “start dictation” to write, “scratch that” to remove a sentence, then “finish dictation” to return to commands.")
                    }
                }.foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 13)).lineSpacing(1).padding(.horizontal, 26).padding(.bottom, 17)
    }

    private var dictation: some View {
        Form {
            Section {
                LabeledContent("Speech recognition") {
                    Label(model.assets.hasVoice ? "Parakeet Ultra · On this Mac" : "Missing local files",
                          systemImage: model.assets.hasVoice ? "checkmark.circle.fill" : "exclamationmark.triangle")
                }
                Toggle("Clean up fillers and spoken corrections", isOn: $model.settings.polish)
                Toggle("Format spoken punctuation and line breaks", isOn: $model.settings.punctuation)
            } footer: {
                Text("Say “comma”, “question mark”, “new line” or “new paragraph”. Dictation only writes text. It never presses Return.")
            }
            Section {
                Toggle("Learn spellings automatically", isOn: Binding(
                    get: { model.settings.adapts }, set: { model.settings.adaptSpelling = $0 }))
                if model.settings.adapts {
                    Text("Ceramic uses installed app names and watches for a single spelling correction for 15 seconds after dictation. Learned words stay on this Mac.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    DisclosureGroup("App names (\(model.applications.count))") {
                        Text(model.applications.joined(separator: ", ")).fixedSize(horizontal: false, vertical: true)
                    }.privacySensitive()
                }
                if let words = model.settings.corrections, !words.isEmpty {
                    DisclosureGroup("Learned words (\(words.count))") {
                        ForEach(words, id: \.self) { word in
                            LabeledContent(word) {
                                Button("Forget") { model.settings.corrections?.removeAll { $0 == word } }
                            }
                        }
                        Button("Clear learned words") { model.settings.corrections = [] }
                    }.privacySensitive()
                }
            } header: {
                Text("Vocabulary")
            }
            Section {
                TextEditor(text: $model.settings.vocabulary)
                    .font(.system(size: 13)).scrollContentBackground(.hidden).disableAutocorrection(true)
                    .frame(minHeight: 139).accessibilityLabel("Custom vocabulary")
            } header: {
                Text("Custom spellings")
            } footer: {
                Text("One spelling per line, up to 256. For common mishearings, write what you say, then = and the correct spelling. For example, T three = T3.")
            }
        }.formStyle(.grouped)
    }

    private var shortcuts: some View {
        Form {
            Section {
                LabeledContent("Copy recovered dictation", value: MacModel.recoverShortcut.display)
                KeyRow(model: model, choice: .talk, title: "Hold to dictate or command")
                LabeledContent("Hands-free dictation or commands") { Text("Double-tap " + model.settings.keys.label) }
                KeyRow(model: model, choice: .command, title: "Hold for a command in any app")
                KeyRow(model: model, choice: .lock, title: "Start or finish locked dictation")
                KeyRow(model: model, choice: .box, title: "Type a command")
                LabeledContent("Emergency stop") { KeyLabel("Esc  Esc") }
            } footer: {
                Text("For locked dictation, click a text field first. Press the shortcut again to finish. Say “stop” during a conversation or press Esc twice to end everything.")
            }
            if !model.assets.hasVoice && !model.isolated {
                Button("Download speech to get started…") { pane = .models }
            } else if !model.keyConflicts.isEmpty {
                Section {
                    Label("Already in use · " + model.keyConflicts.joined(separator: ", "), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            Section {
                HStack {
                    Text("If Wispr Flow or VoiceOver uses the same keys, choose a different shortcut here.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Restore Defaults") { model.settings.keys = Bindings() }
                }
            }
        }.formStyle(.grouped)
    }

    private var scope: Binding<String> {
        Binding(get: {
            if case .app(let id, _) = model.settings.policy.scope { return id }
            return ""
        }, set: { id in
            if id.isEmpty { model.settings.policy.scope = .screen }
            else if let app = choices.first(where: { $0.id == id }) { model.settings.policy.scope = app.scope }
        })
    }
    private var assistant: some View {
        Form {
            Section {
                Picker("Mode", selection: $model.settings.policy.guide) {
                    Text("Background").tag(false)
                    Text("Guide").tag(true)
                }.pickerStyle(.segmented).fixedSize()
                Picker("Control", selection: scope) {
                    Text("Whole Screen").tag("")
                    Divider()
                    ForEach(choices) { app in Text(app.name).tag(app.id) }
                }
            } footer: {
                Text(model.settings.policy.guide ? "Guide explains commands without acting. Dictation still writes in the selected field."
                     : "Background targets the active app without moving your pointer. Asking to open an app brings it forward. Select one app to limit all actions to it.")
            }
            Section {
                Toggle("Listen for answers after a held command", isOn: $model.settings.spokenAnswers)
                Toggle("Speak replies", isOn: $model.settings.speak)
                Picker("Voice", selection: $model.settings.voice) {
                    Text("Automatic").tag("")
                    ForEach(voices, id: \.identifier) { voice in
                        Text(voice.name + " · " + voice.language + (voice.quality == .premium ? " · Premium" :
                            voice.quality == .enhanced ? " · Enhanced" : "")).tag(voice.identifier)
                    }
                }.disabled(!model.settings.speak)
            } footer: {
                Text("A held command can listen for a requested answer or confirmation for up to 45 seconds. Wait for the reply to end before confirming, or say “cancel” at any time. Double-tap keeps listening until you say “stop listening”.")
            }
            Section {
                Toggle("Use Dexter for local targeting", isOn: $model.settings.policy.dexter)
                    .disabled(!Assets.supportsDexter)
                HStack {
                    Text("Dexter · " + model.dexterLabel).foregroundStyle(.secondary)
                    Spacer()
                    if model.testingDexter { ProgressView().controlSize(.small) }
                    Button("Test Dexter") { model.checkDexter() }
                        .disabled(!model.assets.hasDexter || model.testingDexter || !model.settings.policy.dexter || model.mode != nil)
                }
                if !model.dexterCheck.isEmpty { Text(model.dexterCheck).font(.callout) }
            } footer: {
                Text("The test uses a bundled sample image. Dexter unloads after three minutes without a control request.")
            }
        }.formStyle(.grouped)
    }

    private var connections: some View {
        Form {
            Section {
                HStack {
                    Label(model.codexStatus.usable ? "ChatGPT plan via Codex" : "Check Codex sign-in",
                          systemImage: model.codexStatus.usable ? "checkmark.circle.fill" : "person.crop.circle.badge.questionmark")
                    Spacer()
                    if model.checkingPlan { ProgressView().controlSize(.small) }
                    Button("Check Models") { model.checkModels() }.disabled(model.checkingPlan || model.mode != nil)
                }
                if !model.codexStatus.usable { Text(model.codexStatus.summary).font(.callout).textSelection(.enabled) }
                if !model.modelCheck.isEmpty { Text(model.modelCheck).font(.callout).foregroundStyle(.secondary) }
                Toggle("Plan complex commands with ChatGPT", isOn: Binding(get: { model.settings.policy.planner }, set: {
                    model.settings.policy.planner = $0
                    if !$0 { model.settings.policy.cloudVision = false }
                }))
                Toggle("Allow cloud vision for controls and screen questions", isOn: $model.settings.policy.cloudVision)
                    .disabled(!model.settings.policy.planner)
            } footer: {
                Text("Planning can share your command and recent requests. Writing a reply with ChatGPT shares the selected message and task context. Cloud vision asks before sharing one app window if local targeting fails. Screen questions ask before sharing a screenshot of the active display or scoped window. API keys are disabled.")
            }
            Section {
                Toggle("Start and update T3 threads", isOn: $model.settings.policy.allowT3)
                Toggle("Review desktop requests from T3", isOn: $model.settings.externalControl)
                Toggle("Draft in Mail and reply in Superhuman", isOn: $model.settings.policy.allowMail)
                if model.settings.policy.allowMail {
                    LabeledContent("Mailbox") {
                        TextField("Primary account", text: $model.settings.policy.account)
                            .multilineTextAlignment(.trailing).textFieldStyle(.plain).disableAutocorrection(true)
                            .accessibilityLabel("Superhuman account email")
                    }
                }
                HStack {
                    Text(model.integrationCheck).font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    if model.checkingIntegration { ProgressView().controlSize(.small) }
                    Button("Check Access") { model.checkIntegrations() }.disabled(model.checkingIntegration || model.mode != nil)
                }
            } footer: {
                Text("New drafts stay unsent in Apple Mail. Superhuman replies use Codex and require confirmation to send. T3 uses its command line tool. Each desktop request from T3 needs your click.")
            }
        }.formStyle(.grouped)
    }
}

private struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.foregroundStyle(.green); configuration.title }
    }
}
private extension View {
    func groupSurface() -> some View {
        background(Color.primary.opacity(0.033), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.11), lineWidth: 0.7))
    }
}

private struct KeyRow: View {
    enum Choice { case talk, command, lock, box }
    @ObservedObject var model: MacModel
    var choice: Choice
    var title: String
    @State private var recording = false
    @State private var monitor: Any?
    @State private var issue: String?
    @State private var modifiers = Set<Shortcut.Modifier>()
    private var current: Shortcut? {
        switch choice {
        case .talk: model.settings.keys.primary
        case .command: model.settings.keys.command
        case .lock: model.settings.keys.lock
        case .box: model.settings.keys.box
        }
    }
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            LabeledContent(title) {
                KeyLabel(recording ? "Press keys…" : current?.display ?? model.settings.keys.label)
                Button(recording ? "Cancel" : "Change") { recording ? stop() : start() }
                    .disabled(model.keyRecording && !recording)
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
        }.onDisappear { stop() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }
    private func start() {
        guard !model.keyRecording else { return }
        issue = choice == .talk ? "Press two modifiers together or a key combination." : nil
        modifiers = []
        recording = true
        model.recordingShortcut(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { e in
            let set = Shortcut.modifiers(fromFlags: UInt64(e.modifierFlags.rawValue))
            if e.type == .flagsChanged {
                guard choice == .talk else { return e }
                if set.count > modifiers.count { modifiers = set }
                if set.isEmpty {
                    let captured = modifiers
                    modifiers = []
                    if captured.count == 2 {
                        var newKeys = model.settings.keys
                        newKeys.primary = nil
                        newKeys.modifiers = captured
                        model.settings.keys = newKeys
                        issue = nil
                        stop()
                    }
                }
                return e
            }
            let key = Shortcut(keyCode: e.keyCode, modifiers: set)
            if key.keyCode == Shortcut.escapeKeyCode { issue = nil; stop(); return nil }
            let conflict = ShortcutRules.conflict(key, others: model.settings.keys.all.filter { $0 != current })
            issue = conflict?.message
            if conflict?.blocking != true {
                var keys = model.settings.keys
                switch choice {
                case .talk: keys.primary = key
                case .command: keys.command = key
                case .lock: keys.lock = key
                case .box: keys.box = key
                }
                model.settings.keys = keys
            }
            stop()
            return nil
        }
    }
    private func stop() {
        guard recording else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        model.recordingShortcut(false)
    }
}

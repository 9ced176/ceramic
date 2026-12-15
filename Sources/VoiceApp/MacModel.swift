import AppKit
import AVFoundation
import Combine

@MainActor
final class MacModel: ObservableObject {
    let isolated: Bool
    let assets: Assets
    let codex: Codex
    let speech: LocalSpeech
    let dexter: Dexter
    let desktop: DesktopService
    let conversation: Conversation
    let keys = VoiceKeys()
    let level = SignalLevel()
    let voice = SpokenReply()
    private var delayedReply: Task<Void, Never>?
    private let io: VoiceIO
    private let storage: UserDefaults?
    private let login = LaunchAtLogin()
    private var helper: PermissionHelp?
    private var subscriptions = Set<AnyCancellable>()
    private var active = false
    @Published private(set) var keyRecording = false
    private enum Pause { case system, display, session, lock }
    private var pauses = Set<Pause>()
    private var suspended: Bool { !pauses.isEmpty }
    var commandEntryOpen = false

    @Published var settings: Preferences {
        didSet {
            settings.save(storage)
            guard active else { return }
            if settings.adapts != oldValue.adapts { refreshHints() }
            if !settings.adapts || settings.corrections != oldValue.corrections { observation?.cancel() }
            var relevant = settings.policy
            if mode?.isWriting == true { relevant.guide = oldValue.policy.guide }
            if settings.enabled != oldValue.enabled || relevant != oldValue.policy ||
                settings.keys != oldValue.keys || settings.externalControl != oldValue.externalControl {
                stop(clear: true)
                if !settings.enabled || !settings.policy.dexter { dexter.unload() }
                if !settings.enabled { Task { await speech.unload() } }
                if settings.keys != oldValue.keys || settings.enabled != oldValue.enabled { registerKeys() }
            }
            if !settings.speak { voice.cancel() }
        }
    }
    @Published var permissions = AccessState()
    @Published var codexStatus: ChatGPTPlan.SignIn = .unchecked
    @Published var dexterState: Dexter.State
    @Published var keyConflicts = [String]()
    @Published var startsAtLogin = false
    @Published var loginNote: String?
    @Published var modelCheck = ""
    @Published var dexterCheck = ""
    @Published var modelDownload: Task<Void, Never>?
    @Published var downloadStatus = ""
    @Published var restartingForUpdate = false
    var canRestartForUpdate: Bool {
        mode == nil && !busy && !capturing && !speaking && !commandEntryOpen && external == nil &&
        !conversation.waiting && feedback?.kind != .question && approval == nil && recovery == nil &&
        feedback?.copyableDraft == nil && !keyRecording && !checkingIntegration && !checkingPlan && !testingDexter && modelDownload == nil
    }
    @Published var testingDexter = false
    @Published var checkingPlan = false
    @Published var integrationCheck = ""
    @Published var checkingIntegration = false
    @Published private(set) var doubleTap = DoubleTapSession()
    @Published var mode: VoiceMode?
    @Published var capturing = false
    @Published var working: String?
    @Published var feedback: Feedback?
    private var copyKey: Hotkey?
    static let recoverShortcut = Shortcut("control+shift+cmd+c")!
    var copyLabel: String { copyKey?.registered == true ? "Copy text  " + Self.recoverShortcut.display : "Copy text" }
    @Published var recovery: String?
    @Published private(set) var applications = [String]()
    private var observation: Task<Void, Never>?

    func refreshHints() {
        guard settings.adapts && !isolated else { applications = []; return }
        let fm = FileManager.default
        let dirs = fm.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        applications = ApplicationHints.names(from: dirs.flatMap { (try? fm.contentsOfDirectory(atPath: $0.path)) ?? [] })
    }

    private func observeSpelling(_ transcript: String, in focus: FocusSnapshot) {
        guard settings.adapts, !isolated, let mark = focus.mark, let start = mark.selection?.location,
              let document = focus.eligibleDocument() else { return }
        let inserted = DictationFormat.spaced(transcript, before: mark.before, after: mark.after)
        guard let edit = SpellingEdit(insertion: inserted, at: start, document: document) else { return }
        let deadline = Timebase.now + 15
        observation = Task { [weak self] in
            var last: String?
            while Timebase.now < deadline {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled, self.canReceive, self.settings.adapts, self.mode == nil,
                      !self.busy, !self.commandEntryOpen, let fresh = focus.eligibleDocument(),
                      Timebase.now <= deadline else { return }
                let current = edit.candidate(fresh)
                if let current, last == current {
                    self.settings.remember(current)
                    return
                }
                last = current
            }
        }
    }
    @Published var preview = ""
    @Published private(set) var finalCaption: String?
    private var clearCaption: Task<Void, Never>?
    private func settleCaption(_ text: String? = nil) {
        clearCaption?.cancel()
        finalCaption = text.map { CaptionCadence.visible(DictationFormat().format($0)) }
        guard text != nil else { return }
        clearCaption = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(690)) } catch { return }
            self?.finalCaption = nil
        }
    }
    @Published var elapsed: Int = 0
    @Published var speaking = false

    var openCommand: () -> Void = {}
    var openSetup: () -> Void = {}
    var closeCommand: () -> Void = {}
    var external: RemoteRequest?
    var approval: Approval? { feedback?.approval }
    var busy: Bool { working != nil || !clips.isEmpty }
    var showing: Bool { mode != nil || working != nil || feedback != nil || recovery != nil || speaking }
    // Opening a new window steals the destination's focus and stops the stream.
    // Protect the entire write, including final decoding after key release.
    var canOpenSettings: Bool { mode?.isWriting != true && !doubleTap.writing }

    func prepareForSettings() -> Bool {
        guard canOpenSettings else { return false }
        // Keep a failed insertion available for Copy with its original expiry.
        if (recovery == nil && feedback?.copyableDraft == nil) || mode != nil || busy || external != nil { stop() }
        return true
    }

    var canReceive: Bool { !restartingForUpdate && active && !suspended && settings.enabled && !keyRecording }
    var canRequest: Bool {
        canReceive && !commandEntryOpen && settings.externalControl && permissions.keys && permissions.accessibility
    }
    var dexterLabel: String {
        if !Assets.supportsDexter { return "Requires macOS 27" }
        return settings.policy.dexter ? dexterState.rawValue : "Off"
    }
    var shortStatus: String {
        if !settings.enabled { return "Off" }
        if buffering { return "Command" }
        if doubleTap.writing { return "Dictating" }
        if let mode, capturing { return mode.rawValue }
        if busy { return "Working…" }
        if feedback?.approval != nil { return "Waiting for approval" }
        if !keyConflicts.isEmpty { return "Shortcut conflict" }
        if !permissions.ready { return "Finish setup" }
        return "Ready"
    }

    private var streamTask: Task<Void, Never>?
    private var safetyTask: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?
    private var expiration: Task<Void, Never>?
    private var forget: Task<Void, Never>?
    private(set) var streamVersion = 0
    private var turnVersion = 0
    private var lastPacket = Timebase.now
    private var interruptedEffect: String?

    init(storage: UserDefaults? = nil, assets: Assets = .bundled, isolated: Bool = false,
         io: VoiceIO? = nil, workflow: Conversation? = nil, screen: DesktopService? = nil) {
        self.isolated = isolated
        self.storage = storage
        self.assets = assets
        self.io = io ?? (isolated ? VoiceIO.isolated : VoiceIO.live())
        self.settings = Preferences.read(storage)
        let codex = Codex()
        self.codex = codex
        let planner = Planner(codex: codex)
        self.speech = LocalSpeech(assets: assets)
        let dexter = Dexter(assets: assets)
        self.dexter = dexter
        self.dexterState = assets.hasDexter ? .ready : .missing
        let desktop = screen ?? Desktop(dexter: dexter, planner: planner)
        self.desktop = desktop
        self.conversation = workflow ?? Conversation(planner: planner, desktop: desktop, mail: Superhuman(codex: codex),
                                     t3: T3(), ledger: Receipts(storage: storage),
                                     activeSite: { isolated ? nil : ActiveSite.read($0) }, subscription: { await codex.status().usable })
        if !isolated && workflow == nil {
            conversation.fetchGames = GameSchedule.fetch
            conversation.composeMessage = MailComposer.write
            conversation.observeScreen = { try await ScreenContext.observe($0, policy: $1, planner: planner) }
        }
        conversation.onProgress = { [weak self] label in self?.working = label }
        dexter.onState = { [weak self] state in self?.dexterState = state }
        voice.onChange = { [weak self] talking in self?.speaking = talking }
        keys.action = { [weak self] action in self?.handle(action) }
        keys.busy = { [weak self] in self?.busy == true }
    }

    func start() {
        active = true
        guard !isolated else { return }
        // Limit AX latency. A hung
        // target must not hang the microphone controls or the stop shortcut.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.22)
        registerKeys()
        refreshPermissions()
        checkLogin()
        refreshAccount()
        let center = NSWorkspace.shared.notificationCenter
        refreshHints()
        center.publisher(for: NSWorkspace.didLaunchApplicationNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshHints() }.store(in: &subscriptions)
        for (reason, sleep, wake) in [
            (Pause.system, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (.session, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
            (.display, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification)
        ] {
            center.publisher(for: sleep).receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.suspend(reason)
            }.store(in: &subscriptions)
            center.publisher(for: wake).receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.resume(reason)
            }.store(in: &subscriptions)
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.publisher(for: ScreenLock.didLock).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.suspend(.lock) }.store(in: &subscriptions)
        distributed.publisher(for: Notification.Name("com.apple.screenIsUnlocked")).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resume(.lock) }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshPermissions()
                self?.checkLogin()
            }.store(in: &subscriptions)
    }

    func shutdown() {
        active = false
        stop(clear: true)
        keys.stop()
        helper?.close()
        subscriptions.removeAll()
        dexter.unload()
    }
    private func suspend(_ reason: Pause) {
        guard pauses.insert(reason).inserted, pauses.count == 1 else { return }
        stop(clear: true)
        closeCommand()
        keys.stop()
        dexter.unload()
        Task { await speech.unload() }
    }
    private func resume(_ reason: Pause) {
        guard pauses.remove(reason) != nil, !suspended else { return }
        registerKeys()
        refreshPermissions()
    }

    func checkLogin() {
        guard !isolated else { return }
        startsAtLogin = login.isOn
        loginNote = login.note
    }
    func setLogin(_ on: Bool) {
        guard !isolated else { return }
        _ = login.set(on)
        checkLogin()
    }
    func refreshAccount() {
        guard !isolated, mode == nil else { return }
        Task { [weak self, codex] in
            let state = await codex.status()
            self?.codexStatus = state
        }
    }
    func checkModels() {
        guard !isolated, mode == nil, !checkingPlan else { return }
        checkingPlan = true
        Task {
            defer { checkingPlan = false }
            codexStatus = await codex.status()
            do { modelCheck = try await codex.models().display }
            catch { modelCheck = (error as? MacIssue)?.message ?? "Couldn’t verify the plan." }
        }
    }
    func checkDexter() {
        guard !isolated, mode == nil, !testingDexter, settings.policy.dexter else { return }
        testingDexter = true
        dexterCheck = ""
        Task {
            defer { testingDexter = false }
            do { dexterCheck = try await DexterProbe.check(dexter, full: false) }
            catch { dexterCheck = (error as? MacIssue)?.message ?? "Couldn’t check local targeting." }
        }
    }
    func checkIntegrations() {
        guard !isolated, mode == nil, !checkingIntegration else { return }
        checkingIntegration = true
        integrationCheck = ""
        Task {
            defer { checkingIntegration = false }
            integrationCheck = await IntegrationProbe.check(codex, t3: settings.policy.allowT3, mail: settings.policy.allowMail)
        }
    }

    func recordingShortcut(_ value: Bool) {
        // Closing Settings also calls this when no shortcut was being edited.
        // Re-registering in that case discards the pending key-up for a hold.
        guard !isolated, keyRecording != value else { return }
        keyRecording = value
        if value { stop(clear: false); keys.stop() } else { registerKeys() }
    }
    private func registerKeys() {
        guard !isolated else { return }
        keys.stop()
        keyConflicts = canReceive ? keys.start(settings.keys) : []
        permissions.keys = keys.active
    }
    func refreshPermissions() {
        guard !isolated, !capturing, !busy else { return }
        let trusted = AXIsProcessTrusted()
        if canReceive && !keys.active && (trusted || CGPreflightListenEventAccess()) { registerKeys() }
        let value = AccessState(mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                                accessibility: trusted, keys: canReceive ? keys.active : CGPreflightListenEventAccess(),
                                screen: CGPreflightScreenCaptureAccess())
        if value.ready && !permissions.ready && !settings.introduced && canReceive && assets.hasVoice {
            // Let Core ML prepare while the practice field is visible. A
            // regular start after setup stays idle until a voice gesture.
            warmTask = Task { [speech] in try? await speech.warm() }
        }
        if value != permissions { permissions = value }
        for item in Access.allCases where value.granted(item) { helper?.dismiss(item.pane) }
    }
    func request(_ item: Access) {
        guard !isolated else { return }
        helper?.close()
        switch item {
        case .mic:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    DispatchQueue.main.async { self?.refreshPermissions() }
                }
                return
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(item.pane)") {
                NSWorkspace.shared.open(url)
            }
            return
        case .accessibility:
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        case .keys: _ = CGRequestListenEventAccess()
        case .screen: _ = CGRequestScreenCaptureAccess()
        }
        let panel = PermissionHelp(pane: item.pane, title: item.rawValue)
        helper = panel
        panel.openSettings()
    }
    func closeHelp() { helper?.close() }

    // A second hold can start while the previous command is decoding.
    // Keep each bounded microphone stream separate, then decode in order.
    private struct Clip {
        let stream: AsyncStream<MicInput.Packet>
        let focus: FocusSnapshot
        let started: Double
    }
    @Published private var clips = [Clip]()
    @Published private(set) var buffering = false
    private var drain: Task<Void, Never>?
    private var clipWatch: Task<Void, Never>?

    private func queueHold() {
        guard !capturing, !buffering, mode == nil || mode == .command,
              !commandEntryOpen, external == nil, permissions.ready,
              !conversation.waiting, !io.protected(), clips.count < 5 else { return }
        let focus = io.focus()
        guard [.other, .unknown].contains(focus.kind), focus.owner != nil,
              !FocusSnapshot.terminals.contains(focus.appID ?? "") else { return }
        do {
            voice.cancel()
            clips.append(Clip(stream: try io.start(), focus: focus, started: Timebase.now))
            buffering = true
        } catch { show(.failure("Couldn’t start the next recording.")); return }
        clipWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.buffering, let clip = self.clips.last else { return }
                if self.io.protected() || Timebase.now - clip.started > 15 {
                    self.stop(clear: true)
                    self.show(.failure("Stopped the queued recording."))
                    return
                }
            }
        }
    }

    private func endClip(discard: Bool) {
        io.stop()
        clipWatch?.cancel()
        buffering = false
        if discard { clips.removeLast() }
        guard drain == nil, !clips.isEmpty else { return }
        drain = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard !self.clips.isEmpty else { self.drain = nil; return }
                if self.conversation.waiting || self.external != nil || self.recovery != nil {
                    self.clearClips()
                    return
                }
                if self.mode != nil || self.working != nil || self.buffering {
                    do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
                    continue
                }
                let clip = self.clips.removeFirst()
                guard self.canReceive, !self.io.protected(), Timebase.now - clip.started < 20 else {
                    self.clearClips()
                    self.show(.failure("The queued command expired."))
                    return
                }
                self.voice.cancel()
                self.mode = .command
                self.working = "Listening back…"
                self.streamVersion &+= 1
                let id = self.streamVersion
                self.streamTask = Task {
                    do {
                        try await self.record(clip.stream, mode: .command, automatic: true, focus: clip.focus,
                                              id: id, started: clip.started, format: DictationFormat(), queued: true)
                    } catch {
                        guard id == self.streamVersion, !Task.isCancelled else { return }
                        self.stop()
                        self.show(.failure((error as? MacIssue)?.message ?? "Couldn’t process the next command."))
                    }
                }
            }
        }
    }

    private func clearClips() {
        if buffering { io.stop() }
        buffering = false
        clipWatch?.cancel()
        drain?.cancel()
        drain = nil
        clips.removeAll()
    }

    func handle(_ action: KeyAction) {
        guard canReceive else { return }
        switch action {
        case .start(let gesture):
            if mode == .locked { return }
            if mode == .assistant {
                if gesture == .doubleTap {
                    if !doubleTap.commands { stopMic() }
                    else { stop(clear: true) }
                }
                else if gesture == .explicitCommand && doubleTap.commands { stop(); begin(gesture) }
                return
            }
            if gesture == .hold && busy { queueHold() }
            else { begin(gesture) }
        case .toggleLock:
            if mode == .locked { finishRecording() }
            else if mode == nil { begin(.lockDictation) }
        case .finish:
            if buffering { endClip(discard: false); return }
            if mode == .command || mode == .dictate { finishRecording() }
        case .abandon:
            if buffering { endClip(discard: true); return }
            if capturing && (mode == .command || mode == .dictate) { stop() }
        case .commandBox: if mode == nil && !busy && external == nil { openCommand() }
        case .cancel:
            if showing || speaking { stop() }
            closeCommand()
        case .emergency, .lostTap:
            stop(clear: true)
            closeCommand()
            dexter.unload()
            if action == .lostTap {
                refreshPermissions()
                if !permissions.keys { show(.failure("Shortcuts stopped. Check Input Monitoring in Settings.")) }
            }
        case .takeover:
            clearClips()
            if busy && mode?.isWriting != true {
                if mode == .command { stop() }
                else {
                    let possible = conversation.possibleEffect
                    cancelTurn()
                    if let possible { show(.unverified(possible)) }
                }
            }
        }
    }

    private func begin(_ gesture: SpokenGesture) {
        guard canReceive, !commandEntryOpen, external == nil, mode == nil, !busy else { return }
        guard permissions.ready else { openSetup(); return }
        let focus = io.focus()
        do {
            observation?.cancel()
            let selected = try Routing.mode(for: gesture, field: focus.kind)
            if selected.isWriting {
                try settings.policy.scope.require(focus.appID ?? "")
                conversation.interrupt()
            }
            guard assets.hasVoice else { throw MacIssue("Download speech in Settings → Models.") }
            let started = Timebase.now
            voice.cancel()
            // A new command recording may answer the visible question. Keep
            // the review, its original deadline and its pointer while listening.
            if !conversation.waiting { hideResult() }
            let stream = try io.start()
            if selected == .assistant && !conversation.waiting {
                doubleTap = DoubleTapSession(state: .choosing, focus: focus)
            }
            mode = selected
            capturing = true
            elapsed = 0
            preview = ""
            lastPacket = started
            streamVersion &+= 1
            let id = streamVersion
            let format = selected.isWriting ? settings.dictation(using: applications) : DictationFormat()
            warmTask = Task { [speech] in try? await speech.warm() }
            if !selected.isWriting {
                if selected != .assistant, !isolated, settings.policy.planner, gesture != .hold || focus.kind == .other {
                    codex.preparePlanning()
                }
                (selected == .assistant ? CommandEvent.conversationStarted : .commandStarted).record()
            }
            safetyTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, id == self.streamVersion, self.capturing else { return }
                    if self.io.protected() || (!self.isolated && !AXIsProcessTrusted()) {
                        self.stop(clear: true)
                        self.show(.failure("Stopped for privacy."))
                        return
                    }
                    // The session lasts until Stop or a privacy/device boundary.
                    // Reviews and conversation memory expire independently.
                    if Timebase.now - self.lastPacket > 30 {
                        self.stop()
                        self.show(.failure("No audio is coming through. Check your microphone in Sound settings."))
                        return
                    }
                    self.elapsed = Int(Timebase.now - started)
                }
            }
            streamTask = Task { [weak self] in
                guard let self else { return }
                do {
                    if selected == .assistant { try await self.listen(stream, id: id) }
                    else {
                        try await self.record(stream, mode: selected, automatic: gesture == .hold,
                                              focus: focus, id: id, started: started, format: format)
                    }
                } catch {
                    guard self.streamVersion == id, !Task.isCancelled else { return }
                    self.stop()
                    self.show(.failure((error as? MacIssue)?.message ?? "Local speech failed. Check your microphone and try again."))
                }
            }
        } catch {
            stop()
            show(.failure((error as? MacIssue)?.message ?? "Couldn’t start recording."))
        }
    }

    private func stopMic() {
        capturing = false
        safetyTask?.cancel()
        safetyTask = nil
        io.stop()
        level.value = 0
    }
    func finishRecording() {
        guard capturing, let mode, mode != .assistant else { return }
        stopMic()
        preview = ""
        working = mode.isWriting ? "Transcribing on this Mac…" : "Listening back…"
    }

    private func record(_ stream: AsyncStream<MicInput.Packet>, mode type: VoiceMode, automatic: Bool, focus: FocusSnapshot,
                        id: Int, started: Double, format: DictationFormat, queued: Bool = false) async throws {
        var audio = Recording()
        var health: CaptureHealth?
        for await packet in stream {
            try Task.checkCancellation()
            guard case .samples(let chunk, let timestamp, let source) = packet, source?.intact != false,
                  Timebase.now - timestamp <= 30 else {
                throw MacIssue("The microphone changed or fell behind. I stopped recording.")
            }
            health = source
            lastPacket = Timebase.now
            level.feed(chunk)
            if let text = try await audio.append(chunk, speech: speech, format: format, writing: type.isWriting,
                                                 showPreview: capturing && !queued && Timebase.now - timestamp < 0.45),
               streamVersion == id, capturing, !io.protected() { preview = text }
            if !type.isWriting && audio.elapsed > 90 {
                throw MacIssue("The command was longer than 90 seconds. Ask in smaller parts.")
            }
            if audio.full { finishRecording(); break }
        }
        try Task.checkCancellation()
        guard id == streamVersion else { return }
        if capturing { throw MacIssue("The microphone stopped unexpectedly.") }
        let transcript = try await audio.finish(speech: speech, format: format, writing: type.isWriting)
        try Task.checkCancellation()
        guard id == streamVersion else { return }
        guard health?.intact != false else { throw MacIssue("The audio was incomplete. I discarded the recording.") }
        guard !io.protected() else { stop(clear: true); show(.failure("Stopped for privacy.")); return }
        if transcript.text.isEmpty {
            if !type.isWriting { CommandEvent.noSpeech.record() }
            mode = nil
            working = nil
            if !conversation.waiting { show(.message("No speech detected.")) }
            return
        }
        if type.isWriting {
            // This branch has no calls to a parser, desktop targeting, Codex,
            // App Intents, T3 or Superhuman. The transcript is always data.
            let result = try await io.insert(focus, transcript.text)
            try Task.checkCancellation()
            guard id == streamVersion else { return }
            mode = nil
            working = nil
            switch result {
            case .verified:
                CommandEvent.textVerified.record()
                observeSpelling(transcript.text, in: focus)
                show(.message("Inserted."))
            case .copied:
                CommandEvent.localCopy.record()
                show(.message("Copied locally. If the text is missing, paste with ⌘V."))
            case .moved:
                CommandEvent.fieldMoved.record()
                holdText(transcript.text, reason: "Focus changed. Nothing inserted.")
            case .unsupported:
                CommandEvent.noWriter.record()
                holdText(transcript.text, reason: "This field doesn’t support safe insertion.")
            case .unverified:
                CommandEvent.editUncertain.record()
                holdText(transcript.text, reason: "Check the field before pasting. I couldn’t verify the edit.")
            }
        } else {
            self.mode = nil
            working = nil
            if automatic && (focus.kind == .unknown || queued) {
                cancelTurn()
                let current = io.focus()
                guard current.kind != .protected else { stop(clear: true); return }
                guard focus.owner != nil, current.owner != nil,
                      [.other, .unknown].contains(current.kind),
                      !FocusSnapshot.terminals.contains(focus.appID ?? ""),
                      !FocusSnapshot.terminals.contains(current.appID ?? ""),
                      transcript.confidence >= 0.6, let request = Desktop.limitedCommand(transcript.text) else {
                    holdText(transcript.text, reason: "I couldn’t identify a text field. Nothing inserted.")
                    return
                }
                if current.owner != focus.owner || current.appID != focus.appID {
                    // An earlier launch can change the foreground app. Only explicit,
                    // independently targeted actions can follow that transition.
                    switch request {
                    case .open where queued && focus.kind == .other,
                         .playback where queued && focus.kind == .other: break
                    default:
                        holdText(transcript.text, reason: "Focus changed. Nothing executed.")
                        return
                    }
                }
                CommandEvent.localRoute.record()
                let token = nextTurn(request.summary)
                turnTask = streamTask
                defer { if token == turnVersion { working = nil; turnTask = nil } }
                let proposal = try await desktop.prepare(request, policy: settings.policy)
                try Task.checkCancellation()
                let latest = io.focus()
                guard token == turnVersion, !io.protected(),
                      current.owner == latest.owner, current.appID == latest.appID,
                      [.other, .unknown].contains(latest.kind) else { return }
                if proposal.review != nil {
                    receive(conversation.reviewShortcut(proposal, policy: settings.policy), spoken: true)
                    return
                }
                let result = try await proposal.perform()
                if token == turnVersion && !Task.isCancelled {
                    receive(result.verified ? .message(result.text) : .unverified(result.text), spoken: true)
                }
                return
            }
            if automatic && !focus.stillNonText(io.focus()) {
                cancelTurn()
                CommandEvent.focusChanged.record()
                show(.failure("Focus changed. I discarded the command."))
                return
            }
            submit(transcript.text, began: started, confidence: transcript.confidence, spoken: true)
        }
    }

    private func listen(_ stream: AsyncStream<MicInput.Packet>, id: Int) async throws {
        var endpointer = try Endpointer(model: await speech.voiceDetector())
        var start = Timebase.now
        var overlap = false
        var captions = CaptionCadence()
        var health: CaptureHealth?
        for await packet in stream {
            try Task.checkCancellation()
            guard case .samples(let chunk, let endingAt, let source) = packet, source?.intact != false,
                  Timebase.now - endingAt <= 30 else {
                throw MacIssue("The microphone changed or fell behind. Assistant stopped.")
            }
            lastPacket = Timebase.now
            health = source
            level.feed(chunk)
            for event in try await endpointer.feed(chunk) {
                guard streamVersion == id, !Task.isCancelled else { return }
                switch event {
                case .began:
                    settleCaption()
                    delayedReply?.cancel()
                    preview = ""
                    captions = CaptionCadence()
                    // Bind approval to capture time, never to the time a
                    // delayed decode reaches the front of the queue.
                    start = endingAt - EchoGate.onsetLookback
                    overlap = voice.overlaps(start)
                    if !overlap && doubleTap.commands && !isolated && settings.policy.planner { codex.preparePlanning() }
                    if !overlap && busy {
                        interruptedEffect = conversation.possibleEffect
                        cancelTurn()
                        if let interruptedEffect { show(.unverified(interruptedEffect)) }
                    }
                case .tooLong:
                    preview = ""
                    cancelTurn()
                    show(.failure("That turn was longer than 90 seconds. Ask in smaller parts."))
                case .utterance(let samples):
                    let format = settings.dictation(using: applications)
                    let result = try await speech.transcribe(samples, vocabulary: doubleTap.writing ? format.vocabulary : Vocabulary(),
                                                             punctuation: doubleTap.writing && format.spokenPunctuation)
                    guard streamVersion == id, !Task.isCancelled else { return }
                    preview = ""
                    guard source?.intact != false else { throw MacIssue("The audio was interrupted. Assistant stopped.") }
                    let text = result.text
                    guard !text.isEmpty else { CommandEvent.noSpeech.record(); continue }
                    guard EchoGate.accept(text, overlapped: overlap || voice.overlaps(start)) else {
                        CommandEvent.echoFiltered.record()
                        continue
                    }
                    try await routeDoubleTap(result, began: start, id: id, split: false)
                }
            }
            if !overlap, !speaking, !busy, approval == nil, !conversation.waiting,
               Timebase.now - endingAt < 0.45, captions.due(endpointer.phraseSamples),
               let partial = try? await speech.transcribe(endpointer.captionSamples, vocabulary: Vocabulary()),
               !partial.text.isEmpty, streamVersion == id, !Task.isCancelled, capturing,
               !io.protected(), !voice.overlaps(start) {
                preview = CaptionCadence.visible(DictationFormat().format(partial.text))
            }
            guard streamVersion == id, !Task.isCancelled else { return }
            if !doubleTap.commands, !overlap, let samples = endpointer.takeLongPhrase() {
                captions = CaptionCadence()
                let result = try await speech.transcribe(samples, vocabulary: settings.dictation(using: applications).vocabulary)
                guard streamVersion == id, !Task.isCancelled else { return }
                guard source?.intact != false else { throw MacIssue("The audio was interrupted. Assistant stopped.") }
                try await routeDoubleTap(result, began: start, id: id, split: true)
            }
        }
        guard streamVersion == id, !Task.isCancelled else { return }
        if capturing { throw MacIssue("The microphone stopped unexpectedly.") }
        guard health?.intact != false else { throw MacIssue("The audio was incomplete. Nothing inserted.") }
        let tail = endpointer.remainder()
        if !tail.isEmpty && !overlap {
            let result = try await speech.transcribe(tail, vocabulary: settings.dictation(using: applications).vocabulary)
            guard streamVersion == id, !Task.isCancelled else { return }
            if !result.text.isEmpty { try await routeDoubleTap(result, began: start, id: id, split: doubleTap.writing) }
        }
        guard streamVersion == id, !Task.isCancelled else { return }
        if doubleTap.writing { try await finishDoubleTap(end: true, id: id) }
        else { stop(clear: true) }
    }

    func routeDoubleTap(_ result: LocalSpeech.Transcript, began: Double, id: Int, split: Bool) async throws {
        let text = result.text, phrase = text.utterance.folded
        guard !io.protected() else { stop(clear: true); show(.failure("Stopped for privacy.")); return }
        let startWriting = ["start dictation", "start dictating", "dictation mode", "switch to dictation"].contains(phrase)
        let startCommands = ["command mode", "start command mode"].contains(phrase)
        if !split, result.confidence < 0.6, startWriting || startCommands ||
            (doubleTap.writing && ["finish dictation", "stop dictating", "end dictation", "switch to commands",
                                   "stop listening", "cancel dictation", "discard dictation"].contains(phrase)) {
            if !conversation.waiting { show(.message("Please repeat the mode change.")) }
            return
        }
        if doubleTap.writing {
            if !split && result.confidence >= 0.6 {
                switch phrase {
                case "finish dictation", "stop dictating", "end dictation", "switch to commands", "command mode":
                    try await finishDoubleTap(end: false, id: id)
                    return
                case "stop", "stop listening", "end session", "end conversation":
                    try await finishDoubleTap(end: true, id: id)
                    return
                case "cancel dictation", "discard dictation", "cancel":
                    doubleTap = DoubleTapSession()
                    preview = ""
                    show(.message("Dictation cancelled. Listening for commands."))
                    return
                case "scratch that", "delete the last sentence", "actually, change that last sentence", "change that last sentence":
                    doubleTap.removeSentence()
                    preview = String(doubleTap.draft.suffix(94))
                    show(.message("Removed the last sentence. Keep dictating."))
                    return
                default: break
                }
            }
            doubleTap.append(text)
            preview = String(doubleTap.draft.suffix(94))
            if doubleTap.draft.utf8.count >= 250_000 { try await finishDoubleTap(end: true, id: id) }
            return
        }

        if !capturing && doubleTap.commands { return }
        if Language.stop(text) || Language.cancel(text) {
            if !doubleTap.commands { doubleTap = DoubleTapSession(state: .choosing, focus: io.focus()) }
            submit(text, began: began, confidence: result.confidence, spoken: true)
            return
        }
        if doubleTap.commands && (conversation.waiting || !startWriting) {
            submit(text, began: began, confidence: result.confidence, spoken: true)
            return
        }
        var original = result, onset = began
        let intent: DoubleTapIntent
        if case .asking(let pending, let recorded, let issued) = doubleTap.state {
            guard began >= issued, Timebase.now - issued < 90, result.confidence >= 0.6 else {
                stop(clear: true)
                holdText(pending.text, reason: "I couldn’t verify the choice. Nothing sent or inserted.")
                return
            }
            original = pending
            onset = recorded
            switch phrase {
            case "dictation", "dictate", "dictate it", "dictation mode": intent = .dictation
            case "command", "command mode", "a command": intent = .command
            default:
                stop(clear: true)
                holdText(pending.text + " " + text, reason: "I didn’t hear a choice. Nothing sent or inserted.")
                return
            }
        } else if startWriting && result.confidence >= 0.6 {
            doubleTap.focus = io.focus()
            original.text = ""
            intent = .dictation
        } else if startCommands {
            doubleTap = DoubleTapSession()
            show(.message("Listening for commands."))
            return
        } else if split {
            intent = .dictation
        } else {
            intent = await DoubleTapIntent.classify(text, field: doubleTap.focus?.kind ?? .unknown, confidence: result.confidence)
        }
        guard streamVersion == id, !Task.isCancelled else { return }
        guard !io.protected() else { stop(clear: true); return }
        hideResult()
        switch intent {
        case .command:
            guard capturing else { return }
            if let initial = doubleTap.focus, initial.owner != io.focus().owner {
                stop(clear: true)
                holdText(original.text, reason: "Focus changed. Nothing sent or inserted.")
                return
            }
            doubleTap = DoubleTapSession()
            submit(original.text, began: onset, confidence: original.confidence, spoken: true)
        case .ambiguous:
            guard capturing else {
                stop(clear: true)
                holdText(text, reason: "Nothing sent or inserted.")
                return
            }
            doubleTap.state = .asking(original, onset, Timebase.now)
            let question = "Dictation or command?"
            show(.ask(question, "Say “dictation”, “command” or “cancel”."))
            if settings.speak && !isolated { voice.play(question, voice: settings.voice) }
        case .dictation:
            guard let focus = doubleTap.focus, focus.kind == .text, settings.policy.scope.permits(focus.appID ?? "") else {
                if original.text.isEmpty {
                    doubleTap = DoubleTapSession()
                    show(.message("Focus a writable field first. I’m still listening for commands."))
                } else {
                    stop(clear: true)
                    holdText(original.text, reason: "No writable field in scope. Nothing sent or inserted.")
                }
                return
            }
            conversation.interrupt()
            doubleTap.state = .writing
            doubleTap.draft = original.text
            preview = String(original.text.suffix(94))
        }
    }

    private func finishDoubleTap(end: Bool, id: Int) async throws {
        guard let focus = doubleTap.focus, doubleTap.writing else { return }
        let text = settings.dictation(using: applications).format(doubleTap.draft)
        doubleTap = DoubleTapSession()
        preview = ""
        guard !io.protected() else { stop(clear: true); return }
        if text.isEmpty {
            if end { stop(clear: true) }
            show(.message("No text to insert."))
            return
        }
        working = "Inserting dictation…"
        let result = try await io.insert(focus, text)
        guard streamVersion == id, !Task.isCancelled else { return }
        working = nil
        if end || result != .verified { stop(clear: true) }
        switch result {
        case .verified:
            show(.message(end ? "Inserted." : "Inserted. Listening for commands."))
            if end { observeSpelling(text, in: focus) }
        case .copied: show(.message("Copied locally. Check the field before pasting."))
        case .moved: holdText(text, reason: "Focus changed. Nothing inserted.")
        case .unsupported: holdText(text, reason: "This field doesn’t support safe insertion.")
        case .unverified: holdText(text, reason: "Check the field before pasting.")
        }
    }

    func submit(_ words: String, began: Double? = nil, confidence: Float = 1, spoken: Bool = false) {
        guard canReceive, !doubleTap.writing, !words.trimmed.isEmpty, mode == nil || mode == .assistant, external == nil else { return }
        if Language.stop(words) || Language.cancel(words) {
            let possible = conversation.possibleEffect ?? interruptedEffect
            interruptedEffect = nil
            let ending = Language.stop(words)
            if ending { stop(clear: true) } else { cancelTurn() }
            if let possible { show(.unverified(possible)) }
            else { show(.message(ending ? "Stopped." : "Cancelled.")) }
            return
        }
        guard !io.protected() else { stop(clear: true); show(.failure("Stopped for privacy.")); return }
        if working != nil { cancelTurn() }
        interruptedEffect = nil
        voice.cancel()
        hideResult()
        let policy = settings.policy
        if mode == .assistant, spoken, !conversation.waiting, confidence >= 0.6 { settleCaption(words) }
        let version = nextTurn("Working…")
        turnTask = Task {
            let reply = await conversation.hear(words, policy: policy, voiceBegan: spoken ? began : nil, confidence: confidence)
            guard turnVersion == version, !Task.isCancelled else { return }
            guard !io.protected() else { stop(clear: true); show(.failure("Stopped for privacy.")); return }
            switch reply.kind {
            case .failure: CommandEvent.failed.record()
            case .question: CommandEvent.clarification.record()
            case .unverified: CommandEvent.unverified.record()
            default: CommandEvent.responded.record()
            }
            receive(reply, spoken: spoken)
        }
    }
    func approve(_ id: UUID) {
        guard canReceive, !busy, (mode == nil || mode == .assistant), approval?.id == id else { return }
        voice.cancel()
        if external != nil { approveExternal(id); return }
        guard !io.protected() else { stop(clear: true); return }
        hideResult()
        let policy = settings.policy
        let version = nextTurn("Checking…")
        turnTask = Task {
            let reply = await conversation.approve(id, policy: policy)
            guard !Task.isCancelled, version == turnVersion else { return }
            receive(reply, spoken: mode == .assistant)
        }
    }
    func nextTurn(_ text: String) -> Int {
        working = text
        turnVersion &+= 1
        return turnVersion
    }
    private func receive(_ reply: Feedback, spoken: Bool) {
        working = nil
        turnTask = nil
        if reply.kind == .stopped { stop(clear: true) }
        show(reply)
        delayedReply?.cancel()
        if spoken && clips.isEmpty && settings.speak && !isolated {
            if reply.speechDelay > 0, mode == .assistant {
                delayedReply = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(reply.speechDelay)) } catch { return }
                    guard let self, self.settings.speak, self.mode == .assistant, !self.busy else { return }
                    self.voice.play(reply.voice, voice: self.settings.voice)
                }
            } else { voice.play(reply.voice, voice: settings.voice) }
        }
        forget?.cancel()
        forget = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(900)) } catch { return }
            guard let self, !self.busy else { return }
            self.conversation.interrupt(clear: true)
        }
    }
    func cancelTurn(clear: Bool = false) {
        if case .asking = doubleTap.state { doubleTap = DoubleTapSession(state: .choosing, focus: io.focus()) }
        settleCaption()
        delayedReply?.cancel()
        turnVersion &+= 1
        turnTask?.cancel()
        turnTask = nil
        external?.decline()
        external = nil
        working = nil
        voice.cancel()
        conversation.interrupt(clear: clear)
        if clear { forget?.cancel() }
        hideResult()
    }
    func stop(clear: Bool = false) {
        doubleTap = DoubleTapSession()
        codex.discardPlanning()
        clearClips()
        observation?.cancel()
        observation = nil
        interruptedEffect = nil
        streamVersion &+= 1
        streamTask?.cancel()
        streamTask = nil
        stopMic()
        warmTask?.cancel()
        warmTask = nil
        mode = nil
        elapsed = 0
        preview = ""
        cancelTurn(clear: clear)
    }
    func hideResult() {
        expiration?.cancel()
        expiration = nil
        feedback = nil
        copyKey = nil
        recovery = nil
    }
    func show(_ response: Feedback) {
        expiration?.cancel()
        feedback = response
        let seconds: Double
        if let approval = response.approval { seconds = max(0, approval.deadline - Timebase.now) }
        else if recovery != nil || response.copyableDraft != nil { seconds = 180 }
        else if response.kind == .question { seconds = 90 }
        else if response.title == "Inserted." { seconds = 0.95 }
        else if response.score != nil { seconds = 11 }
        else if !response.detail.isEmpty { seconds = 22 }
        else { seconds = response.kind == .message ? 4 : 9 }
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self else { return }
            if response.approval != nil || response.kind == .question {
                // Discard an unfinished reply as well. It may contain a code
                // or a fragment that must never be reinterpreted as a command.
                if self.mode == .command || !self.doubleTap.commands { self.stop() } else { self.cancelTurn() }
            }
            else { self.hideResult(); self.conversation.hidePointer() }
        }
    }
    private func holdText(_ text: String, reason: String) {
        let key = Self.recoverShortcut
        if !isolated && canReceive && !settings.keys.all.contains(key) {
            let epoch = streamVersion
            copyKey = Hotkey(id: 109, keyCode: UInt32(key.keyCode), modifiers: key.carbonModifiers, down: { [weak self] in
                Task { @MainActor in
                    guard let self, self.copyKey != nil, self.streamVersion == epoch, self.canReceive else { return }
                    self.copyText()
                }
            }, up: {})
        }
        recovery = text
        show(.unverified(reason))
    }
    func copyText() {
        guard let recovery = recovery ?? feedback?.copyableDraft, !isolated, !io.protected() else { return }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(recovery, forType: .string) else { return }
        hideResult()
        show(.message("Copied to this Mac."))
    }
}

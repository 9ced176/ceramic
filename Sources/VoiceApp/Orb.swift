import AppKit
import Combine
import SwiftUI

private struct ListeningLens: View {
    @ObservedObject var level: SignalLevel
    var appearance: GlassOrb.Appearance
    var speaking: Bool
    var animate: Bool
    var diameter: CGFloat
    var fixedTime: Double?
    var phaseStarted: Date
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animate || reduce || fixedTime != nil)) { tick in
            let elapsed = fixedTime != nil ? 0.24 : max(0, tick.date.timeIntervalSince(phaseStarted))
            let time = fixedTime ?? (reduce || !animate ? 1.55 : 1.55 + elapsed)
            let activeLevel = reduce ? 0 : level.value
            ZStack {
                if appearance == .locked {
                    let pulse = 0.5 + 0.5 * sin(time * 2.1)
                    let halo = diameter + 7
                    Circle()
                        .stroke(Color(red: 0.16, green: 0.26, blue: 0.42).opacity(0.22), lineWidth: 1.8)
                        .frame(width: halo, height: halo)
                    Circle()
                        .stroke(Color(red: 0.76, green: 0.87, blue: 0.99).opacity(0.56 + pulse * 0.22), lineWidth: 1.05)
                        .frame(width: halo, height: halo)
                    Circle()
                        .fill(Color.white.opacity(0.92))
                        .overlay(Circle().stroke(Color(red: 0.18, green: 0.27, blue: 0.42).opacity(0.35), lineWidth: 0.5))
                        .frame(width: 3.4, height: 3.4)
                        .offset(y: -halo * 0.5)
                }
                GlassOrb(
                    time: time,
                    level: activeLevel,
                    appearance: appearance,
                    speaking: speaking,
                    phaseElapsed: elapsed
                )
                .frame(width: diameter, height: diameter)
            }
            .frame(width: 56, height: 56)
        }
    }
}

extension VoiceMode {
    var symbol: String {
        switch self {
        case .locked: "lock.fill"
        case .dictate: "text.cursor"
        case .command: "command"
        case .assistant: "waveform"
        }
    }
}

struct OrbView: View {
    @ObservedObject var model: MacModel
    var fixedTime: Double? = nil
    var availableWidth: CGFloat = 760
    var onControlsChange: () -> Void = {}
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hoveringOrb = false
    @State private var phaseStarted = Date()

    private var appearance: GlassOrb.Appearance {
        if let feedback = model.feedback {
            if feedback.approval != nil { return .command }
            if feedback.title == "Inserted." { return .done }
            if feedback.title == "Cancelled." || feedback.title == "Stopped." || feedback.kind == .failure {
                return .cancel
            }
        }
        if model.buffering { return .command }
        if model.busy { return .processing }
        switch model.mode {
        case .dictate: return .dictate
        case .locked: return .locked
        case .command: return .command
        case .assistant: return model.doubleTap.writing ? .dictate : .assistant
        case nil: return .dictate
        }
    }

    private var animated: Bool {
        model.capturing || model.busy || appearance == .done || appearance == .cancel
    }

    private var diameter: CGFloat {
        if appearance == .locked { return 44 }
        return 50
    }

    private var isRoutineTranscription: Bool {
        guard let working = model.working else { return false }
        return working == "Transcribing on this Mac…" || working == "Listening back…"
    }

    private var showWorkingPill: Bool {
        model.working != nil && !isRoutineTranscription
    }

    private var showHoverControls: Bool {
        hoveringOrb && model.capturing && !showWorkingPill && (model.mode == .locked || model.mode == .assistant)
    }

    private var liveCaption: String? {
        guard model.capturing, model.approval == nil, model.recovery == nil,
              model.feedback?.kind != .question else { return nil }
        if !model.preview.isEmpty { return model.preview }
        if let result = model.feedback, result.kind != .message || result.score != nil || !result.detail.isEmpty { return nil }
        return model.finalCaption
    }

    private var showFeedbackCard: Bool {
        guard liveCaption == nil, let feedback = model.feedback else { return false }
        // Routine dictation completion is communicated purely by the orb’s completion animation.
        if feedback.title == "Inserted." && feedback.detail.isEmpty && feedback.approval == nil && model.recovery == nil {
            return false
        }
        return true
    }

    private var accessibilityTitle: String {
        if model.speaking { return "Speaking — click to quiet" }
        if model.listeningForAnswer { return "Listening for your answer — click to cancel" }
        if model.doubleTap.writing { return "Dictation — click to finish" }
        switch appearance {
        case .dictate: return "Dictation — click to cancel"
        case .locked: return "Locked dictation — click to finish"
        case .command: return "Command — click to cancel"
        case .assistant: return "Listening — say stop listening or click to stop"
        case .processing: return "Working — click to stop"
        case .done: return "Inserted"
        case .cancel: return "Canceled"
        }
    }

    private func handleOrbTap() {
        if model.doubleTap.writing {
            model.handle(.start(.doubleTap))
        } else if model.capturing && model.mode == .locked {
            model.finishRecording()
        } else if model.speaking {
            model.voice.cancel()
        } else {
            model.stopFromOrb()
        }
    }

    var body: some View {
        VStack(spacing: 7) {
            // Keep the controls visible as the pointer moves through the
            // gap between the lens and the Done, Stop or Quiet button.
            VStack(spacing: 8) {
                Button(action: handleOrbTap) {
                    ListeningLens(
                        level: model.level,
                        appearance: appearance,
                        speaking: model.speaking,
                        animate: animated,
                        diameter: diameter,
                        fixedTime: fixedTime,
                        phaseStarted: phaseStarted
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(accessibilityTitle)
                .accessibilityLabel(accessibilityTitle)

                if liveCaption != nil {
                    EmptyView()
                } else if showWorkingPill, let working = model.working {
                    workingPill(working)
                } else if showHoverControls {
                    hoverPill
                } else if model.capturing && model.settings.policy.guide && liveCaption == nil && !showFeedbackCard {
                    guideBadge
                }
            }
            .contentShape(Rectangle())
            .onHover { hoveringOrb = $0 }
            .onChange(of: showHoverControls) { _, _ in onControlsChange() }

            if showFeedbackCard, let feedback = model.feedback {
                if let score = feedback.score {
                    ScorePanel(result: score, limit: availableWidth, snapshot: fixedTime != nil, resized: onControlsChange)
                        .id(score)
                        .onTapGesture { model.cancelFromCard() }
                        .accessibilityAction(named: "Dismiss") { model.cancelFromCard() }
                } else if feedback.kind == .message, feedback.detail.isEmpty, model.recovery == nil,
                          feedback.title.count <= 94 {
                    CaptionStrip(text: feedback.title.displaySafe, limit: availableWidth)
                        .onTapGesture { model.cancelFromCard() }
                        .accessibilityAction(named: "Dismiss") { model.cancelFromCard() }
                } else {
                    bodyCard(feedback)
                }
            }

            if let liveCaption {
                CaptionStrip(text: liveCaption, limit: availableWidth)
            }
            if model.doubleTap.writing {
                Text(model.doubleTap.label)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(panelSurface(12))
            }
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 12)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onChange(of: appearance) { _, _ in
            phaseStarted = Date()
        }
    }

    private func workingPill(_ text: String) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: text).lineLimit(2).frame(maxWidth: 245)
            smallButton(model.speaking ? "Quiet" : "Stop") {
                if model.speaking { model.voice.cancel() }
                else { model.stopFromOrb() }
            }
        }
        .font(.system(size: 12.5))
        .padding(.leading, 13)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .background(panelSurface(13))
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityElement(children: .contain)
    }

    private var hoverPill: some View {
        HStack(spacing: 8) {
            if model.mode == .locked {
                Text(String(format: "%d:%02d", model.elapsed / 60, model.elapsed % 60))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                smallButton("Done") { model.finishRecording() }
            } else if model.mode == .assistant {
                smallButton(model.doubleTap.writing ? "Finish" : model.speaking ? "Quiet" : "Stop") {
                    handleOrbTap()
                }
            }
        }
        .font(.system(size: 12))
        .padding(.leading, model.mode == .locked ? 11 : 5)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(panelSurface(12))
        .fixedSize(horizontal: true, vertical: true)
    }

    private var guideBadge: some View {
        Text("Guide")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(panelSurface(10))
    }

    private func smallButton(_ name: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(name).font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 11).padding(.vertical, 4)
                .background(.white.opacity(0.14), in: Capsule())
        }.buttonStyle(.plain)
    }

    @ViewBuilder
    private func panelSurface(_ radius: CGFloat, detailed: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if reduceTransparency {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else if #available(macOS 26.0, *) {
                // Let the desktop show through captions. Longer replies need more diffusion.
                if detailed {
                    Color.clear.glassEffect(.regular, in: shape)
                } else {
                    shape.fill(.black.opacity(0.26))
                        .glassEffect(.clear, in: shape)
                }
            } else {
                shape.fill(.ultraThinMaterial)
                    .overlay(shape.strokeBorder(.white.opacity(0.3), lineWidth: 0.7))
            }
        }
        .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func bodyCard(_ reply: Feedback) -> some View {
        let review = reply.approval
        let recovery = model.recovery
        let hasDetail = !reply.detail.isEmpty || review != nil || recovery != nil
        let question = reply.kind == .question
        let cardWidth = min(review == nil ? 360 : 408, max(238, availableWidth - 34))
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Group {
                    if review != nil { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                    else if question { Image(systemName: "questionmark.bubble").foregroundStyle(.cyan) }
                    else if reply.kind == .failure || reply.kind == .unverified {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else if reply.title.hasPrefix("Inserted") { Image(systemName: "checkmark").foregroundStyle(.mint) }
                }
                Text(verbatim: reply.title.displaySafe.abbreviated(340))
                    .font(.system(size: hasDetail ? 14 : 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                if hasDetail { Spacer(minLength: 1) }
                if review == nil && recovery == nil {
                    Button { model.cancelFromCard() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
                }
            }
            if !reply.detail.isEmpty || recovery != nil {
                let value = (recovery ?? reply.detail).displaySafe
                let content = Text(verbatim: value).font(.system(size: 13)).lineSpacing(3)
                    .foregroundStyle(.white.opacity(0.87)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .vertical) {
                    content
                    ScrollView { content.padding(.trailing, 9) }.scrollIndicators(.visible).id(value)
                }.frame(maxHeight: 186).privacySensitive()
            }
            if let review {
                Divider()
                if review.voiceAllowed {
                    let prompt: String = {
                        if model.mode != .assistant {
                            return "Hold \(model.settings.keys.command.display) and say “\(review.phrase)”."
                        }
                        if model.speaking { return "After I finish, say “\(review.phrase)” or “cancel”." }
                        return "Listening · Say “\(review.phrase)” or “cancel”."
                    }()
                    Text(prompt).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Cancel") { model.cancelFromCard() }
                    Spacer()
                    Button(review.buttonLabel) { model.approve(review.id) }
                        .buttonStyle(.borderedProminent)
                }.controlSize(.regular)
            } else if recovery != nil {
                if model.mode == .assistant && model.capturing {
                    Text("Say “copy text” or “discard text”.")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                }
                HStack {
                    Button("Discard") { model.hideResult() }
                    Spacer()
                    Button(model.copyLabel) { model.copyText() }.buttonStyle(.borderedProminent)
                }
            } else if reply.copyableDraft != nil {
                HStack {
                    Spacer()
                    Button("Copy draft") { model.copyText() }.buttonStyle(.borderedProminent)
                }
            } else if question && model.listeningForAnswer {
                Text(model.speaking ? "Answer after I finish, or say “cancel”." : "Listening · Say “cancel” to dismiss.")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
            } else if question && model.mode != .assistant {
                Text("Hold \(model.settings.keys.command.display) to answer or press Esc to cancel.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .frame(width: hasDetail || question ? cardWidth : nil, alignment: .leading)
        .frame(maxWidth: cardWidth)
        .padding(.horizontal, hasDetail ? 17 : 13).padding(.vertical, hasDetail ? 15 : 10)
        .background(panelSurface(hasDetail ? 21 : 17, detailed: hasDetail || question))
        .accessibilityElement(children: .contain)
    }
}

@MainActor
final class OrbWindow {
    static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isOpaque = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Let macOS capture what the user sees. Sight separately excludes
        // this process when Ceramic itself reads the display.
        panel.sharingType = .readOnly
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityLabel(AppIdentity.name + " voice controls")
        return panel
    }

    private let panel = OrbWindow.makePanel()
    private var host: NSHostingView<OrbView>?
    private var observation = Set<AnyCancellable>()
    private let model: MacModel
    private var screen: NSScreen?
    init(_ model: MacModel) {
        self.model = model
        model.objectWillChange.debounce(for: .milliseconds(12), scheduler: DispatchQueue.main).sink { [weak self] in
            self?.refresh()
        }.store(in: &observation)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.screen = nil; self?.refresh() }.store(in: &observation)
    }

    func refresh() {
        guard model.showing, !model.isolated else {
            if host != nil { panel.orderOut(nil); panel.contentView = nil; host = nil; screen = nil }
            return
        }
        let p = NSEvent.mouseLocation
        guard let display = screen ?? NSScreen.screens.first(where: { $0.frame.contains(p) }) ?? NSScreen.main else { return }
        screen = display
        if host == nil {
            let view = NSHostingView(rootView: OrbView(model: model, availableWidth: min(760, display.visibleFrame.width - 44), onControlsChange: { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.refresh() }
            }))
            view.sizingOptions = [.intrinsicContentSize]
            panel.contentView = view
            host = view
        }
        guard let host else { return }
        let width = min(760, display.visibleFrame.width - 44)
        if host.rootView.availableWidth != width { host.rootView.availableWidth = width }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let frame = OrbLayout.frame(screen: display.frame, visible: display.visibleFrame, safeTop: display.safeAreaInsets.top,
                                    left: display.auxiliaryTopLeftArea, right: display.auxiliaryTopRightArea,
                                    content: CGSize(width: ceil(size.width), height: ceil(size.height)))
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}

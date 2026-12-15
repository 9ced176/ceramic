import AppKit
import SwiftUI

/// Keep the actual app within dragging distance while System Settings is frontmost.
@MainActor
package final class PermissionHelp {
    package let pane: String
    package let title: String
    private var panel: NSPanel?

    package init(pane: String, title: String) {
        self.pane = pane
        self.title = title
    }

    package func openSettings(openPane: Bool = true) {
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        if openPane, let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
        guard let area = screen?.visibleFrame else { return }
        let content = PermissionCard(title: title) { [weak self] in self?.close() }
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        self.panel = panel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.setAccessibilityLabel(title + " instructions")
        let view = NSHostingView(rootView: content)
        panel.contentView = view
        let size = view.fittingSize
        let x = max(area.minX + 12, area.midX - 395 - size.width)
        panel.setFrame(NSRect(x: x, y: area.midY - size.height / 2, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    package func dismiss(_ setting: String) { if setting == pane { close() } }
    package func close() { panel?.close(); panel = nil }
}

struct PermissionCard: View {
    var title: String
    var close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close instructions")
            }
            Text("Turn on \(AppIdentity.name) in System Settings. If it’s missing, drag the app into the list. If access still fails after an update, remove its old entry with − and drag it back.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                    .resizable().frame(width: 38, height: 38)
                Text(AppIdentity.name).fontWeight(.medium)
                Spacer()
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
            }
            .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
            .overlay { PermissionDragSource().accessibilityHidden(true) }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Drag \(AppIdentity.name) to the list in System Settings.")
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                .buttonStyle(.link)
        }
        .padding(16).frame(width: 255)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

// A SwiftUI file drag can materialize an entire .app under SwiftUI.Drag-*.
// Give System Settings a reference to the installed copy, as Finder does.
private struct PermissionDragSource: NSViewRepresentable {
    func makeNSView(context: Context) -> PermissionDragView { PermissionDragView() }
    func updateNSView(_ view: PermissionDragView, context: Context) {}
}

final class PermissionDragView: NSView, NSDraggingSource {
    private var origin: NSPoint?
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { origin = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { origin = nil }

    static func reference(to app: URL) -> NSPasteboardItem? {
        guard app.isFileURL, app.pathExtension == "app" else { return nil }
        let item = NSPasteboardItem()
        guard item.setString(app.absoluteString, forType: .fileURL) else { return nil }
        return item
    }

    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        guard let start = origin, hypot(point.x - start.x, point.y - start.y) >= 3,
              let reference = Self.reference(to: Bundle.main.bundleURL) else { return }
        origin = nil
        let item = NSDraggingItem(pasteboardWriter: reference)
        let cursor = convert(point, from: nil)
        item.setDraggingFrame(NSRect(x: cursor.x - 19, y: cursor.y - 19, width: 38, height: 38),
                              contents: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }
}

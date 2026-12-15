import AppKit

final class MenuCommand: NSMenuItem {
    private let operation: () -> Void
    init(_ label: String, key: String, perform: @escaping () -> Void) {
        operation = perform
        super.init(title: label, action: #selector(selectItem), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError("Use the action initializer") }
    @objc private func selectItem() { operation() }
}

final class MenuHeader: NSView {
    private let update: () -> Void
    init(label: String, on: Bool, change: @escaping () -> Void) {
        update = change
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: 298, height: 48)))
        let heading = NSTextField(labelWithString: AppIdentity.name)
        heading.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let detail = NSTextField(labelWithString: label)
        detail.textColor = .secondaryLabelColor
        detail.font = NSFont.systemFont(ofSize: 11)
        let column = NSStackView(views: [heading, detail])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        let button = NSSwitch()
        button.state = on ? .on : .off
        button.setAccessibilityLabel("Enable " + AppIdentity.name)
        button.target = self
        button.action = #selector(applySetting)
        for child in [column as NSView, button] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            column.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8)
        ])
    }
    required init?(coder: NSCoder) { return nil }
    @objc private func applySetting() {
        let perform = update
        enclosingMenuItem?.menu?.cancelTracking()
        DispatchQueue.main.async { perform() }
    }
}

enum StatusIcon {
    static func image(running: Bool) -> NSImage {
        let artwork = NSImage(named: "MenuOrb")
        let side = CGFloat(18)
        return NSImage(size: CGSize(width: side, height: side), flipped: false) { box in
            if let artwork {
                let scale = artwork.size.width / 72
                let crop = CGRect(x: 16 * scale, y: 16 * scale, width: 40 * scale, height: 40 * scale)
                artwork.draw(in: box, from: crop, operation: .sourceOver, fraction: 1)
            } else {
                NSColor.systemTeal.setFill()
                NSBezierPath(ovalIn: box).fill()
            }
            if running {
                let dot = NSBezierPath(ovalIn: CGRect(x: 12.5, y: 0.5, width: 5, height: 5))
                NSColor.systemOrange.setFill()
                dot.fill()
                NSColor.black.setStroke()
                dot.stroke()
            }
            return true
        }
    }
}

import AppKit

/// One menu item with two independently accessible actions.
final class MountedDriveMenuRow: NSView {
    private let iconView = NSImageView()
    private let driveButton = NSButton()
    private let capacity = NSTextField(labelWithString: "")
    private let ejectButton = NSButton()
    private var pressedEjectButton: Bool?
    private var driveTitle = ""
    private var isActive = false
    private var titleHighlighted: Bool?
    private let onAction: (DriveMenuAction) -> Void

    init(name: String, icon: NSImage?, status: String?, freeSpace: String?, active: Bool,
         help: String, enabled: Bool, onAction: @escaping (DriveMenuAction) -> Void) {
        self.onAction = onAction
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        autoresizingMask = [.width]
        setAccessibilityElement(false)

        driveButton.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        driveButton.alignment = .left
        driveButton.lineBreakMode = .byTruncatingTail
        driveButton.action = #selector(openDrive)
        driveButton.setAccessibilityLabel(name)
        capacity.font = .menuFont(ofSize: NSFont.smallSystemFontSize)
        capacity.setAccessibilityElement(false)

        let ejectLabel = String(localized: "Eject \(name)")
        ejectButton.image = NSImage(systemSymbolName: "eject", accessibilityDescription: ejectLabel)
        ejectButton.imagePosition = .imageOnly
        ejectButton.action = #selector(ejectDrive)
        ejectButton.setAccessibilityLabel(ejectLabel)
        ejectButton.toolTip = ejectLabel

        for button in [driveButton, ejectButton] {
            button.target = self
            button.isBordered = false
            button.isEnabled = enabled
        }
        for view in [iconView, driveButton, capacity, ejectButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        driveButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        update(name: name, icon: icon, status: status, freeSpace: freeSpace, active: active, help: help)
        // Leave space for a late capacity result without moving the eject target.
        let idealWidth = driveButton.intrinsicContentSize.width + max(112, capacity.intrinsicContentSize.width) + 100
        setFrameSize(NSSize(width: min(440, max(300, idealWidth)), height: frame.height))
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            driveButton.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            driveButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            driveButton.trailingAnchor.constraint(equalTo: capacity.leadingAnchor, constant: -10),
            capacity.centerYAnchor.constraint(equalTo: centerYAnchor),
            capacity.trailingAnchor.constraint(equalTo: ejectButton.leadingAnchor, constant: -6),
            ejectButton.widthAnchor.constraint(equalToConstant: 32),
            ejectButton.heightAnchor.constraint(equalTo: heightAnchor),
            ejectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            ejectButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func enableActions() {
        driveButton.isEnabled = true
        ejectButton.isEnabled = true
        titleHighlighted = nil
        refreshDriveTitle(selected: enclosingMenuItem?.isHighlighted == true)
    }

    func update(name: String, icon: NSImage?, status: String?, freeSpace: String?, active: Bool, help: String) {
        driveTitle = [name, status].compactMap { $0 }.joined(separator: " · ")
        isActive = active
        titleHighlighted = nil
        refreshDriveTitle(selected: enclosingMenuItem?.isHighlighted == true)
        iconView.image = icon
        capacity.stringValue = freeSpace ?? ""
        driveButton.setAccessibilityHelp(help)
        driveButton.toolTip = help
        toolTip = help
        needsDisplay = true
    }

    required init?(coder: NSCoder) { nil }

    private func refreshDriveTitle(selected: Bool) {
        guard titleHighlighted != selected else { return }
        titleHighlighted = selected
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = driveButton.alignment
        paragraph.lineBreakMode = driveButton.lineBreakMode
        let textColor: NSColor = !driveButton.isEnabled ? .disabledControlTextColor :
            (selected ? .selectedMenuItemTextColor : .labelColor)
        let title = NSMutableAttributedString(string: driveTitle, attributes: [
            .font: driveButton.font ?? NSFont.menuFont(ofSize: 0),
            .paragraphStyle: paragraph,
            .foregroundColor: textColor
        ])
        if isActive {
            title.append(NSAttributedString(string: " ●", attributes: [
                .foregroundColor: selected ? textColor : NSColor.systemBlue, .paragraphStyle: paragraph
            ]))
        }
        driveButton.attributedTitle = title
    }

    override func viewWillDraw() {
        let selected = enclosingMenuItem?.isHighlighted == true
        iconView.contentTintColor = selected ? .selectedMenuItemTextColor : .secondaryLabelColor
        refreshDriveTitle(selected: selected)
        ejectButton.contentTintColor = selected ? .selectedMenuItemTextColor : .secondaryLabelColor
        capacity.textColor = selected ? .selectedMenuItemTextColor : .secondaryLabelColor
        super.viewWillDraw()
    }

    override func draw(_ dirtyRect: NSRect) {
        if enclosingMenuItem?.isHighlighted == true {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
    }

    // Route both buttons through the same mouse-up handling, including a physical
    // secondary button and a Control-modified primary event. AX presses use their button targets.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pressedEjectButton = nil
    }

    override func mouseDown(with event: NSEvent) {
        pressedEjectButton = ejectButton.frame.contains(convert(event.locationInWindow, from: nil))
    }
    override func rightMouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { select(with: event, click: .primary) }
    override func rightMouseUp(with event: NSEvent) { select(with: event, click: .secondary) }

    private func select(with event: NSEvent, click: DriveMenuClickKind) {
        let point = convert(event.locationInWindow, from: nil)
        defer { pressedEjectButton = nil }
        guard bounds.contains(point) else { return }
        let overEject = ejectButton.frame.contains(point)
        if click == .primary, let pressedEjectButton, pressedEjectButton != overEject { return }
        if overEject {
            activate(.eject)
        } else {
            let flags = event.modifierFlags
            activate(DriveMenuActionPolicy.action(click: click, hasCommand: flags.contains(.command),
                hasOption: flags.contains(.option), hasControl: flags.contains(.control), hasShift: flags.contains(.shift)))
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if ["\r", " ", "\u{3}"].contains(event.charactersIgnoringModifiers) {
            openDrive()
        } else {
            super.keyDown(with: event)
        }
    }

    @objc private func openDrive() { activate(.openInFinder) }
    @objc private func ejectDrive() { activate(.eject) }

    private func activate(_ action: DriveMenuAction) {
        guard driveButton.isEnabled, let item = enclosingMenuItem, item.isEnabled else { return }
        item.menu?.cancelTracking()
        // Let menu tracking unwind before a write-confirmation dialog takes focus.
        DispatchQueue.main.async { [onAction] in onAction(action) }
    }
}

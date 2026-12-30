import AppKit

/// Banner makes the pieces of Maxwell's banners in the screen's corner: the translucent panel
/// that never takes the keyboard, and its round buttons. The ringing banner and the banner of
/// a call in progress are both built from them, so they look and behave alike.
enum Banner {
    private static let cornerRadius: CGFloat = 22
    static let minimumWidth: CGFloat = 420
    private static let buttonDiameter: CGFloat = 42
    private static let screenMargin: CGFloat = 12
    private static let edgeWidth: CGFloat = 2.5
    private static let droppedTopRightKey = "bannerDroppedTopRight"
    // The banners that somebody still holds, shown or not.
    private static let panels = NSHashTable<NSPanel>.weakObjects()

    /// The lowest banner on screen, for another to show under it.
    static var lowestVisiblePanel: NSPanel? {
        panels.allObjects.filter(\.isVisible).min { $0.frame.minY < $1.frame.minY }
    }

    /// The top right corner of the banner the owner last dropped, which the next banner takes.
    /// It is nil until a banner is dragged, and while that corner is on no connected screen.
    fileprivate static var droppedTopRight: NSPoint? {
        get {
            guard let droppedTopRight = UserDefaults.standard.string(forKey: droppedTopRightKey).map(NSPointFromString) else { return nil }
            // A point just inside the corner, since a banner dropped at a screen's edge has its corner on the edge itself.
            let pointInBanner = NSPoint(x: droppedTopRight.x - screenMargin, y: droppedTopRight.y - screenMargin)
            return NSScreen.screens.contains(where: { $0.frame.contains(pointInBanner) }) ? droppedTopRight : nil
        }
        set { UserDefaults.standard.set(newValue.map(NSStringFromPoint), forKey: droppedTopRightKey) }
    }

    /// The banner's shape, as an image that stretches between its corners to any size.
    private static let roundedMaskImage: NSImage = {
        let edgeLength = cornerRadius * 2 + 1
        let image = NSImage(size: NSSize(width: edgeLength, height: edgeLength), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }()

    /// A panel that shows content, drawn after the banner macOS shows for a call on an iPhone:
    /// translucent and rounded, and at least minimumWidth wide. It shows where the owner last
    /// dropped a banner, or at the top right of the main screen, and can be dragged from there.
    /// A call's banner has an edge of edgeColor, which sets it apart from the windows behind
    /// it, and the edge of a ringing call pulses.
    static func makePanel(content: NSView, minimumWidth: CGFloat = Banner.minimumWidth, edgeColor: NSColor? = nil,
                          edgePulses: Bool = false) -> NSPanel {
        content.translatesAutoresizingMaskIntoConstraints = false
        let background = DraggedBackground()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        // A mask image, not the layer's corner radius: that one leaves the blur and the
        // shadow behind the window square, which shows as a pale edge around each corner.
        background.maskImage = roundedMaskImage
        if let edgeColor {
            // Under the content, so the buttons keep their clicks.
            background.addSubview(makeEdge(color: edgeColor, pulses: edgePulses, in: background))
        }
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            background.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth),
        ])

        let panel = BannerPanel(contentRect: NSRect(origin: .zero, size: background.fittingSize),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = background
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panels.add(panel)
        let cornerTopRight = NSScreen.main.map { NSPoint(x: $0.visibleFrame.maxX - screenMargin, y: $0.visibleFrame.maxY - screenMargin) }
        if let topRight = droppedTopRight ?? cornerTopRight {
            panel.setFrameTopLeftPoint(NSPoint(x: topRight.x - panel.frame.width, y: topRight.y))
        }
        return panel
    }

    /// A coloured line along the banner's rounded edge, which fades in and out when it pulses.
    private static func makeEdge(color: NSColor, pulses: Bool, in background: NSView) -> NSView {
        let edge = NSView()
        edge.wantsLayer = true
        edge.layer?.cornerRadius = cornerRadius
        edge.layer?.borderWidth = edgeWidth
        edge.layer?.borderColor = color.cgColor
        edge.frame = background.bounds
        edge.autoresizingMask = [.width, .height]
        // A steady edge for whoever asked macOS to reduce motion.
        if pulses && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.25
            pulse.duration = 0.7
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            edge.layer?.add(pulse, forKey: "pulse")
        }
        return edge
    }

    /// Shows lowerPanel under panel, with their right edges in line, and keeps it there while panel is dragged.
    static func show(_ lowerPanel: NSPanel, below panel: NSPanel) {
        lowerPanel.setFrameTopLeftPoint(NSPoint(x: panel.frame.maxX - lowerPanel.frame.width, y: panel.frame.minY - 8))
        panel.addChildWindow(lowerPanel, ordered: .above)
        lowerPanel.orderFrontRegardless()
    }

    /// A banner's content: two lines of text at the left, which take the spare width, and round buttons at the right.
    static func makeContent(titleLabel: NSTextField, detailLabel: NSTextField, buttons: [NSButton]) -> NSStackView {
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        let labels = NSStackView(views: [titleLabel, detailLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        // The labels take the spare width, which keeps the buttons at the right edge.
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let content = NSStackView(views: [labels] + buttons)
        content.orientation = .horizontal
        content.alignment = .centerY
        content.distribution = .fill
        content.spacing = 12
        content.setCustomSpacing(24, after: labels)
        content.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 18)
        // A stack view gives up its insets for views that are taller than the others, such as a text of three lines.
        content.heightAnchor.constraint(greaterThanOrEqualTo: labels.heightAnchor, constant: 36).isActive = true
        return content
    }

    static func makeRoundButton(symbolName: String, color: NSColor, label: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: target, action: action)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = buttonDiameter / 2
        button.contentTintColor = .white
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: buttonDiameter),
            button.heightAnchor.constraint(equalToConstant: buttonDiameter),
        ])
        style(button, symbolName: symbolName, color: color, label: label)
        return button
    }

    /// Gives a round button its symbol, colour and name, at its making and whenever what it does changes.
    static func style(_ button: NSButton, symbolName: String, color: NSColor, label: String) {
        button.layer?.backgroundColor = color.cgColor
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
}

/// BannerPanel is a banner's window. A panel shown under another is that one's child window,
/// which AppKit keeps on screen with its parent, so a closing banner lets go of both sides first.
private final class BannerPanel: NSPanel {
    override func close() {
        parent?.removeChildWindow(self)
        childWindows?.forEach(removeChildWindow)
        super.close()
    }
}

/// DraggedBackground is a banner's background, which moves the banner with the mouse: a
/// borderless panel has no title bar to drag it by. Clicks on the banner's buttons never reach it.
private final class DraggedBackground: NSVisualEffectView {
    private var grabPointInWindow: NSPoint?

    // The banner's text and the gaps around it drag the banner; only a button takes its own click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hitView = super.hitTest(point)
        return hitView == nil || hitView is NSButton ? hitView : self
    }

    // The banner never becomes the key window, so every drag starts with a first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        // A panel under another follows that one, and would leave its place under it if dragged alone.
        grabPointInWindow = window?.parent == nil ? event.locationInWindow : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let grabPointInWindow else { return }
        let mouseLocation = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: mouseLocation.x - grabPointInWindow.x, y: mouseLocation.y - grabPointInWindow.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard let window, grabPointInWindow != nil else { return }
        grabPointInWindow = nil
        Banner.droppedTopRight = NSPoint(x: window.frame.maxX, y: window.frame.maxY)
    }
}

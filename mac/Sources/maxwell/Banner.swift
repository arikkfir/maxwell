import AppKit

/// Banner makes the pieces of Maxwell's banners in the screen's corner: the translucent panel
/// that never takes the keyboard, and its round buttons. The ringing banner and the banner of
/// a call in progress are both built from them, so they look and behave alike.
enum Banner {
    private static let cornerRadius: CGFloat = 22
    static let minimumWidth: CGFloat = 420
    private static let buttonDiameter: CGFloat = 42
    private static let avatarDiameter: CGFloat = 44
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

    /// A banner's content: a round picture at the left when there is one, two lines of text, which take the spare
    /// width, and round buttons at the right.
    static func makeContent(titleLabel: NSTextField, detailLabel: NSTextField, buttons: [NSButton], avatar: NSView? = nil) -> NSStackView {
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
        let content = NSStackView(views: (avatar.map { [$0] } ?? []) + [labels] + buttons)
        content.orientation = .horizontal
        content.alignment = .centerY
        content.distribution = .fill
        content.spacing = 12
        content.setCustomSpacing(24, after: labels)
        content.edgeInsets = NSEdgeInsets(top: 18, left: avatar == nil ? 20 : 16, bottom: 18, right: 18)
        // A stack view gives up its insets for views that are taller than the others, such as a text of three lines.
        content.heightAnchor.constraint(greaterThanOrEqualTo: labels.heightAnchor, constant: 36).isActive = true
        return content
    }

    /// A round picture of who a banner is about: their initials on a colour of their own, or symbolName when the name
    /// has no letters, as a bare number has none.
    static func makeAvatar(name: String, symbolName: String = "person.fill") -> NSView {
        let initials = name.split(separator: " ").prefix(2).compactMap { $0.first(where: \.isLetter) }.map { String($0).uppercased() }.joined()
        // The same name always gets the same colour, so a caller looks the same on each banner.
        let colors: [NSColor] = [.systemBlue, .systemIndigo, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemGreen]
        let color = initials.isEmpty ? NSColor.systemGray : colors[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 7919 } % colors.count]
        let avatar = NSView()
        avatar.wantsLayer = true
        let gradient = CAGradientLayer()
        gradient.colors = [(color.blended(withFraction: 0.25, of: .white) ?? color).cgColor, (color.blended(withFraction: 0.2, of: .black) ?? color).cgColor]
        gradient.cornerRadius = avatarDiameter / 2
        gradient.frame = NSRect(x: 0, y: 0, width: avatarDiameter, height: avatarDiameter)
        avatar.layer?.addSublayer(gradient)
        let mark: NSView
        if initials.isEmpty {
            let imageView = NSImageView(image: NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20, weight: .semibold)) ?? NSImage())
            imageView.contentTintColor = .white
            mark = imageView
        } else {
            let label = NSTextField(labelWithString: initials)
            label.font = .systemFont(ofSize: 17, weight: .semibold)
            label.textColor = .white
            mark = label
        }
        mark.translatesAutoresizingMaskIntoConstraints = false
        avatar.addSubview(mark)
        avatar.translatesAutoresizingMaskIntoConstraints = false
        avatar.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: avatarDiameter),
            avatar.heightAnchor.constraint(equalToConstant: avatarDiameter),
            mark.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            mark.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
        ])
        return avatar
    }

    static func makeRoundButton(symbolName: String, color: NSColor, label: String, target: AnyObject, action: Selector) -> RoundButton {
        let button = RoundButton(diameter: buttonDiameter, target: target, action: action)
        style(button, symbolName: symbolName, color: color, label: label)
        return button
    }

    /// Gives a round button its symbol, colour and name, at its making and whenever what it does changes.
    static func style(_ button: RoundButton, symbolName: String, color: NSColor, label: String) {
        button.color = color
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
}

/// RoundButton is a banner's round button. It answers the owner's hand at once: lighter under the
/// pointer, darker while pressed and for a moment after, and, while what it asked of the phone is on
/// its way, a ring that turns around it until the phone answers (KFIRS-847). A pending button takes
/// no second click, so one press reaches the phone once.
final class RoundButton: NSButton {
    // How long a press stays visible after the mouse is let go: a quick click would show nothing.
    private static let pressShownSeconds = 0.18
    private let diameter: CGFloat
    private let ringLayer = CAShapeLayer()
    private var isHovered = false
    private var isPressed = false
    private var pendingTimeoutWork: DispatchWorkItem?

    /// The button's colour, which a hover lightens and a press darkens.
    var color = NSColor.systemGray {
        didSet { showState() }
    }

    /// The colour of the button's symbol or title.
    var symbolColor = NSColor.white {
        didSet { showState() }
    }

    /// Whether the button's request is on its way to the phone.
    private(set) var isPending = false

    init(diameter: CGFloat, target: AnyObject?, action: Selector?) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        self.target = target
        self.action = action
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        contentTintColor = .white
        imagePosition = .imageOnly
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
        ])
        ringLayer.fillColor = nil
        ringLayer.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        ringLayer.lineWidth = 3
        ringLayer.lineCap = .round
        ringLayer.strokeEnd = 0.3
        ringLayer.isHidden = true
        layer?.addSublayer(ringLayer)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        showState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RoundButton is made in code")
    }

    /// Shows that the button's request is on its way, or that it arrived. A request the phone never answers stops
    /// showing after timeoutSeconds, when given, so the owner may ask again.
    func setPending(_ pending: Bool, timeoutSeconds: Double? = nil) {
        pendingTimeoutWork?.cancel()
        pendingTimeoutWork = nil
        isPending = pending
        ringLayer.isHidden = !pending
        ringLayer.removeAllAnimations()
        if pending && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi
            spin.duration = 0.9
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            ringLayer.add(spin, forKey: "spin")
        }
        if pending, let timeoutSeconds {
            let work = DispatchWorkItem { [weak self] in self?.setPending(false) }
            pendingTimeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
        }
        showState()
    }

    override func layout() {
        super.layout()
        // Around the button, just inside its edge, turning about its centre.
        let ringRect = bounds.insetBy(dx: 2.5, dy: 2.5)
        ringLayer.bounds = CGRect(origin: .zero, size: ringRect.size)
        ringLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        ringLayer.path = CGPath(ellipseIn: ringLayer.bounds, transform: nil)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        showState()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        showState()
    }

    // The banner never becomes the key window, so a button must take the first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !isPending else { return }
        isPressed = true
        showState()
        // Tracks the mouse until it is let go, and sends the action if that was over the button.
        super.mouseDown(with: event)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pressShownSeconds) { [weak self] in
            self?.isPressed = false
            self?.showState()
        }
    }

    override var isEnabled: Bool {
        didSet { showState() }
    }

    private func showState() {
        let shownColor: NSColor?
        if isPressed {
            shownColor = color.blended(withFraction: 0.35, of: .black)
        } else if isHovered && isEnabled && !isPending {
            shownColor = color.blended(withFraction: 0.18, of: .white)
        } else {
            shownColor = color
        }
        layer?.backgroundColor = (shownColor ?? color).cgColor
        alphaValue = isEnabled ? 1 : 0.45
        // The symbol makes room for the ring, which says more than it while the request is on its way.
        contentTintColor = isPending ? symbolColor.withAlphaComponent(0.6) : symbolColor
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

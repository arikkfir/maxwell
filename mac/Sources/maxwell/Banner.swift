import AppKit

/// Banner makes the pieces of Maxwell's banners in the screen's corner: the translucent panel
/// that never takes the keyboard, and its round buttons. The ringing banner and the banner of
/// a call in progress are both built from them, so they look and behave alike.
enum Banner {
    private static let cornerRadius: CGFloat = 18
    static let minimumWidth: CGFloat = 340
    private static let buttonDiameter: CGFloat = 34

    /// A panel at the top right of the main screen that shows content, drawn after the banner
    /// macOS shows for a call on an iPhone: translucent and rounded, and at least minimumWidth wide.
    static func makePanel(content: NSView, minimumWidth: CGFloat = Banner.minimumWidth) -> NSPanel {
        content.translatesAutoresizingMaskIntoConstraints = false
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = cornerRadius
        background.layer?.masksToBounds = true
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            background.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth),
        ])

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: background.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = background
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        if let screenFrame = NSScreen.main?.visibleFrame {
            let margin: CGFloat = 12
            panel.setFrameTopLeftPoint(NSPoint(x: screenFrame.maxX - panel.frame.width - margin, y: screenFrame.maxY - margin))
        }
        return panel
    }

    /// A banner's content: two lines of text at the left, which take the spare width, and round buttons at the right.
    static func makeContent(titleLabel: NSTextField, detailLabel: NSTextField, buttons: [NSButton]) -> NSStackView {
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        let labels = NSStackView(views: [titleLabel, detailLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        // The labels take the spare width, which keeps the buttons at the right edge.
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let content = NSStackView(views: [labels] + buttons)
        content.orientation = .horizontal
        content.alignment = .centerY
        content.distribution = .fill
        content.spacing = 10
        content.setCustomSpacing(24, after: labels)
        content.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 14)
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
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
}

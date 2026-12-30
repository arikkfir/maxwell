import AppKit

/// AboutWindow says what Maxwell is: its version, who built it, where its source is hosted and
/// the setup it was tested on. MenuBar opens it.
final class AboutWindow: NSObject {
    private static let links: [(role: String, title: String, address: String)] = [
        ("Built by", "arikkfir.dev", "https://arikkfir.dev"),
        ("Software house", "kfirs.com", "https://www.kfirs.com"),
        ("Source hosted on", "cobranch.dev", "https://cobranch.dev"),
    ]
    private static let testedSetups: [(device: String, system: String)] = [
        ("Pixel 11 Pro XL", "Android 17"),
        ("MacBook Pro 16\" (M3 Pro)", "macOS 27.2.1"),
    ]

    private let window: NSPanel

    /// The version install.sh wrote into the app, with the commit it was built from. Started
    /// from a terminal, maxwell has no bundle to read them from.
    static var versionText: String {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return "Development build"
        }
        let commit = Bundle.main.object(forInfoDictionaryKey: "MaxwellCommit") as? String ?? ""
        return commit.isEmpty ? "Version \(version)" : "Version \(version) (\(commit))"
    }

    override init() {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 420),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "About Maxwell"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false

        let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 44, weight: .medium)
        let symbolView = NSImageView()
        symbolView.image = NSImage(systemSymbolName: "phone.connection.fill", accessibilityDescription: "Maxwell")?
            .withSymbolConfiguration(symbolConfiguration)
        symbolView.contentTintColor = .systemGreen
        let nameLabel = NSTextField(labelWithString: "Maxwell")
        nameLabel.font = .systemFont(ofSize: 26, weight: .bold)
        let taglineLabel = NSTextField(labelWithString: "Your Pixel, on your Mac")
        taglineLabel.textColor = .secondaryLabelColor
        let versionLabel = NSTextField(labelWithString: Self.versionText)
        versionLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        versionLabel.textColor = .tertiaryLabelColor
        versionLabel.isSelectable = true

        let linkRows = Self.links.enumerated().map { index, link -> [NSView] in
            let linkButton = NSButton(title: link.title, target: self, action: #selector(openLink(_:)))
            linkButton.isBordered = false
            linkButton.contentTintColor = .linkColor
            linkButton.tag = index
            linkButton.refusesFirstResponder = true
            return [Self.makeRoleLabel(link.role), linkButton]
        }
        let setupRows = Self.testedSetups.map { setup -> [NSView] in
            [Self.makeRoleLabel(setup.device), NSTextField(labelWithString: setup.system)]
        }
        let testedLabel = NSTextField(labelWithString: "TESTED ON")
        testedLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        testedLabel.textColor = .tertiaryLabelColor

        let content = NSStackView(views: [symbolView, nameLabel, taglineLabel, versionLabel, Self.makeGrid(linkRows),
                                          testedLabel, Self.makeGrid(setupRows)])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 8
        content.setCustomSpacing(18, after: versionLabel)
        content.setCustomSpacing(18, after: content.views[4])
        content.edgeInsets = NSEdgeInsets(top: 36, left: 28, bottom: 28, right: 28)
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        content.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        window.contentView = background
        // The window takes the height of what it shows: a fixed height stretched the rows apart.
        window.setContentSize(NSSize(width: 340, height: content.fittingSize.height))
    }

    /// Opens the window in front. A click in the menu bar does not make Maxwell the active app, so it activates itself.
    func show() {
        window.center()
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private static func makeRoleLabel(_ role: String) -> NSTextField {
        let roleLabel = NSTextField(labelWithString: role)
        roleLabel.textColor = .secondaryLabelColor
        return roleLabel
    }

    private static func makeGrid(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.columnSpacing = 12
        grid.rowSpacing = 6
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.setContentHuggingPriority(.required, for: .vertical)
        return grid
    }

    @objc private func openLink(_ linkButton: NSButton) {
        guard Self.links.indices.contains(linkButton.tag), let linkURL = URL(string: Self.links[linkButton.tag].address) else { return }
        NSWorkspace.shared.open(linkURL)
    }
}

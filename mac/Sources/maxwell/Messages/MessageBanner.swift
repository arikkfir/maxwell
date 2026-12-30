import AppKit
import MaxwellMessages

/// MessageBanner tells of a message that arrived while the owner looks elsewhere: who wrote what, for a few seconds. The
/// next message takes the place of the one before. It makes no sound, as the Pixel makes its own.
@MainActor
final class MessageBanner: NSObject {
    private static let shownSeconds = 8.0
    private static let maxTextWidth: CGFloat = 260

    private var panel: NSPanel?
    private var conversation: Conversation?
    private let onOpen: (Conversation) -> Void

    init(onOpen: @escaping (Conversation) -> Void) {
        self.onOpen = onOpen
    }

    func show(_ message: Message, in conversation: Conversation) {
        dismiss()
        self.conversation = conversation
        let textLabel = NSTextField(wrappingLabelWithString: text(of: message, in: conversation))
        textLabel.maximumNumberOfLines = 3
        textLabel.cell?.truncatesLastVisibleLine = true
        textLabel.isSelectable = false
        textLabel.preferredMaxLayoutWidth = Self.maxTextWidth
        let titleLabel = NSTextField(labelWithString: conversation.name)
        for label in [titleLabel, textLabel] {
            label.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxTextWidth).isActive = true
        }
        let upperPanel = Banner.lowestVisiblePanel
        let panel = Banner.makePanel(content: Banner.makeContent(titleLabel: titleLabel, detailLabel: textLabel, buttons: [
            Banner.makeRoundButton(symbolName: "xmark", color: .systemGray, label: "Dismiss", target: self, action: #selector(dismiss)),
            Banner.makeRoundButton(symbolName: "message.fill", color: .systemGreen, label: "Open", target: self, action: #selector(open)),
        ], avatar: Banner.makeAvatar(name: conversation.name, symbolName: conversation.isGroup ? "person.2.fill" : "person.fill")))
        self.panel = panel
        if let upperPanel {
            // A call's banner keeps its place.
            Banner.show(panel, below: upperPanel)
        } else {
            panel.orderFrontRegardless()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.shownSeconds) { [weak self, weak panel] in
            if let self, let panel, self.panel === panel {
                self.dismiss()
            }
        }
    }

    private func text(of message: Message, in conversation: Conversation) -> String {
        let text = message.text.isEmpty ? (message.attachments?.first?.isImage == true ? "A picture" : "A file") : message.text
        guard conversation.isGroup, let sender = conversation.participants.first(where: { $0.id == message.senderID }) else { return text }
        return "\(sender.name.isEmpty ? sender.formattedNumber : sender.name): \(text)"
    }

    @objc private func dismiss() {
        panel?.close()
        panel = nil
    }

    @objc private func open() {
        dismiss()
        if let conversation {
            onOpen(conversation)
        }
    }
}

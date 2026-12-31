import MaxwellMessages
import SwiftUI

/// MessageView is one message: the owner's at the right, others' at the left.
struct MessageView: View {
    let row: MessageRow
    let conversation: ConversationModel
    let model: MessagesModel
    @State private var isAskingToDelete = false

    private var message: Message { row.message }
    private var isTrusted: Bool { conversation.conversation.folder == .inbox || conversation.conversation.folder == .archive }

    var body: some View {
        HStack(spacing: 0) {
            if message.isOutgoing { Spacer(minLength: 80) }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 3) {
                if !row.senderName.isEmpty {
                    Text(row.senderName).font(.caption).foregroundStyle(.secondary).padding(.leading, 10).padding(.top, 4)
                }
                if message.replyToID != nil {
                    repliedMessage
                }
                // By their places, so that a picture goes on showing while its attachment changes.
                ForEach(Array((message.attachments ?? []).enumerated()), id: \.offset) { _, attachment in
                    AttachmentView(attachment: attachment, message: message, model: model, sentFileURL: conversation.sentFileURL(of: message))
                }
                if !message.text.isEmpty || message.subject != nil {
                    bubble
                }
                if let reactions = message.reactions, !reactions.isEmpty {
                    Text(reactions.map(\.emoji).joined()).padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                }
                if !row.caption.isEmpty {
                    Text(row.caption).font(.caption2).foregroundStyle(message.state == .failed ? Color.red : Color.secondary).padding(.horizontal, 10)
                }
            }
            .contextMenu { actions }
            .confirmationDialog("Delete this message?", isPresented: $isAskingToDelete) {
                Button("Delete", role: .destructive) { Task { await conversation.delete([message]) } }
            } message: {
                Text("It is deleted on the Pixel too, for good.")
            }
            if !message.isOutgoing { Spacer(minLength: 80) }
        }
        .help(message.sentTime.formatted(date: .abbreviated, time: .standard))
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let subject = message.subject, !subject.isEmpty {
                Text(subject).bold()
            }
            // Spam's links are not made easy to open.
            Text(isTrusted ? MessageText.withLinks(message.text) : AttributedString(message.text)).textSelection(.enabled)
            if isTrusted, let link = message.link, !link.title.isEmpty {
                Text(link.title).font(.caption).opacity(0.8).lineLimit(2)
            }
        }
        .tint(message.isOutgoing ? Color.white : Color.accentColor)
        .foregroundStyle(message.isOutgoing ? Color.white : Color.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .environment(\.layoutDirection, message.text.isRightToLeft ? .rightToLeft : .leftToRight)
        .background(message.isOutgoing ? AnyShapeStyle(bubbleColor) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 16))
        .opacity(message.state == .sending ? 0.6 : 1)
    }

    private var bubbleColor: Color {
        conversation.conversation.protocol == .rcs ? .blue : .green
    }

    private var repliedMessage: some View {
        Button {
            conversation.seek(message.replyToID ?? "")
        } label: {
            Text(row.repliedMessage.map { $0.text.isEmpty ? "A picture or a file" : $0.text } ?? "An earlier message")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2).padding(.horizontal, 10).padding(.vertical, 4)
                .overlay(alignment: .leading) { Rectangle().fill(.tertiary).frame(width: 2) }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var actions: some View {
        if !message.text.isEmpty {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.text, forType: .string)
            }
        }
        if message.state == .failed || message.state == .unknown {
            if message.attachments?.isEmpty ?? true {
                Button("Send Again") { Task { await conversation.sendAgain(message) } }
            }
        } else if conversation.conversation.protocol == .rcs && !conversation.conversation.isReadOnly {
            Button("Reply") { conversation.repliedMessage = message }
        }
        Divider()
        Button("Delete…", role: .destructive) { isAskingToDelete = true }
    }
}

/// MessageText makes a message's links and phone numbers ones to click.
enum MessageText {
    // Its pattern is one of macOS's own, so it is always made.
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType([.link, .phoneNumber]).rawValue)

    static func withLinks(_ text: String) -> AttributedString {
        let linkedText = NSMutableAttributedString(string: text)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            let url = match.url ?? match.phoneNumber.flatMap { URL(string: "tel:" + $0.filter { $0.isNumber || $0 == "+" || $0 == "*" }) }
            if let url {
                linkedText.addAttribute(.link, value: url, range: match.range)
            }
        }
        return AttributedString(linkedText)
    }
}

import MaxwellMessages
import SwiftUI

/// ConversationView is the open conversation: its messages, oldest at the top, and the field to answer in.
struct ConversationView: View {
    @Bindable var conversation: ConversationModel
    let model: MessagesModel
    private static let maxTextWidth: CGFloat = 760

    // The message that was at the top when older ones were asked for, to stay at.
    @State private var topRowID: String?
    @State private var pointedOutID: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if conversation.hasOlderMessages {
                            ProgressView().controlSize(.small).onAppear {
                                topRowID = conversation.rows.first { if case .message = $0 { true } else { false } }?.id
                                conversation.loadOlderMessages()
                            }
                        }
                        ForEach(conversation.rows) { row in
                            TimelineRowView(row: row, conversation: conversation, model: model, isPointedOut: row.id == pointedOutID)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    // Lines as long as a wide window are hard to read.
                    .frame(maxWidth: Self.maxTextWidth)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: conversation.rows.first?.id) {
                    guard let topRowID else { return }
                    scroll.scrollTo(topRowID, anchor: .top)
                    self.topRowID = nil
                }
                .onChange(of: conversation.rows.last) { _, lastRow in
                    // What the owner sends shows, wherever they had scrolled to.
                    if case .message(let row) = lastRow, row.message.isOutgoing {
                        scroll.scrollTo(row.message.id, anchor: .bottom)
                    }
                }
                .onChange(of: conversation.soughtMessageID, initial: true) { _, soughtMessageID in
                    guard let soughtMessageID else { return }
                    pointOut(soughtMessageID, scroll)
                }
            }
            Divider()
            ComposerView(conversation: conversation, model: model).frame(maxWidth: Self.maxTextWidth)
        }
        .dropDestination(for: URL.self) { fileURLs, _ in
            conversation.draftFileURL = fileURLs.first { $0.isFileURL }
            return conversation.draftFileURL != nil
        }
        .navigationTitle(conversation.conversation.name)
        .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        let others = conversation.conversation.otherParticipants
        let kind = conversation.conversation.protocol == .rcs ? "RCS" : "SMS"
        if conversation.conversation.isGroup {
            return "You and \(others.count) \(others.count == 1 ? "other" : "others") · \(kind)"
        }
        // Whoever has no name has the number for a title.
        guard let other = others.first, !other.name.isEmpty else { return kind }
        return "\(other.formattedNumber) · \(kind)"
    }

    private func pointOut(_ messageID: String, _ scroll: ScrollViewProxy) {
        Task {
            // The rows that hold it are laid out only after the change that this one came with.
            await Task.yield()
            scroll.scrollTo(messageID, anchor: .center)
            withAnimation { pointedOutID = messageID }
            conversation.soughtMessageID = nil
            try? await Task.sleep(for: .seconds(2)) // Cut short, it only ends sooner.
            withAnimation { pointedOutID = nil }
        }
    }
}

/// TimelineRowView is a day, a notice or a message.
private struct TimelineRowView: View {
    let row: TimelineRow
    let conversation: ConversationModel
    let model: MessagesModel
    let isPointedOut: Bool

    var body: some View {
        switch row {
        case .day(let date):
            notice(date.formatted(date: .complete, time: .omitted)).padding(.vertical, 10)
        case .message(let row) where row.message.state == .notice:
            notice(row.message.text).padding(.vertical, 6)
        case .message(let row):
            MessageView(row: row, conversation: conversation, model: model)
                .padding(.bottom, row.isRunEnd ? 8 : 0)
                .background(isPointedOut ? Color.yellow.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }
}

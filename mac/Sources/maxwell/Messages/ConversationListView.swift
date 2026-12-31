import MaxwellMessages
import SwiftUI

/// ConversationListView is the window's list: a folder, or what a search finds in names and in messages.
struct ConversationListView: View {
    @Bindable var model: MessagesModel
    @Bindable var list: ConversationListModel
    let onRequest: (ConversationRequest) -> Void

    var body: some View {
        List(selection: $model.selectedConversationIDs) {
            Section {
                ForEach(list.conversations) { conversation in
                    ConversationRow(conversation: conversation)
                }
                if list.hasMoreConversations {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).onAppear { list.loadMore() }
                }
            } header: {
                if list.isSearching && !list.conversations.isEmpty {
                    Text("Conversations")
                }
            }
            if !list.foundMessages.isEmpty {
                Section("Messages") {
                    ForEach(list.foundMessages) { found in
                        Button { model.open(found.conversation, at: found.message.id) } label: { FoundMessageRow(found: found) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .contextMenu(forSelectionType: String.self) { conversationIDs in
            ConversationActions(model: model, conversations: list.conversations.filter { conversationIDs.contains($0.id) }, onRequest: onRequest)
        }
        .overlay {
            if list.conversations.isEmpty && list.foundMessages.isEmpty {
                Text(list.isSearching ? "Nothing found" : "Nothing here").foregroundStyle(.secondary)
            }
        }
        .searchable(text: $list.searchText, placement: .sidebar, prompt: "Search")
        .safeAreaInset(edge: .top) {
            Picker("Folder", selection: $list.folder) {
                ForEach(MessageFolder.allCases, id: \.self) { Text($0.title) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
        }
    }
}

extension MessageFolder {
    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .archive: "Archived"
        case .spam: "Spam"
        case .blocked: "Blocked"
        }
    }
}

/// ConversationRow is a conversation in the list.
private struct ConversationRow: View {
    let conversation: Conversation

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(conversation.isUnread ? Color.accentColor : .clear).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(conversation.name).fontWeight(conversation.isUnread ? .bold : .medium).lineLimit(1)
                    if conversation.isPinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    if conversation.isMuted {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    if conversation.isHiddenFromAgents {
                        Image(systemName: "eye.slash.fill").font(.caption2).foregroundStyle(.secondary)
                            .help("Hidden from agents")
                            .accessibilityLabel("Hidden from agents")
                    }
                    Spacer()
                    Text(ListTime.text(conversation.lastMessage.time)).font(.caption).foregroundStyle(.secondary)
                }
                PreviewText(text: conversation.lastMessage.text, isOutgoing: conversation.lastMessage.isOutgoing).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityValue(conversation.isUnread ? "Unread" : "")
    }
}

/// FoundMessageRow is a message that a search found.
private struct FoundMessageRow: View {
    let found: FoundMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(found.conversation.name).fontWeight(.medium).lineLimit(1)
                Spacer()
                Text(ListTime.text(found.message.sentTime)).font(.caption).foregroundStyle(.secondary)
            }
            PreviewText(text: found.message.text, isOutgoing: found.message.isOutgoing).lineLimit(3)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

/// PreviewText is what a row shows of a message, at the side that its script starts from.
private struct PreviewText: View {
    let text: String
    let isOutgoing: Bool

    var body: some View {
        Text((isOutgoing ? "You: " : "") + text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(text.isRightToLeft ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: text.isRightToLeft ? .trailing : .leading)
    }
}

/// ListTime says when a message of a list was sent: a time today, else a date.
enum ListTime {
    static func text(_ time: Date) -> String {
        if Calendar.current.isDateInToday(time) {
            return time.formatted(date: .omitted, time: .shortened)
        }
        return Calendar.current.isDateInYesterday(time) ? "Yesterday" : time.formatted(date: .numeric, time: .omitted)
    }
}

/// ConversationActions are the menu's items of what can be done to conversations.
struct ConversationActions: View {
    let model: MessagesModel
    let conversations: [Conversation]
    let onRequest: (ConversationRequest) -> Void

    private var conversationIDs: Set<String> { Set(conversations.map(\.id)) }

    var body: some View {
        if !conversations.isEmpty {
            if conversations.contains(where: \.isUnread) {
                item("Mark as Read", .markRead)
            } else {
                item("Mark as Unread", .markUnread)
            }
            let isMuted = conversations.allSatisfy(\.isMuted)
            Button(isMuted ? "Show Banners" : "Hide Banners") {
                Task { await model.mute(conversationIDs, !isMuted) }
            }
            let isHidden = conversations.allSatisfy(\.isHiddenFromAgents)
            Button(isHidden ? "Show to Agents" : "Hide from Agents") {
                Task { await model.hideFromAgents(conversationIDs, !isHidden) }
            }
            Divider()
            if conversations.contains(where: { $0.folder == .inbox }) {
                item("Archive", .archive)
            }
            if conversations.contains(where: { $0.folder != .inbox }) {
                item(restoreTitle, .restore)
            }
            if conversations.contains(where: { $0.folder != .blocked && $0.folder != .spam }) {
                item("Block", .block)
                Button("Report Spam…") { onRequest(ConversationRequest(conversationIDs: conversationIDs, change: .reportSpam)) }
            }
            Divider()
            Button("Delete…", role: .destructive) { onRequest(ConversationRequest(conversationIDs: conversationIDs, change: .delete)) }
        }
    }

    private var restoreTitle: String {
        switch Set(conversations.map(\.folder)) {
        case [.spam]: "Not Spam"
        case [.blocked]: "Unblock"
        default: "Move to Inbox"
        }
    }

    private func item(_ title: String, _ change: ConversationChange) -> some View {
        Button(title) {
            Task { await model.change(conversationIDs, change) }
        }
    }
}

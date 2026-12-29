import Foundation
import Observation

/// FoundMessage is a message that a search found, and its conversation.
public struct FoundMessage: Identifiable, Equatable, Sendable {
    public var message: Message
    public var conversation: Conversation
    public var id: String { message.id }
}

/// ConversationListModel is the window's list: a folder's conversations, or what a search finds.
@MainActor
@Observable
public final class ConversationListModel {
    private static let pageConversationCount = 200
    private static let foundMessageCount = 100

    public var folder = MessageFolder.inbox {
        didSet { if folder != oldValue { reloadFromStart() } }
    }
    public var searchText = "" {
        didSet { if searchText != oldValue { reloadFromStart() } }
    }
    public private(set) var conversations = [Conversation]()
    public private(set) var foundMessages = [FoundMessage]()
    /// How many conversations of the inbox are unread.
    public private(set) var unreadCount = 0 {
        didSet { if unreadCount != oldValue { onUnreadCountChanged?(unreadCount) } }
    }
    public private(set) var hasMoreConversations = false
    /// Whether nothing is listed, whatever the Mac holds.
    @ObservationIgnored var isHidden = false {
        didSet { if isHidden != oldValue { reload() } }
    }

    @ObservationIgnored public var onUnreadCountChanged: ((Int) -> Void)?

    @ObservationIgnored private let client: MessagesClient
    @ObservationIgnored var onProblem: (Error) -> Void = { _ in }
    @ObservationIgnored private let reloader = Reloader()
    @ObservationIgnored private var limit = pageConversationCount

    init(client: MessagesClient) {
        self.client = client
    }

    public var isSearching: Bool { !searchWords.isEmpty }

    /// Lists again what may have changed.
    func reload() {
        reloader.request { [weak self] in await self?.load() }
    }

    /// Lists further, once the owner reached the end: twice as far, so that the last of thousands takes few loads.
    public func loadMore() {
        guard hasMoreConversations else { return }
        limit *= 2
        reload()
    }

    private var searchWords: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func reloadFromStart() {
        limit = Self.pageConversationCount
        reload()
    }

    private func load() async {
        guard !isHidden else {
            (conversations, foundMessages, unreadCount, hasMoreConversations) = ([], [], 0, false)
            return
        }
        let (folder, searchWords) = (folder, searchWords)
        // A search from the inbox finds what is archived too, and one from another folder finds that folder's alone.
        let searchedFolder: MessageFolder? = folder == .inbox ? nil : folder
        do {
            let page = try await client.listConversations(folder: searchWords.isEmpty ? folder : searchedFolder, text: searchWords, limit: limit)
            let found = searchWords.isEmpty ? FoundMessages(messages: [], conversations: [])
                : try await client.searchMessages(text: searchWords, folder: searchedFolder, limit: Self.foundMessageCount)
            unreadCount = try await client.listConversations(folder: .inbox, onlyUnread: true, limit: 0).totalCount
            // The owner went on typing, so the load that is due shows what they look for now.
            guard folder == self.folder, searchWords == self.searchWords else { return }
            conversations = page.conversations.filter { searchedFolder != nil || $0.folder == .inbox || $0.folder == .archive }
            hasMoreConversations = page.conversations.count < page.totalCount
            let conversationsByID = Dictionary(found.conversations.map { ($0.id, $0) }) { $1 }
            foundMessages = found.messages.compactMap { message in
                conversationsByID[message.conversationID].map { FoundMessage(message: message, conversation: $0) }
            }
        } catch is NoHelperError {
            // The window says how the connection is, and lists again once a helper runs.
        } catch {
            onProblem(error)
        }
    }
}

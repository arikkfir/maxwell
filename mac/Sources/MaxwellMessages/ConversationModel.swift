import Foundation
import Observation

/// ConversationModel is one conversation as the window shows it: its messages, and what the owner is writing in it.
@MainActor
@Observable
public final class ConversationModel: Identifiable {
    private static let pageMessageCount = 100

    public nonisolated let id: String
    public private(set) var conversation: Conversation
    public private(set) var rows = [TimelineRow]()
    public private(set) var hasOlderMessages = false
    /// The message to scroll to and point out, such as one that a search found.
    public var soughtMessageID: String?
    public var draftText = ""
    public var draftFileURL: URL?
    /// The message that the draft answers.
    public var repliedMessage: Message?
    /// Whether the owner sees the conversation, which marks it read.
    var isSeen = false {
        didSet { if isSeen && !oldValue { markRead() } }
    }

    @ObservationIgnored private let client: MessagesClient
    @ObservationIgnored private let onProblem: (Error) -> Void
    /// Called when the conversation is gone, as when it was deleted on the Pixel.
    @ObservationIgnored private let onRemoved: (String) -> Void
    @ObservationIgnored private let reloader = Reloader()
    @ObservationIgnored private let timeline = MessageTimeline()
    @ObservationIgnored private var limit = pageMessageCount
    // The oldest message that has to be among the rows, or empty.
    @ObservationIgnored private var oldestShownID = ""
    // Sought before the rows had it.
    @ObservationIgnored private var awaitedMessageID: String?
    // The last message for which the conversation was marked read, or which the owner marked unread again.
    @ObservationIgnored private var settledMessageID: String?
    // The files that were sent from here, by their messages' request IDs.
    @ObservationIgnored private var sentFileURLs = [String: URL]()

    init(conversation: Conversation, client: MessagesClient, onProblem: @escaping (Error) -> Void, onRemoved: @escaping (String) -> Void) {
        id = conversation.id
        self.conversation = conversation
        self.client = client
        self.onProblem = onProblem
        self.onRemoved = onRemoved
    }

    /// Shows what the Mac has, and then what the phone has beyond it.
    func open() {
        settledMessageID = nil
        reload()
        Task {
            // Without the phone the window shows what the Mac has, and says how the connection is.
            try? await client.copyConversation(id)
        }
    }

    /// Reads again what may have changed.
    func reload() {
        reloader.request { [weak self] in await self?.load() }
    }

    /// Shows twice as many messages, so that the first of thousands takes few loads.
    public func loadOlderMessages() {
        guard hasOlderMessages else { return }
        limit *= 2
        reload()
    }

    /// Shows a message, however old.
    public func seek(_ messageID: String) {
        (oldestShownID, awaitedMessageID) = (messageID, messageID)
        reload()
    }

    private func load() async {
        do {
            let messages = try await client.listMessages(conversationID: id, limit: limit, throughID: oldestShownID)
            guard let conversation = try await client.getConversation(id) else {
                onRemoved(id)
                return
            }
            self.conversation = conversation
            hasOlderMessages = messages.count >= limit
            // What was sought further back than the pages went stays, whatever is shown next.
            limit = max(limit, messages.count)
            rows = timeline.rows(of: messages, in: conversation)
            if let awaitedMessageID, messages.contains(where: { $0.id == awaitedMessageID }) {
                soughtMessageID = awaitedMessageID
                self.awaitedMessageID = nil
            }
            markRead()
        } catch is NoHelperError {
            // The window says how the connection is, and reads again once a helper runs.
        } catch {
            onProblem(error)
        }
    }

    // MARK: Writing

    public var canSend: Bool {
        !conversation.isReadOnly && (!draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftFileURL != nil)
    }

    public func send() async {
        guard canSend else { return }
        let message = OutgoingMessage(conversationID: id, text: draftText.trimmingCharacters(in: .whitespacesAndNewlines),
                                      replyToID: repliedMessage?.id ?? "", filePath: draftFileURL?.path ?? "")
        let draft = (draftText, draftFileURL, repliedMessage)
        sentFileURLs[message.requestID] = draftFileURL
        (draftText, draftFileURL, repliedMessage) = ("", nil, nil)
        do {
            try await client.sendMessage(message)
        } catch {
            // The message isn't in the conversation, so what was written goes back, unless the owner writes on.
            if draftText.isEmpty && draftFileURL == nil {
                (draftText, draftFileURL, repliedMessage) = draft
            }
            onProblem(error)
        }
    }

    /// Answers the file that was sent with a message from here, which shows until the phone has uploaded its copy.
    public func sentFileURL(of message: Message) -> URL? {
        message.requestID.flatMap { sentFileURLs[$0] }
    }

    /// Sends a message that wasn't sent again, in place of it.
    public func sendAgain(_ message: Message) async {
        do {
            try await client.sendMessage(OutgoingMessage(conversationID: id, text: message.text, replyToID: message.replyToID ?? ""))
        } catch {
            onProblem(error)
            return
        }
        await delete([message])
    }

    public func delete(_ messages: [Message]) async {
        do {
            let failures = try await client.deleteMessages(messages.map(\.id))
            if let failure = failures.first {
                throw MessagesError(failure.reason)
            }
        } catch {
            onProblem(error)
        }
    }

    // MARK: Read and unread

    // One that the owner marked unread stays so until its next message, or until it is opened again.
    private func markRead() {
        guard isSeen, conversation.isUnread, conversation.folder == .inbox || conversation.folder == .archive,
              settledMessageID != conversation.lastMessage.id else { return }
        settledMessageID = conversation.lastMessage.id
        Task {
            // If it fails, the next message marks it, or the Pixel does.
            _ = try? await client.changeConversations([id], .markRead)
        }
    }

    /// Leaves the conversation unread, though the owner sees it.
    func keepUnread() {
        settledMessageID = conversation.lastMessage.id
    }
}

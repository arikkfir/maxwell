import Foundation
import Observation

/// MessagesModel is what the Messages window shows. It asks the helper, and hears from it what changed.
@MainActor
@Observable
public final class MessagesModel {
    public private(set) var connection = PhoneConnection(state: .connecting)
    public private(set) var copyProgress: CopyProgress?
    public let list: ConversationListModel
    /// What the owner selected in the list. One selected conversation is open.
    public var selectedConversationIDs = Set<String>() {
        didSet { if selectedConversationIDs != oldValue { openSelected() } }
    }
    public private(set) var openConversation: ConversationModel?
    /// What went wrong last, for the window to say.
    public var problemText: String?
    public var hasProblem: Bool {
        get { problemText != nil }
        set { if !newValue { problemText = nil } }
    }
    /// Whether the owner looks at the window, which marks the open conversation read.
    public var isWindowSeen = false {
        didSet { tellWhatIsSeen() }
    }

    /// Whether the owner disconnected the phone while the Mac still holds its messages, which only a helper can delete.
    /// It outlives Maxwell, and nothing is listed until it is over.
    public var isDisconnecting: Bool {
        didSet {
            defaults.set(isDisconnecting, forKey: Self.isDisconnectingKey)
            list.isHidden = isDisconnecting
        }
    }

    /// Called with a message that arrived while the owner looks elsewhere.
    @ObservationIgnored public var onMessageArrived: ((Message, Conversation) -> Void)?
    /// Called with the ID of a conversation the owner now looks at in the window, whose notifications have then been seen.
    @ObservationIgnored public var onConversationSeen: ((String) -> Void)?
    /// Called once the Mac's copy of a phone's messages is forgotten, so that nothing shown elsewhere outlives it.
    @ObservationIgnored public var onPhoneForgotten: (() -> Void)?

    @ObservationIgnored private let client: MessagesClient
    @ObservationIgnored private let defaults: UserDefaults
    // Where Maxwell kept the muted conversations before the helper did.
    private static let quietConversationsKey = "quietConversationIDs"
    private static let isDisconnectingKey = "isDisconnectingMessages"
    // Every conversation opened so far, so that a draft waits where it was written.
    @ObservationIgnored private var openedConversations = [String: ConversationModel]()
    // Replies typed in notifications that the helper didn't take, by conversation, until its draft holds them.
    @ObservationIgnored private var unsentReplies = [String: [String]]()

    public init(client: MessagesClient, defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
        isDisconnecting = defaults.bool(forKey: Self.isDisconnectingKey)
        list = ConversationListModel(client: client)
        list.isHidden = isDisconnecting
        list.onProblem = { [weak self] in self?.show($0) }
    }

    private func show(_ problem: Error) {
        problemText = problem.localizedDescription
    }

    /// Lists what the Mac holds, once the helper runs.
    public func reload() {
        list.reload()
        openConversation?.reload()
    }

    public func handle(_ event: MessagesEvent) {
        switch event {
        case .conversationsChanged:
            reload()
        case .storeEmptied:
            forgetPhone()
            reload()
        case .messagesChanged(let conversationID):
            openedConversations[conversationID]?.reload()
        case .messageArrived(let message, let conversation):
            if !conversation.isMuted, !isWindowSeen || openConversation?.id != conversation.id {
                onMessageArrived?(message, conversation)
            }
        case .copyChanged(let copyProgress):
            self.copyProgress = copyProgress
        case .connectionChanged(let connection):
            self.connection = connection
        case .sessionChanged, .pairingEmoji, .relayLinkChanged, .agentSessionChanged, .agentActivityChanged:
            break
        }
    }

    // Another phone gives its conversations the same IDs.
    private func forgetPhone() {
        openedConversations = [:]
        selectedConversationIDs = []
        copyProgress = nil
        unsentReplies = [:]
        defaults.removeObject(forKey: Self.quietConversationsKey)
        onPhoneForgotten?()
    }

    // MARK: Disconnecting

    /// Ends the pairing, and deletes the Mac's copy of the messages. If no helper can do it now, finishDisconnecting does.
    public func disconnect(deleteSession: () throws -> Void) async {
        isDisconnecting = true
        forgetPhone()
        do {
            try await leavePhone(deleteSession: deleteSession)
        } catch {
            problemText = "\(error.localizedDescription) Maxwell disconnects the Pixel when Messages next starts."
        }
    }

    /// Goes on with a disconnecting that waited for a helper, once one runs.
    public func finishDisconnecting(deleteSession: () throws -> Void) async {
        do {
            try await leavePhone(deleteSession: deleteSession)
        } catch is NoHelperError {
            // The next helper goes on with it.
        } catch {
            show(error)
        }
    }

    private func leavePhone(deleteSession: () throws -> Void) async throws {
        let phoneProblem = try await client.unpair()
        // Last, since the helper leaves the phone with it, and may change it until then.
        try deleteSession()
        isDisconnecting = false
        connection = PhoneConnection(state: .unpaired)
        if let phoneProblem {
            problemText = "\(phoneProblem) On the Pixel, look in Google Messages under your picture, Device pairing."
        }
    }

    // MARK: Opening

    private func openSelected() {
        guard selectedConversationIDs.count == 1, let conversationID = selectedConversationIDs.first else {
            openConversation = nil
            tellWhatIsSeen()
            return
        }
        if let openedConversation = openedConversations[conversationID] {
            show(openedConversation)
        } else if let conversation = (list.conversations + list.foundMessages.map(\.conversation)).first(where: { $0.id == conversationID }) {
            show(conversationModel(of: conversation))
        }
    }

    private func conversationModel(of conversation: Conversation) -> ConversationModel {
        openedConversations[conversation.id] ?? {
            let model = ConversationModel(conversation: conversation, client: client, onProblem: { [weak self] in self?.show($0) },
                                          onRemoved: { [weak self] in self?.forget($0) })
            openedConversations[conversation.id] = model
            return model
        }()
    }

    private func takeUnsentReplies(into conversation: ConversationModel) {
        if let replies = unsentReplies.removeValue(forKey: conversation.id) {
            conversation.draftText = ([conversation.draftText] + replies).filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private func show(_ conversation: ConversationModel) {
        takeUnsentReplies(into: conversation)
        guard openConversation !== conversation else { return }
        openConversation = conversation
        conversation.open()
        tellWhatIsSeen()
    }

    private func forget(_ conversationID: String) {
        openedConversations[conversationID] = nil
        selectedConversationIDs.remove(conversationID)
        if openConversation?.id == conversationID {
            openConversation = nil
        }
    }

    /// Opens a conversation, in the list or not, at a message if one is named.
    public func open(_ conversation: Conversation, at messageID: String? = nil) {
        let model = conversationModel(of: conversation)
        show(model)
        selectedConversationIDs = [conversation.id]
        if let messageID {
            model.seek(messageID)
        }
    }

    /// Opens the conversation of this ID at a message, as a click on the message's notification asks. It answers whether it
    /// could: the conversation may be gone from the Pixel since.
    @discardableResult
    public func open(conversationID: String, at messageID: String?) async -> Bool {
        do {
            guard let conversation = try await client.getConversation(conversationID) else {
                throw MessagesError("That conversation is no longer on the Pixel.")
            }
            open(conversation, at: messageID)
            return true
        } catch {
            show(error)
            return false
        }
    }

    /// Sends a text to a conversation, as one typed in a message's notification. How that goes shows in the conversation.
    /// It answers whether the helper took it. When it didn't, the conversation opens with the text as its draft, so that
    /// nothing typed is lost.
    public func reply(_ text: String, inConversation conversationID: String) async -> Bool {
        do {
            try await client.sendMessage(OutgoingMessage(conversationID: conversationID, text: text))
            return true
        } catch {
            // Its draft takes it once the conversation opens, now or later.
            unsentReplies[conversationID, default: []].append(text)
            if let openConversation, openConversation.id == conversationID {
                takeUnsentReplies(into: openConversation)
            } else {
                await open(conversationID: conversationID, at: nil)
            }
            show(error)
            return false
        }
    }

    /// Opens the conversation with these numbers, a new one if there is none. It answers whether that worked.
    public func startConversation(numbers: [String]) async -> Bool {
        do {
            open(try await client.startConversation(numbers: numbers))
            return true
        } catch {
            show(error)
            return false
        }
    }

    public func listContacts(text: String) async -> [MessageContact] {
        do {
            return try await client.listContacts(text: text, limit: 50)
        } catch {
            show(error)
            return []
        }
    }

    /// Answers an attachment's file, or nil while the phone has yet to upload it. The message changes once it has.
    public func fetchAttachment(_ attachment: MessageAttachment, of message: Message) async throws -> URL? {
        guard !attachment.partID.isEmpty else { return nil }
        let path = try await client.fetchAttachment(messageID: message.id, partID: attachment.partID)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    // MARK: Changing

    public func mute(_ conversationIDs: Set<String>, _ isMuted: Bool) async {
        do {
            try await client.muteConversations(conversationIDs.sorted(), isMuted: isMuted)
        } catch {
            show(error)
        }
    }

    public func hideFromAgents(_ conversationIDs: Set<String>, _ isHidden: Bool) async {
        do {
            try await client.hideFromAgents(conversationIDs.sorted(), isHidden: isHidden)
        } catch {
            show(error)
        }
    }

    /// Gives the helper the muted conversations that an earlier Maxwell kept by itself, once.
    public func moveMutedConversations() async {
        guard let conversationIDs = defaults.stringArray(forKey: Self.quietConversationsKey) else { return }
        do {
            try await client.muteConversations(conversationIDs, isMuted: true)
            defaults.removeObject(forKey: Self.quietConversationsKey)
        } catch is NoHelperError {
            // The next helper gets them.
        } catch {
            show(error)
        }
    }

    /// Makes a change to conversations, and says how many of them it failed for. It answers whether all of them changed.
    @discardableResult
    public func change(_ conversationIDs: Set<String>, _ change: ConversationChange) async -> Bool {
        if change == .markUnread {
            conversationIDs.forEach { openedConversations[$0]?.keepUnread() }
        }
        do {
            let failures = try await client.changeConversations(conversationIDs.sorted(), change)
            guard let failure = failures.first else { return true }
            throw MessagesError(conversationIDs.count == 1 ? failure.reason
                : "\(failures.count) of \(conversationIDs.count) conversations failed. The first: \(failure.reason)")
        } catch {
            show(error)
            return false
        }
    }

    private func tellWhatIsSeen() {
        for conversation in openedConversations.values {
            conversation.isSeen = isWindowSeen && conversation === openConversation
        }
        if isWindowSeen, let openConversation {
            onConversationSeen?(openConversation.id)
        }
    }
}

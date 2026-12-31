import Foundation

/// MessagesClient sends the helper requests. MessagesHelper is the one that does; tests have their own.
@MainActor
public protocol MessagesClient: AnyObject {
    /// Sends a request and answers the line that answered it. It throws what the helper says went wrong.
    func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data
}

/// MessagesError is why the helper couldn't do something, in words for the owner's window.
public struct MessagesError: LocalizedError, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// NoHelperError is why a request got no answer: no helper runs, or it ended first.
public struct NoHelperError: LocalizedError {
    public let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

/// PairingAnswer holds either the script of a browser check that Google asks for, or the session.
public struct PairingAnswer: Decodable, Sendable {
    public var browserCheckScript: String?
    public var session: String?
}

/// ConversationPage is the first conversations of a list, and how many the whole list has.
public struct ConversationPage: Decodable, Sendable {
    public var conversations: [Conversation]
    public var totalCount: Int
}

/// FoundMessages is the messages that a search found, and the conversations they are in.
public struct FoundMessages: Decodable, Sendable {
    public var messages: [Message]
    public var conversations: [Conversation]
}

/// OutgoingMessage is a message to send.
public struct OutgoingMessage: Codable, Equatable, Sendable {
    /// Names the message, so that the phone's copy of it takes the place of the Mac's.
    public var requestID = UUID().uuidString.lowercased()
    public var conversationID: String
    public var text: String
    public var replyToID = ""
    /// A file to send along, or empty.
    public var filePath = ""
}

// A generic function, as each of a protocol's extension is, can't hold these.
private struct ResultLine<Result: Decodable>: Decodable { var result: Result }
private struct UnpairingAnswer: Decodable { var phoneProblem: String? }
private struct ConversationAnswer: Decodable { var conversation: Conversation? }
private struct MessagesAnswer: Decodable { var messages: [Message] }
private struct ContactsAnswer: Decodable { var contacts: [MessageContact] }
private struct BatchAnswer: Decodable { var failures: [ItemFailure] }
private struct FileAnswer: Decodable { var path: String }
private struct SignInAnswer: Decodable { var signInURL: URL }
private struct AgentDisconnectionAnswer: Decodable { var relayProblem: String? }
private struct AgentsAnswer: Decodable { var agents: [Agent] }
private struct ActivityAnswer: Decodable { var activity: [AgentActivity] }

/// The requests that the helper answers (messages/internal/server).
extension MessagesClient {
    fileprivate func ask<Result: Decodable>(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Result {
        try MessagesLines.decoder.decode(ResultLine<Result>.self, from: try await send(kind, parameters)).result
    }

    fileprivate func tell(_ kind: String, _ parameters: some Encodable & Sendable) async throws {
        _ = try await send(kind, parameters)
    }

    /// Pairs by the cookies of a Google sign-in, or goes on by the token of the browser check it asked for.
    public func pair(cookies: [String: String], botGuardToken: String) async throws -> PairingAnswer {
        try await ask("pair", ["cookies": .dictionary(cookies), "botGuardToken": .string(botGuardToken)] as Parameters)
    }

    public func cancelPairing() async throws {
        try await tell("cancelPairing", Parameters())
    }

    public func connect(session: String) async throws {
        try await tell("connect", ["session": .string(session)] as Parameters)
    }

    /// Ends the pairing, and deletes the Mac's copy of the messages. It throws if that may be left, and answers why the
    /// phone couldn't be told, or nil.
    public func unpair() async throws -> String? {
        let answer: UnpairingAnswer = try await ask("unpair", Parameters())
        return answer.phoneProblem
    }

    /// Lists conversations of a folder, or of all of them, that match the text.
    public func listConversations(folder: MessageFolder?, text: String = "", onlyUnread: Bool = false, limit: Int) async throws -> ConversationPage {
        try await ask("listConversations", ["folder": .string(folder?.rawValue ?? ""), "text": .string(text),
                                            "onlyUnread": .bool(onlyUnread), "limit": .int(limit)] as Parameters)
    }

    /// Answers a conversation, or nil once it is gone, as when it was deleted on the Pixel.
    public func getConversation(_ conversationID: String) async throws -> Conversation? {
        let page: ConversationAnswer = try await ask("getConversation", ["conversationID": .string(conversationID)] as Parameters)
        return page.conversation
    }

    /// Lists a conversation's newest messages, oldest first, and at least those since throughID, if it isn't empty.
    public func listMessages(conversationID: String, limit: Int, throughID: String) async throws -> [Message] {
        let page: MessagesAnswer = try await ask("listMessages", ["conversationID": .string(conversationID), "limit": .int(limit),
                                                        "throughID": .string(throughID)] as Parameters)
        return page.messages
    }

    /// Copies a conversation's newest messages from the phone, if the Mac lacks them.
    public func copyConversation(_ conversationID: String) async throws {
        try await tell("copyConversation", ["conversationID": .string(conversationID)] as Parameters)
    }

    /// Searches a folder's messages, or those of the inbox and the archive.
    public func searchMessages(text: String, folder: MessageFolder?, limit: Int) async throws -> FoundMessages {
        try await ask("searchMessages", ["text": .string(text), "folder": .string(folder?.rawValue ?? ""), "limit": .int(limit)] as Parameters)
    }

    public func listContacts(text: String, limit: Int) async throws -> [MessageContact] {
        let page: ContactsAnswer = try await ask("listContacts", ["text": .string(text), "limit": .int(limit)] as Parameters)
        return page.contacts
    }

    /// Answers the conversation with these numbers, a new one if there is none.
    public func startConversation(numbers: [String]) async throws -> Conversation {
        try await ask("startConversation", ["numbers": .strings(numbers)] as Parameters)
    }

    /// Puts a message in line for the phone to send. How that goes shows in the conversation.
    public func sendMessage(_ message: OutgoingMessage) async throws {
        try await tell("sendMessage", message)
    }

    public func changeConversations(_ conversationIDs: [String], _ change: ConversationChange) async throws -> [ItemFailure] {
        try await failures("changeConversations", ["conversationIDs": .strings(conversationIDs), "change": .string(change.rawValue)])
    }

    /// Keeps the banners of conversations from showing on this Mac, or has them show again.
    public func muteConversations(_ conversationIDs: [String], isMuted: Bool) async throws {
        try await tell("muteConversations", ["conversationIDs": .strings(conversationIDs), "isMuted": .bool(isMuted)] as Parameters)
    }

    /// Keeps conversations from agents, or has agents find them again.
    public func hideFromAgents(_ conversationIDs: [String], isHidden: Bool) async throws {
        try await tell("hideFromAgents", ["conversationIDs": .strings(conversationIDs), "isHidden": .bool(isHidden)] as Parameters)
    }

    public func deleteMessages(_ messageIDs: [String]) async throws -> [ItemFailure] {
        try await failures("deleteMessages", ["messageIDs": .strings(messageIDs)])
    }

    private func failures(_ kind: String, _ parameters: Parameters) async throws -> [ItemFailure] {
        let batch: BatchAnswer = try await ask(kind, parameters)
        return batch.failures
    }

    /// Answers where an attachment's file is, once the phone has given it. Empty while the phone has uploaded nothing: the
    /// message changes once it has.
    public func fetchAttachment(messageID: String, partID: String) async throws -> String {
        let file: FileAnswer = try await ask("fetchAttachment", ["messageID": .string(messageID), "partID": .string(partID)] as Parameters)
        return file.path
    }
}

/// The requests about agents.
extension MessagesClient {
    /// Answers the address where the owner signs in, in a browser, to have their agents reach this Mac.
    public func startConnectingAgents(macName: String) async throws -> URL {
        let answer: SignInAnswer = try await ask("startConnectingAgents", ["macName": .string(macName)] as Parameters)
        return answer.signInURL
    }

    /// Takes the address that the browser came back with.
    public func finishConnectingAgents(callbackURL: URL) async throws {
        try await tell("finishConnectingAgents", ["callbackURL": .string(callbackURL.absoluteString)] as Parameters)
    }

    public func connectAgents(session: String) async throws {
        try await tell("connectAgents", ["session": .string(session)] as Parameters)
    }

    public func pauseAgents(_ isPaused: Bool) async throws {
        try await tell("pauseAgents", ["isPaused": .bool(isPaused)] as Parameters)
    }

    public func showCodesToAgents(_ areShown: Bool) async throws {
        try await tell("showCodesToAgents", ["areShown": .bool(areShown)] as Parameters)
    }

    /// Has this Mac answer no agent any more, and answers why the relay couldn't be told, or nil.
    public func disconnectAgents() async throws -> String? {
        let answer: AgentDisconnectionAnswer = try await ask("disconnectAgents", Parameters())
        return answer.relayProblem
    }

    public func listAgents() async throws -> [Agent] {
        let answer: AgentsAnswer = try await ask("listAgents", Parameters())
        return answer.agents
    }

    /// Signs an agent out, if it is still as it was listed.
    public func signOutAgent(_ agent: Agent) async throws {
        try await tell("signOutAgent", ["agentID": .string(agent.id), "eTag": .string(agent.eTag)] as Parameters)
    }

    /// Lists the agents' latest calls, the latest one first.
    public func listAgentActivity(limit: Int) async throws -> [AgentActivity] {
        let answer: ActivityAnswer = try await ask("listAgentActivity", ["limit": .int(limit)] as Parameters)
        return answer.activity
    }
}

/// Parameters are a request's, by their names.
typealias Parameters = [String: ParameterValue]

/// ParameterValue is one parameter of a request.
enum ParameterValue: Encodable, Sendable {
    case string(String), int(Int), bool(Bool), strings([String]), dictionary([String: String])

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .string(let string): try value.encode(string)
        case .int(let int): try value.encode(int)
        case .bool(let bool): try value.encode(bool)
        case .strings(let strings): try value.encode(strings)
        case .dictionary(let dictionary): try value.encode(dictionary)
        }
    }
}

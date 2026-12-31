import Foundation

/// RelayLink says whether the agents of the owner's account reach this Mac.
public struct RelayLink: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// The Mac belongs to no account that agents sign in to.
        case notJoined
        case connecting, connected
        /// The Mac can't reach the relay.
        case offline
        /// The owner's off switch is on, or the Mac sleeps.
        case paused
        /// Another Mac took the place of this one.
        case replaced
    }

    public var state: State
    /// The address that the owner gives an agent.
    public var agentURL: String
    /// Of the Google account that agents sign in with, or nil while the Mac belongs to none.
    public var email: String?

    public init(state: State, agentURL: String = "", email: String? = nil) {
        self.state = state
        self.agentURL = agentURL
        self.email = email
    }
}

/// Agent is an app that the owner signed in, such as Claude.
public struct Agent: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// What the app is known by, the address of a page of its own.
    public var clientID: String
    public var signInTime: Date
    /// When it is signed out, unless it asks for something before that.
    public var expiryTime: Date
    /// The version that was listed.
    public var eTag: String
}

/// AgentActivity is a call that an agent made.
public struct AgentActivity: Codable, Equatable, Identifiable, Sendable {
    public var id: Int64
    public var agentID: String
    public var agentName: String
    /// The MCP tool it called, such as read_conversations.
    public var tool: String
    public var time: Date
    /// What the call was about, such as the conversations it changed.
    public var details: String
    /// How it ended. Empty while it runs.
    public var outcome: String
    public var isProblem: Bool

    /// The tool in words, such as "Read conversations".
    public var toolTitle: String {
        let words = tool.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

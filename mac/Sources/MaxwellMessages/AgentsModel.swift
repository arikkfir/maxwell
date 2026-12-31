import Foundation
import Observation

/// AgentsModel is what the owner sees of agents, such as Claude, and decides about them: whether they reach this Mac, who
/// is signed in, and what they did.
@MainActor
@Observable
public final class AgentsModel {
    private static let listedActivityCount = 500
    private static let isPausedKey = "areAgentsPaused"
    private static let areCodesShownKey = "areCodesShownToAgents"

    public private(set) var link = RelayLink(state: .connecting)
    public private(set) var agents = [Agent]()
    /// What agents did, the latest first.
    public private(set) var activity = [AgentActivity]()
    public private(set) var isSigningIn = false
    /// What went wrong last, for the window to say.
    public var problemText: String?
    public var hasProblem: Bool {
        get { problemText != nil }
        set { if !newValue { problemText = nil } }
    }

    /// The owner's off switch: this Mac asks for no call while it is on.
    public private(set) var isPaused: Bool
    /// Whether agents read one-time codes, which they otherwise find hidden.
    public private(set) var areCodesShown: Bool
    /// Whether the window is open, which lists the agents and their activity.
    @ObservationIgnored public var isWindowOpen = false {
        didSet { if isWindowOpen { reload() } }
    }

    @ObservationIgnored private var isAsleep = false
    @ObservationIgnored private let client: MessagesClient
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let agentsReloader = Reloader()
    @ObservationIgnored private let activityReloader = Reloader()

    public init(client: MessagesClient, defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
        isPaused = defaults.bool(forKey: Self.isPausedKey)
        areCodesShown = defaults.bool(forKey: Self.areCodesShownKey)
    }

    /// Whether this Mac belongs to an account that agents sign in to, reachable now or not.
    public var isJoined: Bool { link.email != nil }

    private func show(_ problem: Error) {
        problemText = problem.localizedDescription
    }

    /// Tells a helper that just started what the owner decided, and has it answer agents with the session of an earlier
    /// run, if there is one.
    public func start(session: String?) async {
        do {
            // Before any agent can ask.
            try await client.showCodesToAgents(areCodesShown)
            try await client.pauseAgents(isPaused || isAsleep)
            if let session {
                try await client.connectAgents(session: session)
            }
        } catch is NoHelperError {
            // The next helper is told.
        } catch {
            show(error)
        }
    }

    /// Shows that no agent is answered until the next helper runs.
    public func noteHelperEnded() {
        if isJoined {
            link.state = .connecting
        }
    }

    public func handle(_ event: MessagesEvent) {
        switch event {
        case .relayLinkChanged(let link):
            self.link = link
            if !isJoined {
                agents = []
            }
            reload()
        case .agentActivityChanged, .storeEmptied:
            reload()
        default:
            break
        }
    }

    // MARK: Listing

    private func reload() {
        guard isWindowOpen else { return }
        activityReloader.request { [weak self] in await self?.loadActivity() }
        if isJoined {
            agentsReloader.request { [weak self] in await self?.loadAgents() }
        }
    }

    private func loadActivity() async {
        do {
            activity = try await client.listAgentActivity(limit: Self.listedActivityCount)
        } catch is NoHelperError {
            // The window lists again once a helper runs.
        } catch {
            show(error)
        }
    }

    // The owner asked for nothing here, so a relay that can't be reached is no more than what the link's state says.
    private func loadAgents() async {
        guard let agents = try? await client.listAgents(), isJoined else { return }
        self.agents = agents
    }

    // MARK: Deciding

    /// Joins this Mac to the Google account that the owner signs in with, which openSignIn shows in the browser. That
    /// answers the address that the browser came back with, or nil if the owner gave up.
    public func connect(macName: String, openSignIn: (URL) async throws -> URL?) async {
        guard !isSigningIn else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        do {
            let signInURL = try await client.startConnectingAgents(macName: macName)
            guard let callbackURL = try await openSignIn(signInURL) else { return }
            try await client.finishConnectingAgents(callbackURL: callbackURL)
            // Whoever connects agents means them to get in.
            await setPaused(false)
        } catch {
            show(error)
        }
    }

    /// Signs every agent out, and has this Mac answer none.
    public func disconnect() async {
        do {
            if let relayProblem = try await client.disconnectAgents() {
                problemText = "This Mac answers no agent any more, but Maxwell's server doesn't know. \(relayProblem)"
            }
        } catch {
            show(error)
        }
    }

    public func signOut(_ agent: Agent) async {
        do {
            try await client.signOutAgent(agent)
        } catch {
            show(error)
        }
        // It may have changed or left since it was listed.
        await loadAgents()
    }

    public func setPaused(_ isPaused: Bool) async {
        self.isPaused = isPaused
        defaults.set(isPaused, forKey: Self.isPausedKey)
        await tellPaused()
    }

    /// Stops asking for calls before the Mac sleeps, so that agents hear at once that it is offline.
    public func setAsleep(_ isAsleep: Bool) async {
        self.isAsleep = isAsleep
        await tellPaused()
    }

    private func tellPaused() async {
        await tell { try await client.pauseAgents(isPaused || isAsleep) }
    }

    public func setCodesShown(_ areCodesShown: Bool) async {
        self.areCodesShown = areCodesShown
        defaults.set(areCodesShown, forKey: Self.areCodesShownKey)
        await tell { try await client.showCodesToAgents(areCodesShown) }
    }

    // A helper that starts is told all of it, so one that doesn't run is no problem.
    private func tell(_ request: () async throws -> Void) async {
        do {
            try await request()
        } catch is NoHelperError {
        } catch {
            show(error)
        }
    }
}

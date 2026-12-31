import XCTest
@testable import MaxwellMessages

/// FakeAgentsClient is a helper that notes what it is asked, and answers what a test gives it.
@MainActor
private final class FakeAgentsClient: MessagesClient {
    /// The JSON of each request's result.
    var results = [
        "startConnectingAgents": #"{"signInURL":"https://relay.example/oauth/authorize?state=a"}"#,
        "disconnectAgents": "{}",
        "listAgents": """
            {"agents":[{"id":"claude","name":"Claude","clientID":"https://claude.example/client","signInTime":1798545600000,
            "expiryTime":1801137600000,"eTag":"\\"3\\""}]}
            """,
        "listAgentActivity": """
            {"activity":[{"id":9,"agentID":"claude","agentName":"Claude","tool":"update_conversations","time":1798545600000,
            "details":"Dana: archived","outcome":"1 done","isProblem":false}]}
            """,
    ]
    var errors = [String: Error]()
    private(set) var requests = [String]()

    func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data {
        await Task.yield()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        requests.append("\(kind) \(String(decoding: try encoder.encode(parameters), as: UTF8.self))")
        if let error = errors[kind] { throw error }
        return Data(#"{"result":\#(results[kind] ?? "null")}"#.utf8)
    }

    /// Answers the requests since the last time.
    func takeRequests() -> [String] {
        defer { requests = [] }
        return requests
    }
}

@MainActor
final class AgentsModelTests: XCTestCase {
    private let client = FakeAgentsClient()
    private let defaults = UserDefaults(suiteName: "AgentsModelTests")!
    private lazy var model = AgentsModel(client: client, defaults: defaults)
    private let connected = RelayLink(state: .connected, agentURL: "https://relay.example/mcp", email: "dana@example.com")

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: "AgentsModelTests")
    }

    func testAHelperHearsWhatTheOwnerDecidedBeforeItConnects() async {
        await model.start(session: nil)
        XCTAssertEqual(client.takeRequests(), [#"showCodesToAgents {"areShown":false}"#, #"pauseAgents {"isPaused":false}"#])
        await model.setCodesShown(true)
        await model.setPaused(true)
        XCTAssertEqual(client.takeRequests(), [#"showCodesToAgents {"areShown":true}"#, #"pauseAgents {"isPaused":true}"#])

        // Maxwell starts again.
        let nextModel = AgentsModel(client: client, defaults: defaults)
        XCTAssertTrue(nextModel.isPaused && nextModel.areCodesShown)
        await nextModel.start(session: "s")
        XCTAssertEqual(client.takeRequests(), [
            #"showCodesToAgents {"areShown":true}"#, #"pauseAgents {"isPaused":true}"#, #"connectAgents {"session":"s"}"#,
        ])
    }

    func testAHelperThatMissedTheOffSwitchIsNotConnected() async {
        client.errors["pauseAgents"] = MessagesError("It failed.")
        await model.start(session: "s")
        XCTAssertEqual(client.takeRequests().count, 2)
        XCTAssertEqual(model.problemText, "It failed.")
    }

    func testDecisionsWaitForAHelperThatRuns() async {
        let error = NoHelperError("Messages isn't running.")
        client.errors = ["pauseAgents": error, "showCodesToAgents": error]
        await model.setPaused(true)
        await model.setCodesShown(true)
        await model.start(session: "s")
        XCTAssertNil(model.problemText)
        client.errors = [:]
        _ = client.takeRequests()
        await model.start(session: nil)
        XCTAssertEqual(client.takeRequests(), [#"showCodesToAgents {"areShown":true}"#, #"pauseAgents {"isPaused":true}"#])
    }

    func testAMacThatWakesStaysOffIfTheOwnerTurnedItOff() async {
        await model.setAsleep(true)
        await model.setAsleep(false)
        await model.setPaused(true)
        await model.setAsleep(true)
        await model.setAsleep(false)
        XCTAssertEqual(client.takeRequests(), [true, false, true, true, true].map { #"pauseAgents {"isPaused":\#($0)}"# })
        XCTAssertFalse(AgentsModel(client: client, defaults: UserDefaults(suiteName: "AgentsModelTests-other")!).isPaused)
    }

    func testConnectingGoesThroughTheBrowserAndTurnsAgentsOn() async {
        await model.setPaused(true)
        _ = client.takeRequests()
        await model.connect(macName: "Dana's Mac") { signInURL in
            XCTAssertEqual(signInURL.absoluteString, "https://relay.example/oauth/authorize?state=a")
            XCTAssertTrue(self.model.isSigningIn)
            return URL(string: "app.maxwell.mac:/connected?code=c&state=a")
        }
        XCTAssertEqual(client.takeRequests(), [
            #"startConnectingAgents {"macName":"Dana's Mac"}"#,
            #"finishConnectingAgents {"callbackURL":"app.maxwell.mac:/connected?code=c&state=a"}"#, #"pauseAgents {"isPaused":false}"#,
        ])
        XCTAssertFalse(model.isPaused || model.isSigningIn)
        XCTAssertNil(model.problemText)
    }

    func testASignInThatTheOwnerLeavesChangesNothing() async {
        await model.setPaused(true)
        _ = client.takeRequests()
        await model.connect(macName: "Mac") { _ in nil }
        XCTAssertEqual(client.takeRequests(), [#"startConnectingAgents {"macName":"Mac"}"#])
        XCTAssertTrue(model.isPaused)
        XCTAssertNil(model.problemText)
        XCTAssertFalse(model.isSigningIn)
    }

    func testAnOpenWindowFollowsAgents() async {
        model.handle(.relayLinkChanged(connected))
        model.handle(.agentActivityChanged)
        for _ in 1...100 { await Task.yield() }
        XCTAssertEqual(client.takeRequests(), [])

        model.isWindowOpen = true
        await eventually("agents and activity are listed") { model.agents.map(\.name) == ["Claude"] && model.activity.map(\.id) == [9] }
        XCTAssertEqual(model.activity.first?.toolTitle, "Update conversations")
        XCTAssertEqual(model.activity.first?.time, noon)

        client.results["listAgentActivity"] = #"{"activity":[]}"#
        model.handle(.storeEmptied)
        await eventually("a forgotten phone leaves no activity") { model.activity.isEmpty }
        client.results["listAgents"] = #"{"agents":[]}"#
        model.handle(.relayLinkChanged(RelayLink(state: .notJoined, agentURL: "https://relay.example/mcp")))
        XCTAssertEqual(model.agents, [])
        XCTAssertFalse(model.isJoined)
    }

    func testAHelperThatEndedAnswersNoAgent() async {
        model.noteHelperEnded()
        model.handle(.relayLinkChanged(connected))
        model.noteHelperEnded()
        XCTAssertEqual(model.link.state, .connecting)
        XCTAssertTrue(model.isJoined)
    }

    func testAnAgentIsSignedOutAsItWasListed() async {
        model.handle(.relayLinkChanged(connected))
        model.isWindowOpen = true
        await eventually("it is listed") { model.agents.count == 1 && model.activity.count == 1 }
        _ = client.takeRequests()
        let agent = model.agents[0]
        client.results["listAgents"] = #"{"agents":[]}"#
        await model.signOut(agent)
        XCTAssertEqual(client.takeRequests(), [#"signOutAgent {"agentID":"claude","eTag":"\"3\""}"#, "listAgents {}"])
        XCTAssertEqual(model.agents, [])
    }

    func testDisconnectingSaysWhenTheServerDoesNotKnow() async {
        client.results["disconnectAgents"] = #"{"relayProblem":"The Mac can't reach Maxwell's server."}"#
        await model.disconnect()
        XCTAssertEqual(model.problemText, "This Mac answers no agent any more, but Maxwell's server doesn't know. The Mac can't reach Maxwell's server.")
    }

    func testEventsOfAgents() throws {
        func event(_ json: String) throws -> MessagesEvent { try MessagesLines.decoder.decode(MessagesEvent.self, from: Data(json.utf8)) }
        XCTAssertEqual(
            try event(#"{"kind":"relayLinkChanged","relayLink":{"state":"connected","agentURL":"https://relay.example/mcp","email":"dana@example.com"}}"#),
            .relayLinkChanged(connected))
        XCTAssertEqual(try event(#"{"kind":"agentSessionChanged","session":"s"}"#), .agentSessionChanged("s"))
        XCTAssertEqual(try event(#"{"kind":"agentSessionChanged"}"#), .agentSessionChanged(nil))
        XCTAssertEqual(try event(#"{"kind":"agentActivityChanged"}"#), .agentActivityChanged)
    }
}

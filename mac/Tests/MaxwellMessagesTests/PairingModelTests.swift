import XCTest
@testable import MaxwellMessages

/// FakePairing is a Google that asks for a check of the browser a number of times.
@MainActor
private final class FakePairing: MessagesClient {
    var browserCheckCount = 0
    private(set) var requests = [[String: Any]]()
    var onRequest: () -> Void = {}

    func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data {
        requests.append(try JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as! [String: Any])
        onRequest()
        if browserCheckCount > 0 {
            browserCheckCount -= 1
            return Data(#"{"result":{"browserCheckScript":"script"}}"#.utf8)
        }
        return Data(#"{"result":{"session":"the session"}}"#.utf8)
    }
}

@MainActor
final class PairingModelTests: XCTestCase {
    private let client = FakePairing()
    private lazy var model = PairingModel(client: client)
    private let cookies = ["SID", "HSID", "SSID", "APISID", "SAPISID"].map { SignInCookie(name: $0, domain: ".google.com", value: "v\($0)") }
        + [SignInCookie(name: "OSID", domain: "messages.google.com", value: "right"), SignInCookie(name: "OSID", domain: "mail.google.com", value: "wrong"),
           SignInCookie(name: "NID", domain: ".google.com", value: "unneeded")]

    func testPairingHandsOverOnlyTheCookiesOfMessages() async {
        client.onRequest = { [model] in model.handle(.pairingEmoji("🐙")) }
        let session = await model.pair(cookies: cookies) { _ in "" }
        XCTAssertEqual(session, "the session")
        XCTAssertEqual(model.step, .tapEmoji("🐙"))
        XCTAssertEqual(client.requests.first?["cookies"] as? [String: String],
                       ["SID": "vSID", "HSID": "vHSID", "SSID": "vSSID", "APISID": "vAPISID", "SAPISID": "vSAPISID", "OSID": "right"])
    }

    func testABrowserCheckGoesOnWithItsToken() async {
        client.browserCheckCount = 1
        let session = await model.pair(cookies: cookies) { script in "token of \(script)" }
        XCTAssertEqual(session, "the session")
        XCTAssertEqual(client.requests.map { $0["botGuardToken"] as? String }, ["", "token of script"])
    }

    func testAnUnfinishedSignInSaysWhatIsMissing() async {
        let session = await model.pair(cookies: Array(cookies.dropFirst())) { _ in "" }
        XCTAssertNil(session)
        XCTAssertEqual(model.step, .failed("Google did not finish the sign-in. Missing: SID."))
        XCTAssertEqual(client.requests.count, 0)
    }
}

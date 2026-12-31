import XCTest
@testable import MaxwellMessages

@MainActor
final class MessagesHelperTests: XCTestCase {
    /// Makes a helper whose program is a shell script.
    private func makeHelper(script: String) throws -> MessagesHelper {
        let directoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directoryURL) }
        let scriptURL = directoryURL.appendingPathComponent("program")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return MessagesHelper(executableURL: scriptURL, directoryURL: directoryURL)
    }

    func testAnswersReachTheirRequests() async throws {
        // Answers the second request before the first, and names the directory it was given.
        let helper = try makeHelper(script: """
            read -r first
            read -r second
            echo '{"event":{"kind":"connectionChanged","connection":{"state":"elsewhere"}}}'
            echo '{"id":2,"error":"The Pixel refused."}'
            printf '{"id":1,"result":{"path":"%s"}}\\n' "$MAXWELL_MESSAGES_DIRECTORY_PATH"
            echo "a line of the log" >&2
            read -r third
            """)
        var events = [MessagesEvent]()
        var logLines = [String]()
        let logged = expectation(description: "the log line arrives")
        let ended = expectation(description: "the program ends")
        helper.onEvent = { events.append($0) }
        helper.onLogLine = { logLines.append($0); logged.fulfill() }
        helper.onEnd = { ended.fulfill() }
        try helper.start()
        let path = Task { try await helper.fetchAttachment(messageID: "m", partID: "p") }
        let connecting = Task { try await helper.connect(session: "s") }

        let fetchedPath = try await path.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: fetchedPath))
        do {
            try await connecting.value
            XCTFail("a refused request succeeded")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Pixel refused.")
        }
        XCTAssertEqual(events, [.connectionChanged(PhoneConnection(state: .elsewhere))])
        await fulfillment(of: [logged], timeout: 10)
        XCTAssertEqual(logLines, ["a line of the log"])
        helper.stop()
        await fulfillment(of: [ended], timeout: 10)
    }

    func testAProgramThatEndsFailsWhatItLeftAndStartsAgain() async throws {
        let helper = try makeHelper(script: "read -r request")
        for _ in 1...2 {
            let ended = expectation(description: "the program ends")
            helper.onEnd = { ended.fulfill() }
            try helper.start()
            do {
                _ = try await helper.unpair()
                XCTFail("a request that nobody answered succeeded")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Messages stopped before it answered.")
            }
            await fulfillment(of: [ended], timeout: 10)
        }
        do {
            _ = try await helper.unpair()
            XCTFail("a request succeeded without a program")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Messages isn't running.")
        }
    }

    func testAProgramsLastWordsComeBeforeItsEnd() async throws {
        let helper = try makeHelper(script: """
            exec >&-
            sleep 0.2
            echo "why it ended" >&2
            """)
        var logLines = [String]()
        let ended = expectation(description: "the program ends")
        helper.onLogLine = { logLines.append($0) }
        helper.onEnd = {
            XCTAssertEqual(logLines, ["why it ended"])
            ended.fulfill()
        }
        try helper.start()
        await fulfillment(of: [ended], timeout: 10)
    }

    func testLinesAreWholeHoweverTheyArrive() {
        var lineBuffer = LineBuffer()
        XCTAssertEqual(lineBuffer.append(Data("on".utf8)), [])
        XCTAssertEqual(lineBuffer.append(Data("e\ntwo\nthr".utf8)), [Data("one".utf8), Data("two".utf8)])
        XCTAssertEqual(lineBuffer.append(Data("ee\n".utf8)), [Data("three".utf8)])
    }

    func testAMessageThatArrivesIsReadWhole() throws {
        // As the helper writes it.
        let line = """
            {"event":{"kind":"messageArrived","conversation":{"id":"7","name":"Dana","isGroup":false,"protocol":"rcs",\
            "folder":"inbox","isUnread":true,"isPinned":false,"isReadOnly":false,"isHiddenFromAgents":true,"isMuted":false,"lastMessage":{"id":"m1","time":1798545600123,\
            "text":"look","isOutgoing":false},"participants":[{"id":"1","name":"Dana","number":"+972501234567",\
            "formattedNumber":"050-123-4567","isSelf":false}]},"message":{"id":"m1","conversationID":"7","senderID":"1",\
            "isOutgoing":false,"state":"received","sentTime":1798545600123,"text":"look","replyToID":"m0",\
            "attachments":[{"partID":"p","name":"cat.jpg","mediaType":"image/jpeg","byteCount":5,"width":3,"height":4,"isUploaded":false}],\
            "reactions":[{"senderID":"1","emoji":"👍"}]}}}
            """
        guard case .event(.messageArrived(let message, let conversation)) = try MessagesLines.answer(Data(line.utf8)) else {
            return XCTFail("it was read as something else")
        }
        XCTAssertEqual(conversation.otherParticipants.map(\.formattedNumber), ["050-123-4567"])
        XCTAssertEqual(message.sentTime.timeIntervalSince1970, 1798545600.123, accuracy: 0.0005)
        XCTAssertEqual(message.attachments?.first?.isImage, true)
        XCTAssertNil(message.link)
    }
}

import XCTest
@testable import MaxwellMessages

/// FakeClient is a helper that holds a few conversations, and notes what it is asked to change.
@MainActor
private final class FakeClient: MessagesClient {
    var conversations = [Conversation]()
    var messages = [Message]()
    var error: Error?
    var phoneProblem: String?
    var failsToSend = false
    var attachmentPath = ""
    private(set) var sentRequestIDs = [String]()
    private(set) var changes = [String]()
    private(set) var listCount = 0

    func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data {
        await Task.yield()
        let parameters = try JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as! [String: Any]
        func text(_ name: String) -> String { parameters[name] as? String ?? "" }
        if let error { throw error }
        switch kind {
        case "listConversations":
            listCount += 1
            let listed = conversations.filter {
                (text("folder").isEmpty || $0.folder.rawValue == text("folder")) && (text("text").isEmpty || $0.name.contains(text("text")))
                    && (parameters["onlyUnread"] as? Bool != true || $0.isUnread)
            }
            return try result(["conversations": Array(listed.prefix(parameters["limit"] as! Int))], count: listed.count)
        case "getConversation":
            return try result(["conversation": conversations.first { $0.id == text("conversationID") }])
        case "listMessages":
            let ofConversation = messages.filter { $0.conversationID == text("conversationID") }
            let soughtIndex = ofConversation.firstIndex { $0.id == text("throughID") } ?? ofConversation.count
            let count = max(parameters["limit"] as! Int, ofConversation.count - soughtIndex)
            return try result(["messages": Array(ofConversation.suffix(count))])
        case "searchMessages":
            let found = messages.filter { $0.text.contains(text("text")) }
            let messagesJSON = String(decoding: try encoder.encode(found), as: UTF8.self)
            let conversationsJSON = String(decoding: try encoder.encode(conversations), as: UTF8.self)
            return Data(#"{"result":{"messages":\#(messagesJSON),"conversations":\#(conversationsJSON)}}"#.utf8)
        case "changeConversations":
            let conversationIDs = parameters["conversationIDs"] as! [String]
            changes.append("\(text("change")) \(conversationIDs.joined(separator: ","))")
            for index in conversations.indices where conversationIDs.contains(conversations[index].id) && text("change") == "markRead" {
                conversations[index].isUnread = false
            }
            return try result(["failures": [ItemFailure]()])
        case "muteConversations", "hideFromAgents":
            let conversationIDs = parameters["conversationIDs"] as! [String]
            changes.append("\(kind) \(parameters["isMuted"] ?? parameters["isHidden"]!) \(conversationIDs.joined(separator: ","))")
            return Data("{}".utf8)
        case "deleteMessages":
            changes.append("delete \((parameters["messageIDs"] as! [String]).joined(separator: ","))")
            return try result(["failures": [ItemFailure]()])
        case "unpair":
            conversations = []
            return try result(["phoneProblem": phoneProblem])
        case "fetchAttachment":
            return try result(["path": attachmentPath])
        case "sendMessage":
            if failsToSend { throw MessagesError("no signal") }
            sentRequestIDs.append(text("requestID"))
            changes.append("send \(text("text")) in answer to \(text("replyToID"))")
            return Data("{}".utf8)
        default:
            return Data("{}".utf8)
        }
    }

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    private func result(_ result: [String: some Encodable], count: Int = 0) throws -> Data {
        let json = String(decoding: try encoder.encode(result), as: UTF8.self)
        return Data(#"{"result":{"totalCount":\#(count),\#(json.dropFirst())}"#.utf8)
    }
}

@MainActor
final class MessagesModelTests: XCTestCase {
    private let client = FakeClient()
    private let defaults = UserDefaults(suiteName: "MessagesModelTests")!
    private lazy var model = MessagesModel(client: client, defaults: defaults)

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: "MessagesModelTests")
    }

    private func messageIDs(of conversation: ConversationModel?) -> [String] {
        (conversation?.rows ?? []).compactMap { row in
            if case .message(let row) = row { row.message.id } else { nil }
        }
    }

    func testAFolderListsItsConversations() async {
        client.conversations = [makeConversation("1"), makeConversation("2", isUnread: true), makeConversation("3", folder: .spam)]
        model.reload()
        await eventually("the inbox is listed") { model.list.conversations.map(\.id) == ["1", "2"] && model.list.unreadCount == 1 }
        model.list.folder = .spam
        await eventually("spam is listed") { model.list.conversations.map(\.id) == ["3"] }
        XCTAssertEqual(model.list.unreadCount, 1)
    }

    func testABurstOfChangesListsAtMostTwice() async {
        model.reload()
        await eventually("a load begins") { client.listCount >= 1 }
        for _ in 1...50 {
            model.handle(.conversationsChanged)
        }
        // Each load lists the folder, and counts what is unread.
        await eventually("the list is read again") { client.listCount >= 4 }
        for _ in 1...100 { await Task.yield() }
        XCTAssertEqual(client.listCount, 4)
    }

    func testASearchLeavesSpamOut() async {
        client.conversations = [makeConversation("1"), makeConversation("2", folder: .spam), makeConversation("3", folder: .archive)]
        client.messages = [makeMessage("m", conversationID: "3")]
        model.list.searchText = " Conversation "
        await eventually("names are found") { model.list.conversations.map(\.id) == ["1", "3"] }
        model.list.searchText = "text of m"
        await eventually("messages are found") { model.list.foundMessages.map(\.conversation.id) == ["3"] }
        model.list.searchText = "Conversation"
        model.list.folder = .archive
        await eventually("the archive is searched alone") { model.list.conversations.map(\.id) == ["3"] }
        model.list.folder = .inbox
        model.list.searchText = ""
        await eventually("the inbox is back") { model.list.conversations.map(\.id) == ["1"] && model.list.foundMessages.isEmpty }
    }

    func testAConversationThatIsSeenIsMarkedReadOnceForEachMessage() async {
        client.conversations = [makeConversation("7", isUnread: true)]
        model.open(client.conversations[0])
        await eventually("it opens") { model.openConversation?.conversation.isUnread == true }
        XCTAssertEqual(client.changes, [])
        model.isWindowSeen = true
        await eventually("it is marked read") { client.changes == ["markRead 7"] }

        await model.change(["7"], .markUnread)
        client.conversations[0].isUnread = true
        model.handle(.conversationsChanged)
        await eventually("it is unread again") { model.openConversation?.conversation.isUnread == true }
        XCTAssertEqual(client.changes, ["markRead 7", "markUnread 7"])

        client.conversations[0].lastMessage.id = "next"
        model.handle(.conversationsChanged)
        await eventually("the next message marks it read") { client.changes == ["markRead 7", "markUnread 7", "markRead 7"] }
    }

    func testOpeningAConversationAgainMarksItReadThoughItWasMarkedUnread() async {
        client.conversations = [makeConversation("7", isUnread: true), makeConversation("8")]
        model.isWindowSeen = true
        model.open(client.conversations[0])
        await eventually("it is marked read") { client.changes == ["markRead 7"] }
        await model.change(["7"], .markUnread)
        client.conversations[0].isUnread = true
        model.open(client.conversations[1])
        model.open(client.conversations[0])
        await eventually("it is marked read again") { client.changes == ["markRead 7", "markUnread 7", "markRead 7"] }
    }

    func testNothingOfAPhoneIsLeftOnceItsMessagesAreForgotten() async {
        client.conversations = [makeConversation("7"), makeConversation("8")]
        model.open(client.conversations[0])
        model.openConversation?.draftText = "for Dana alone"
        defaults.set(["8"], forKey: "quietConversationIDs")
        model.handle(.copyChanged(CopyProgress(conversationCount: 2, completeCount: 1)))
        model.handle(.storeEmptied)
        XCTAssertNil(model.openConversation)
        XCTAssertNil(model.copyProgress)
        XCTAssertEqual(model.selectedConversationIDs, [])
        XCTAssertNil(defaults.stringArray(forKey: "quietConversationIDs"))
        // Another phone gives its conversations the same IDs.
        model.open(client.conversations[0])
        XCTAssertEqual(model.openConversation?.draftText, "")
    }

    func testDisconnectingWaitsForAHelperThatRuns() async {
        client.conversations = [makeConversation("7", isUnread: true)]
        model.reload()
        await eventually("it is listed") { model.list.unreadCount == 1 }
        var sessionDeletionCount = 0
        client.error = NoHelperError("Messages isn't running.")
        await model.disconnect { sessionDeletionCount += 1 }
        XCTAssertEqual(model.problemText, "Messages isn't running. Maxwell disconnects the Pixel when Messages next starts.")
        await eventually("nothing is listed") { model.list.conversations.isEmpty && model.list.unreadCount == 0 }

        // Maxwell starts again, first with a helper that ends at once.
        let nextModel = MessagesModel(client: client, defaults: defaults)
        await nextModel.finishDisconnecting { sessionDeletionCount += 1 }
        XCTAssertNil(nextModel.problemText)
        XCTAssertEqual(sessionDeletionCount, 0)
        client.error = nil
        nextModel.reload()
        for _ in 1...100 { await Task.yield() }
        XCTAssertEqual(nextModel.list.conversations, [])

        await nextModel.finishDisconnecting { sessionDeletionCount += 1 }
        XCTAssertEqual(client.conversations, [])
        XCTAssertEqual(sessionDeletionCount, 1)
        XCTAssertEqual(nextModel.connection, PhoneConnection(state: .unpaired))
        XCTAssertFalse(MessagesModel(client: client, defaults: defaults).isDisconnecting)

        client.conversations = [makeConversation("8")]
        nextModel.reload()
        await eventually("another phone's conversations are listed") { nextModel.list.conversations.map(\.id) == ["8"] }
    }

    func testDisconnectingAPhoneThatCannotBeToldSaysWhereToLook() async {
        client.phoneProblem = "The Mac can't reach Google."
        var sessionDeletionCount = 0
        await model.disconnect { sessionDeletionCount += 1 }
        XCTAssertEqual(sessionDeletionCount, 1)
        XCTAssertFalse(model.isDisconnecting)
        XCTAssertEqual(model.problemText, "The Mac can't reach Google. On the Pixel, look in Google Messages under your picture, Device pairing.")
    }

    func testAHelperThatEndedIsAProblemOnlyForWhatTheOwnerDoes() async {
        client.error = NoHelperError("Messages isn't running.")
        model.open(makeConversation("7"))
        model.reload()
        for _ in 1...100 { await Task.yield() }
        XCTAssertNil(model.problemText)
        model.openConversation?.draftText = "hello"
        await model.openConversation?.send()
        XCTAssertEqual(model.problemText, "Messages isn't running.")
    }

    func testASoughtMessageShowsHoweverOld() async {
        client.conversations = [makeConversation("7")]
        client.messages = (0..<500).map { makeMessage("m\($0)", minute: Double($0)) }
        model.open(client.conversations[0])
        await eventually("the newest show") { messageIDs(of: model.openConversation).first == "m400" }
        XCTAssertEqual(model.openConversation?.hasOlderMessages, true)
        model.open(client.conversations[0], at: "m90")
        await eventually("it is sought") { model.openConversation?.soughtMessageID == "m90" }
        XCTAssertEqual(messageIDs(of: model.openConversation).first, "m90")
        model.openConversation?.loadOlderMessages()
        await eventually("all show") { messageIDs(of: model.openConversation).count == 500 }
    }

    func testTheOldestOfThousandsIsReachedInAFewLoads() async {
        client.conversations = (0..<3000).map { makeConversation("\($0)") }
        client.messages = (0..<3000).map { makeMessage("m\($0)", minute: Double($0)) }
        model.reload()
        await eventually("some conversations are listed") { model.list.hasMoreConversations }
        for count in [400, 800, 1600, 3000] {
            model.list.loadMore()
            await eventually("\(count) conversations are listed") { model.list.conversations.count == count }
        }
        XCTAssertFalse(model.list.hasMoreConversations)
        model.open(client.conversations[7])
        await eventually("the newest messages show") { model.openConversation?.hasOlderMessages == true }
        for count in [200, 400, 800, 1600, 3000] {
            model.openConversation?.loadOlderMessages()
            await eventually("\(count) messages show") { messageIDs(of: model.openConversation).count == count }
        }
        XCTAssertEqual(model.openConversation?.hasOlderMessages, false)
    }

    func testADraftWaitsInItsConversationAndComesBackWhenItIsNotSent() async {
        client.conversations = [makeConversation("7"), makeConversation("8")]
        model.reload()
        await eventually("both are listed") { model.list.conversations.count == 2 }
        model.selectedConversationIDs = ["7"]
        model.openConversation?.draftText = "hello "
        model.openConversation?.repliedMessage = makeMessage("m1")
        model.selectedConversationIDs = ["8"]
        XCTAssertEqual(model.openConversation?.draftText, "")
        model.selectedConversationIDs = ["7"]
        XCTAssertEqual(model.openConversation?.draftText, "hello ")

        client.error = MessagesError("The disk is full.")
        await model.openConversation?.send()
        XCTAssertEqual(model.openConversation?.draftText, "hello ")
        XCTAssertEqual(model.problemText, "The disk is full.")
        client.error = nil
        await model.openConversation?.send()
        XCTAssertEqual(client.changes.last, "send hello in answer to m1")
        XCTAssertEqual(model.openConversation?.canSend, false)
        XCTAssertNil(model.openConversation?.repliedMessage)
    }

    func testAFileThatWasSentIsKnownByThePhonesCopyOfItsMessage() async throws {
        client.conversations = [makeConversation("7")]
        model.open(client.conversations[0])
        let conversation = try XCTUnwrap(model.openConversation)
        let fileURL = URL(fileURLWithPath: "/tmp/cat.png")
        conversation.draftFileURL = fileURL
        await conversation.send()
        XCTAssertNil(conversation.draftFileURL)
        var copiedMessage = makeMessage("6393", from: "me", state: .sent)
        copiedMessage.requestID = client.sentRequestIDs.first
        XCTAssertEqual(conversation.sentFileURL(of: copiedMessage), fileURL)
        XCTAssertNil(conversation.sentFileURL(of: makeMessage("from the phone", from: "me", state: .sent)))
    }

    func testAnAttachmentHasNoFileUntilThePhoneUploadedIt() async throws {
        let attachment = MessageAttachment(partID: "p", name: "140", mediaType: "image/png", byteCount: 5, width: 3, height: 4, isUploaded: false)
        let missingFileURL = try await model.fetchAttachment(attachment, of: makeMessage("6393"))
        XCTAssertNil(missingFileURL)
        client.attachmentPath = "/tmp/140.png"
        let fileURL = try await model.fetchAttachment(attachment, of: makeMessage("6393"))
        XCTAssertEqual(fileURL?.path, "/tmp/140.png")
    }

    func testAConversationThatIsGoneCloses() async {
        client.conversations = [makeConversation("7")]
        model.open(client.conversations[0])
        client.conversations = []
        model.handle(.conversationsChanged)
        await eventually("it closes") { model.openConversation == nil }
        XCTAssertEqual(model.selectedConversationIDs, [])
        XCTAssertNil(model.problemText)
    }

    func testAnArrivalIsToldUnlessItsConversationIsSeen() async {
        client.conversations = [makeConversation("7"), makeConversation("8")]
        var toldIDs = [String]()
        model.onMessageArrived = { message, _ in toldIDs.append(message.id) }
        model.open(client.conversations[0])
        model.handle(.messageArrived(makeMessage("a"), in: client.conversations[0]))
        model.isWindowSeen = true
        model.handle(.messageArrived(makeMessage("b"), in: client.conversations[0]))
        model.handle(.messageArrived(makeMessage("c"), in: client.conversations[1]))
        XCTAssertEqual(toldIDs, ["a", "c"])

        model.handle(.messageArrived(makeMessage("d"), in: makeConversation("8", isMuted: true)))
        XCTAssertEqual(toldIDs, ["a", "c"])
    }

    func testTheOwnersChoicesReachTheHelper() async {
        await model.mute(["8", "7"], true)
        await model.hideFromAgents(["7"], true)
        await model.hideFromAgents(["7"], false)
        XCTAssertEqual(client.changes, ["muteConversations 1 7,8", "hideFromAgents 1 7", "hideFromAgents 0 7"])
    }

    func testMutedConversationsOfAnEarlierMaxwellMoveOnce() async {
        defaults.set(["7", "8"], forKey: "quietConversationIDs")
        client.error = NoHelperError("Messages isn't running.")
        await model.moveMutedConversations()
        XCTAssertNil(model.problemText)
        client.error = nil
        await model.moveMutedConversations()
        await model.moveMutedConversations()
        XCTAssertEqual(client.changes, ["muteConversations 1 7,8"])
    }

    func testAClickedNotificationOpensItsConversationAtItsMessage() async {
        client.conversations = [makeConversation("7", folder: .archive)]
        client.messages = [makeMessage("a"), makeMessage("b", minute: 1)]
        let opened = await model.open(conversationID: "7", at: "a")
        XCTAssertTrue(opened)
        XCTAssertEqual(model.openConversation?.id, "7")
        XCTAssertEqual(model.selectedConversationIDs, ["7"])

        let openedGone = await model.open(conversationID: "8", at: "c")
        XCTAssertFalse(openedGone)
        XCTAssertEqual(model.openConversation?.id, "7")
        XCTAssertNotNil(model.problemText)
    }

    func testAConversationIsToldSeenOnlyWhileTheWindowIsSeen() async {
        client.conversations = [makeConversation("7"), makeConversation("8")]
        var seenIDs = [String]()
        model.onConversationSeen = { seenIDs.append($0) }
        model.open(client.conversations[0])
        XCTAssertEqual(seenIDs, [])
        model.isWindowSeen = true
        model.open(client.conversations[1])
        model.isWindowSeen = false
        model.open(client.conversations[0])
        XCTAssertEqual(seenIDs, ["7", "8"])
    }

    func testAReplyTypedInANotificationIsSent() async {
        let sent = await model.reply("on my way", inConversation: "7")
        XCTAssertTrue(sent)
        XCTAssertEqual(client.changes, ["send on my way in answer to "])
        XCTAssertNil(model.problemText)
    }

    func testAReplyThatFailsWaitsAsTheDraftOfItsConversation() async {
        client.conversations = [makeConversation("7")]
        client.failsToSend = true
        let sent = await model.reply("on my way", inConversation: "7")
        XCTAssertFalse(sent)
        XCTAssertEqual(model.openConversation?.id, "7")
        XCTAssertEqual(model.openConversation?.draftText, "on my way")
        XCTAssertEqual(model.problemText, "no signal")

        // A second one joins the draft.
        _ = await model.reply("10 minutes", inConversation: "7")
        XCTAssertEqual(model.openConversation?.draftText, "on my way\n10 minutes")
    }

    func testAReplyThatFailsWhileItsConversationCannotOpenWaitsForIt() async {
        client.failsToSend = true
        let sent = await model.reply("on my way", inConversation: "7")
        XCTAssertFalse(sent)
        XCTAssertNil(model.openConversation)
        model.open(makeConversation("7"))
        XCTAssertEqual(model.openConversation?.draftText, "on my way")
    }

    func testAReplyThatFailsWithoutAHelperJoinsTheDraftOfItsOpenConversation() async {
        model.open(makeConversation("7"))
        client.error = MessagesError("no helper")
        let sent = await model.reply("on my way", inConversation: "7")
        XCTAssertFalse(sent)
        XCTAssertEqual(model.openConversation?.draftText, "on my way")
    }

    func testAReplyThatFailsWithoutAHelperLeavesTheOpenConversationAsItIs() async {
        model.open(makeConversation("8"))
        model.open(makeConversation("7"))
        client.error = MessagesError("no helper")
        _ = await model.reply("on my way", inConversation: "8")
        XCTAssertEqual(model.openConversation?.id, "7")
        XCTAssertEqual(model.selectedConversationIDs, ["7"])
        XCTAssertEqual(model.openConversation?.draftText, "")
        model.open(makeConversation("8"))
        XCTAssertEqual(model.openConversation?.draftText, "on my way")
    }

    func testAChangeAnswersWhetherItWorked() async {
        client.conversations = [makeConversation("7", isUnread: true)]
        let marked = await model.change(["7"], .markRead)
        XCTAssertTrue(marked)
        client.error = MessagesError("no helper")
        let markedWithoutHelper = await model.change(["7"], .markRead)
        XCTAssertFalse(markedWithoutHelper)
    }

    func testForgettingAPhoneIsTold() async {
        var forgotten = false
        model.onPhoneForgotten = { forgotten = true }
        model.handle(.storeEmptied)
        XCTAssertTrue(forgotten)
    }
}

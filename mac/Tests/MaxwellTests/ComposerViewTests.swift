import AppKit
import SwiftUI
import XCTest
@testable import maxwell
@testable import MaxwellMessages

/// SendingClient is a helper that sends, and holds nothing.
@MainActor
private final class SendingClient: MessagesClient {
    private(set) var requestKinds = [String]()

    func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data {
        requestKinds.append(kind)
        guard kind == "sendMessage" else { throw NoHelperError("No helper runs.") }
        return Data("{}".utf8)
    }
}

@MainActor
final class ComposerViewTests: XCTestCase {
    private let client = SendingClient()
    private lazy var model = MessagesModel(client: client, defaults: UserDefaults(suiteName: "ComposerViewTests")!)
    private var window: NSWindow!

    override func setUp() async throws {
        model.open(Conversation(
            id: "7", name: "Dana", isGroup: false, protocol: .sms, folder: .inbox, isUnread: false, isPinned: false, isReadOnly: false,
            isHiddenFromAgents: false, isMuted: false,
            lastMessage: LastMessage(id: "last", time: .now, text: "", isOutgoing: false), participants: []
        ))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ComposerView(conversation: try XCTUnwrap(model.openConversation), model: model))
        window.orderBack(nil)
        await eventually("the field has the focus") { window.firstResponder is NSTextView }
    }

    override func tearDown() async throws {
        window.close()
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), what)
    }

    /// What takes the keys that are typed.
    private var editor: NSTextView {
        get throws { try XCTUnwrap(window.firstResponder as? NSTextView, "the field lost the focus") }
    }

    /// Types letter by letter, as the owner does, and lets the window draw each.
    private func type(_ text: String) async throws {
        for letter in text {
            let draftText = model.openConversation?.draftText
            try editor.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0))
            await eventually("\"\(letter)\" is typed") { model.openConversation?.draftText != draftText }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testTypingGoesOnWhenItsTextMovesToTheOtherSide() async throws {
        try await type("שלום Dana")
        XCTAssertEqual(model.openConversation?.draftText, "שלום Dana")
        XCTAssertGreaterThan(try editor.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil).minX, window.frame.midX)
        try editor.selectAll(nil)
        try await type("Hi")
        XCTAssertEqual(model.openConversation?.draftText, "Hi")
        XCTAssertLessThan(try editor.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil).minX, window.frame.midX)
    }

    func testReturnSendsAndOptionReturnAddsALine() async throws {
        try await type("one")
        try editor.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        try await type("two")
        XCTAssertEqual(model.openConversation?.draftText, "one\ntwo")
        try editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await eventually("it is sent") { client.requestKinds.contains("sendMessage") }
        await eventually("the field is empty") { (try? editor.string) == "" }
        try await type("next")
        XCTAssertEqual(model.openConversation?.draftText, "next")
    }

    func testAPictureShowsBeforeItIsSent() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 280, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: fileURL)
        let emptyHeight = try XCTUnwrap(window.contentView).fittingSize.height
        model.openConversation?.draftFileURL = fileURL
        await eventually("the picture shows") { (window.contentView?.fittingSize.height ?? 0) > emptyHeight + 100 }
        model.openConversation?.draftFileURL = nil
        await eventually("the picture is gone") { window.contentView?.fittingSize.height == emptyHeight }
    }

    func testAFileIsLeftToTheConversation() throws {
        XCTAssertEqual(try editor.acceptableDragTypes, [.string])
    }
}

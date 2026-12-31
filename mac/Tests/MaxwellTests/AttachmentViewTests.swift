import AppKit
import SwiftUI
import XCTest
@testable import maxwell
@testable import MaxwellMessages

/// ThumbnailClient is a helper that has the attachments' names, and none of their files.
@MainActor
private final class ThumbnailClient: MessagesClient {
    private(set) var requestedPartIDs = [String]()

    func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data {
        guard kind == "fetchAttachment" else { throw NoHelperError("No helper runs.") }
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as? [String: Any]
        requestedPartIDs.append(try XCTUnwrap(fields?["partID"] as? String))
        return Data("{\"result\":{\"path\":\"\"}}".utf8)
    }
}

@MainActor
final class AttachmentViewTests: XCTestCase {
    private let client = ThumbnailClient()
    private lazy var model = MessagesModel(client: client, defaults: UserDefaults(suiteName: "AttachmentViewTests")!)

    private func attachmentView(partID: String, sentFileURL: URL?) -> AttachmentView {
        let attachment = MessageAttachment(
            partID: partID, name: "", mediaType: "image/png", byteCount: 1, width: 40, height: 40, isUploaded: false
        )
        let message = Message(
            id: "1", conversationID: "7", senderID: "me", isOutgoing: true, state: .sent, sentTime: .now, text: "", attachments: [attachment]
        )
        return AttachmentView(attachment: attachment, message: message, model: model, sentFileURL: sentFileURL)
    }

    func testAPictureThatWasSentIsNotReplacedByThePhonesThumbnail() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: fileURL)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: VStack {
            attachmentView(partID: "sent", sentFileURL: fileURL)
            attachmentView(partID: "received", sentFileURL: nil)
        })
        window.orderBack(nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while !client.requestedPartIDs.contains("received"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(client.requestedPartIDs, ["received"])
    }
}

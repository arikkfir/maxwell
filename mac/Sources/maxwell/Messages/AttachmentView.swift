import CoreServices
import MaxwellMessages
import QuickLook
import SwiftUI

/// AttachmentView is a picture, or another file by its name. A click looks at either without opening it in an app: its
/// sender chose its name and its kind.
struct AttachmentView: View {
    private static let maxPictureSize = CGSize(width: 300, height: 340)

    let attachment: MessageAttachment
    let message: Message
    let model: MessagesModel
    /// The file itself, if it was sent from here, or nil.
    let sentFileURL: URL?
    @State private var image: NSImage?
    @State private var isSentFileShown = false
    @State private var previewedURL: URL?
    @State private var problemText: String?

    var body: some View {
        Button(action: look) {
            // One that is on its way to the phone can't be fetched, and may never be.
            if attachment.isImage && problemText == nil && (image != nil || !attachment.partID.isEmpty) {
                picture
            } else {
                file
            }
        }
        .buttonStyle(.plain)
        .disabled(attachment.partID.isEmpty && sentFileURL == nil)
        .quickLookPreview($previewedURL)
        .contextMenu {
            Button("Save As…") { Task { await save() } }.disabled(attachment.partID.isEmpty && sentFileURL == nil)
        }
        .onAppear {
            if attachment.isImage, image == nil, let sentFileURL {
                image = NSImage(contentsOf: sentFileURL)
                isSentFileShown = image != nil
            }
        }
        // Again once the phone has uploaded it, or the whole of what was a thumbnail.
        .task(id: attachment) {
            problemText = nil
            // What was sent is the whole picture, and the phone may have no more than its thumbnail yet.
            guard attachment.isImage, !isSentFileShown else { return }
            do {
                _ = try await fetch()
            } catch {
                // One that shows already goes on showing.
                problemText = image == nil ? error.localizedDescription : nil
            }
        }
    }

    private var picture: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(.quaternary).overlay { ProgressView().controlSize(.small) }
            }
        }
        .frame(width: pictureSize.width, height: pictureSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityLabel("Picture")
    }

    // Known before the picture is there, so that the messages don't move when it arrives.
    private var pictureSize: CGSize {
        let size = attachment.width > 0 && attachment.height > 0 ? CGSize(width: attachment.width, height: attachment.height)
            : image?.size ?? CGSize(width: 220, height: 160)
        let scale = min(Self.maxPictureSize.width / size.width, Self.maxPictureSize.height / size.height, 1)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private var file: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.fill").font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.name.isEmpty ? "File" : attachment.name).lineLimit(1).truncationMode(.middle)
                Text(problemText ?? ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: Self.maxPictureSize.width, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }

    private func look() {
        Task { previewedURL = await findFile() }
    }

    /// Answers the file, or says why there is none.
    private func findFile() async -> URL? {
        if let sentFileURL, FileManager.default.isReadableFile(atPath: sentFileURL.path) {
            return sentFileURL
        }
        do {
            if let fileURL = try await fetch() {
                return fileURL
            }
            problemText = "The Pixel hasn't uploaded it yet."
        } catch {
            problemText = error.localizedDescription
        }
        return nil
    }

    /// Fetches the file and shows it, if it is a picture. Answers nil while the phone has yet to upload it.
    private func fetch() async throws -> URL? {
        guard let fileURL = try await model.fetchAttachment(attachment, of: message) else { return nil }
        try Self.quarantine(fileURL)
        // What came for an attachment that changed meanwhile doesn't take the place of what came since.
        guard !Task.isCancelled else { return fileURL }
        if attachment.isImage {
            image = NSImage(contentsOf: fileURL) ?? image
        }
        problemText = attachment.isImage && image == nil ? "This Mac can't show it." : nil
        return fileURL
    }

    // As a browser marks what it downloads, so that macOS checks a program before it runs.
    private static func quarantine(_ fileURL: URL) throws {
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeInstantMessageAttachment as String]
        var quarantinedURL = fileURL
        try quarantinedURL.setResourceValues(values)
    }

    private func save() async {
        guard let fileURL = await findFile() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.name.isEmpty ? fileURL.lastPathComponent : attachment.name
        guard await panel.begin() == .OK, let savedURL = panel.url else { return }
        do {
            // The panel has asked before it replaces a file, which stays if this fails.
            try Data(contentsOf: fileURL, options: .mappedIfSafe).write(to: savedURL, options: .atomic)
            try Self.quarantine(savedURL)
        } catch {
            problemText = error.localizedDescription
        }
    }
}

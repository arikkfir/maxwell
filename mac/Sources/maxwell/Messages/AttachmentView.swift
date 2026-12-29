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
    @State private var image: NSImage?
    @State private var fileURL: URL?
    @State private var previewedURL: URL?
    @State private var problemText: String?

    var body: some View {
        Button(action: look) {
            // One that is on its way to the phone can't be fetched, and may never be.
            if attachment.isImage && !attachment.partID.isEmpty && problemText == nil {
                picture
            } else {
                file
            }
        }
        .buttonStyle(.plain)
        .disabled(attachment.partID.isEmpty)
        .quickLookPreview($previewedURL)
        .contextMenu {
            Button("Save As…") { Task { await save() } }.disabled(attachment.partID.isEmpty)
        }
        // Again once the phone has uploaded the whole of what was a thumbnail.
        .task(id: attachment) {
            if attachment.isImage && !attachment.partID.isEmpty {
                await fetch()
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
        Task {
            await fetch()
            previewedURL = fileURL
        }
    }

    private func fetch() async {
        do {
            let fileURL = try await model.fetchAttachment(attachment, of: message)
            try Self.quarantine(fileURL)
            self.fileURL = fileURL
            image = attachment.isImage ? NSImage(contentsOf: fileURL) : nil
            problemText = attachment.isImage && image == nil ? "This Mac can't show it." : nil
        } catch {
            problemText = error.localizedDescription
        }
    }

    // As a browser marks what it downloads, so that macOS checks a program before it runs.
    private static func quarantine(_ fileURL: URL) throws {
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeInstantMessageAttachment as String]
        var quarantinedURL = fileURL
        try quarantinedURL.setResourceValues(values)
    }

    private func save() async {
        await fetch()
        guard let fileURL else { return }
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

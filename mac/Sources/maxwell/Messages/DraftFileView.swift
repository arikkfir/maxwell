import QuickLookThumbnailing
import SwiftUI

/// DraftFileView is the file that goes with what the owner writes: what is in it, as Finder shows it, and its name.
struct DraftFileView: View {
    private static let maxThumbnailSize = CGSize(width: 200, height: 140)

    let fileURL: URL
    let onRemove: () -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    // A document is a white page, which a light window would hide.
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.4)) }
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "paperclip")
            }
            Text(fileURL.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Button("Remove", systemImage: "xmark.circle.fill", action: onRemove).labelStyle(.iconOnly).buttonStyle(.plain)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
        .task(id: fileURL) {
            let request = QLThumbnailGenerator.Request(
                fileAt: fileURL, size: Self.maxThumbnailSize, scale: displayScale, representationTypes: .thumbnail
            )
            // A file without a thumbnail shows by its name alone.
            thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        }
    }
}

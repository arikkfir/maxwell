import MaxwellMessages
import SwiftUI

/// ComposerView is where the owner writes: a text, a file to send with it, and the message it answers. A conversation out
/// of reach has the way back in its place.
struct ComposerView: View {
    @Bindable var conversation: ConversationModel
    let model: MessagesModel
    @FocusState private var isFocused: Bool

    var body: some View {
        if conversation.conversation.folder == .spam {
            wayBack("This conversation is in spam.", "Not Spam")
        } else if conversation.conversation.folder == .blocked {
            wayBack("This sender is blocked.", "Unblock")
        } else if conversation.conversation.isReadOnly {
            Text("Nobody can answer in this conversation.").foregroundStyle(.secondary).padding(14)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let repliedMessage = conversation.repliedMessage {
                    part("arrowshape.turn.up.left", repliedMessage.text.isEmpty ? "A picture or a file" : repliedMessage.text) {
                        conversation.repliedMessage = nil
                    }
                }
                if let draftFileURL = conversation.draftFileURL {
                    part("paperclip", draftFileURL.lastPathComponent) { conversation.draftFileURL = nil }
                }
                field
            }
            .padding(12)
            .onAppear { isFocused = true }
            .onChange(of: conversation.repliedMessage) { isFocused = true }
        }
    }

    private func wayBack(_ text: String, _ buttonTitle: String) -> some View {
        HStack(spacing: 12) {
            Text(text).foregroundStyle(.secondary)
            Button(buttonTitle) { Task { await model.change([conversation.id], .restore) } }
        }
        .padding(14)
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button("Attach a File", systemImage: "paperclip", action: chooseFile).labelStyle(.iconOnly).buttonStyle(.plain).font(.title3)
            MessageField(prompt: prompt, text: $conversation.draftText, onSubmit: send)
                .focused($isFocused)
                .overlay(alignment: .topLeading) {
                    if conversation.draftText.isEmpty {
                        Text(prompt).foregroundStyle(.secondary).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            Button("Send", systemImage: "arrow.up.circle.fill", action: send).labelStyle(.iconOnly).buttonStyle(.plain).font(.title2)
                .foregroundStyle(conversation.canSend ? Color.accentColor : .secondary)
                .disabled(!conversation.canSend)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 18))
    }

    private var prompt: String { conversation.conversation.protocol == .rcs ? "RCS message" : "Text message" }

    private func part(_ symbolName: String, _ text: String, onRemove: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: symbolName)
            Text(text).lineLimit(1).truncationMode(.middle)
            Button("Remove", systemImage: "xmark.circle.fill", action: onRemove).labelStyle(.iconOnly).buttonStyle(.plain)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
    }

    private func send() {
        Task {
            await conversation.send()
            isFocused = true
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        Task {
            if await panel.begin() == .OK {
                conversation.draftFileURL = panel.url
            }
        }
    }
}

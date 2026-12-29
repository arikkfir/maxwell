import MaxwellMessages
import SwiftUI

/// ConversationRequest is a change that the owner has to confirm, as it can't be undone.
struct ConversationRequest {
    let conversationIDs: Set<String>
    let change: ConversationChange

    var title: String {
        let subject = conversationIDs.count == 1 ? "this conversation" : "these \(conversationIDs.count) conversations"
        return change == .delete ? "Delete \(subject)?" : "Report \(subject) as spam?"
    }

    var detail: String {
        change == .delete ? "They are deleted on the Pixel too, for good." : "The sender is blocked, and Google gets their last messages."
    }

    var buttonTitle: String { change == .delete ? "Delete" : "Block and Report" }
}

/// MessagesView is the whole of the Messages window: the list at the left, the open conversation at the right, and the
/// way to connect the Pixel while there is nothing else to show.
struct MessagesView: View {
    @Bindable var model: MessagesModel
    let pairingFlow: PairingFlow
    @State private var isConnecting = false
    @State private var isStartingConversation = false
    @State private var isAsking = false
    @State private var request: ConversationRequest?

    var body: some View {
        Group {
            if model.connection.state == .unpaired && model.list.conversations.isEmpty && !model.list.isSearching && model.list.folder == .inbox {
                ConnectView(pairingFlow: pairingFlow)
            } else {
                conversations
            }
        }
        .alert("That did not work", isPresented: $model.hasProblem) {
            Button("OK") {}
        } message: {
            Text(model.problemText ?? "")
        }
        .confirmationDialog(request?.title ?? "", isPresented: $isAsking, presenting: request) { request in
            Button(request.buttonTitle, role: .destructive) {
                Task { await model.change(request.conversationIDs, request.change) }
            }
        } message: { request in
            Text(request.detail)
        }
    }

    private func ask(_ request: ConversationRequest) {
        self.request = request
        isAsking = true
    }

    private var conversations: some View {
        NavigationSplitView {
            ConversationListView(model: model, list: model.list, onRequest: ask)
                .safeAreaInset(edge: .bottom) {
                    ConnectionView(connection: model.connection, copyProgress: model.copyProgress, onConnect: { isConnecting = true })
                }
                .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 440)
                .toolbar {
                    Button("New Message", systemImage: "square.and.pencil") { isStartingConversation = true }
                        .keyboardShortcut("n")
                        .help("New Message")
                }
        } detail: {
            detail
        }
        .sheet(isPresented: $isStartingConversation) {
            NewMessageView(model: model)
        }
        .sheet(isPresented: $isConnecting, onDismiss: { pairingFlow.cancel() }) {
            VStack(spacing: 0) {
                ConnectView(pairingFlow: pairingFlow)
                if pairingFlow.pairing == nil {
                    Button("Not Now") { isConnecting = false }.keyboardShortcut(.cancelAction).padding(.bottom, 16)
                }
            }
        }
        .onChange(of: model.connection.state) {
            if model.connection.state != .unpaired {
                isConnecting = false
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let conversation = model.openConversation {
            ConversationView(conversation: conversation, model: model)
                .id(conversation.id)
                .toolbar {
                    Menu("Conversation", systemImage: "ellipsis.circle") {
                        ConversationActions(model: model, conversations: [conversation.conversation], onRequest: ask)
                    }
                }
        } else if model.selectedConversationIDs.count > 1 {
            ContentUnavailableView("\(model.selectedConversationIDs.count) conversations", systemImage: "checklist",
                                   description: Text("Right-click them to mark, archive, block, report or delete them all."))
        } else {
            ContentUnavailableView("No conversation open", systemImage: "message")
        }
    }
}

/// ConnectionView says how the connection to the Pixel is, while it isn't as it should be, and how far the copy got.
private struct ConnectionView: View {
    let connection: PhoneConnection
    let copyProgress: CopyProgress?
    let onConnect: () -> Void

    var body: some View {
        content
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var content: some View {
        switch connection.state {
        case .unpaired:
            line(connection.reason ?? "Not connected to the Pixel.") { Button("Connect…", action: onConnect) }
        case .connecting:
            line(connection.reason ?? "Connecting to the Pixel…") { ProgressView().controlSize(.small) }
        case .offline:
            line("This Mac can't reach Google.") { Image(systemName: "wifi.slash") }
        case .phoneOffline:
            line("The Pixel doesn't answer.") { Image(systemName: "iphone.slash") }
        case .elsewhere:
            line("The Pixel serves another browser. Maxwell asks for it back.") { Image(systemName: "macwindow.on.rectangle") }
        case .connected:
            if let copyProgress, copyProgress.completeCount < copyProgress.conversationCount {
                line("Copying messages: \(copyProgress.completeCount) of \(copyProgress.conversationCount) conversations") {
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    private func line(_ text: String, @ViewBuilder accessory: () -> some View) -> some View {
        HStack {
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer()
            accessory()
        }
        .padding(10)
        .background(.bar)
    }
}

import MaxwellMessages
import MaxwellWire
import SwiftUI

/// NewMessageView is where the owner picks whom to write to, one or more, by name or number.
struct NewMessageView: View {
    let model: MessagesModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var contacts = [MessageContact]()
    @State private var recipients = [MessageContact]()
    @State private var isStarting = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Message").font(.headline)
            if !recipients.isEmpty {
                recipientList
            }
            TextField("Name or number", text: $text).focused($isFocused).onSubmit {
                if let first = matches.first { add(first) }
            }
            List(matches) { contact in
                Button { add(contact) } label: {
                    HStack {
                        Text(contact.name.isEmpty ? "Write to this number" : contact.name)
                        Spacer()
                        Text(contact.formattedNumber).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.bordered)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(recipients.count > 1 ? "Write to the Group" : "Write", action: start)
                    .buttonStyle(.borderedProminent)
                    .disabled(recipients.isEmpty || isStarting)
            }
        }
        .padding(16)
        .frame(width: 420, height: 460)
        .onAppear { isFocused = true }
        .task(id: text) {
            let foundContacts = await model.listContacts(text: text)
            // The owner typed on, and the answer to that may have come first.
            guard !Task.isCancelled else { return }
            contacts = foundContacts
        }
    }

    // A number that is typed whole can be written to without being a contact.
    private var matches: [MessageContact] {
        let unpickedContacts = contacts.filter { !recipients.contains($0) }
        guard let number = ContactBook.dialableNumber(text), number.count >= 3 else { return unpickedContacts }
        return [MessageContact(name: "", number: number, formattedNumber: text)] + unpickedContacts
    }

    private var recipientList: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(recipients) { recipient in
                    Button { recipients.removeAll { $0 == recipient } } label: {
                        Label(recipient.name.isEmpty ? recipient.formattedNumber : recipient.name, systemImage: "xmark")
                    }
                }
            }
        }
    }

    private func add(_ contact: MessageContact) {
        recipients.append(contact)
        text = ""
        isFocused = true
    }

    private func start() {
        isStarting = true
        Task {
            if await model.startConversation(numbers: recipients.map(\.number)) {
                dismiss()
            }
            isStarting = false
        }
    }
}

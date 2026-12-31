import MaxwellMessages
import SwiftUI

/// AgentsView is the whole of the Agents window: how to connect agents, and then which are signed in and what they did.
struct AgentsView: View {
    @Bindable var model: AgentsModel
    let onConnect: () -> Void

    var body: some View {
        Group {
            if model.isJoined {
                AgentListView(model: model)
            } else {
                ConnectAgentsView(model: model, onConnect: onConnect)
            }
        }
        // The window takes its smallest size from here.
        .frame(minWidth: 520, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .alert("That did not work", isPresented: $model.hasProblem) {
            Button("OK") {}
        } message: {
            Text(model.problemText ?? "")
        }
    }
}

/// ConnectAgentsView says what connecting agents means, and does it.
private struct ConnectAgentsView: View {
    let model: AgentsModel
    let onConnect: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "tray.full.fill").font(.system(size: 48)).foregroundStyle(.tint)
            if model.link.state == .replaced {
                Text("Your agents reach another Mac").font(.title.bold())
                Text("Connect them here to have them reach this one instead.")
            } else {
                Text("Let Claude sort your messages").font(.title.bold())
            }
            VStack(alignment: .leading, spacing: 14) {
                point("checklist", "Claude and other agents read, search, sort and answer your conversations, many at once. They send without asking you here, so decide in their own app what they may do.")
                point("lock", "The messages stay on this Mac. It fetches each question from Maxwell's server and sends the answer back, so nothing connects to the Mac, and the server keeps no message.")
                point("eye.slash", "Right-click a conversation and choose Hide from Agents, and no agent finds it. One-time codes are hidden from them too.")
            }
            // With a widest one alone, the window would be as high as the text is at its narrowest.
            .frame(width: 440)
            Button(action: onConnect) {
                Text(model.isSigningIn ? "Waiting for the browser…" : "Sign In with Google…")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.isSigningIn)
        }
        .padding(32)
    }

    private func point(_ symbolName: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbolName).foregroundStyle(.secondary).frame(width: 22)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// AgentListView shows a Mac that agents reach: its address, who is signed in, and what they did.
private struct AgentListView: View {
    let model: AgentsModel
    @State private var isAskingToDisconnect = false

    var body: some View {
        List {
            Section { state }
            Section("Add an agent") { address }
            Section("Signed in") { agents }
            Section("Activity") { activity }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Toggle("Let agents read one-time codes", isOn: Binding(
                    get: { model.areCodesShown }, set: { areShown in Task { await model.setCodesShown(areShown) } }))
                Spacer()
                Button("Disconnect…") { isAskingToDisconnect = true }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .confirmationDialog("Disconnect every agent?", isPresented: $isAskingToDisconnect) {
            Button("Disconnect", role: .destructive) {
                Task { await model.disconnect() }
            }
        } message: {
            Text("They are signed out, and this Mac answers none until you connect them again.")
        }
    }

    private var state: some View {
        HStack(spacing: 10) {
            Circle().fill(stateColor).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.link.state.title).fontWeight(.medium)
                Text(model.link.email ?? "").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Let agents reach this Mac", isOn: Binding(
                get: { !model.isPaused }, set: { isOn in Task { await model.setPaused(!isOn) } }))
                .toggleStyle(.switch)
                .labelsHidden()
        }
        .padding(.vertical, 4)
    }

    private var stateColor: Color {
        switch model.link.state {
        case .connected: .green
        case .connecting: .yellow
        case .offline: .red
        case .notJoined, .paused, .replaced: .gray
        }
    }

    private var address: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.link.agentURL).font(.body.monospaced()).textSelection(.enabled)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.link.agentURL, forType: .string)
                }
            }
            Text("In Claude, add it as a custom connector, and sign in with \(model.link.email ?? "").")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var agents: some View {
        if model.agents.isEmpty {
            Text("No agent yet").foregroundStyle(.secondary)
        }
        ForEach(model.agents) { agent in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.name).fontWeight(.medium)
                    Text("Since \(agent.signInTime.formatted(date: .abbreviated, time: .omitted))").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Sign Out") {
                    Task { await model.signOut(agent) }
                }
            }
            .help(agent.clientID)
        }
    }

    @ViewBuilder
    private var activity: some View {
        if model.activity.isEmpty {
            Text("Nothing yet").foregroundStyle(.secondary)
        }
        ForEach(model.activity) { AgentActivityRow(activity: $0) }
    }
}

/// AgentActivityRow is a call that an agent made.
private struct AgentActivityRow: View {
    let activity: AgentActivity

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(activity.toolTitle).fontWeight(.medium)
                if !activity.details.isEmpty {
                    Text(activity.details).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if activity.outcome.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    Text(activity.outcome).foregroundStyle(activity.isProblem ? Color.red : Color.primary).multilineTextAlignment(.trailing)
                }
                Text("\(activity.agentName), \(timeText)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }

    private var timeText: String {
        activity.time.formatted(date: Calendar.current.isDateInToday(activity.time) ? .omitted : .abbreviated, time: .shortened)
    }
}

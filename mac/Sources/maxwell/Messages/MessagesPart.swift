import AppKit
import MaxwellMessages

/// MessagesPart is Maxwell's part for texts. It keeps the helper running and its session in the Keychain, and opens the
/// Messages window and a notification for each message that arrives. Its AgentsPart lets agents at the messages. main
/// makes one, if the helper is there.
@MainActor
final class MessagesPart: NSObject {
    private static let minRestartDelaySeconds = 5.0
    private static let maxRestartDelaySeconds = 600.0
    private static let helperPath = "Contents/Helpers/maxwell-messages"

    /// Opens the window, and shows how many conversations are unread. The menu bar holds it.
    let menuItem = NSMenuItem(title: "Messages…", action: #selector(openWindow), keyEquivalent: "")
    let agents: AgentsPart
    private let helper: MessagesHelper
    private let model: MessagesModel
    private let pairingFlow: PairingFlow
    private lazy var window = MessagesWindow(model: model, pairingFlow: pairingFlow)
    /// Shows the messages that arrive in the Notification Center. PhoneNotifications hands it the owner's picks on them.
    private(set) lazy var notifications = MessageNotifications(model: model) { [weak self] in self?.openWindow() }
    private var startTime = Date.distantPast
    private var restartDelaySeconds = minRestartDelaySeconds
    private var lastLogLine = ""

    /// Answers nil in a Maxwell that carries no helper, as one that was started from a terminal without it.
    init?(helperPath: String?) {
        let executableURL = helperPath.map { URL(fileURLWithPath: $0) } ?? Bundle.main.bundleURL.appendingPathComponent(Self.helperPath)
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else { return nil }
        helper = MessagesHelper(executableURL: executableURL, directoryURL: .applicationSupportDirectory.appending(path: "Maxwell"))
        model = MessagesModel(client: helper)
        pairingFlow = PairingFlow(client: helper)
        agents = AgentsPart(client: helper)
        super.init()
        menuItem.target = self
        helper.onEvent = { [weak self] in self?.handle($0) }
        helper.onLogLine = { [weak self] in
            log("[messages] \($0)")
            self?.lastLogLine = $0
        }
        helper.onEnd = { [weak self] in self?.startAgain() }
        pairingFlow.onSession = { [weak self] in self?.use($0) }
        model.onMessageArrived = { [weak self] in self?.notifications.show($0, in: $1) }
        model.onConversationSeen = { [weak self] in self?.notifications.clear(conversationID: $0) }
        model.onPhoneForgotten = { [weak self] in self?.notifications.clear(conversationID: nil) }
        model.list.onUnreadCountChanged = { [weak self] in self?.showUnreadCount($0) }
        NSApp.mainMenu = MessagesMenu.make(target: self, disconnectAction: #selector(disconnect))
    }

    /// Whether the Pixel's texts reach the Mac now, which shows them itself.
    var isConnected: Bool {
        model.connection.state == .connected
    }

    func start() {
        (startTime, lastLogLine) = (Date.now, "")
        do {
            try helper.start()
        } catch {
            log("Messages did not start: \(error)")
            model.problemText = "Messages did not start: \(error.localizedDescription)"
            return
        }
        model.reload()
        Task { await model.moveMutedConversations() }
        Task { await connectAgain() }
        Task { await agents.start() }
    }

    private func startAgain() {
        // One that can't run, as when it can't read its store, ends each time it starts.
        let ranLong = Date.now.timeIntervalSince(startTime) > Self.maxRestartDelaySeconds
        restartDelaySeconds = ranLong ? Self.minRestartDelaySeconds : min(2 * restartDelaySeconds, Self.maxRestartDelaySeconds)
        log("Messages ended. Starting it again in \(Int(restartDelaySeconds)) seconds.")
        model.handle(.connectionChanged(PhoneConnection(state: .connecting, reason: "Messages ended, and starts again soon. Its log says: \(lastLogLine)")))
        agents.noteHelperEnded()
        DispatchQueue.main.asyncAfter(deadline: .now() + restartDelaySeconds) { [weak self] in self?.start() }
    }

    private func handle(_ event: MessagesEvent) {
        if case .sessionChanged(let session) = event {
            save(session)
        }
        pairingFlow.pairing?.handle(event)
        agents.handle(event)
        model.handle(event)
    }

    // MARK: Connecting

    /// Connects with the session of an earlier pairing, if there was one: also to end that pairing, if the owner did.
    private func connectAgain() async {
        do {
            // Apart from the main thread, which macOS would hold while it asks the owner to allow it.
            if let session = try await Task.detached(operation: { try KeptSession.phone.read() }).value {
                await connect(session)
            } else {
                model.handle(.connectionChanged(PhoneConnection(state: .unpaired)))
            }
        } catch {
            log("Could not read the session of Messages: \(error.localizedDescription)")
            model.handle(.connectionChanged(PhoneConnection(state: .unpaired, reason: error.localizedDescription)))
        }
        if model.isDisconnecting {
            await model.finishDisconnecting(deleteSession: KeptSession.phone.delete)
        }
    }

    private func use(_ session: String) {
        // Whatever was left of an earlier disconnecting would end this pairing.
        model.isDisconnecting = false
        save(session)
        Task { await connect(session) }
    }

    private func save(_ session: String) {
        do {
            try KeptSession.phone.save(session)
        } catch {
            log("Could not keep the session of Messages: \(error.localizedDescription)")
            model.problemText = "\(error.localizedDescription) Maxwell will have to be connected to the Pixel again after it restarts."
        }
    }

    private func connect(_ session: String) async {
        // How it went is an event, which the window shows.
        try? await helper.connect(session: session)
    }

    @objc private func disconnect() {
        let alert = NSAlert()
        alert.messageText = "Disconnect the Pixel’s messages?"
        alert.informativeText = "Maxwell leaves Google Messages, and deletes this Mac’s copy of the messages. The Pixel keeps them all."
        alert.addButton(withTitle: "Disconnect").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await model.disconnect(deleteSession: KeptSession.phone.delete) }
    }

    // MARK: Showing

    /// openWindow shows the Messages window, from the menu bar's item and from a click on the Dock icon.
    @objc func openWindow() {
        window.show()
    }

    private func showUnreadCount(_ unreadCount: Int) {
        menuItem.badge = unreadCount == 0 ? nil : NSMenuItemBadge(count: unreadCount)
        NSApp.dockTile.badgeLabel = unreadCount == 0 ? nil : String(unreadCount)
    }
}

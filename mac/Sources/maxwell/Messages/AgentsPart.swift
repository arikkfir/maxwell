import AppKit
import MaxwellMessages

/// AgentsPart lets agents, such as Claude, at the owner's messages. It keeps this Mac's session with the relay in the
/// Keychain, and has the menu and the window in which the owner decides about agents. MessagesPart makes one.
@MainActor
final class AgentsPart: NSObject, NSMenuDelegate {
    /// Opens the submenu about agents. The menu bar holds it.
    let menuItem = NSMenuItem(title: "Agents", action: nil, keyEquivalent: "")
    private let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let windowItem = NSMenuItem(title: "", action: #selector(openWindow), keyEquivalent: "")
    private let switchItem = NSMenuItem(title: "Let Agents Reach This Mac", action: #selector(togglePaused), keyEquivalent: "")
    private let codesItem = NSMenuItem(title: "Let Agents Read One-Time Codes", action: #selector(toggleCodesShown), keyEquivalent: "")

    private let model: AgentsModel
    private let browserSignIn = BrowserSignIn()
    private lazy var window = AgentsWindow(model: model, onConnect: { [weak self] in self?.connect() })

    init(client: MessagesClient) {
        model = AgentsModel(client: client)
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in [stateItem, windowItem, .separator(), switchItem, codesItem] {
            item.target = self
            menu.addItem(item)
        }
        stateItem.isEnabled = false
        menu.delegate = self
        menuItem.submenu = menu
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// Has a helper that just started answer agents, if the owner connected them.
    func start() async {
        do {
            // Apart from the main thread, which macOS would hold while it asks the owner to allow it.
            let session = try await Task.detached { try KeptSession.agents.read() }.value
            await model.start(session: session)
        } catch {
            log("Could not read the session of agents: \(error.localizedDescription)")
            await model.start(session: nil)
            model.problemText = "Agents aren't connected. \(error.localizedDescription)"
        }
    }

    func handle(_ event: MessagesEvent) {
        if case .agentSessionChanged(let session) = event {
            keep(session)
        }
        model.handle(event)
    }

    /// Shows that agents can't reach a helper that ended.
    func noteHelperEnded() {
        model.noteHelperEnded()
    }

    private func keep(_ session: String?) {
        do {
            if let session {
                try KeptSession.agents.save(session)
            } else {
                try KeptSession.agents.delete()
            }
        } catch {
            log("Could not keep the session of agents: \(error.localizedDescription)")
            model.problemText = session == nil ? error.localizedDescription
                : "\(error.localizedDescription) Agents will have to be connected again after Maxwell restarts."
        }
    }

    private func connect() {
        Task {
            await model.connect(macName: Host.current().localizedName ?? "Mac") {
                try await browserSignIn.open($0, over: window.window)
            }
            // The browser is in front.
            window.show()
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        stateItem.title = model.link.state.title
        windowItem.title = model.isJoined ? "Agent Activity…" : "Connect Agents…"
        switchItem.state = model.isJoined && !model.isPaused ? .on : .off
        switchItem.isEnabled = model.isJoined
        codesItem.state = model.areCodesShown ? .on : .off
    }

    @objc private func openWindow() {
        window.show()
    }

    @objc private func togglePaused() {
        Task { await model.setPaused(!model.isPaused) }
    }

    @objc private func toggleCodesShown() {
        Task { await model.setCodesShown(!model.areCodesShown) }
    }

    // MARK: Sleep

    @objc private func willSleep() {
        Task { await model.setAsleep(true) }
    }

    @objc private func didWake() {
        Task { await model.setAsleep(false) }
    }
}

extension RelayLink.State {
    var title: String {
        switch self {
        case .notJoined: "Not connected"
        case .connecting: "Connecting…"
        case .connected: "Agents reach this Mac"
        case .offline: "Can’t reach Maxwell’s server"
        case .paused: "Off: agents don’t reach this Mac"
        case .replaced: "Agents reach another Mac"
        }
    }
}

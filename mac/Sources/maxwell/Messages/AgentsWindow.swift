import AppKit
import MaxwellMessages
import SwiftUI

/// AgentsWindow is the window that AgentsView fills.
@MainActor
final class AgentsWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let model: AgentsModel

    init(model: AgentsModel, onConnect: @escaping () -> Void) {
        self.model = model
        window = NSWindow(contentViewController: NSHostingController(rootView: AgentsView(model: model, onConnect: onConnect)))
        super.init()
        window.title = "Agents"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 620, height: 640))
        window.center()
        window.setFrameAutosaveName("Agents")
        window.delegate = self
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // Lists the agents again, one of which may have signed in since.
    func windowDidBecomeKey(_ notification: Notification) {
        model.isWindowOpen = true
    }

    func windowWillClose(_ notification: Notification) {
        model.isWindowOpen = false
    }
}

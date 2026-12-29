import AppKit
import MaxwellMessages
import SwiftUI

/// MessagesWindow is the window that MessagesView fills. While it is open Maxwell is an app like others, with a Dock icon
/// and a place in the app switcher, since the owner comes and goes between it and other apps.
@MainActor
final class MessagesWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let model: MessagesModel

    init(model: MessagesModel, pairingFlow: PairingFlow) {
        self.model = model
        let hostingController = NSHostingController(rootView: MessagesView(model: model, pairingFlow: pairingFlow))
        hostingController.sceneBridgingOptions = [.title, .toolbars]
        window = NSWindow(contentViewController: hostingController)
        super.init()
        window.title = "Messages"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 960, height: 680))
        window.minSize = NSSize(width: 640, height: 420)
        window.center()
        // After the size and the place of the first time, which the ones the owner chose replace.
        window.setFrameAutosaveName("Messages")
        window.delegate = self
    }

    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.isWindowSeen = true
    }

    func windowDidResignKey(_ notification: Notification) {
        model.isWindowSeen = false
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

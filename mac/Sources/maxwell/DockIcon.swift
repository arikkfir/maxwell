import AppKit

/// DockIcon answers what the owner does with Maxwell's icon in the Dock. A click opens a window
/// when none shows, since Maxwell otherwise lives in the menu bar and the click would do nothing,
/// and Quit from the Dock stops Maxwell as its menu does, tidying the phone up first. main makes
/// one as the application's delegate.
final class DockIcon: NSObject, NSApplicationDelegate {
    private let onOpenWindow: () -> Void
    private let onQuit: () -> Void

    init(onOpenWindow: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.onOpenWindow = onOpenWindow
        self.onQuit = onQuit
        super.init()
    }

    // A window that shows comes to the front by itself, as AppKit brings it. Banners are non-activating panels that
    // count as visible windows, yet can't be switched to, so they don't stand in for a window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !sender.windows.contains(where: { $0.isVisible && !$0.styleMask.contains(.nonactivatingPanel) }) {
            onOpenWindow()
        }
        return true
    }

    // Quit ends the process itself, once the phone is tidied up.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        onQuit()
        return .terminateLater
    }
}

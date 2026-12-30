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

    // A window that shows comes to the front by itself, as AppKit brings it. Only a titled window counts: the
    // banners and the menu bar item are borderless windows that AppKit counts as visible, yet can't be switched to.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !sender.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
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

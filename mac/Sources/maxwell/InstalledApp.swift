import AppKit
import ServiceManagement

/// InstalledApp is what Maxwell can ask of macOS only as Maxwell.app, which install.sh builds:
/// a place in Login Items, and being the app that opens phone number links. Started from a
/// terminal, maxwell has no bundle for macOS to name, so MenuBar offers neither.
enum InstalledApp {
    static let isRunning = Bundle.main.bundleURL.pathExtension == "app"

    static var opensAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setOpensAtLogin(_ opensAtLogin: Bool) {
        do {
            if opensAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            log("Could not change Maxwell's place in Login Items: \(error)")
        }
    }

    /// Asks macOS to open phone number links with Maxwell. macOS may ask the owner to confirm.
    static func becomePhoneLinkApp() {
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "tel") { error in
            if let error {
                log("Could not become the app for phone number links: \(error)")
            }
        }
    }
}

import AppKit
import MaxwellWire

/// PhoneLinks receives the phone number links (tel:) that macOS hands to Maxwell.app, from a web
/// page, a mail or Contacts, and passes each one's number on. main opens the dial window with it,
/// so a link never dials by itself.
final class PhoneLinks: NSObject {
    private let onNumber: (String) -> Void

    /// onNumber is called on the main thread with a link's number.
    init(onNumber: @escaping (String) -> Void) {
        self.onNumber = onNumber
    }

    func register() {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openLink(_:replyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func openLink(_ event: NSAppleEventDescriptor, replyEvent: NSAppleEventDescriptor) {
        guard let link = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let number = ContactBook.number(fromPhoneLink: link) else {
            log("Ignored a link that holds no phone number.")
            return
        }
        onNumber(number)
    }
}

import Foundation

/// UpdateState is what the updater decides by: whether it may check, keep a checked app, and put it in place.
/// It holds no files and does no work, so the updater's rules are tested apart from the Mac. Updater keeps one,
/// on the main thread.
public struct UpdateState {
    /// What a request for a check led to.
    public enum CheckStart: Equatable {
        /// A check started.
        case started
        /// A check already runs; one the owner asked for reports when it ends.
        case running
        /// A checked app waits for a call to end, so nothing is checked.
        case appWaits
        /// Updates are off and nobody asked.
        case off
    }

    /// The owner's switch.
    public private(set) var automatic: Bool
    /// Whether the phone rings or has a call, during which nothing is put in place.
    public var callInProgress = false
    public private(set) var checking = false
    /// Whether the owner asked for the check that runs, or for the app that waits: its result is told, and it
    /// installs whatever the switch says.
    public private(set) var requested = false
    /// A checked app that waits to take the running one's place.
    public private(set) var stagedAppURL: URL?

    public init(automatic: Bool) {
        self.automatic = automatic
    }

    /// Starts a check: the hourly one while updates are on, or one the owner asked for at any time.
    public mutating func beginCheck(requested: Bool = false) -> CheckStart {
        if stagedAppURL != nil {
            self.requested = self.requested || requested
            return .appWaits
        }
        if checking {
            self.requested = self.requested || requested
            return .running
        }
        guard automatic || requested else { return .off }
        checking = true
        self.requested = requested
        return .started
    }

    /// Ends a check that found nothing to keep, and answers whether the owner asked for it.
    public mutating func endCheck() -> Bool {
        let requested = self.requested
        checking = false
        self.requested = false
        return requested
    }

    /// Ends a check with a checked app, and answers whether it is kept: the owner may have turned updates off
    /// meanwhile, which drops an app nobody asked for.
    public mutating func endCheck(staging appURL: URL) -> Bool {
        checking = false
        guard automatic || requested else { return false }
        stagedAppURL = appURL
        return true
    }

    /// Sets the switch. Turning it off gives back the app that waited, unless the owner asked for it, for the
    /// updater to delete.
    public mutating func setAutomatic(_ automatic: Bool) -> URL? {
        self.automatic = automatic
        guard !automatic, !requested, let stagedAppURL else { return nil }
        self.stagedAppURL = nil
        return stagedAppURL
    }

    /// Takes the app that waits, when it may be put in place now: updates are on or the owner asked, and no call
    /// goes on.
    public mutating func takeInstallable() -> URL? {
        guard automatic || requested, !callInProgress, let stagedAppURL else { return nil }
        self.stagedAppURL = nil
        requested = false
        return stagedAppURL
    }
}

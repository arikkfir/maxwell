import Foundation

/// UpdateState is what the updater decides by: whether it may check, keep a checked app, and put it in place.
/// It holds no files and does no work, so the updater's rules are tested apart from the Mac. Updater keeps one,
/// on the main thread.
public struct UpdateState {
    /// The owner's switch.
    public private(set) var automatic: Bool
    /// Whether the phone rings or has a call, during which nothing is put in place.
    public var callInProgress = false
    public private(set) var checking = false
    /// A checked app that waits to take the running one's place.
    public private(set) var stagedAppURL: URL?

    public init(automatic: Bool) {
        self.automatic = automatic
    }

    /// Starts a check, and answers whether one may start: updates are on, none runs, and none waits.
    public mutating func beginCheck() -> Bool {
        guard automatic, !checking, stagedAppURL == nil else { return false }
        checking = true
        return true
    }

    /// Ends a check that found nothing to keep.
    public mutating func endCheck() {
        checking = false
    }

    /// Ends a check with a checked app, and answers whether it is kept: the owner may have turned updates off meanwhile.
    public mutating func endCheck(staging appURL: URL) -> Bool {
        checking = false
        guard automatic else { return false }
        stagedAppURL = appURL
        return true
    }

    /// Sets the switch. Turning it off gives back the app that waited, for the updater to delete.
    public mutating func setAutomatic(_ automatic: Bool) -> URL? {
        self.automatic = automatic
        guard !automatic, let stagedAppURL else { return nil }
        self.stagedAppURL = nil
        return stagedAppURL
    }

    /// Takes the app that waits, when it may be put in place now: updates are on and no call goes on.
    public mutating func takeInstallable() -> URL? {
        guard automatic, !callInProgress, let stagedAppURL else { return nil }
        self.stagedAppURL = nil
        return stagedAppURL
    }
}

import AppKit
import CoreBluetooth
import MaxwellNotifications

/// AwayWatch knows whether the owner is away from the Mac, so that the phone's notifications
/// arrive silently there and calls stay on the phone. Any one of these is enough: the Mac is
/// locked or its screens sleep, the phone is far from the Mac, the owner walks, or holds the
/// phone and uses it. How far the phone is comes from the strength of its Bluetooth signal,
/// which the Mac only listens to: it pairs with nothing and connects to nothing.
@MainActor
final class AwayWatch: NSObject, CBCentralManagerDelegate {
    /// The Bluetooth service the companion's signal carries data of. Its Presence holds the same.
    private static let beaconService = CBUUID(string: "6D617877-656C-4C00-8000-00805F9B34FB")
    // A signal weaker than this, on average, comes from another room. Bluetooth signals vary, so the average is slow.
    private static let farSignalStrength = -80.0
    private static let signalAveragingWeight = 0.15
    // A signal not heard for this long is from a phone out of reach.
    private static let silentSignalSeconds = 30.0
    // The Mac listens for a few seconds in every fifteen, and not while it is locked, which says
    // the owner is away anyway: a scan that never ends keeps the radio busy and the app awake.
    private static let scanIntervalSeconds = 15.0
    private static let scanSeconds = 3.0

    private var macLocked = false
    private var phone: PhonePresence?
    private var averageSignalStrength: Double?
    private var lastSignalDate: Date?
    private var central: CBCentralManager?
    private var scanTimer: Timer?

    /// Why the owner is away, or nil while they are at the Mac.
    var awayReason: String? {
        if macLocked { return "the Mac is locked" }
        if let lastSignalDate, Date().timeIntervalSince(lastSignalDate) > Self.silentSignalSeconds { return "the phone is out of the Mac's reach" }
        if let averageSignalStrength, averageSignalStrength < Self.farSignalStrength { return "the phone is far from the Mac" }
        if phone?.walking == true { return "you were walking" }
        if phone?.inHand == true { return "the phone was in your hand" }
        return nil
    }

    func start() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(locked), name: .init("com.apple.screenIsLocked"), object: nil)
        center.addObserver(self, selector: #selector(unlocked), name: .init("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(locked), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(unlocked), name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    /// Takes what the phone says of its owner. The first time it names its signal, the Mac starts to listen for it.
    func take(_ presence: PhonePresence) {
        phone = presence
        if central == nil, presence.beacon != nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    @objc private func locked() {
        macLocked = true
    }

    @objc private func unlocked() {
        // Waking screens can still show the lock screen, which then says so.
        macLocked = false
        if lastSignalDate != nil {
            // Nothing was listened for while locked: the phone gets until the next scans to be heard.
            lastSignalDate = Date()
        }
    }

    private func scanOnce() {
        guard let central, central.state == .poweredOn, !macLocked, !central.isScanning else { return }
        // Every signal: the phone's carries Maxwell's service in its data only, which a filter on services misses.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scanSeconds) { [weak self] in
            self?.central?.stopScan()
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            if central.state == .poweredOn {
                if scanTimer == nil {
                    scanTimer = Timer.scheduledTimer(withTimeInterval: Self.scanIntervalSeconds, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated { self?.scanOnce() }
                    }
                }
                scanOnce()
                log("Listening for the phone's Bluetooth signal, to tell how far it is.")
            } else {
                log("Bluetooth is \(central.state == .unauthorized ? "not allowed" : "off"): Maxwell cannot tell how far the phone is.")
                averageSignalStrength = nil
                lastSignalDate = nil
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi: NSNumber) {
        guard let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              let beacon = serviceData[Self.beaconService] else { return }
        let beaconHex = beacon.map { String(format: "%02x", $0) }.joined()
        let strength = rssi.doubleValue
        MainActor.assumeIsolated {
            // 127 is CoreBluetooth's "no reading".
            guard beaconHex == phone?.beacon, strength < 0 else { return }
            lastSignalDate = Date()
            averageSignalStrength = averageSignalStrength.map { $0 + Self.signalAveragingWeight * (strength - $0) } ?? strength
        }
    }
}

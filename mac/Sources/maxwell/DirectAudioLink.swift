import Foundation
import MaxwellAudio
import MaxwellWire
import Network

/// DirectAudioLink is the Mac's end of a call's direct path: the call's frames, one encrypted
/// datagram each, straight between the Mac and the Pixel. adb sends one packet and waits for its
/// answer before the next, so on a busy Wi-Fi a frame that is late holds up all that follow
/// (KFIRS-1088). Session makes one for each offer of the agent's, and sends inside adb each
/// frame that this one does not take. DirectAudio.java is the Pixel's side.
final class DirectAudioLink {
    // Longer than the pauses that the phone's Wi-Fi takes, which adb would not get past either.
    private static let heardSeconds: TimeInterval = 2
    private static let reportedFrameCount = 250

    private let connection: NWConnection
    private let onDownlinkFrame: (Data) -> Void
    private let lock = NSLock()
    // Guarded by lock: the microphone's queue sends, and the session's queue receives.
    private var sealer: AudioPacket.Sealer
    private var opener: AudioPacket.Opener
    private var heardTime = Date.distantPast
    private var phoneHeardTime = Date.distantPast
    private var offeredFrameCount = 0
    private var sentFrameCount = 0
    private var receivedFrameCount = 0
    private var longestGapSeconds: TimeInterval = 0

    init(offer: Wire.DirectAudioOffer, onDownlinkFrame: @escaping (Data) -> Void) {
        let parameters = NWParameters.udp
        // Wi-Fi sends voice ahead of other traffic.
        parameters.serviceClass = .interactiveVoice
        self.connection = NWConnection(host: NWEndpoint.Host(offer.address), port: NWEndpoint.Port(rawValue: offer.port)!, using: parameters)
        self.onDownlinkFrame = onDownlinkFrame
        self.sealer = AudioPacket.Sealer(key: offer.key, sender: .mac)
        self.opener = AudioPacket.Opener(key: offer.key, sender: .phone)
    }

    /// Looks for the phone. onDownlinkFrame is called on the queue.
    func start(queue: DispatchQueue) {
        connection.start(queue: queue)
        receive()
        // The phone learns where the Mac is from its first packet.
        send(Data())
    }

    func close() {
        connection.cancel()
    }

    /// Sends one frame of the microphone, and says whether it did. When it did not, the frame
    /// belongs on adb: the phone has not said lately that packets reach it, and gets an empty one to answer.
    @discardableResult
    func send(_ frame: Data) -> Bool {
        lock.lock()
        let now = Date()
        let direct = now.timeIntervalSince(phoneHeardTime) < Self.heardSeconds
        let packet = AudioPacket(peerHeard: now.timeIntervalSince(heardTime) < Self.heardSeconds, frame: direct ? frame : Data())
        let bytes = sealer.seal(packet)
        offeredFrameCount += 1
        sentFrameCount += direct ? 1 : 0
        let report = offeredFrameCount == Self.reportedFrameCount ? takeReport() : nil
        lock.unlock()
        if let report {
            log(report)
        }
        guard let bytes else { return false }
        connection.send(content: bytes, completion: .idempotent)
        return direct
    }

    // Called with the lock held.
    private func takeReport() -> String {
        let report = "Direct path, last \(offeredFrameCount) frames of the microphone: \(sentFrameCount) sent, \(receivedFrameCount) of the far end's received, "
            + "\(opener.lostPacketCount) lost on the way, \(Int(longestGapSeconds * 1000)) ms at most between two."
        offeredFrameCount = 0
        sentFrameCount = 0
        receivedFrameCount = 0
        opener.lostPacketCount = 0
        longestGapSeconds = 0
        return report
    }

    private func receive() {
        connection.receiveMessage { [weak self] bytes, _, _, error in
            guard let self else { return }
            if let bytes, let frame = self.take(bytes) {
                self.onDownlinkFrame(frame)
            }
            guard let error else {
                self.receive()
                return
            }
            // Both sides stop hearing each other within two seconds, and the call goes on inside adb.
            if case .posix(.ECANCELED) = error {
                return
            }
            log("The call's direct path to the phone ended: \(error)")
        }
    }

    // The frame that the packet carries, if any.
    private func take(_ bytes: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let packet = opener.open(bytes) else { return nil }
        let now = Date()
        if heardTime != .distantPast {
            longestGapSeconds = max(longestGapSeconds, now.timeIntervalSince(heardTime))
        }
        heardTime = now
        if packet.peerHeard {
            phoneHeardTime = now
        }
        guard !packet.frame.isEmpty else { return nil }
        receivedFrameCount += 1
        return packet.frame
    }
}

import CryptoKit
import Foundation

/// AudioPacket is one datagram of the call's direct path, which carries a frame between the Mac
/// and the Pixel without adb. The agent's DirectAudio.java reads and writes the same bytes: an
/// eight-byte counter, then the rest sealed with the call's key.
public struct AudioPacket: Equatable {
    /// Whether the sender has lately heard from the other side.
    public let peerHeard: Bool
    /// The frame, or nothing in a packet that only looks for the other side.
    public let frame: Data

    /// Who sent a packet: the first byte of its nonce, so that the two directions never share one.
    public enum Sender: UInt8 {
        case phone = 1
        case mac = 2
    }

    static let counterByteCount = 8
    private static let tagByteCount = 16

    static func nonce(sender: Sender, counter: UInt64) -> AES.GCM.Nonce {
        let bytes = [sender.rawValue, 0, 0, 0] + withUnsafeBytes(of: counter.bigEndian) { Array($0) }
        // Twelve bytes are always a nonce.
        return try! AES.GCM.Nonce(data: bytes)
    }

    /// Sealer makes one side's packets. A key serves one call, so no counter comes twice under it.
    public struct Sealer {
        private let key: SymmetricKey
        private let sender: Sender
        private var counter: UInt64 = 0

        public init(key: Data, sender: Sender) {
            self.key = SymmetricKey(data: key)
            self.sender = sender
        }

        public mutating func seal(_ packet: AudioPacket) -> Data? {
            counter += 1
            let plain = Data([packet.peerHeard ? 1 : 0]) + packet.frame
            guard let box = try? AES.GCM.seal(plain, using: key, nonce: AudioPacket.nonce(sender: sender, counter: counter)) else { return nil }
            return withUnsafeBytes(of: counter.bigEndian) { Data($0) } + box.ciphertext + box.tag
        }
    }

    /// Opener reads the other side's packets, and counts those that never came.
    public struct Opener {
        private let key: SymmetricKey
        private let sender: Sender
        private var lastCounter: UInt64 = 0
        /// The packets that never came, since whoever reads this last set it to 0.
        public var lostPacketCount = 0

        public init(key: Data, sender: Sender) {
            self.key = SymmetricKey(data: key)
            self.sender = sender
        }

        /// The packet in the bytes; nil for bytes that the key does not open, and for a packet that
        /// comes again or after a later one, which is of no use to a call.
        public mutating func open(_ bytes: Data) -> AudioPacket? {
            guard bytes.count > AudioPacket.counterByteCount + AudioPacket.tagByteCount else { return nil }
            let counter = bytes.prefix(AudioPacket.counterByteCount).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard counter > lastCounter,
                  let box = try? AES.GCM.SealedBox(
                      nonce: AudioPacket.nonce(sender: sender, counter: counter),
                      ciphertext: bytes.dropFirst(AudioPacket.counterByteCount).dropLast(AudioPacket.tagByteCount),
                      tag: bytes.suffix(AudioPacket.tagByteCount)),
                  let plain = try? AES.GCM.open(box, using: key), let flag = plain.first else { return nil }
            lostPacketCount += Int(clamping: counter - lastCounter - 1)
            lastCounter = counter
            return AudioPacket(peerHeard: flag != 0, frame: Data(plain.dropFirst()))
        }
    }

    public init(peerHeard: Bool, frame: Data) {
        self.peerHeard = peerHeard
        self.frame = frame
    }
}

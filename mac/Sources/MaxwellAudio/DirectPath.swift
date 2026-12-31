import Foundation

/// DirectPath decides, frame by frame, whether a call's sound may leave adb: only while the phone
/// says that packets reach it. It seals and opens those packets and counts how they fared, for
/// the log. DirectAudioLink carries them. Times are nanoseconds of a clock that never goes back.
public struct DirectPath {
    // Longer than the pauses that the phone's Wi-Fi takes, which adb would not get past either.
    static let heardNanoseconds: UInt64 = 2_000_000_000
    static let reportedFrameCount = 250

    private var sealer: AudioPacket.Sealer
    private var opener: AudioPacket.Opener
    // When the last packet came from the phone, and when one last said that the phone hears the Mac.
    private var heardTime: UInt64?
    private var phoneHeardTime: UInt64?
    private var offeredFrameCount = 0
    private var sentFrameCount = 0
    private var receivedFrameCount = 0
    private var longestGapNanoseconds: UInt64 = 0

    public init(key: Data) {
        sealer = AudioPacket.Sealer(key: key, sender: .mac)
        opener = AudioPacket.Opener(key: key, sender: .phone)
    }

    /// The packet to send for a frame of the microphone, and whether it carries the frame. When it
    /// does not, the frame belongs on adb, and the packet is an empty one for the phone to answer.
    public mutating func packet(for frame: Data, at time: UInt64) -> (bytes: Data?, carriesFrame: Bool) {
        let phoneHears = isRecent(phoneHeardTime, at: time)
        let bytes = sealer.seal(AudioPacket(peerHeard: isRecent(heardTime, at: time), frame: phoneHears ? frame : Data()))
        let carriesFrame = phoneHears && bytes != nil
        offeredFrameCount += 1
        sentFrameCount += carriesFrame ? 1 : 0
        return (bytes, carriesFrame)
    }

    /// The far end's frame in a packet that arrived, if it carries one.
    public mutating func frame(in bytes: Data, at time: UInt64) -> Data? {
        guard let packet = opener.open(bytes) else { return nil }
        if let heardTime {
            longestGapNanoseconds = max(longestGapNanoseconds, time - heardTime)
        }
        heardTime = time
        if packet.peerHeard {
            phoneHeardTime = time
        }
        guard !packet.frame.isEmpty else { return nil }
        receivedFrameCount += 1
        return packet.frame
    }

    /// A line for the log every few seconds of a call, nil in between.
    public mutating func report() -> String? {
        guard offeredFrameCount >= Self.reportedFrameCount else { return nil }
        let report = "Direct path, last \(offeredFrameCount) frames of the microphone: \(sentFrameCount) sent, \(receivedFrameCount) of the far end's received, "
            + "\(opener.lostPacketCount) lost on the way, \(longestGapNanoseconds / 1_000_000) ms at most between two."
        offeredFrameCount = 0
        sentFrameCount = 0
        receivedFrameCount = 0
        opener.lostPacketCount = 0
        longestGapNanoseconds = 0
        return report
    }

    private func isRecent(_ heardTime: UInt64?, at time: UInt64) -> Bool {
        heardTime.map { time - $0 < Self.heardNanoseconds } ?? false
    }
}

/// UplinkVoice makes what goes into the call out of the microphone's frames: it takes out the
/// echo of the speakers, then the owner's room, and sends silence while the owner is muted.
/// AudioBridge gives it each frame of a call, in order, on one queue.
public final class UplinkVoice {
    private let echoCanceller: EchoCanceller
    // Returns the voice in a frame, some frames late, or nil when it failed. nil while the room is left in.
    private var isolate: (([Int16]) -> [Int16]?)?
    private let onIsolationFailed: () -> Void
    private var isolationMeter = IsolationMeter()

    public init(echoCanceller: EchoCanceller, isolate: (([Int16]) -> [Int16]?)?, onIsolationFailed: @escaping () -> Void) {
        self.echoCanceller = echoCanceller
        self.isolate = isolate
        self.onIsolationFailed = onIsolationFailed
    }

    /// The frame to send for a frame of the microphone.
    public func sentFrame(for microphoneFrame: [Int16], muted: Bool) -> [Int16] {
        // Every frame goes through the canceller, muted or not: one it missed would leave what it
        // learned out of step with what the speakers played, and the echo would return at each unmute.
        let echolessFrame = echoCanceller.cancel(microphoneFrame, measured: !muted)
        let silentFrame = [Int16](repeating: 0, count: microphoneFrame.count)
        // The isolation returns a frame late, so it hears silence while muted: what the owner says then must not come out at the unmute.
        let unmutedFrame = muted ? silentFrame : echolessFrame
        guard let isolate else { return unmutedFrame }
        guard let isolatedFrame = isolate(unmutedFrame) else {
            // The rest of the call goes without it. The voice skips once, by the isolation's delay.
            self.isolate = nil
            onIsolationFailed()
            return unmutedFrame
        }
        isolationMeter.add(voice: unmutedFrame, isolated: isolatedFrame)
        return muted ? silentFrame : isolatedFrame
    }

    /// What the isolation did since the last report, for the call's log; nil when it heard no sound.
    public func isolationReport() -> String? {
        defer { isolationMeter.startReport() }
        return isolationMeter.soundFrameCount > 0 ? isolationMeter.description : nil
    }
}

/// IsolationMeter counts how much of the microphone's sound the voice isolation took out. While
/// the owner talks that is their voice being cut; while they are silent it is the room's noise.
struct IsolationMeter: CustomStringConvertible {
    // The isolation's delay of about 63 ms, in whole frames.
    private static let delayFrameCount = 3
    // A frame quieter than this, -45 dB below full scale, is a pause.
    private static let soundEnergyFloor = 3.2e-5 * 32768 * 32768
    // 6 dB. The part of the microphone that VoiceIsolator leaves as it was keeps any cut under 9 dB.
    private static let cutEnergyRatio = 0.25

    private(set) var soundFrameCount = 0
    private var cutFrameCount = 0
    // The energies of the frames whose isolated sound is yet to come out.
    private var waitingEnergies = [Double]()

    mutating func add(voice: [Int16], isolated: [Int16]) {
        waitingEnergies.append(Self.energy(voice))
        guard waitingEnergies.count > Self.delayFrameCount else { return }
        let voiceEnergy = waitingEnergies.removeFirst()
        guard voiceEnergy >= Self.soundEnergyFloor else { return }
        soundFrameCount += 1
        cutFrameCount += Self.energy(isolated) < voiceEnergy * Self.cutEnergyRatio ? 1 : 0
    }

    mutating func startReport() {
        soundFrameCount = 0
        cutFrameCount = 0
    }

    var description: String {
        "Voice isolation: of \(soundFrameCount) frames with sound it took over 6 dB out of \(cutFrameCount)."
    }

    private static func energy(_ samples: [Int16]) -> Double {
        samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(samples.count, 1))
    }
}

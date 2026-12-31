/// UplinkVoice makes what goes into the call out of the microphone's frames: it takes out the
/// echo of the speakers, then the owner's room, and sends silence while the owner is muted.
/// AudioBridge gives it each frame of a call, in order, on one queue.
public final class UplinkVoice {
    private let echoCanceller: EchoCanceller
    // Returns the voice in a frame, some frames late, or nil when it failed. nil while the room is left in.
    private var isolate: (([Int16]) -> [Int16]?)?
    private let onIsolationFailed: () -> Void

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
        return muted ? silentFrame : isolatedFrame
    }
}

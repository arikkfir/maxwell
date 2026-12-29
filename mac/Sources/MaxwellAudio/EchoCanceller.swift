import Foundation
import SpeexDSP

/// EchoCanceller removes from the microphone's frames the far end's voice that the speakers
/// played into it. It runs after Apple's voice processing, which leaves an echo behind when the
/// output adds delay it does not report, as speakers behind a monitor do. It learns the echo's
/// delay and colour by itself, so it works with any speakers and microphone. AudioBridge feeds
/// it each frame it plays and each frame it sends, both at the call's sample rate.
public final class EchoCanceller {
    // The echo can come this late after Maxwell hands a frame to the speakers: the play queue,
    // the output device and the room together.
    private static let tailMillis = 500
    // Played frames waiting for the microphone, which delivers 32 ms at a time. Kept short, so
    // that each played frame reaches the canceller before its echo does.
    private static let waitingPlayedFrameLimit = 4

    private let frameSampleCount: Int
    private let echoState: OpaquePointer
    private let preprocessState: OpaquePointer
    private let lock = NSLock()
    // Guarded by lock: notePlayed and cancel run on different threads.
    private var waitingPlayedSamples = [Int16]()
    // Used by cancel alone.
    private var meter = EchoMeter()

    public init(sampleRate: Int, frameSampleCount: Int) {
        self.frameSampleCount = frameSampleCount
        echoState = speex_echo_state_init(Int32(frameSampleCount), Int32(sampleRate * Self.tailMillis / 1000))
        var rate = Int32(sampleRate)
        speex_echo_ctl(echoState, SPEEX_ECHO_SET_SAMPLING_RATE, &rate)
        preprocessState = speex_preprocess_state_init(Int32(frameSampleCount), Int32(sampleRate))
        // Apple's voice processing already removes noise; this stage only suppresses the echo the filter leaves.
        // Its denoiser stays on with no noise to take away: turned off, it would switch the echo suppression off too.
        var off: Int32 = 0
        speex_preprocess_ctl(preprocessState, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &off)
        speex_preprocess_ctl(preprocessState, SPEEX_PREPROCESS_SET_AGC, &off)
        speex_preprocess_ctl(preprocessState, SPEEX_PREPROCESS_SET_DEREVERB, &off)
        speex_preprocess_ctl(preprocessState, SPEEX_PREPROCESS_SET_ECHO_STATE, UnsafeMutableRawPointer(echoState))
    }

    deinit {
        speex_preprocess_state_destroy(preprocessState)
        speex_echo_state_destroy(echoState)
    }

    /// Notes a frame of the far end as the speakers play it. Any thread.
    public func notePlayed(_ frame: [Int16]) {
        lock.lock()
        defer { lock.unlock() }
        waitingPlayedSamples.append(contentsOf: frame)
        let excessSampleCount = waitingPlayedSamples.count - Self.waitingPlayedFrameLimit * frameSampleCount
        if excessSampleCount > 0 {
            waitingPlayedSamples.removeFirst(excessSampleCount)
        }
    }

    /// Returns the microphone's frame without the far end's echo. A frame of another length passes as it is.
    /// measured says whether the frame counts in the report: one that is not sent, as while muted, does not.
    public func cancel(_ microphoneFrame: [Int16], measured: Bool = true) -> [Int16] {
        guard microphoneFrame.count == frameSampleCount else { return microphoneFrame }
        let playedFrame = takePlayedFrame()
        var outputFrame = [Int16](repeating: 0, count: frameSampleCount)
        speex_echo_cancellation(echoState, microphoneFrame, playedFrame, &outputFrame)
        speex_preprocess_run(preprocessState, &outputFrame)
        if measured {
            meter.add(played: playedFrame, microphone: microphoneFrame, sent: outputFrame)
        }
        return outputFrame
    }

    /// What the canceller did since the last report, for the call's log; nil when the far end was silent.
    public func report() -> String? {
        defer { meter = EchoMeter() }
        return meter.speechFrameCount > 0 ? meter.description : nil
    }

    private func takePlayedFrame() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        // Before the first frame plays, and in a gap of the far end's audio, the speakers play silence.
        guard waitingPlayedSamples.count >= frameSampleCount else {
            return [Int16](repeating: 0, count: frameSampleCount)
        }
        let playedFrame = Array(waitingPlayedSamples.prefix(frameSampleCount))
        waitingPlayedSamples.removeFirst(frameSampleCount)
        return playedFrame
    }
}

/// EchoMeter measures, over the frames where the far end spoke, how loud the microphone was
/// against the far end, before and after EchoCanceller. While the owner is silent, the
/// microphone hears only the echo, so the two levels say how much of the far end goes back.
struct EchoMeter: CustomStringConvertible {
    // A frame of the far end quieter than this is a pause, whose echo is too quiet to measure.
    private static let speechEnergyFloor = 1e-4 * 32768 * 32768
    private(set) var speechFrameCount = 0
    private var playedEnergy = 0.0
    private var microphoneEnergy = 0.0
    private var sentEnergy = 0.0

    mutating func add(played: [Int16], microphone: [Int16], sent: [Int16]) {
        let frameEnergy = Self.energy(played)
        guard frameEnergy >= Self.speechEnergyFloor * Double(played.count) else { return }
        speechFrameCount += 1
        playedEnergy += frameEnergy
        microphoneEnergy += Self.energy(microphone)
        sentEnergy += Self.energy(sent)
    }

    /// The microphone's level against the far end's, in dB, before the canceller.
    var microphoneDecibels: Double { Self.decibels(microphoneEnergy, playedEnergy) }
    /// The level that went into the call against the far end's, in dB.
    var sentDecibels: Double { Self.decibels(sentEnergy, playedEnergy) }

    var description: String {
        String(format: "Echo, while the far end spoke (%d frames): the microphone heard it at %.0f dB, Maxwell sent %.0f dB, so %.0f dB removed.",
                      speechFrameCount, microphoneDecibels, sentDecibels, microphoneDecibels - sentDecibels)
    }

    private static func energy(_ samples: [Int16]) -> Double {
        samples.reduce(0) { $0 + Double($1) * Double($1) }
    }

    private static func decibels(_ energy: Double, _ referenceEnergy: Double) -> Double {
        10 * log10(max(energy, 1) / max(referenceEnergy, 1))
    }
}

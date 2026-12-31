import Foundation
import WebRTCAudio

/// EchoCanceller removes from the microphone's frames the far end's voice that the speakers
/// played into it, with WebRTC's echo canceller (AEC3) on the raw microphone. Apple's voice
/// processing left an audible echo on some speakers, and a second canceller after it could not
/// learn what it left (KFIRS-896). AEC3 finds the echo's delay itself, so it works with any
/// speakers and microphone. AudioBridge feeds it each frame it plays and each frame it sends,
/// both at the call's sample rate.
public final class EchoCanceller {
    // Played frames waiting for the microphone, which delivers 32 ms at a time. Kept short, so
    // that each played frame reaches the canceller before its echo does.
    private static let waitingPlayedFrameLimit = 4

    private let frameSampleCount: Int
    // WebRTC takes 10 ms at a time.
    private let chunkSampleCount: Int
    private let state: OpaquePointer
    private let lock = NSLock()
    // Guarded by lock: notePlayed and cancel run on different threads.
    private var waitingPlayedSamples = [Int16]()
    // Used by cancel alone.
    private var meter = EchoMeter()

    /// A canceller for frames of frameSampleCount samples, a whole number of 10 ms; nil when WebRTC refuses.
    public init?(sampleRate: Int, frameSampleCount: Int) {
        let chunkSampleCount = sampleRate / 100
        guard frameSampleCount % chunkSampleCount == 0, let state = maxwell_webrtc_create(Int32(sampleRate)) else { return nil }
        self.frameSampleCount = frameSampleCount
        self.chunkSampleCount = chunkSampleCount
        self.state = state
    }

    deinit {
        maxwell_webrtc_destroy(state)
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
        // WebRTC may filter what it is given in place, and the meter wants what played.
        var referenceFrame = playedFrame
        var outputFrame = microphoneFrame
        // Each 10 ms of the far end goes in before the 10 ms of the microphone that may hold its echo.
        for chunkStart in stride(from: 0, to: frameSampleCount, by: chunkSampleCount) {
            referenceFrame.withUnsafeMutableBufferPointer { _ = maxwell_webrtc_play(state, $0.baseAddress! + chunkStart) }
            outputFrame.withUnsafeMutableBufferPointer { _ = maxwell_webrtc_capture(state, $0.baseAddress! + chunkStart) }
        }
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
        String(format: "Echo, while the far end spoke (%d frames): the microphone heard it at %.0f dB, the echo canceller left %.0f dB, so it removed %.0f dB.",
                      speechFrameCount, microphoneDecibels, sentDecibels, microphoneDecibels - sentDecibels)
    }

    private static func energy(_ samples: [Int16]) -> Double {
        samples.reduce(0) { $0 + Double($1) * Double($1) }
    }

    private static func decibels(_ energy: Double, _ referenceEnergy: Double) -> Double {
        10 * log10(max(energy, 1) / max(referenceEnergy, 1))
    }
}

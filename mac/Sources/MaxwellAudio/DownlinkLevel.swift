import Foundation

/// DownlinkLevel brings the far end's voice up to the loudness of other audio on the Mac. A phone
/// call's downlink is not mastered as loud as media such as YouTube, so at a Mac volume where
/// YouTube sounded right a caller sounded faint (KFIRS-1051). It follows the level of
/// the caller's speech, raises it towards targetDecibels by at most maxGainDecibels, never lets
/// pauses and line noise move it, and rounds off peaks rather than clip them. AudioBridge passes each frame
/// it plays through it, before the echo canceller learns the frame.
public struct DownlinkLevel: CustomStringConvertible {
    /// The level speech is brought to, in dB below full scale, about that of media on the Mac.
    public static let targetDecibels = -14.0
    /// The most a caller is raised by: more would raise the line's noise with a whisper.
    public static let maxGainDecibels = 18.0
    // A frame quieter than this is a pause or line noise, which does not move the speech level.
    private static let speechFloorDecibels = -50.0
    // How fast the speech level follows a frame: fast for the first second of speech, then slowly,
    // so the gain follows a caller, not each syllable.
    private static let learningFrameCount = 50
    private static let learningRate = 0.2
    private static let followingRate = 0.02
    // Above this, samples are rounded off towards full scale instead of growing on.
    private static let kneeLevel = 0.75

    // The mean energy of the caller's speech, nil until its first frame. A mean of the frames'
    // decibels would follow the soft syllables, and raise the loud ones past full scale (KFIRS-1101).
    private var speechEnergy: Double?
    private var speechFrameCount = 0
    private var gain = 1.0
    // For the report: speech frames and the sum of their levels and gains since the last one.
    private var reportedFrameCount = 0
    private var reportedSpeechDecibelsSum = 0.0
    private var reportedGainDecibelsSum = 0.0
    private var reportedRoundedSampleCount = 0

    public init() {}

    /// The speech level and gain since the last report, for the call's log; nil when the far end was silent.
    public mutating func report() -> String? {
        defer {
            (reportedFrameCount, reportedSpeechDecibelsSum, reportedGainDecibelsSum, reportedRoundedSampleCount) = (0, 0, 0, 0)
        }
        return reportedFrameCount > 0 ? description : nil
    }

    public var description: String {
        let frameCount = Double(max(reportedFrameCount, 1))
        return String(format: "Downlink level, while the far end spoke (%d frames): speech at %.0f dB, raised by %.0f dB to about %.0f dB, %d peaks rounded off.",
                      reportedFrameCount, reportedSpeechDecibelsSum / frameCount, reportedGainDecibelsSum / frameCount,
                      (reportedSpeechDecibelsSum + reportedGainDecibelsSum) / frameCount, reportedRoundedSampleCount)
    }

    /// Returns frame at the level to play it at.
    public mutating func apply(_ frame: [Int16]) -> [Int16] {
        guard !frame.isEmpty else { return frame }
        let frameEnergy = Self.energy(frame)
        let frameDecibels = Self.decibels(energy: frameEnergy)
        if frameDecibels > Self.speechFloorDecibels {
            let rate = speechFrameCount < Self.learningFrameCount ? Self.learningRate : Self.followingRate
            speechEnergy = speechEnergy.map { $0 + rate * (frameEnergy - $0) } ?? frameEnergy
            speechFrameCount += 1
        }
        let speechDecibels = speechEnergy.map(Self.decibels(energy:))
        let gainDecibels = speechDecibels.map { min(max(Self.targetDecibels - $0, 0), Self.maxGainDecibels) } ?? 0
        let targetGain = pow(10, gainDecibels / 20)
        if frameDecibels > Self.speechFloorDecibels, let speechDecibels {
            reportedFrameCount += 1
            reportedSpeechDecibelsSum += speechDecibels
            reportedGainDecibelsSum += gainDecibels
        }
        // The gain moves across the frame, so its change makes no click.
        let startGain = gain
        let step = (targetGain - startGain) / Double(frame.count)
        gain = targetGain
        return frame.indices.map { index in
            let level = Double(frame[index]) / 32768 * (startGain + step * Double(index + 1))
            let magnitude = abs(level)
            guard magnitude > Self.kneeLevel else { return Int16(level * 32767) }
            reportedRoundedSampleCount += 1
            let headroom = 1 - Self.kneeLevel
            let rounded = Self.kneeLevel + headroom * tanh((magnitude - Self.kneeLevel) / headroom)
            return Int16((level < 0 ? -rounded : rounded) * 32767)
        }
    }

    /// A frame's level in dB below full scale, from its root mean square.
    static func decibels(_ frame: [Int16]) -> Double {
        decibels(energy: energy(frame))
    }

    private static func energy(_ frame: [Int16]) -> Double {
        frame.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(frame.count, 1))
    }

    private static func decibels(energy: Double) -> Double {
        10 * log10(max(energy, 1) / (32768 * 32768))
    }
}

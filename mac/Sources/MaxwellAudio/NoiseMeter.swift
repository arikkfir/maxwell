import Foundation

/// NoiseMeter says how much of a sound was noise, for the call's log: static and speech can be
/// equally loud, so loudness alone can't tell a spoiled call from a good one (KFIRS-1152). Noise
/// spreads its energy evenly over the frequencies that a phone carries, and a voice gathers it in
/// a few. AudioBridge keeps one for each sound of a call, and gives it each frame.
public struct NoiseMeter {
    // A frame whose energy in the bands is less than this is a pause: a hum below them is no static.
    private static let soundFloorDecibels = -45.0
    // Of 320 samples at 16 kHz, each band is 50 Hz wide: 300 to 3400 Hz, which every phone call carries.
    private static let bands = 6...68
    // The flatness, 0 for a pure tone and about 0.56 for noise, above which a frame counts as noise. On recordings
    // up to 5% of the frames of clean speech pass it, its hissing consonants, and over 40% with static 20 dB below it.
    private static let noiseFlatness = 0.3

    private let soundName: String
    private let window: [Double]
    // Turns the bands' energies into the mean energy of the samples.
    private let energyScale: Double
    private let cosines: [[Double]]
    private let sines: [[Double]]
    private var frameDecibels = [Double]()
    private var soundFrameCount = 0
    private var noiseFrameCount = 0

    public init(soundName: String, frameSampleCount: Int) {
        self.soundName = soundName
        let window = (0..<frameSampleCount).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(frameSampleCount)) }
        self.window = window
        energyScale = 2 / (Double(frameSampleCount) * window.reduce(0) { $0 + $1 * $1 })
        func wave(_ function: (Double) -> Double) -> [[Double]] {
            Self.bands.map { band in
                (0..<frameSampleCount).map { function(2 * .pi * Double(band * $0 % frameSampleCount) / Double(frameSampleCount)) }
            }
        }
        cosines = wave(cos)
        sines = wave(sin)
    }

    public mutating func add(_ frame: [Int16]) {
        guard frame.count == window.count else { return }
        let decibels = DownlinkLevel.decibels(frame)
        frameDecibels.append(decibels)
        guard decibels > Self.soundFloorDecibels else { return }
        let energies = bandEnergies(frame)
        let energySum = energies.reduce(0, +)
        guard DownlinkLevel.decibels(energy: energySum * energyScale) > Self.soundFloorDecibels else { return }
        soundFrameCount += 1
        // The bands' geometric mean energy over their plain mean: the nearer the two, the more even the bands.
        let bandCount = Double(energies.count)
        let flatness = exp(energies.reduce(0) { $0 + log($1) } / bandCount) / (energySum / bandCount)
        noiseFrameCount += flatness > Self.noiseFlatness ? 1 : 0
    }

    /// What came since the last report, nil when nothing did.
    public mutating func report() -> String? {
        guard !frameDecibels.isEmpty else { return nil }
        let sortedDecibels = frameDecibels.sorted()
        let tenthCount = sortedDecibels.count / 10
        let report = String(format: "Sound %@, last %d frames: the quietest tenth below %.0f dB, the loudest above %.0f dB, %d of %d frames with sound were noise.",
                            soundName, sortedDecibels.count, sortedDecibels[tenthCount], sortedDecibels[sortedDecibels.count - 1 - tenthCount],
                            noiseFrameCount, soundFrameCount)
        frameDecibels.removeAll(keepingCapacity: true)
        soundFrameCount = 0
        noiseFrameCount = 0
        return report
    }

    private func bandEnergies(_ frame: [Int16]) -> [Double] {
        let samples = zip(frame, window).map { Double($0) * $1 }
        return zip(cosines, sines).map { cosine, sine in
            var real = 0.0
            var imaginary = 0.0
            for index in samples.indices {
                real += samples[index] * cosine[index]
                imaginary += samples[index] * sine[index]
            }
            return real * real + imaginary * imaginary + 1e-9
        }
    }
}

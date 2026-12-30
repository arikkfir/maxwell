import XCTest
@testable import MaxwellAudio

final class EchoCancellerTests: XCTestCase {
    private let sampleRate = 16000
    private let frameSampleCount = 320

    // A room that returns the speakers 200 ms late, a little softer, with two reflections:
    // quieter and later than the echo the echo check measured on the HECATE and the DELL.
    private func echo(of played: [Int16], at index: Int) -> Double {
        let taps: [(delay: Int, gain: Double)] = [(3200, 0.5), (3280, 0.2), (3500, -0.1)]
        return taps.reduce(0) { sum, tap in
            index >= tap.delay ? sum + tap.gain * Double(played[index - tap.delay]) : sum
        }
    }

    private func noise(count: Int, amplitude: Double, seed: UInt64) -> [Int16] {
        var generator = SeededGenerator(state: seed)
        return (0..<count).map { _ in Int16(Double.random(in: -amplitude...amplitude, using: &generator)) }
    }

    func testTheFarEndsEchoIsRemovedOnceTheCancellerHasLearnedTheRoom() {
        let canceller = EchoCanceller(sampleRate: sampleRate, frameSampleCount: frameSampleCount)!
        let frameCount = 15 * sampleRate / frameSampleCount
        let played = noise(count: frameCount * frameSampleCount, amplitude: 8000, seed: 1)
        var meter = EchoMeter()
        for frameIndex in 0..<frameCount {
            let start = frameIndex * frameSampleCount
            let playedFrame = Array(played[start..<start + frameSampleCount])
            canceller.notePlayed(playedFrame)
            let microphoneFrame = (start..<start + frameSampleCount).map { Int16(clamping: Int(echo(of: played, at: $0))) }
            let sentFrame = canceller.cancel(microphoneFrame)
            // The last five seconds: by then the canceller has had ten to learn.
            if frameIndex >= frameCount - 5 * sampleRate / frameSampleCount {
                meter.add(played: playedFrame, microphone: microphoneFrame, sent: sentFrame)
            }
        }
        XCTAssertGreaterThan(meter.microphoneDecibels - meter.sentDecibels, 20, meter.description)
    }

    func testTheOwnersVoicePassesWhileTheFarEndIsSilent() {
        let canceller = EchoCanceller(sampleRate: sampleRate, frameSampleCount: frameSampleCount)!
        let frameCount = 3 * sampleRate / frameSampleCount
        let voice = noise(count: frameCount * frameSampleCount, amplitude: 8000, seed: 2)
        var voiceEnergy = 0.0
        var sentEnergy = 0.0
        for frameIndex in 0..<frameCount {
            let start = frameIndex * frameSampleCount
            canceller.notePlayed([Int16](repeating: 0, count: frameSampleCount))
            let microphoneFrame = Array(voice[start..<start + frameSampleCount])
            let sentFrame = canceller.cancel(microphoneFrame)
            voiceEnergy += microphoneFrame.reduce(0) { $0 + Double($1) * Double($1) }
            sentEnergy += sentFrame.reduce(0) { $0 + Double($1) * Double($1) }
        }
        XCTAssertGreaterThan(10 * log10(sentEnergy / voiceEnergy), -3)
    }
}

/// SeededGenerator makes the same noise on every run, so a failure can be run again.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        // SplitMix64.
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

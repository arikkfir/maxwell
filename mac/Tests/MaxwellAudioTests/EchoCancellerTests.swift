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

    // Speech as the canceller sees it: noise in syllables, some samples on and some off.
    private func syllables(count: Int, amplitude: Double, onCount: Int, offCount: Int, seed: UInt64) -> [Int16] {
        noise(count: count, amplitude: amplitude, seed: seed).enumerated().map { $0 % (onCount + offCount) < onCount ? $1 : 0 }
    }

    func testTheOwnersVoiceIsNotCutUpWhileTheFarEndTalksToo() {
        let canceller = EchoCanceller(sampleRate: sampleRate, frameSampleCount: frameSampleCount)!
        let frameCount = 20 * sampleRate / frameSampleCount
        let played = syllables(count: frameCount * frameSampleCount, amplitude: 8000, onCount: 4000, offCount: 1600, seed: 5)
        let voice = syllables(count: frameCount * frameSampleCount, amplitude: 4000, onCount: 3200, offCount: 2400, seed: 6)
        var spokenFrameCount = 0
        var cutFrameCount = 0
        for frameIndex in 0..<frameCount {
            let start = frameIndex * frameSampleCount
            canceller.notePlayed(Array(played[start..<start + frameSampleCount]))
            // The owner starts to talk after ten seconds, once the canceller has learned the room.
            let voiceFrame = frameIndex < frameCount / 2 ? [Int16](repeating: 0, count: frameSampleCount) : Array(voice[start..<start + frameSampleCount])
            let sentFrame = canceller.cancel(voiceFrame.indices.map { Int16(clamping: Int(voiceFrame[$0]) + Int(echo(of: played, at: start + $0))) })
            // A whole syllable is 200 ms. The canceller is about 8 ms late, so a syllable's first frame doesn't count.
            guard voiceFrame.first != 0, voiceFrame.last != 0, voice[start - 1] != 0 else { continue }
            let voiceEnergy = voiceFrame.reduce(0) { $0 + Double($1) * Double($1) }
            let sentEnergy = sentFrame.reduce(0) { $0 + Double($1) * Double($1) }
            spokenFrameCount += 1
            cutFrameCount += 10 * log10(max(sentEnergy, 1) / voiceEnergy) < -12 ? 1 : 0
        }
        XCTAssertGreaterThan(spokenFrameCount, 200)
        // With WebRTC's own settings half of them were cut.
        XCTAssertLessThan(Double(cutFrameCount) / Double(spokenFrameCount), 0.15)
    }
}

/// SeededGenerator makes the same noise on every run, so a failure can be run again.
struct SeededGenerator: RandomNumberGenerator {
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

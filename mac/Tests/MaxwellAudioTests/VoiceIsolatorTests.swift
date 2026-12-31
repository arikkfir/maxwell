import AVFoundation
import XCTest
@testable import MaxwellAudio

final class VoiceIsolatorTests: XCTestCase {
    private let sampleRate = 16000
    private let frameSampleCount = 320

    // The level of what comes out against what went in, in dB, over the second half: by then the unit has settled.
    private func isolatedDecibels(_ samples: [Int16]) throws -> Double {
        let isolator = try XCTUnwrap(VoiceIsolator(sampleRate: sampleRate, frameSampleCount: frameSampleCount))
        let frameCount = samples.count / frameSampleCount
        var energy = 0.0
        var isolatedEnergy = 0.0
        for frameIndex in 0..<frameCount {
            let start = frameIndex * frameSampleCount
            let frame = Array(samples[start..<start + frameSampleCount])
            let isolatedFrame = try XCTUnwrap(isolator.isolate(frame))
            XCTAssertEqual(isolatedFrame.count, frameSampleCount)
            if frameIndex >= frameCount / 2 {
                energy += frame.reduce(0) { $0 + Double($1) * Double($1) }
                isolatedEnergy += isolatedFrame.reduce(0) { $0 + Double($1) * Double($1) }
            }
        }
        return 10 * log10(max(isolatedEnergy, 1) / energy)
    }

    func testNoiseThatIsNoVoiceIsTakenOut() throws {
        var generator = SeededGenerator(state: 3)
        let noise = (0..<6 * sampleRate).map { _ in Int16.random(in: -2000...2000, using: &generator) }
        // The part of the microphone that is left as it was is 9 dB below the whole.
        XCTAssertLessThan(try isolatedDecibels(noise), -8)
    }

    func testAVoicePasses() throws {
        // Speech that macOS makes: a recording of someone would need their consent.
        let speechURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: speechURL) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", speechURL.path, "--data-format=LEI16@\(sampleRate)",
                         "The quick brown fox jumps over the lazy dog, and then it comes back to tell everyone at home about it."]
        try say.run()
        say.waitUntilExit()
        let file = try AVAudioFile(forReading: speechURL)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        let speech = (0..<Int(buffer.frameLength)).map { Int16(max(-32768, min(32767, samples[$0] * 32768))) }
        XCTAssertGreaterThan(speech.count, 3 * sampleRate)
        XCTAssertGreaterThan(try isolatedDecibels(speech), -6)
    }

    func testAFrameOfAnotherLengthIsRefused() throws {
        let isolator = try XCTUnwrap(VoiceIsolator(sampleRate: sampleRate, frameSampleCount: frameSampleCount))
        XCTAssertNil(isolator.isolate([1, 2, 3]))
    }
}

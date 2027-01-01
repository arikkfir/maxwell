import XCTest
@testable import MaxwellAudio

final class NoiseMeterTests: XCTestCase {
    private let frameSampleCount = 320

    // A voice's vowel: a pitch of 140 Hz and its overtones, each softer than the one before.
    private func vowelSample(at sampleIndex: Int) -> Double {
        (1...20).reduce(0.0) { $0 + 3000 / Double($1) * sin(2 * .pi * 140 * Double($1 * sampleIndex) / 16000) }
    }

    private func report(staticAmplitude: Double, vowelGain: Double) -> String? {
        var meter = NoiseMeter(soundName: "from the Pixel", frameSampleCount: frameSampleCount)
        // A fixed seed: the same static at every run.
        var randomState: UInt64 = 1
        for frameIndex in 0..<100 {
            meter.add((0..<frameSampleCount).map { sampleIndex in
                randomState = randomState &* 6364136223846793005 &+ 1442695040888963407
                let noise = Double(randomState >> 33) / Double(UInt64(1) << 31) * 2 - 1
                return Int16(staticAmplitude * noise + vowelGain * vowelSample(at: frameIndex * frameSampleCount + sampleIndex))
            })
        }
        return meter.report()
    }

    func testStaticIsNoise() {
        let report = report(staticAmplitude: 5000, vowelGain: 0)
        XCTAssertTrue(report!.hasSuffix("100 of 100 frames with sound were noise."), report!)
    }

    func testAVowelIsNoNoise() {
        let report = report(staticAmplitude: 0, vowelGain: 1)
        XCTAssertTrue(report!.hasSuffix("0 of 100 frames with sound were noise."), report!)
    }

    func testSilenceIsNoSound() {
        let report = report(staticAmplitude: 0, vowelGain: 0)
        XCTAssertTrue(report!.hasSuffix("0 of 0 frames with sound were noise."), report!)
    }

    func testAHumBelowTheBandsIsNoSound() {
        var meter = NoiseMeter(soundName: "of the microphone", frameSampleCount: frameSampleCount)
        // A microphone's constant offset, and mains hum.
        meter.add([Int16](repeating: 3000, count: frameSampleCount))
        meter.add((0..<frameSampleCount).map { Int16(3000 * sin(2 * .pi * 50 * Double($0) / 16000)) })
        let report = meter.report()
        XCTAssertTrue(report!.hasSuffix("0 of 0 frames with sound were noise."), report!)
    }

    func testAReportStartsOver() {
        var meter = NoiseMeter(soundName: "from the Pixel", frameSampleCount: frameSampleCount)
        XCTAssertNil(meter.report())
        meter.add([Int16](repeating: 0, count: frameSampleCount))
        XCTAssertNotNil(meter.report())
        XCTAssertNil(meter.report())
    }
}

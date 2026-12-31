import XCTest
@testable import MaxwellAudio

final class VoiceIsolatorTests: XCTestCase {
    private let sampleRate = 16000
    private let frameSampleCount = 320

    func testNoiseThatIsNoVoiceIsTakenOut() throws {
        let isolator = try XCTUnwrap(VoiceIsolator(sampleRate: sampleRate, frameSampleCount: frameSampleCount))
        let frameCount = 6 * sampleRate / frameSampleCount
        var noiseEnergy = 0.0
        var sentEnergy = 0.0
        for frameIndex in 0..<frameCount {
            let noiseFrame = (0..<frameSampleCount).map { _ in Int16.random(in: -2000...2000) }
            let sentFrame = try XCTUnwrap(isolator.isolate(noiseFrame))
            XCTAssertEqual(sentFrame.count, frameSampleCount)
            // The last three seconds: by then the unit has settled.
            if frameIndex >= frameCount / 2 {
                noiseEnergy += noiseFrame.reduce(0) { $0 + Double($1) * Double($1) }
                sentEnergy += sentFrame.reduce(0) { $0 + Double($1) * Double($1) }
            }
        }
        XCTAssertLessThan(10 * log10(max(sentEnergy, 1) / noiseEnergy), -10)
    }

    func testAFrameOfAnotherLengthIsRefused() throws {
        let isolator = try XCTUnwrap(VoiceIsolator(sampleRate: sampleRate, frameSampleCount: frameSampleCount))
        XCTAssertNil(isolator.isolate([1, 2, 3]))
    }
}

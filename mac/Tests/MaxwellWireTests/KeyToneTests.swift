import XCTest
@testable import MaxwellWire

final class KeyToneTests: XCTestCase {
    func testEachKeyHasItsStandardPair() {
        XCTAssertEqual(KeyTone.frequencies(forKey: "1")?.low, 697)
        XCTAssertEqual(KeyTone.frequencies(forKey: "1")?.high, 1209)
        XCTAssertEqual(KeyTone.frequencies(forKey: "5")?.low, 770)
        XCTAssertEqual(KeyTone.frequencies(forKey: "5")?.high, 1336)
        XCTAssertEqual(KeyTone.frequencies(forKey: "0")?.low, 941)
        XCTAssertEqual(KeyTone.frequencies(forKey: "0")?.high, 1336)
        XCTAssertEqual(KeyTone.frequencies(forKey: "#")?.low, 941)
        XCTAssertEqual(KeyTone.frequencies(forKey: "#")?.high, 1477)
        XCTAssertNil(KeyTone.frequencies(forKey: "a"))
    }

    func testSamplesAreAToneThenSilence() throws {
        let samples = try XCTUnwrap(KeyTone.samples(forKey: "7", sampleRate: 16000, toneMillis: 160, gapMillis: 80))
        XCTAssertEqual(samples.count, 16000 * 240 / 1000)
        XCTAssertTrue(samples[2560...].allSatisfy { $0 == 0 })
        XCTAssertNil(KeyTone.samples(forKey: "x", sampleRate: 16000, toneMillis: 160, gapMillis: 80))
    }

    func testTheToneCarriesItsTwoFrequenciesAndNotAnother() throws {
        let tone = try XCTUnwrap(KeyTone.samples(forKey: "7", sampleRate: 16000, toneMillis: 160, gapMillis: 0))
        // 852 Hz and 1209 Hz are key 7's pair; 1336 Hz belongs to the next column.
        XCTAssertGreaterThan(power(of: tone, at: 852, sampleRate: 16000), 100 * power(of: tone, at: 1336, sampleRate: 16000))
        XCTAssertGreaterThan(power(of: tone, at: 1209, sampleRate: 16000), 100 * power(of: tone, at: 1336, sampleRate: 16000))
    }

    // The Goertzel measure of one frequency's power in the samples, as a tone detector computes it.
    private func power(of samples: [Int16], at frequency: Double, sampleRate: Double) -> Double {
        let coefficient = 2 * cos(2 * .pi * frequency / sampleRate)
        var previous = 0.0
        var beforePrevious = 0.0
        for sample in samples {
            let current = Double(sample) + coefficient * previous - beforePrevious
            beforePrevious = previous
            previous = current
        }
        return previous * previous + beforePrevious * beforePrevious - coefficient * previous * beforePrevious
    }
}

import XCTest
@testable import MaxwellAudio

final class DownlinkLevelTests: XCTestCase {
    private let frameSampleCount = 320

    // A tone of amplitude (of full scale), which sounds like speech to the level: its RMS is amplitude / √2.
    private func toneFrame(amplitude: Double, frameIndex: Int) -> [Int16] {
        (0..<frameSampleCount).map { sampleIndex in
            let time = Double(frameIndex * frameSampleCount + sampleIndex) / 16000
            return Int16(amplitude * 32767 * sin(2 * .pi * 440 * time))
        }
    }

    private func levelAfter(seconds: Int, amplitude: Double, level: inout DownlinkLevel) -> Double {
        var lastFrame = [Int16]()
        for frameIndex in 0..<seconds * 50 {
            lastFrame = level.apply(toneFrame(amplitude: amplitude, frameIndex: frameIndex))
        }
        return DownlinkLevel.decibels(lastFrame)
    }

    func testAQuietCallerIsRaisedToTheLevelOfMedia() {
        var level = DownlinkLevel()
        // A caller at about -33 dB, as a phone's downlink often is.
        let playedDecibels = levelAfter(seconds: 3, amplitude: 0.032, level: &level)
        XCTAssertEqual(playedDecibels, DownlinkLevel.targetDecibels, accuracy: 1.5)
    }

    func testALoudCallerIsNotLowered() {
        var level = DownlinkLevel()
        let playedDecibels = levelAfter(seconds: 3, amplitude: 0.5, level: &level)
        XCTAssertEqual(playedDecibels, DownlinkLevel.decibels(toneFrame(amplitude: 0.5, frameIndex: 0)), accuracy: 0.5)
    }

    func testAWhisperIsRaisedByNoMoreThanTheLimit() {
        var level = DownlinkLevel()
        let quietFrame = toneFrame(amplitude: 0.001, frameIndex: 0)
        let playedDecibels = levelAfter(seconds: 3, amplitude: 0.001, level: &level)
        // -63 dB is under the speech floor, so it is never learned as speech, and keeps its level.
        XCTAssertEqual(playedDecibels, DownlinkLevel.decibels(quietFrame), accuracy: 0.5)
        var softLevel = DownlinkLevel()
        let softDecibels = levelAfter(seconds: 3, amplitude: 0.006, level: &softLevel)
        XCTAssertEqual(softDecibels - DownlinkLevel.decibels(toneFrame(amplitude: 0.006, frameIndex: 0)), DownlinkLevel.maxGainDecibels, accuracy: 0.5)
    }

    func testPausesDoNotMoveTheGain() {
        var level = DownlinkLevel()
        _ = levelAfter(seconds: 3, amplitude: 0.032, level: &level)
        for _ in 0..<5 * 50 {
            _ = level.apply([Int16](repeating: 0, count: frameSampleCount))
        }
        let frame = level.apply(toneFrame(amplitude: 0.032, frameIndex: 0))
        XCTAssertEqual(DownlinkLevel.decibels(frame), DownlinkLevel.targetDecibels, accuracy: 1.5)
    }

    func testPeaksAreRoundedOffNotClipped() {
        var level = DownlinkLevel()
        _ = levelAfter(seconds: 3, amplitude: 0.032, level: &level)
        // A shout after a quiet start: raised by the gain the quiet speech set, it would pass full scale.
        let frame = level.apply(toneFrame(amplitude: 0.4, frameIndex: 0))
        XCTAssertLessThan(frame.map { abs(Int($0)) }.max()!, 32767)
        XCTAssertGreaterThan(frame.map { abs(Int($0)) }.max()!, Int(0.75 * 32767))
    }

    func testSoftSyllablesDoNotRaiseTheLoudOnesPastFullScale() {
        var level = DownlinkLevel()
        // One loud frame in four, 20 dB above the rest: speech at about -21 dB.
        var playedFrames = [[Int16]]()
        for frameIndex in 0..<10 * 50 {
            playedFrames.append(level.apply(toneFrame(amplitude: frameIndex % 4 == 0 ? 0.25 : 0.025, frameIndex: frameIndex)))
        }
        let settledSamples = playedFrames.suffix(5 * 50).flatMap { $0 }
        XCTAssertEqual(DownlinkLevel.decibels(settledSamples), DownlinkLevel.targetDecibels, accuracy: 1.5)
        XCTAssertLessThan(settledSamples.map { abs(Int($0)) }.max()!, Int(0.75 * 32767))
    }

    func testTheReportSaysTheSpeechLevelAndTheGain() {
        var level = DownlinkLevel()
        _ = levelAfter(seconds: 3, amplitude: 0.032, level: &level)
        let report = level.report()
        XCTAssertNotNil(report)
        XCTAssertTrue(report!.contains("speech at -33 dB"), report!)
        XCTAssertNil(level.report())
    }
}

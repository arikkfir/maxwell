import XCTest
@testable import MaxwellAudio

final class UplinkVoiceTests: XCTestCase {
    private let frameSampleCount = 320
    private let speech = [Int16](repeating: 0, count: 320).indices.map { Int16($0 % 2 == 0 ? 4000 : -4000) }

    // Stands in for the isolation: what goes in comes out as it is, three frames later.
    private func delay() -> ([Int16]) -> [Int16]? {
        var waitingFrames = [[Int16]](repeating: [Int16](repeating: 0, count: frameSampleCount), count: 3)
        return { frame in
            waitingFrames.append(frame)
            return waitingFrames.removeFirst()
        }
    }

    private func voice(isolate: (([Int16]) -> [Int16]?)?, onIsolationFailed: @escaping () -> Void = {}) throws -> UplinkVoice {
        let echoCanceller = try XCTUnwrap(EchoCanceller(sampleRate: 16000, frameSampleCount: frameSampleCount))
        return UplinkVoice(echoCanceller: echoCanceller, isolate: isolate, onIsolationFailed: onIsolationFailed)
    }

    func testWhatIsSaidWhileMutedNeverGoesOut() throws {
        let voice = try voice(isolate: delay())
        let silence = [Int16](repeating: 0, count: frameSampleCount)
        for _ in 0..<50 {
            XCTAssertEqual(voice.sentFrame(for: speech, muted: true), silence)
        }
        // The first frames after the unmute are the ones the isolation still held.
        for _ in 0..<3 {
            XCTAssertEqual(voice.sentFrame(for: speech, muted: false), silence)
        }
        XCTAssertNotEqual(voice.sentFrame(for: speech, muted: false), silence)
    }

    func testTheReportCountsWhatTheIsolationCut() throws {
        let kept = try voice(isolate: delay())
        let cut = try voice(isolate: { [frameSampleCount] _ in [Int16](repeating: 0, count: frameSampleCount) })
        for _ in 0..<100 {
            _ = kept.sentFrame(for: speech, muted: false)
            _ = cut.sentFrame(for: speech, muted: false)
        }
        XCTAssertEqual(kept.isolationReport(), "Voice isolation: of 97 frames with sound it took over 12 dB out of 0.")
        XCTAssertEqual(cut.isolationReport(), "Voice isolation: of 97 frames with sound it took over 12 dB out of 97.")
        XCTAssertNil(kept.isolationReport())
    }

    func testAMuteIsNotCountedAsACut() throws {
        let voice = try voice(isolate: delay())
        for frameIndex in 0..<60 {
            _ = voice.sentFrame(for: speech, muted: (20..<40).contains(frameIndex))
        }
        XCTAssertEqual(voice.isolationReport(), "Voice isolation: of 37 frames with sound it took over 12 dB out of 0.")
    }

    func testAnIsolationThatFailsIsLeftOutAndTheVoiceGoesOn() throws {
        var isolatedFrameCount = 0
        var failureCount = 0
        let voice = try voice(isolate: { _ in
            isolatedFrameCount += 1
            return nil
        }, onIsolationFailed: { failureCount += 1 })
        for _ in 0..<20 {
            XCTAssertEqual(voice.sentFrame(for: speech, muted: false).count, frameSampleCount)
        }
        XCTAssertEqual(isolatedFrameCount, 1)
        XCTAssertEqual(failureCount, 1)
    }
}

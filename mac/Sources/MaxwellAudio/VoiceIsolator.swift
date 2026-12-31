import AVFoundation

/// VoiceIsolator keeps the owner's voice in the microphone's frames and takes out the room: the
/// echo that lingers after each word when the microphone is far from the mouth, and noise. It
/// runs Apple's voice isolation audio unit, which delays the voice by about 56 ms (KFIRS-1089).
/// AudioBridge passes it each frame after EchoCanceller, which must hear the raw microphone.
public final class VoiceIsolator {
    // The unit's delay and effect were measured at this rate. The engine converts to it and back.
    private static let isolationSampleRate = 48000.0
    // How much of what comes out is the isolated voice; the rest is the microphone as it was. The unit cuts
    // into words, most of all while the far end talks too, and the more it is given the more is gone (KFIRS-1102).
    private static let isolatedPercent: AudioUnitParameterValue = 65
    // Silence ahead of the voice, because converting the rate reads a little past the frame it returns.
    private static let headStartMillis = 5

    private let engine = AVAudioEngine()
    private let frameSampleCount: Int
    private let outputBuffer: AVAudioPCMBuffer
    // What the engine has yet to read. It reads during isolate alone, on the caller's thread.
    private var waitingSamples: [Float]

    /// An isolator for frames of frameSampleCount samples; nil when macOS refuses the audio unit.
    public init?(sampleRate: Int, frameSampleCount: Int) {
        guard let callFormat = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
              let isolationFormat = AVAudioFormat(standardFormatWithSampleRate: Self.isolationSampleRate, channels: 1),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: callFormat, frameCapacity: AVAudioFrameCount(frameSampleCount)) else { return nil }
        self.frameSampleCount = frameSampleCount
        self.outputBuffer = outputBuffer
        self.waitingSamples = [Float](repeating: 0, count: sampleRate * Self.headStartMillis / 1000)
        let isolationUnit = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        let source = AVAudioSourceNode(format: callFormat) { [weak self] _, _, sampleCount, audioBufferList in
            self?.read(Int(sampleCount), into: audioBufferList)
            return noErr
        }
        // This mixer converts to the unit's rate, and the main mixer back to the call's.
        let inputMixer = AVAudioMixerNode()
        guard AudioUnitSetParameter(isolationUnit.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent),
                                    kAudioUnitScope_Global, 0, Self.isolatedPercent, 0) == noErr else { return nil }
        do {
            try engine.enableManualRenderingMode(.offline, format: callFormat, maximumFrameCount: AVAudioFrameCount(frameSampleCount))
            engine.attach(source)
            engine.attach(inputMixer)
            engine.attach(isolationUnit)
            engine.connect(source, to: inputMixer, format: callFormat)
            engine.connect(inputMixer, to: isolationUnit, format: isolationFormat)
            engine.connect(isolationUnit, to: engine.mainMixerNode, format: isolationFormat)
            try engine.start()
        } catch {
            return nil
        }
    }

    deinit {
        engine.stop()
    }

    /// Returns the voice in the frame, later by the unit's delay; nil when the unit fails, or for a frame of another length.
    public func isolate(_ frame: [Int16]) -> [Int16]? {
        guard frame.count == frameSampleCount else { return nil }
        waitingSamples.append(contentsOf: frame.map { Float($0) / 32768 })
        guard let status = try? engine.renderOffline(AVAudioFrameCount(frameSampleCount), to: outputBuffer), status == .success,
              Int(outputBuffer.frameLength) == frameSampleCount, let outputSamples = outputBuffer.floatChannelData?[0] else { return nil }
        return (0..<frameSampleCount).map { Int16(max(-32768, min(32767, outputSamples[$0] * 32768))) }
    }

    private func read(_ sampleCount: Int, into audioBufferList: UnsafeMutablePointer<AudioBufferList>) {
        guard let samples = audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return }
        let readSampleCount = min(sampleCount, waitingSamples.count)
        for index in 0..<sampleCount {
            samples[index] = index < readSampleCount ? waitingSamples[index] : 0
        }
        waitingSamples.removeFirst(readSampleCount)
    }
}

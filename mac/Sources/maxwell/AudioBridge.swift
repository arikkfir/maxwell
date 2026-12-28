import AVFoundation

struct AudioBridgeError: Error, CustomStringConvertible {
    let description: String
}

/// AudioBridge is one call's audio on the Mac: it plays the far end's frames on the speakers
/// and turns the microphone into frames for the call. It runs both through Apple's voice
/// processing, so the far end does not hear itself echoed from the speakers. main creates one
/// per call, which keeps the microphone off between calls.
final class AudioBridge {
    // Frames waiting to play are delay the far end's voice arrives with, and a queue that filled
    // once stays full, so it is kept short: 80 ms.
    private static let queuedBufferLimit = 4

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let wireFormat: AVAudioFormat
    private let playFormat: AVAudioFormat
    private let frameByteCount: Int
    private let onUplinkFrame: (Data) -> Void
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var pendingUplinkBytes = Data()
    private var queuedBufferCount = 0
    private static let reportedFrameCount = 250
    private var playedFrameCount = 0
    private var droppedFrameCount = 0
    private var queuedBufferCountSum = 0
    private var microphoneBufferReported = false
    private var playerAttached = false
    private var tapInstalled = false

    init(sampleRate: Double, frameMillis: Int, onUplinkFrame: @escaping (Data) -> Void) throws {
        guard let wireFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let playFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw AudioBridgeError(description: "no audio format for \(sampleRate) Hz")
        }
        self.wireFormat = wireFormat
        self.playFormat = playFormat
        self.frameByteCount = Int(sampleRate) * frameMillis / 1000 * 2
        self.onUplinkFrame = onUplinkFrame
    }

    func start() throws {
        do {
            try startEngine(voiceProcessing: true)
        } catch {
            log("Echo cancellation is off: voice processing would not start with these audio devices (\(error)).")
            stop()
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            try startEngine(voiceProcessing: false)
        }
    }

    private func startEngine(voiceProcessing: Bool) throws {
        // The main mixer must exist before voice processing changes the output's format, or the
        // output unit fails to initialize (-10875).
        _ = engine.mainMixerNode
        if voiceProcessing {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            // Voice processing lowers everything else the Mac plays; keep that to the minimum.
            engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        engine.attach(player)
        playerAttached = true
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)

        let microphoneFormat = engine.inputNode.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: microphoneFormat, to: wireFormat) else {
            throw AudioBridgeError(description: "no converter from the microphone's format \(microphoneFormat)")
        }
        if microphoneFormat.channelCount > 1 {
            converter.channelMap = [0]
        }
        self.converter = converter
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: microphoneFormat) { [weak self] buffer, _ in
            self?.capture(buffer)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        player.play()
        log("Audio running: microphone \(Int(microphoneFormat.sampleRate)) Hz, \(microphoneFormat.channelCount) channel(s).")
    }

    func stop() {
        // Only what a start reached: undoing a step that never ran raises an exception Swift cannot catch.
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if playerAttached {
            player.stop()
            playerAttached = false
        }
        engine.stop()
    }

    /// Plays one frame of the far end. Frames that pile up are dropped: late audio is worse than a gap.
    func play(_ frame: Data) {
        let sampleCount = frame.count / 2
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let samples = buffer.floatChannelData?[0] else { return }
        lock.lock()
        let queueFull = queuedBufferCount >= Self.queuedBufferLimit
        queuedBufferCountSum += queuedBufferCount
        playedFrameCount += 1
        droppedFrameCount += queueFull ? 1 : 0
        if !queueFull {
            queuedBufferCount += 1
        }
        // What the delay of the far end's voice is made of, every five seconds of a call.
        let report = playedFrameCount == Self.reportedFrameCount
            ? "Downlink, last \(playedFrameCount) frames: \(droppedFrameCount) dropped, \(queuedBufferCountSum * 20 / playedFrameCount) ms waited to play on average."
            : nil
        if report != nil {
            playedFrameCount = 0
            droppedFrameCount = 0
            queuedBufferCountSum = 0
        }
        lock.unlock()
        if let report {
            log(report)
        }
        if queueFull {
            return
        }
        frame.withUnsafeBytes { bytes in
            let wireSamples = bytes.bindMemory(to: Int16.self)
            for index in 0..<sampleCount {
                samples[index] = Float(Int16(littleEndian: wireSamples[index])) / 32768
            }
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedBufferCount -= 1
            self.lock.unlock()
        }
    }

    private func capture(_ microphoneBuffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        if !microphoneBufferReported {
            microphoneBufferReported = true
            let millis = Int(Double(microphoneBuffer.frameLength) / microphoneBuffer.format.sampleRate * 1000)
            log("The microphone delivers \(millis) ms at a time.")
        }
        let rateRatio = wireFormat.sampleRate / microphoneBuffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(microphoneBuffer.frameLength) * rateRatio) + 32
        guard let wireBuffer = AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: capacity) else { return }
        var microphoneBufferGiven = false
        var conversionError: NSError?
        converter.convert(to: wireBuffer, error: &conversionError) { _, inputStatus in
            if microphoneBufferGiven {
                inputStatus.pointee = .noDataNow
                return nil
            }
            microphoneBufferGiven = true
            inputStatus.pointee = .haveData
            return microphoneBuffer
        }
        guard conversionError == nil, wireBuffer.frameLength > 0, let samples = wireBuffer.int16ChannelData?[0] else { return }
        pendingUplinkBytes.append(UnsafeBufferPointer(start: samples, count: Int(wireBuffer.frameLength)))
        while pendingUplinkBytes.count >= frameByteCount {
            onUplinkFrame(pendingUplinkBytes.prefix(frameByteCount))
            pendingUplinkBytes.removeFirst(frameByteCount)
        }
    }
}

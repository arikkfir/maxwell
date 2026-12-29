import AVFoundation
import CoreAudio
import MaxwellAudio
import MaxwellExceptions
import MaxwellWire

struct AudioBridgeError: Error, CustomStringConvertible {
    let description: String
}

/// AudioBridge is one call's audio on the Mac: it plays the far end's frames on the speakers
/// and turns the microphone into frames for the call. It runs both through Apple's voice
/// processing, and the microphone then through Maxwell's own echo canceller, so the far end does
/// not hear itself echoed from the speakers. main creates one per call, which keeps the
/// microphone off between calls.
final class AudioBridge {
    // Frames waiting to play are delay the far end's voice arrives with, so the queue is kept
    // short, yet long enough for the bursts that Wi-Fi delivers them in: 160 ms.
    private static let queuedBufferLimit = 8

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let wireFormat: AVAudioFormat
    private let playFormat: AVAudioFormat
    private let frameByteCount: Int
    private let frameMillis: Int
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
    private let captureQueue = DispatchQueue(label: "maxwell.capture")
    // Set before the engine starts, nil while echo cancelling is off.
    private var echoCanceller: EchoCanceller?
    // Read and written on the capture queue.
    private var microphoneMuted = false
    private var sentFrameCount = 0

    init(sampleRate: Double, frameMillis: Int, onUplinkFrame: @escaping (Data) -> Void) throws {
        guard let wireFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let playFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw AudioBridgeError(description: "no audio format for \(sampleRate) Hz")
        }
        self.wireFormat = wireFormat
        self.playFormat = playFormat
        self.frameByteCount = Int(sampleRate) * frameMillis / 1000 * 2
        self.frameMillis = frameMillis
        self.onUplinkFrame = onUplinkFrame
    }

    /// The names of the Mac's default output and input devices, for the log line of a start that failed.
    static func defaultDeviceNames() -> (output: String, input: String) {
        func name(_ selector: AudioObjectPropertySelector) -> String {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var deviceID = AudioDeviceID(0)
            var byteCount = UInt32(MemoryLayout<AudioDeviceID>.size)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &byteCount, &deviceID) == noErr else { return "unknown" }
            address.mSelector = kAudioObjectPropertyName
            var deviceName: Unmanaged<CFString>?
            byteCount = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &byteCount, &deviceName) == noErr, let deviceName else { return "unknown" }
            return deviceName.takeRetainedValue() as String
        }
        return (name(kAudioHardwarePropertyDefaultOutputDevice), name(kAudioHardwarePropertyDefaultInputDevice))
    }

    /// Starts the call's audio. wanted says whether the call still waits for it, and is asked before the second try.
    func start(wanted: () -> Bool) throws {
        // Echo cancelling may be what delays the far end's voice; this runs a call without it, to compare.
        if ProcessInfo.processInfo.environment["MAXWELL_ECHO_CANCELLING"] == "off" {
            log("Echo cancellation is off, as MAXWELL_ECHO_CANCELLING asks.")
            try startEngine(voiceProcessing: false)
            return
        }
        // Apple's canceller leaves an echo when the output adds delay it does not report, as speakers behind a monitor do.
        echoCanceller = EchoCanceller(sampleRate: Int(wireFormat.sampleRate), frameSampleCount: frameByteCount / 2)
        do {
            try startEngine(voiceProcessing: true)
        } catch {
            stop()
            guard wanted() else {
                throw AudioBridgeError(description: "given up after voice processing would not start (\(error))")
            }
            log("Apple's voice processing is off: it would not start with these audio devices (\(error)). Maxwell's own echo canceller still runs.")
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
        guard let voiceFormat = AVAudioFormat(standardFormatWithSampleRate: microphoneFormat.sampleRate, channels: 1),
              let converter = AVAudioConverter(from: voiceFormat, to: wireFormat) else {
            throw AudioBridgeError(description: "no converter from the microphone's format \(microphoneFormat)")
        }
        self.converter = converter
        // A sink node, not a tap: a tap hands the microphone over 100 ms at a time, which the far
        // end hears as delay. The sink gets each few milliseconds as the hardware delivers them.
        let sampleStride = microphoneFormat.isInterleaved ? Int(microphoneFormat.channelCount) : 1
        let sinkNode = AVAudioSinkNode { [weak self] _, frameCount, audioBufferList in
            // The first channel is the voice, after echo cancelling when that is on.
            guard let self, let samples = audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let voiceSamples = (0..<Int(frameCount)).map { samples[$0 * sampleStride] }
            self.captureQueue.async { self.capture(voiceSamples, format: voiceFormat) }
            return noErr
        }
        engine.attach(sinkNode)
        engine.connect(engine.inputNode, to: sinkNode, format: microphoneFormat)
        engine.prepare()
        try engine.start()
        // An engine that stopped again by now, as after a change of audio devices, makes the player raise.
        if let exception = MXWCaughtException({ self.player.play() }) {
            throw AudioBridgeError(description: "the player would not start: \(exception.name.rawValue), \(exception.reason ?? "no reason given"), engine running \(engine.isRunning)")
        }
        log("Audio running: microphone \(Int(microphoneFormat.sampleRate)) Hz, \(microphoneFormat.channelCount) channel(s).")
        // Delay that macOS and the audio devices add by themselves, which no queue of Maxwell's can shorten.
        log("The Mac's own delay: \(Int(engine.outputNode.presentationLatency * 1000)) ms to the speakers, \(Int(engine.inputNode.presentationLatency * 1000)) ms from the microphone.")
        logOutputDevice()
    }

    // What the output device says of itself: a wireless or slow device delays the far end's voice by more than Maxwell does.
    private func logOutputDevice() {
        let deviceID = engine.outputNode.auAudioUnit.deviceID
        func number(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> UInt32 {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var value: UInt32 = 0
            var byteCount = UInt32(MemoryLayout<UInt32>.size)
            // A device that does not answer a property counts as 0: the line is a diagnosis, not a decision.
            _ = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &byteCount, &value)
            return value
        }
        var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var sampleRate: Float64 = 0
        var rateByteCount = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(deviceID, &rateAddress, 0, nil, &rateByteCount, &sampleRate)
        let transportType = number(kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal)
        let transport = transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE
            ? "Bluetooth" : transportType == kAudioDeviceTransportTypeUSB ? "USB"
            : transportType == kAudioDeviceTransportTypeBuiltIn ? "built in"
            : transportType == kAudioDeviceTransportTypeAggregate ? "aggregate" : "other (\(transportType))"
        let sampleCount = number(kAudioDevicePropertyLatency) + number(kAudioDevicePropertySafetyOffset) + number(kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal)
        let millis = sampleRate > 0 ? Int(Double(sampleCount) * 1000 / sampleRate) : -1
        log("Output device: \(transport), \(Int(sampleRate)) Hz, \(millis) ms of its own delay (latency \(number(kAudioDevicePropertyLatency)), safety offset \(number(kAudioDevicePropertySafetyOffset)), buffer \(number(kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal)) samples).")
    }

    func stop() {
        // Only what a start reached: undoing a step that never ran raises an exception Swift cannot catch.
        if playerAttached {
            player.stop()
            playerAttached = false
        }
        engine.stop()
    }

    /// Keeps the microphone out of the call, or lets it in again. Muted, the frames carry silence.
    func setMicrophoneMuted(_ microphoneMuted: Bool) {
        captureQueue.async {
            self.microphoneMuted = microphoneMuted
            self.pendingUplinkBytes.removeAll()
        }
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
            ? "Downlink, last \(playedFrameCount) frames: \(droppedFrameCount) dropped, \(queuedBufferCountSum * frameMillis / playedFrameCount) ms waited to play on average."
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
        let wireSamples = frame.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Int16(littleEndian: $0) }
        }
        for index in 0..<sampleCount {
            samples[index] = Float(wireSamples[index]) / 32768
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            // The canceller learns the frame as it plays, which the output's clock paces, as it does the microphone.
            self.echoCanceller?.notePlayed(wireSamples)
            self.lock.lock()
            self.queuedBufferCount -= 1
            self.lock.unlock()
        }
    }

    // Runs on the capture queue, one call for each delivery of the microphone.
    private func capture(_ voiceSamples: [Float], format: AVAudioFormat) {
        guard let converter, !voiceSamples.isEmpty,
              let microphoneBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(voiceSamples.count)),
              let bufferSamples = microphoneBuffer.floatChannelData?[0] else { return }
        // The echo canceller hears the microphone while it is muted too, and what it returns is not sent.
        if microphoneMuted && echoCanceller == nil {
            bufferSamples.update(repeating: 0, count: voiceSamples.count)
        } else {
            voiceSamples.withUnsafeBufferPointer { bufferSamples.update(from: $0.baseAddress!, count: voiceSamples.count) }
        }
        microphoneBuffer.frameLength = AVAudioFrameCount(voiceSamples.count)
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
            sendUplinkFrame(pendingUplinkBytes.prefix(frameByteCount))
            pendingUplinkBytes.removeFirst(frameByteCount)
        }
    }

    // Runs on the capture queue: takes the echo out of one frame and sends it.
    private func sendUplinkFrame(_ frame: Data) {
        guard let echoCanceller else {
            onUplinkFrame(frame)
            return
        }
        let microphoneSamples = frame.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Int16(littleEndian: $0) }
        }
        // Every frame goes through the canceller, muted or not: one it missed would leave what it
        // learned out of step with what the speakers played, and the echo would return at each unmute.
        let sentSamples = echoCanceller.cancel(microphoneSamples, measured: !microphoneMuted).map { $0.littleEndian }
        onUplinkFrame(microphoneMuted ? Data(count: frame.count) : sentSamples.withUnsafeBufferPointer { Data(buffer: $0) })
        sentFrameCount += 1
        // How much of the far end goes back into the call, every five seconds of it.
        if sentFrameCount == Self.reportedFrameCount {
            sentFrameCount = 0
            if let report = echoCanceller.report() {
                log(report)
            }
        }
    }
}

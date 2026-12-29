// echo-check: plays a voice through the Mac's selected speakers and records the selected
// microphone twice, once through Apple's voice processing and once raw, so that echo cancellers
// can be compared offline on the same room, speakers and microphone. See README.md.
import AVFoundation
import CoreAudio
import Foundation

let sampleRate = 16000.0
let leadInSeconds = 3.0
let speechSeconds = 25.0
let outputDirectory = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "echo-check-results")

let text = """
    Hello, this is a test of the echo on this Mac. Please stay quiet while it plays. \
    The quick brown fox jumps over the lazy dog, and then it runs back across the field. \
    One, two, three, four, five, six, seven, eight, nine, ten. \
    Calls through the Mac should never let the other person hear their own voice. \
    This recording lasts about twenty five seconds, and it will play twice. \
    Thank you for waiting, this is nearly the end of the recording, almost done now.
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("echo-check: \(message)\n".utf8))
    exit(1)
}

func defaultDeviceName(_ selector: AudioObjectPropertySelector) -> String {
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

/// The voice, at 16 kHz mono, made with macOS's own speech synthesizer.
func makeSpeech() -> AVAudioPCMBuffer {
    let speechURL = outputDirectory.appendingPathComponent("played.wav")
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-o", speechURL.path, "--file-format=WAVE", "--data-format=LEF32@16000", text]
    do { try say.run() } catch { fail("could not run say: \(error)") }
    say.waitUntilExit()
    guard say.terminationStatus == 0,
          let file = try? AVAudioFile(forReading: speechURL),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buffer)) != nil else { fail("could not make the voice with say") }
    return buffer
}

/// Plays the voice after a silent lead-in and records the microphone's first channel, at 16 kHz.
func record(voiceProcessing: Bool, speech: AVAudioPCMBuffer, name: String) {
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    _ = engine.mainMixerNode
    if voiceProcessing {
        do { try engine.inputNode.setVoiceProcessingEnabled(true) } catch { fail("voice processing would not start: \(error)") }
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
    }
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: speech.format)
    let microphoneFormat = engine.inputNode.outputFormat(forBus: 0)
    guard let monoFormat = AVAudioFormat(standardFormatWithSampleRate: microphoneFormat.sampleRate, channels: 1),
          let wireFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
          let converter = AVAudioConverter(from: monoFormat, to: wireFormat) else { fail("no converter from \(microphoneFormat)") }
    let lock = NSLock()
    var recorded = [Float]()
    let stride = microphoneFormat.isInterleaved ? Int(microphoneFormat.channelCount) : 1
    let sink = AVAudioSinkNode { _, frameCount, bufferList in
        guard let samples = bufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        let firstChannel = (0..<Int(frameCount)).map { samples[$0 * stride] }
        lock.lock()
        recorded.append(contentsOf: firstChannel)
        lock.unlock()
        return noErr
    }
    engine.attach(sink)
    engine.connect(engine.inputNode, to: sink, format: microphoneFormat)
    engine.prepare()
    do { try engine.start() } catch { fail("the audio would not start: \(error)") }
    print("Recording \(name): \(Int(leadInSeconds)) s of silence, then the voice. Stay quiet.")
    Thread.sleep(forTimeInterval: leadInSeconds)
    player.scheduleBuffer(speech, completionHandler: nil)
    player.play()
    Thread.sleep(forTimeInterval: speechSeconds + 1)
    engine.stop()
    lock.lock()
    let samples = recorded
    lock.unlock()

    // From the microphone's rate to 16 kHz, then to a file.
    guard let input = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(samples.count)),
          let output = AVAudioPCMBuffer(pcmFormat: wireFormat, frameCapacity: AVAudioFrameCount(Double(samples.count) * sampleRate / microphoneFormat.sampleRate) + 1024) else {
        fail("no buffer for \(samples.count) samples")
    }
    samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    input.frameLength = AVAudioFrameCount(samples.count)
    var given = false
    var conversionError: NSError?
    converter.convert(to: output, error: &conversionError) { _, status in
        if given {
            status.pointee = .endOfStream
            return nil
        }
        given = true
        status.pointee = .haveData
        return input
    }
    if let conversionError { fail("could not convert the recording: \(conversionError)") }
    let url = outputDirectory.appendingPathComponent("\(name).wav")
    do {
        let file = try AVAudioFile(forWriting: url, settings: wireFormat.settings)
        try file.write(from: output)
    } catch { fail("could not write \(url.path): \(error)") }
    print("Wrote \(url.path), microphone at \(Int(microphoneFormat.sampleRate)) Hz with \(microphoneFormat.channelCount) channel(s).")
}

try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
let devices = "Output: \(defaultDeviceName(kAudioHardwarePropertyDefaultOutputDevice))\nInput: \(defaultDeviceName(kAudioHardwarePropertyDefaultInputDevice))\n"
print(devices, terminator: "")
try? Data(devices.utf8).write(to: outputDirectory.appendingPathComponent("devices.txt"))
let speech = makeSpeech()
record(voiceProcessing: true, speech: speech, name: "apple")
record(voiceProcessing: false, speech: speech, name: "raw")
print("Done. Send the folder \(outputDirectory.path) back.")

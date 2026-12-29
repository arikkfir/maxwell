import AppKit
import CoreAudio

/// MediaPause stops the Mac's music or video for a call and starts it again afterwards, so its
/// owner need not reach for the player before answering. It asks macOS whether a player plays,
/// and presses the keyboard's play/pause key as a person would, because macOS gives an app no
/// other way to pause a player it does not know. The key is a toggle, so it is pressed only
/// when macOS says that something plays: unsure, MediaPause leaves the player alone. The app's
/// start-up code tells it on the main thread when a call begins and ends.
final class MediaPause {
    // The key's code in a system-defined event, NX_KEYTYPE_PLAY.
    private static let playPauseKeyCode = 16

    private var pausedForCall = false
    // The bundle ID of the player that played when Maxwell pressed the key for the call.
    private var pausedPlayerID = ""

    /// When Maxwell last pressed the key. macOS counts that press as input, so whoever asks how
    /// long ago the owner touched the Mac must leave it out. Read on the main thread.
    private(set) static var lastKeyPressUptimeSeconds: TimeInterval?

    /// Whether the phone rings or has a call. Setting it to what it already is changes nothing.
    var callInProgress = false {
        didSet {
            guard callInProgress != oldValue else { return }
            if callInProgress {
                pauseIfPlaying()
            } else {
                resumeIfPaused()
            }
        }
    }

    /// Asks macOS once for the right to press keys, which System Settings lists under
    /// Accessibility. Without it calls go on as before, over whatever plays.
    static func requestKeyAccess() {
        if !CGPreflightPostEventAccess() && !CGRequestPostEventAccess() {
            log("Maxwell may not press keys yet, so it will not pause music for a call. Allow it in System Settings, Privacy & Security, Device Control and Data Access (Accessibility before macOS 27).")
        }
    }

    private func pauseIfPlaying() {
        guard let playingProcessIDs = Self.playingProcessIDs() else {
            log("Could not ask the Mac whether something plays: leaving it alone for this call.")
            return
        }
        // A browser keeps its output running under a paused video, so sound alone is no proof.
        guard !playingProcessIDs.isEmpty else { return }
        guard let nowPlaying = Self.nowPlaying() else {
            log("The Mac would not say whether a player plays: leaving it alone for this call.")
            return
        }
        guard nowPlaying.plays else { return }
        guard CGPreflightPostEventAccess() else {
            log("Something plays on the Mac, but Maxwell may not press keys: it plays on under the call.")
            return
        }
        Self.pressPlayPauseKey()
        pausedForCall = true
        pausedPlayerID = nowPlaying.playerID
        log("Paused what played on the Mac for the call.")
    }

    private func resumeIfPaused() {
        guard pausedForCall else { return }
        pausedForCall = false
        guard let nowPlaying = Self.nowPlaying(), CGPreflightPostEventAccess() else {
            log("Left the Mac's player alone after the call: the Mac would not say whether it plays.")
            return
        }
        // The key goes to the player macOS shows now: another one would be started, not resumed.
        guard nowPlaying.playerID == pausedPlayerID else {
            log("Left the Mac's player alone after the call: what Maxwell paused is no longer the Mac's player.")
            return
        }
        // A player that plays was started again by hand: a second press would stop it.
        guard !nowPlaying.plays else {
            log("Left the Mac's player alone after the call: it plays already.")
            return
        }
        Self.pressPlayPauseKey()
        log("Resumed what Maxwell paused for the call.")
    }

    // Prints true or false, a space, and the player's bundle ID, which is empty when macOS shows
    // no player. Fails when macOS no longer has the class.
    private static let nowPlayingScript = #"$.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/MediaRemote.framework").load;var c=$.NSClassFromString("MRNowPlayingRequest");if(c.isNil())throw 1;var p=c.localNowPlayingPlayerPath,k=p.isNil()?p:p.client,b=k.isNil()?"":ObjC.unwrap(k.bundleIdentifier)||"";(b?ObjC.unwrap(c.localIsPlaying):false)+" "+b"#
    // The answer takes 40 ms on the owner's Mac, and the main thread waits for it.
    private static let nowPlayingTimeoutSeconds = 1.0

    /// The player that macOS shows as Now Playing and whether it plays, or nil when macOS will
    /// not say. macOS has no public call for this, and answers only its own programs, so osascript asks.
    private static func nowPlaying() -> (plays: Bool, playerID: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", nowPlayingScript]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + nowPlayingTimeoutSeconds, execute: timeout)
        defer { timeout.cancel() }
        let answer = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        process.waitUntilExit()
        let answerParts = answer.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard process.terminationStatus == 0, answerParts.count == 2, let plays = Bool(String(answerParts[0])) else { return nil }
        return (plays, String(answerParts[1]))
    }

    /// The programs other than Maxwell that send sound to an output now, or nil when CoreAudio will not say.
    private static func playingProcessIDs() -> Set<pid_t>? {
        let systemObjectID = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var byteCount: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObjectID, &address, 0, nil, &byteCount) == noErr else { return nil }
        var processObjectIDs = [AudioObjectID](repeating: 0, count: Int(byteCount) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(systemObjectID, &address, 0, nil, &byteCount, &processObjectIDs) == noErr else { return nil }
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        return Set(processObjectIDs.prefix(Int(byteCount) / MemoryLayout<AudioObjectID>.size).compactMap { processObjectID in
            // A program that left between the two questions answers neither, and plays nothing.
            guard property(kAudioProcessPropertyIsRunningOutput, of: processObjectID, initialValue: UInt32(0)) == 1 else { return nil }
            return property(kAudioProcessPropertyPID, of: processObjectID, initialValue: pid_t(0)).flatMap { $0 == ownProcessID ? nil : $0 }
        })
    }

    private static func property<Value: BitwiseCopyable>(_ selector: AudioObjectPropertySelector, of objectID: AudioObjectID, initialValue: Value) -> Value? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = initialValue
        var byteCount = UInt32(MemoryLayout<Value>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value) == noErr else { return nil }
        return value
    }

    private static func pressPlayPauseKey() {
        lastKeyPressUptimeSeconds = ProcessInfo.processInfo.systemUptime
        for (keyFlags, keyState) in [(0xa00, 0xa), (0xb00, 0xb)] {
            NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(keyFlags)),
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                data1: (playPauseKeyCode << 16) | (keyState << 8), data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

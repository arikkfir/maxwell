import AppKit

/// RingSound is the Mac's ring for a call on the phone: a system sound through the selected
/// output, again and again until told to stop. Without it the banner is silent and the owner
/// hears the call only from the Pixel. MenuBar starts and stops it on the main thread.
final class RingSound: NSObject {
    private static let soundName = "Glass"
    private static let repeatIntervalSeconds = 2.0

    private var repeatTimer: Timer?
    private var sound: NSSound?

    /// Whether the Mac rings now. Setting it to what it already is changes nothing, so the ring
    /// keeps its rhythm while the banner is redrawn.
    var ringing = false {
        didSet {
            guard ringing != oldValue else { return }
            if ringing {
                play()
                // The timer holds this object until the ringing stops, which every call's end brings.
                let repeatTimer = Timer(timeInterval: Self.repeatIntervalSeconds, target: self, selector: #selector(play), userInfo: nil, repeats: true)
                RunLoop.main.add(repeatTimer, forMode: .common)
                self.repeatTimer = repeatTimer
            } else {
                repeatTimer?.invalidate()
                repeatTimer = nil
                sound?.stop()
                sound = nil
            }
        }
    }

    @objc private func play() {
        sound?.stop()
        sound = NSSound(named: Self.soundName)
        if sound?.play() != true {
            log("Could not play the ring sound \(Self.soundName).")
        }
    }
}

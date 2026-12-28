import Foundation

/// KeyTone makes the sound of a telephone key: the pair of tones that automated lines listen
/// for when they say "press 1". Maxwell plays it into the call in place of the microphone,
/// since nothing on the Pixel lets the agent press the call's own keypad. It is apart from
/// the audio code so that tests can check the tones.
public enum KeyTone {
    public static let keys = "123456789*0#"
    private static let rowFrequencies = [697.0, 770.0, 852.0, 941.0]
    private static let columnFrequencies = [1209.0, 1336.0, 1477.0]
    // Each tone at a third of full scale, so that their sum stays well clear of clipping.
    private static let amplitude = 0.3

    /// The two frequencies of a key, low then high, or nil for a character that is not a key.
    public static func frequencies(forKey key: Character) -> (low: Double, high: Double)? {
        guard let keyIndex = keys.firstIndex(of: key) else { return nil }
        let position = keys.distance(from: keys.startIndex, to: keyIndex)
        return (rowFrequencies[position / 3], columnFrequencies[position % 3])
    }

    /// The key's tone as 16-bit samples: toneMillis of sound, then gapMillis of silence, which
    /// separates it from the next key.
    public static func samples(forKey key: Character, sampleRate: Int, toneMillis: Int, gapMillis: Int) -> [Int16]? {
        guard let (low, high) = frequencies(forKey: key) else { return nil }
        let toneSampleCount = sampleRate * toneMillis / 1000
        let tone = (0..<toneSampleCount).map { index -> Int16 in
            let time = Double(index) / Double(sampleRate)
            let value = amplitude * (sin(2 * .pi * low * time) + sin(2 * .pi * high * time))
            return Int16(value * Double(Int16.max))
        }
        return tone + [Int16](repeating: 0, count: sampleRate * gapMillis / 1000)
    }
}

/// PhoneCall is one of the calls the phone has at a moment, as Maxwell's companion app on the
/// Pixel describes it. The phone's call state says only that it rings or has a call. With two
/// calls, the Mac needs each of them to offer holding, swapping and merging. The agent passes
/// the app's text on as it is, and the menu bar shows what it parses to.
public struct PhoneCall: Equatable {
    public enum State: Character {
        case ringing = "r"
        case active = "a"
        case held = "h"
        case dialling = "d"
    }

    public let state: State
    public let isConference: Bool
    /// Whether the phone can take another of its calls into a conference with this one.
    public let isMergeable: Bool
    /// The other party's number, or empty for a conference and for a caller who withheld it.
    public let number: String

    public init(state: State, isConference: Bool = false, isMergeable: Bool = false, number: String = "") {
        self.state = state
        self.isConference = isConference
        self.isMergeable = isMergeable
        self.number = number
    }

    /// The calls that the app's text describes: an entry for each, `;` between them, each a
    /// state's letter, `c` for a conference, `m` for a mergeable call, `:` and the number. An
    /// entry that does not read so is left out.
    public static func calls(describedBy text: String) -> [PhoneCall] {
        text.split(separator: ";").compactMap { entry in
            let parts = entry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let stateLetter = parts[0].first, let state = State(rawValue: stateLetter) else { return nil }
            let marks = parts[0].dropFirst()
            return PhoneCall(state: state, isConference: marks.contains("c"), isMergeable: marks.contains("m"), number: String(parts[1]))
        }
    }
}

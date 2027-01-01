/// CallsLeftToPhone decides which calls Maxwell stays out of, once the owner turned incoming calls
/// off on the Mac: a call that rings while the phone is idle, until it ends or the owner brings it
/// to the Mac. Calls dialled by the owner are never left out. The menu bar feeds it the phone's
/// call states, and it is apart from it so that tests can check each case.
public struct CallsLeftToPhone {
    /// Whether the Mac takes incoming calls: the menu's switch.
    public private(set) var incomingCallsTaken: Bool
    /// Whether the call that rings or goes on is the phone's alone.
    public private(set) var callLeft = false
    private var callState = Wire.CallState.idle
    private var ringsAlone = false

    public init(incomingCallsTaken: Bool) {
        self.incomingCallsTaken = incomingCallsTaken
    }

    /// Follows a call state that the phone reported, and says whether the phone must now be told to keep the call.
    public mutating func note(_ newCallState: Wire.CallState) -> Bool {
        let previousCallState = callState
        callState = newCallState
        switch newCallState {
        case .idle:
            callLeft = false
            ringsAlone = false
            return false
        case .ringing:
            guard previousCallState == .idle else { return false }
            ringsAlone = true
            callLeft = !incomingCallsTaken
            return callLeft
        case .active:
            ringsAlone = false
            // A call already left to the phone, first seen on a new connection: the phone's agent forgot it with the old one.
            return callLeft && previousCallState == .idle
        }
    }

    /// The connection to the phone was lost, and with it what its calls do. A call left to the phone stays so.
    public mutating func noteDisconnected() {
        callState = .idle
        ringsAlone = false
    }

    /// The owner brings the call to the Mac.
    public mutating func noteMovedToMac() {
        callLeft = false
    }

    /// Turns the switch, and says whether the phone must now be told to keep a call. Off, it takes the
    /// call that rings off the Mac too. On, it holds from the next call.
    public mutating func setIncomingCallsTaken(_ taken: Bool) -> Bool {
        incomingCallsTaken = taken
        guard !taken, ringsAlone, !callLeft else { return false }
        callLeft = true
        return true
    }
}

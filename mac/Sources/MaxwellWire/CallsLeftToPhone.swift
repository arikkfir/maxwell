/// CallsLeftToPhone decides which calls Maxwell stays out of, once the owner turned incoming calls
/// off on the Mac: a call that rings while the phone is idle, until it ends or the owner brings it
/// to the Mac. Calls dialled by the owner are never left out. The menu bar feeds it the phone's
/// call states, and it is apart from it so that tests can check each case.
public struct CallsLeftToPhone {
    /// Whether the Mac takes incoming calls: the menu's switch.
    public private(set) var incomingCallsTaken: Bool
    /// Whether the call that rings or goes on is the phone's alone.
    public private(set) var callLeft = false
    // Whether it is known to belong on the Mac too, which a new connection must not undo.
    private var callTaken = false
    private var ringsAlone = false
    private var moveAsked = false
    // The last state reported on this connection, nil before the first.
    private var callState: Wire.CallState?

    public init(incomingCallsTaken: Bool) {
        self.incomingCallsTaken = incomingCallsTaken
    }

    /// Follows a call state that the phone reported, and says whether the phone must now be told to keep the call.
    public mutating func note(_ newCallState: Wire.CallState) -> Bool {
        let previousCallState = callState
        callState = newCallState
        ringsAlone = newCallState == .ringing && (ringsAlone || previousCallState ?? .idle == .idle)
        switch newCallState {
        case .idle:
            callLeft = false
            callTaken = false
            moveAsked = false
            return false
        case .ringing:
            guard previousCallState ?? .idle == .idle else { return false }
            callLeft = !incomingCallsTaken
            callTaken = incomingCallsTaken
            return callLeft
        case .active:
            // A call in progress as the connection began may have rung unseen, and the phone's agent
            // knows no call that an earlier connection left to the phone.
            if previousCallState == nil && !callTaken && !incomingCallsTaken {
                callLeft = true
            }
            callTaken = !callLeft
            return callLeft && previousCallState == nil
        }
    }

    /// The connection to the phone was lost, and with it what its calls do. A call stays where it was left.
    public mutating func noteDisconnected() {
        callState = nil
        ringsAlone = false
        moveAsked = false
    }

    /// The owner asked for the call on the Mac. It is left to the phone until its audio arrives, which may fail.
    public mutating func noteMoveAsked() {
        moveAsked = true
    }

    /// The call's audio is on the Mac.
    public mutating func noteOnMac() {
        guard moveAsked else { return }
        moveAsked = false
        callLeft = false
        callTaken = true
    }

    /// Turns the switch, and says whether the phone must now be told to keep a call. Off, it takes a
    /// call that rings alone off the Mac too. On, it holds from the next call.
    public mutating func setIncomingCallsTaken(_ taken: Bool) -> Bool {
        incomingCallsTaken = taken
        guard !taken, ringsAlone, !callLeft else { return false }
        callLeft = true
        callTaken = false
        return true
    }
}

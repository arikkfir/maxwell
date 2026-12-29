package gmessages

import (
	"errors"
	"net/http"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
)

const (
	// libgm itself makes a new connection the active one, a few seconds after it starts.
	firstActivationDelay = 15 * time.Second
	minActivationDelay   = 5 * time.Second
	maxActivationDelay   = 30 * time.Minute
	// Another browser that takes over again this soon is one that somebody uses, so Maxwell gives way for longer.
	takeoverInterval = 2 * time.Minute
)

// ConnectionState says whether messages come and go.
type ConnectionState string

const (
	ConnectionStateUnpaired   ConnectionState = "unpaired"
	ConnectionStateConnecting ConnectionState = "connecting"
	ConnectionStateConnected  ConnectionState = "connected"
	// ConnectionStateOffline is a Mac that can't reach Google.
	ConnectionStateOffline ConnectionState = "offline"
	// ConnectionStatePhoneOffline is a phone that doesn't answer.
	ConnectionStatePhoneOffline ConnectionState = "phoneOffline"
	// ConnectionStateElsewhere is a phone that serves another browser now, as it serves one at a time.
	ConnectionStateElsewhere ConnectionState = "elsewhere"
)

// Connection is the connection's state, and why a pairing ended, if it did by itself.
type Connection struct {
	State  ConnectionState `json:"state"`
	Reason string          `json:"reason,omitempty"`
}

// connectionStarted and connectionEnded are events of this package's own, beside libgm's.
type (
	connectionStarted struct{}
	connectionEnded   struct {
		reason string
		// handled, if there is one, is closed once this event and all before it were handled.
		handled chan struct{}
	}
)

// connectionTracker knows the state of the connection, and when to ask the phone to serve this Mac. Only Run uses it.
type connectionTracker struct {
	isPaired       bool
	endReason      string
	isOffline      bool
	isPhoneOffline bool
	isActive       bool
	isElsewhere    bool

	activeTime      time.Time
	activationDelay time.Duration
	// activationTimes tells when to ask, or is nil.
	activationTimes <-chan time.Time
}

func (t *connectionTracker) connection() Connection {
	switch {
	case !t.isPaired:
		return Connection{ConnectionStateUnpaired, t.endReason}
	case t.isOffline:
		return Connection{State: ConnectionStateOffline}
	case t.isPhoneOffline:
		return Connection{State: ConnectionStatePhoneOffline}
	case t.isActive:
		return Connection{State: ConnectionStateConnected}
	case t.isElsewhere:
		return Connection{State: ConnectionStateElsewhere}
	default:
		return Connection{State: ConnectionStateConnecting}
	}
}

func (t *connectionTracker) start() {
	*t = connectionTracker{isPaired: true, activationDelay: minActivationDelay}
	t.activationTimes = time.After(firstActivationDelay)
}

func (t *connectionTracker) end(reason string) {
	*t = connectionTracker{endReason: reason}
}

func (t *connectionTracker) activate() {
	t.isActive, t.isElsewhere = true, false
	t.activeTime = time.Now()
	t.activationTimes = nil
}

func (t *connectionTracker) deactivate() {
	if time.Since(t.activeTime) > takeoverInterval {
		t.activationDelay = minActivationDelay
	}
	t.isActive, t.isElsewhere = false, true
	t.scheduleActivation()
}

// recover asks soon after the Mac or the phone is back online, however long the wait had grown.
func (t *connectionTracker) recover() {
	t.isOffline, t.isPhoneOffline = false, false
	if !t.isActive {
		t.activationDelay = minActivationDelay
		t.scheduleActivation()
	}
}

func (t *connectionTracker) scheduleActivation() {
	t.activationTimes = time.After(t.activationDelay)
	t.activationDelay = min(2*t.activationDelay, maxActivationDelay)
}

// endReason says, to the owner, why Google ended a connection.
func endReason(err error) string {
	var httpErr events.HTTPError
	switch {
	case errors.Is(err, events.ErrRequestedEntityNotFound), errors.Is(err, libgm.ErrPairingKeysRejected),
		errors.Is(err, libgm.ErrPairingPermissionDenied):
		return "The Pixel no longer knows this Mac."
	case errors.Is(err, events.ErrInvalidCredentials),
		errors.As(err, &httpErr) && httpErr.Resp.StatusCode == http.StatusUnauthorized:
		return "Google signed Maxwell out."
	default:
		return "Google ended the connection."
	}
}

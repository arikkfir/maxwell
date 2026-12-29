// Package gmessages is the paired phone's Google Messages, reached the way Google's own web client reaches it, through
// libgm. It pairs, keeps the connection, turns what the phone says into the store's types, and makes the requests of
// messaging.Phone. What it does with Google's protocol follows mautrix-gmessages, the bridge that libgm belongs to.
package gmessages

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sync"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/util/exhttp"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// ErrNotPaired is returned by every request while no phone is paired.
var ErrNotPaired = errors.New("no phone is paired")

// Receiver takes what happens on the phone by itself. One goroutine calls it, in order.
type Receiver interface {
	// ForPhone ties a context to the phone that is paired now. A connection takes it when it starts, and hands it to all
	// that follows, as of the moment that each came. It is refused with store.ErrPhoneChanged once the phone was
	// forgotten or replaced.
	ForPhone(ctx context.Context) context.Context
	// HandlePhone takes an ID that stays the same while the phone keeps its messages.
	HandlePhone(ctx context.Context, phoneID string) error
	HandleConversation(ctx context.Context, conversation store.Conversation) error
	HandleConversationRemoved(ctx context.Context, conversationID string) error
	HandleMessage(ctx context.Context, message store.Message, isOld bool) error
	HandleMessageRemoved(ctx context.Context, conversationID, messageID string) error
	// RequestCopy tells that things may have happened that weren't told of.
	RequestCopy()
}

// Phone is the paired phone, or a place for one. The zero connection is an unpaired one.
type Phone struct {
	// saveSession gets the session whenever it changes. It belongs in the Keychain, and connects without pairing.
	saveSession func(ctx context.Context, session []byte)
	// notify tells of a changed connection.
	notify func(ctx context.Context, connection Connection)
	events *eventQueue

	mutex  sync.Mutex
	client *libgm.Client
	// pairingAuthData is of a pairing that Google asked a browser check for.
	pairingAuthData *libgm.AuthData
	// details are of every conversation that the phone told of since it connected.
	details map[string]conversationDetails
	// simPayloads name the phone's SIMs, by the ID the owner has in the conversations of each.
	simPayloads map[string]*gmproto.SIMPayload
}

// NewPhone makes a place for a phone. Neither function may block.
func NewPhone(
	saveSession func(ctx context.Context, session []byte), notify func(ctx context.Context, connection Connection),
) *Phone {
	return &Phone{saveSession: saveSession, notify: notify, events: newEventQueue()}
}

// Connect connects to the phone that a session is paired with, in place of the one before. The connection lasts as long
// as the context.
func (p *Phone) Connect(ctx context.Context, session []byte) error {
	authData := &libgm.AuthData{}
	readErr := json.Unmarshal(session, authData)
	p.Disconnect()
	client := newClient(authData)
	client.SetEventHandler(func(event any) { p.enqueue(client, event) })
	p.mutex.Lock()
	p.client = client
	p.details = map[string]conversationDetails{}
	p.simPayloads = map[string]*gmproto.SIMPayload{}
	p.mutex.Unlock()
	p.events.add(client, connectionStarted{})
	if readErr != nil {
		p.events.add(client, connectionEnded{reason: "Maxwell can't read its session with Google."})
		return fmt.Errorf("read the session: %w", readErr)
	}
	if err := client.Connect(ctx); err != nil {
		p.events.add(client, connectionEnded{reason: endReason(err)})
		return fmt.Errorf("connect to Google Messages: %w", err)
	}
	return nil
}

// Disconnect ends the connection, if there is one, and leaves the pairing.
func (p *Phone) Disconnect() {
	p.mutex.Lock()
	client := p.client
	p.client = nil
	p.mutex.Unlock()
	client.Disconnect()
}

// Unpair ends the pairing, on the phone too if it can be told. The connection ends either way, and once Unpair returns,
// the receiver gets nothing more of it.
func (p *Phone) Unpair(ctx context.Context) error {
	client, err := p.connectedClient()
	if err != nil {
		return err
	}
	unpairErr := client.Unpair(ctx)
	if unpairErr != nil {
		unpairErr = fmt.Errorf("end the pairing on the phone: %w", unpairErr)
	}
	// It fails the requests that the handling of an event may wait for.
	client.Disconnect()
	handled := make(chan struct{})
	p.events.add(client, connectionEnded{handled: handled})
	select {
	case <-handled:
		return unpairErr
	case <-ctx.Done():
		return errors.Join(unpairErr, fmt.Errorf("wait for the end of the connection: %w", ctx.Err()))
	}
}

func (p *Phone) connectedClient() (*libgm.Client, error) {
	p.mutex.Lock()
	defer p.mutex.Unlock()
	if p.client == nil {
		return nil, ErrNotPaired
	}
	return p.client, nil
}

func newClient(authData *libgm.AuthData) *libgm.Client {
	// Below error, libgm logs what arrives from the phone: as a warning, what it doesn't know.
	logger := zerolog.New(os.Stderr).Level(zerolog.ErrorLevel).With().Timestamp().Str("component", "libgm").Logger()
	client := libgm.NewClient(authData, nil, logger, exhttp.SensibleClientSettings)
	// What the Pixel lists under Device pairing.
	client.BrowserDetails = &gmproto.BrowserDetails{
		UserAgent:   client.BrowserDetails.GetUserAgent(),
		BrowserType: gmproto.BrowserType_OTHER,
		OS:          "Maxwell",
		DeviceType:  gmproto.DeviceType_TABLET,
	}
	client.SetEventHandler(func(any) {})
	return client
}

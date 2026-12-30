// Package server is the helper's one transport: the app that started it writes a request a line to its stdin, and reads
// an answer or an event a line from its stdout, all in JSON. Nobody else can reach either.
package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"sync"

	"cobranch.app/kfirs/maxwell/messages/internal/agentgate"
	"cobranch.app/kfirs/maxwell/messages/internal/gmessages"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/relaylink"
)

// request is a line the app writes.
type request struct {
	// ID is what the answer names the request by. The app makes it.
	ID         int64           `json:"id"`
	Kind       string          `json:"kind"`
	Parameters json.RawMessage `json:"parameters"`
}

// answer is a line that answers a request, with either a result or an error.
type answer struct {
	ID     int64 `json:"id"`
	Result any   `json:"result,omitempty"`
	// Error is in words for the owner. The log has the rest.
	Error string `json:"error,omitempty"`
}

// Kinds of events beside those of the package messaging.
const (
	eventConnectionChanged   messaging.EventKind = "connectionChanged"
	eventSessionChanged      messaging.EventKind = "sessionChanged"
	eventPairingEmoji        messaging.EventKind = "pairingEmoji"
	eventRelayLinkChanged    messaging.EventKind = "relayLinkChanged"
	eventAgentSessionChanged messaging.EventKind = "agentSessionChanged"
)

// event is a line that tells of something nobody asked about.
type event struct {
	messaging.Event
	Connection *gmessages.Connection `json:"connection,omitempty"`
	// Session is what the app keeps in the Keychain. Without one, the app forgets the one it has.
	Session   string            `json:"session,omitempty"`
	Emoji     string            `json:"emoji,omitempty"`
	RelayLink *relaylink.Status `json:"relayLink,omitempty"`
}

// Domains are what the server has carry out the requests.
type Domains struct {
	Service *messaging.Service
	Phone   *gmessages.Phone
	Gate    *agentgate.Service
	Link    *relaylink.Link
}

// Server answers the app's requests. One serves the whole program.
type Server struct {
	Domains
	handlers map[string]handler

	linesLock sync.Mutex
	lines     *json.Encoder
	// writeErr is of the first line that the app couldn't be told, which means that it is gone.
	writeErr error

	pairingLock   sync.Mutex
	cancelPairing context.CancelFunc
}

// New makes a server that writes to the app. Serve needs the domains, which need the server to tell of events.
func New(lines io.Writer) *Server {
	s := &Server{lines: json.NewEncoder(lines), cancelPairing: func() {}}
	s.handlers = s.requestHandlers()
	return s
}

// Serve answers requests until the app closes its end, and then gives up those it still works on: nobody waits for them.
func (s *Server) Serve(ctx context.Context, domains Domains, requests io.Reader) error {
	s.Domains = domains
	ctx, cancel := context.WithCancel(ctx)
	var answers sync.WaitGroup
	defer func() {
		cancel()
		answers.Wait()
	}()
	decoder := json.NewDecoder(requests)
	for {
		var r request
		if err := decoder.Decode(&r); errors.Is(err, io.EOF) {
			return nil
		} else if err != nil {
			return fmt.Errorf("read a request: %w", err)
		}
		if s.handlers[r.Kind].isInOrder {
			s.answer(ctx, r)
			continue
		}
		answers.Go(func() { s.answer(ctx, r) })
	}
}

func (s *Server) answer(ctx context.Context, r request) {
	handler, isKnown := s.handlers[r.Kind]
	if !isKnown {
		handler.handle = func(context.Context, json.RawMessage) (any, error) {
			return nil, fmt.Errorf("unknown kind of request %q", r.Kind)
		}
	}
	result, err := handler.handle(ctx, r.Parameters)
	if err != nil {
		slog.ErrorContext(ctx, "A request failed", "kind", r.Kind, "err", err)
		s.write(ctx, answer{ID: r.ID, Error: s.explain(err)})
		return
	}
	s.write(ctx, answer{ID: r.ID, Result: result})
}

func (s *Server) explain(err error) string {
	if explanation := relaylink.Explain(err); explanation != "" {
		return explanation
	}
	return s.Phone.Explain(err)
}

// NotifyEvent tells the app of what changed in the store.
func (s *Server) NotifyEvent(ctx context.Context, changed messaging.Event) {
	s.writeEvent(ctx, event{Event: changed})
}

// NotifyConnection tells the app how the connection to the phone is.
func (s *Server) NotifyConnection(ctx context.Context, connection gmessages.Connection) {
	s.writeEvent(ctx, event{Event: messaging.Event{Kind: eventConnectionChanged}, Connection: &connection})
}

// SaveSession has the app keep the session.
func (s *Server) SaveSession(ctx context.Context, session []byte) {
	s.writeEvent(ctx, event{Event: messaging.Event{Kind: eventSessionChanged}, Session: string(session)})
}

// NotifyRelayLink tells the app whether agents reach this Mac.
func (s *Server) NotifyRelayLink(ctx context.Context, status relaylink.Status) {
	s.writeEvent(ctx, event{Event: messaging.Event{Kind: eventRelayLinkChanged}, RelayLink: &status})
}

// SaveAgentSession has the app keep the session with the relay, or forget it when it is empty.
func (s *Server) SaveAgentSession(ctx context.Context, session []byte) {
	s.writeEvent(ctx, event{Event: messaging.Event{Kind: eventAgentSessionChanged}, Session: string(session)})
}

func (s *Server) writeEvent(ctx context.Context, told event) {
	s.write(ctx, map[string]event{"event": told})
}

func (s *Server) write(ctx context.Context, line any) {
	s.linesLock.Lock()
	defer s.linesLock.Unlock()
	if s.writeErr != nil {
		return
	}
	if s.writeErr = s.lines.Encode(line); s.writeErr != nil {
		// Its end of stdin closes too, which ends Serve.
		slog.ErrorContext(ctx, "Could not write to the app", "err", s.writeErr)
	}
}

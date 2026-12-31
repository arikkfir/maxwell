// Package relaylink is the Mac's end of the relay, through which agents reach it. It joins this Mac to the owner's account
// there, and then pulls the agents' calls and posts their answers. Every connection goes out from the Mac, so the Mac
// opens no port. The agent gate answers the calls.
package relaylink

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"sync"
	"time"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/agentgate"
	"cobranch.app/kfirs/maxwell/messages/internal/relayapi"
)

const (
	// The relay holds a pull for 25 seconds.
	pullTimeout    = 35 * time.Second
	requestTimeout = 15 * time.Second
	// The relay gives up on an answer 40 seconds after the call, half of which the call may take.
	maxAnswerTryCount = 3
	// mcpPath is where the relay serves agents.
	mcpPath = "/mcp"
)

// State is how the link is.
type State string

const (
	StateNotJoined  State = "notJoined"
	StateConnecting State = "connecting"
	StateConnected  State = "connected"
	// StateOffline is a relay that can't be reached. The link keeps trying.
	StateOffline State = "offline"
	StatePaused  State = "paused"
	// StateReplaced is a Mac that the relay no longer knows, as when the owner joined with another one.
	StateReplaced State = "replaced"
)

// Status is what the owner sees of the link.
type Status struct {
	State State `json:"state"`
	// AgentURL is the address that the owner gives an agent.
	AgentURL string `json:"agentURL"`
	// Email is of the Google account that agents sign in with.
	Email string `json:"email,omitempty"`
}

// Gate answers what agents ask.
type Gate interface {
	Answer(ctx context.Context, call agentgate.Call) agentgate.Answer
}

// Link is this Mac's link to the relay. One serves the whole program.
type Link struct {
	relayURL  string
	transport *http.Transport
	gate      Gate
	// saveSession has the app keep the session, or forget it when it is empty.
	saveSession func(ctx context.Context, session []byte)
	notify      func(ctx context.Context, status Status)
	// The first wait after a failure, which doubles with each one up to the last.
	minRetryInterval, maxRetryInterval time.Duration

	lock sync.Mutex
	// session is nil until the Mac joins.
	session    *session
	isPaused   bool
	isReplaced bool
	signIn     *signIn
	// interrupt ends what Run is doing, for it to look at the above again.
	interrupt  context.CancelFunc
	lastStatus Status
}

// New makes a link to the relay at an address. Neither function may block.
func New(
	relayURL string, gate Gate, saveSession func(ctx context.Context, session []byte), notify func(ctx context.Context, status Status),
) *Link {
	return &Link{
		relayURL: relayURL, transport: newTransport(), gate: gate, saveSession: saveSession, notify: notify,
		minRetryInterval: time.Second, maxRetryInterval: time.Minute, interrupt: func() {},
	}
}

func newTransport() *http.Transport {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	// Finds out that the network went away under a pull that says nothing.
	transport.HTTP2 = &http.HTTP2Config{SendPingTimeout: 10 * time.Second, PingTimeout: 5 * time.Second}
	return transport
}

// Run answers the agents of the account that this Mac joined, whenever it has one and isn't paused, until its context
// ends.
func (l *Link) Run(ctx context.Context) {
	var calls sync.WaitGroup
	defer calls.Wait()
	for ctx.Err() == nil {
		stepCtx, s, resting := l.beginStep(ctx)
		if s != nil {
			l.pullAll(stepCtx, s, func(request relayapi.AgentRequest) {
				calls.Go(func() { l.answer(ctx, s, request) })
			})
			continue
		}
		l.tell(ctx, resting)
		<-stepCtx.Done()
	}
}

// beginStep answers the session to pull for, or how the link is while there is nothing to pull for. The context ends
// once that changes.
func (l *Link) beginStep(ctx context.Context) (stepCtx context.Context, s *session, resting State) {
	l.lock.Lock()
	defer l.lock.Unlock()
	stepCtx, l.interrupt = context.WithCancel(ctx)
	switch {
	case l.session == nil && l.isReplaced:
		return stepCtx, nil, StateReplaced
	case l.session == nil:
		return stepCtx, nil, StateNotJoined
	case l.isPaused:
		return stepCtx, nil, StatePaused
	}
	return stepCtx, l.session, ""
}

// change changes what Run goes by, and has it look again.
func (l *Link) change(change func()) {
	l.lock.Lock()
	defer l.lock.Unlock()
	change()
	l.interrupt()
}

// tell tells the app how the link is, if that changed.
func (l *Link) tell(ctx context.Context, state State) {
	l.lock.Lock()
	defer l.lock.Unlock()
	status := Status{State: state, AgentURL: l.relayURL + mcpPath}
	if l.session != nil {
		status.Email = l.session.Email
	}
	if status == l.lastStatus {
		return
	}
	l.lastStatus = status
	l.notify(ctx, status)
}

// SetPaused stops the pulls at once, as the owner's off switch and the Mac's sleep do, or starts them again. While they
// are stopped, the relay tells agents at once that the Mac is offline.
func (l *Link) SetPaused(isPaused bool) {
	// A connection from before the Mac slept is dead, but doesn't know.
	l.transport.CloseIdleConnections()
	l.change(func() { l.isPaused = isPaused })
}

// pullAll pulls calls until the context ends, past the relay's failures, or until the relay no longer knows this Mac.
func (l *Link) pullAll(ctx context.Context, s *session, take func(request relayapi.AgentRequest)) {
	l.tell(ctx, StateConnecting)
	retryInterval := l.minRetryInterval
	for {
		isConnected, err := l.pullUntilError(ctx, s, take)
		if ctx.Err() != nil {
			return
		}
		if errors.Is(err, errReplaced) {
			slog.WarnContext(ctx, "The relay no longer knows this Mac")
			l.forget(ctx, s, true)
			return
		}
		if isConnected {
			retryInterval = l.minRetryInterval
		}
		slog.WarnContext(ctx, "The relay can't be reached", "retryIn", retryInterval, "err", err)
		l.tell(ctx, StateOffline)
		select {
		case <-ctx.Done():
			return
		// The Macs that a restart of the relay cut off don't all come back at one moment.
		case <-time.After(retryInterval/2 + rand.N(retryInterval/2)):
		}
		retryInterval = min(2*retryInterval, l.maxRetryInterval)
	}
}

// pullUntilError pulls until something fails, and answers whether the relay knew the Mac before that.
func (l *Link) pullUntilError(ctx context.Context, s *session, take func(request relayapi.AgentRequest)) (isConnected bool, err error) {
	// A pull says nothing for up to 25 seconds. This says at once whether the relay is there, and knows the Mac.
	if err := l.check(ctx, s); err != nil {
		return false, err
	}
	l.tell(ctx, StateConnected)
	for {
		startTime := time.Now()
		request, err := l.pull(ctx, s)
		switch {
		case err != nil:
			return true, err
		case request != nil:
			take(*request)
		case time.Since(startTime) < l.minRetryInterval:
			// A relay that stops ends the pulls it holds, and each new one.
			return true, fmt.Errorf("pull an agent's call: %w: the relay is stopping", errOffline)
		}
	}
}

func (l *Link) check(ctx context.Context, s *session) error {
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	response, err := s.client.GetMacWithResponse(ctx, s.MacID, nil)
	if err != nil {
		return offline("ask the relay for this Mac", err)
	}
	return checkStatus("ask the relay for this Mac", response, http.StatusOK)
}

// pull waits for an agent's call. It answers none when none came in time.
func (l *Link) pull(ctx context.Context, s *session) (*relayapi.AgentRequest, error) {
	ctx, cancel := context.WithTimeout(ctx, pullTimeout)
	defer cancel()
	response, err := s.client.NextRequestWithResponse(ctx)
	if err != nil {
		return nil, offline("pull an agent's call", err)
	}
	if response.StatusCode() == http.StatusNoContent {
		return nil, nil
	}
	return contentOf("pull an agent's call", response, http.StatusOK, response.JSON200)
}

// answer has the gate answer a call, and posts the answer.
func (l *Link) answer(ctx context.Context, s *session, request relayapi.AgentRequest) {
	answer := l.gate.Answer(ctx, agentgate.Call{
		AgentID: request.AgentID.String(), AgentName: request.AgentName, Tool: agenttools.Name(request.Tool), Arguments: request.Arguments,
	})
	var err error
	for try := range maxAnswerTryCount {
		if try > 0 {
			select {
			case <-ctx.Done():
				return
			case <-time.After(l.minRetryInterval):
			}
		}
		if err = l.post(ctx, s, request.Id, relayapi.Answer{Text: answer.Text, IsError: answer.IsError}); err == nil || !errors.Is(err, errOffline) {
			break
		}
	}
	if err != nil {
		// The agent is told that the call may have happened.
		slog.WarnContext(ctx, "Could not post an answer", "requestID", request.Id, "tool", request.Tool, "err", err)
	}
}

func (l *Link) post(ctx context.Context, s *session, requestID uuid.UUID, answer relayapi.Answer) error {
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	response, err := s.client.AnswerRequestWithResponse(ctx, requestID, answer)
	if err != nil {
		return offline("post an answer", err)
	}
	return checkStatus("post an answer", response, http.StatusNoContent)
}

// joined answers the session of a Mac that joined.
func (l *Link) joined() (*session, error) {
	l.lock.Lock()
	defer l.lock.Unlock()
	if l.session == nil {
		return nil, ErrNotJoined
	}
	return l.session, nil
}

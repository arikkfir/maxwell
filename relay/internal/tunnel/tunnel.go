// Package tunnel carries agents' requests to Macs, which open no port: a Mac asks for the next request, takes it, and
// posts the answer. It is all in memory, so nothing that an agent reads or sends is ever stored, and one process serves
// everyone (docs/maxwell/designs/messages.mdx, "From agents to the Mac").
package tunnel

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

var tracer = otel.Tracer("cobranch.app/kfirs/maxwell/relay/internal/tunnel")

const (
	// PullTimeout is how long a Mac's pull is held open. Traefik and home routers cut idle connections after longer.
	PullTimeout = 25 * time.Second
	// answerTimeout is how long an agent waits. A Mac answers a long batch with what is done after 20 seconds.
	answerTimeout = 40 * time.Second
	// silenceTimeout is how long after its last pull a Mac still counts as online.
	silenceTimeout = time.Minute
	// maxWaitingCount is how many requests an account has waiting, so that one account's flood doesn't slow the others.
	maxWaitingCount = 20
)

var (
	// ErrOffline is a request to a Mac that doesn't ask for any.
	ErrOffline = errors.New("the Mac is offline")
	// ErrUnanswered is a request that the Mac took, and may have carried out, but didn't answer.
	ErrUnanswered = errors.New("the Mac took the request, but didn't answer")
	// ErrBusy is a request beyond maxWaitingCount.
	ErrBusy = errors.New("too many requests wait for the Mac")
	// ErrNotAwaited is an answer that nobody waits for any more.
	ErrNotAwaited = errors.New("no agent waits for this answer")
)

// Request is what an agent asks of the Mac of its account.
type Request struct {
	ID        uuid.UUID
	AgentID   uuid.UUID
	AgentName string
	Tool      string
	Arguments json.RawMessage
}

// Answer is what the Mac answers.
type Answer struct {
	Text    string
	IsError bool
}

// waitingRequest is a request whose agent waits.
type waitingRequest struct {
	Request
	isTaken bool
	// answer gets the Mac's answer, or is closed when the Mac went offline.
	answer chan Answer
}

// line is what waits for one account's Mac.
type line struct {
	// requests are in the order they came, those that the Mac took included.
	requests []*waitingRequest
	// change is closed when a request came, or the Mac left, for whoever pulls to look again.
	change       chan struct{}
	pullCount    int
	lastPullTime time.Time
	isSilent     bool
	// dropCount tells the pulls of the Mac that answers for the account now from those of the ones before.
	dropCount int
}

// Service holds a line for each account.
type Service struct {
	mutex sync.Mutex
	lines map[uuid.UUID]*line
	// startTime counts as a pull of every Mac, so that a restart of the relay doesn't make them look offline.
	startTime time.Time
	// ended is closed when the relay stops.
	ended chan struct{}
}

// New answers a Service with nothing in it.
func New() *Service {
	return &Service{lines: map[uuid.UUID]*line{}, startTime: time.Now(), ended: make(chan struct{})}
}

// Close ends every wait at once. A relay that stops takes no new connection, so no answer would come any more.
func (s *Service) Close() { close(s.ended) }

// Ask has the account's Mac answer an agent's request, and waits for the answer until the context ends.
func (s *Service) Ask(ctx context.Context, accountID uuid.UUID, request Request) (_ Answer, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "tunnel.Ask", telemetry.OfAccount(accountID),
		trace.WithAttributes(attribute.String("gen_ai.tool.name", request.Tool)))
	defer func() { end(err) }()
	waiting, err := s.enqueue(accountID, request)
	if err != nil {
		return Answer{}, err
	}
	timer := time.NewTimer(answerTimeout)
	defer timer.Stop()
	untakenErr := ErrOffline
	select {
	case answer, isAnswered := <-waiting.answer:
		if isAnswered {
			return answer, nil
		}
	case <-timer.C:
		s.silence(accountID)
	case <-s.ended:
	case <-ctx.Done():
		untakenErr = fmt.Errorf("wait for the Mac's answer: %w", ctx.Err())
	}
	if isTaken := s.dequeue(accountID, waiting); isTaken {
		return Answer{}, ErrUnanswered
	}
	return Answer{}, untakenErr
}

func (s *Service) enqueue(accountID uuid.UUID, request Request) (*waitingRequest, error) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	if l.isSilent || l.pullCount == 0 && time.Since(l.lastPullTime) > silenceTimeout {
		return nil, ErrOffline
	}
	if len(l.requests) >= maxWaitingCount {
		return nil, ErrBusy
	}
	waiting := &waitingRequest{Request: request, answer: make(chan Answer, 1)}
	l.requests = append(l.requests, waiting)
	l.announce()
	return waiting, nil
}

// dequeue takes a request back, and answers whether the Mac was faster. From then on the Mac can't take it, so an agent
// that is told that nothing happened may repeat it.
func (s *Service) dequeue(accountID uuid.UUID, waiting *waitingRequest) (isTaken bool) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	l.requests = slices.DeleteFunc(l.requests, func(r *waitingRequest) bool { return r == waiting })
	return waiting.isTaken
}

// Next answers the account's next request to its Mac, which takes it, or false when none came within PullTimeout. A
// context that ends before is the Mac's own doing: it quit, or went to sleep. Drop ends it too.
func (s *Service) Next(ctx context.Context, accountID uuid.UUID) (_ Request, isFound bool) {
	_, end := telemetry.StartSpan(ctx, tracer, "tunnel.Next", telemetry.OfAccount(accountID))
	defer end(nil)
	dropCount := s.startPull(accountID)
	defer func() { s.endPull(accountID, ctx.Err() != nil) }()
	timer := time.NewTimer(PullTimeout)
	defer timer.Stop()
	for {
		request, change := s.take(accountID, dropCount)
		if request != nil {
			return *request, true
		}
		if change == nil {
			return Request{}, false
		}
		select {
		case <-change:
		case <-timer.C:
			return Request{}, false
		case <-s.ended:
			return Request{}, false
		case <-ctx.Done():
			return Request{}, false
		}
	}
}

func (s *Service) startPull(accountID uuid.UUID) (dropCount int) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	l.pullCount, l.isSilent = l.pullCount+1, false
	return l.dropCount
}

// endPull notes that a pull ended. A Mac that closed its only one left. With another open it only changed networks, and the
// relay learns that late.
func (s *Service) endPull(accountID uuid.UUID, isClosed bool) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	l.pullCount, l.lastPullTime = l.pullCount-1, time.Now()
	if isClosed && l.pullCount == 0 {
		l.silence()
	}
}

// take answers the first request that the Mac hasn't taken, or what tells of a change, or neither to a pull from before
// the last Drop.
func (s *Service) take(accountID uuid.UUID, dropCount int) (*Request, <-chan struct{}) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	if l.dropCount != dropCount {
		return nil, nil
	}
	for _, waiting := range l.requests {
		if !waiting.isTaken {
			waiting.isTaken = true
			return &waiting.Request, nil
		}
	}
	return nil, l.change
}

// Answer gives the Mac's answer to the agent that waits for it, once: ErrNotAwaited when none does.
func (s *Service) Answer(ctx context.Context, accountID, requestID uuid.UUID, answer Answer) (err error) {
	_, end := telemetry.StartSpan(ctx, tracer, "tunnel.Answer", telemetry.OfAccount(accountID))
	defer func() { end(err) }()
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	i := slices.IndexFunc(l.requests, func(r *waitingRequest) bool { return r.isTaken && r.ID == requestID })
	if i < 0 {
		return fmt.Errorf("request %s: %w", requestID, ErrNotAwaited)
	}
	l.requests[i].answer <- answer
	l.requests = slices.Delete(l.requests, i, i+1)
	return nil
}

// Drop fails what waits for an account's Mac, and ends its pulls, as another takes its place, or none does.
func (s *Service) Drop(accountID uuid.UUID) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	l := s.lineOf(accountID)
	l.dropCount++
	l.silence()
	l.announce()
}

func (s *Service) silence(accountID uuid.UUID) {
	s.mutex.Lock()
	defer s.mutex.Unlock()
	s.lineOf(accountID).silence()
}

// silence takes the Mac for offline until its next pull, and fails at once whatever waits for it.
func (l *line) silence() {
	l.isSilent = true
	for _, waiting := range l.requests {
		close(waiting.answer)
	}
	l.requests = nil
}

// lineOf answers the account's line. The caller holds the mutex.
func (s *Service) lineOf(accountID uuid.UUID) *line {
	l := s.lines[accountID]
	if l == nil {
		l = &line{change: make(chan struct{}), lastPullTime: s.startTime}
		s.lines[accountID] = l
	}
	return l
}

func (l *line) announce() {
	close(l.change)
	l.change = make(chan struct{})
}

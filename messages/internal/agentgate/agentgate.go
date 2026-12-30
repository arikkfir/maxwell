// Package agentgate stands between agents and the owner's messages. It answers the tools that agents call through the
// relay from the store alone, without what the owner keeps from agents, and has the messaging domain send and change what
// they ask. It writes every call down for the owner to read.
package agentgate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// EventActivityChanged tells that the list of the agents' calls is out of date.
const EventActivityChanged messaging.EventKind = "agentActivityChanged"

// The relay waits 40 seconds for an answer, and part of them go by on the way.
const maxCallDuration = 20 * time.Second

// Service is the domain. One serves the whole program.
type Service struct {
	store    *store.Store
	messages *messaging.Service
	// notify must not block.
	notify func(ctx context.Context, event messaging.Event)
	tools  map[agenttools.Name]func(ctx context.Context, call Call) (any, error)
	// batches go on after the calls that started them.
	batches chan func(ctx context.Context)
	// changeSlots holds a token for each change that the phone is making, for all batches together.
	changeSlots     chan struct{}
	maxCallDuration time.Duration
	areCodesShown   atomic.Bool
}

// NewService makes the domain, and ends what an earlier run was doing for agents.
func NewService(
	ctx context.Context, messageStore *store.Store, messages *messaging.Service, notify func(ctx context.Context, event messaging.Event),
) (*Service, error) {
	if err := messageStore.EndInterruptedAgentCalls(ctx); err != nil {
		return nil, fmt.Errorf("start the agent gate: %w", err)
	}
	s := &Service{
		store: messageStore, messages: messages, notify: notify, batches: make(chan func(context.Context)),
		changeSlots: make(chan struct{}, messaging.MaxParallelChangeCount), maxCallDuration: maxCallDuration,
	}
	s.tools = map[agenttools.Name]func(context.Context, Call) (any, error){
		agenttools.ListConversations:   s.listConversations,
		agenttools.ReadConversations:   s.readConversations,
		agenttools.SearchMessages:      s.searchMessages,
		agenttools.ListContacts:        s.listContacts,
		agenttools.SendMessages:        s.sendMessages,
		agenttools.UpdateConversations: s.updateConversations,
		agenttools.ReportSpam:          s.reportSpam,
		agenttools.DeleteConversations: s.deleteConversations,
		agenttools.DeleteMessages:      s.deleteMessages,
		agenttools.GetBatch:            s.getBatch,
	}
	return s, nil
}

// Run works on the batches until its context ends, and then waits for what is under way.
func (s *Service) Run(ctx context.Context) {
	var runs sync.WaitGroup
	defer runs.Wait()
	for {
		select {
		case <-ctx.Done():
			return
		case batch := <-s.batches:
			runs.Go(func() { batch(ctx) })
		}
	}
}

// SetCodesShown lets agents read one-time codes, or keeps the codes from them, as they are at first.
func (s *Service) SetCodesShown(areShown bool) { s.areCodesShown.Store(areShown) }

// ListActivity answers the agents' latest calls, the latest one first.
func (s *Service) ListActivity(ctx context.Context, limit int) ([]store.AgentActivity, error) {
	return s.store.ListAgentActivity(ctx, max(0, limit))
}

// Call is an agent's call of a tool.
type Call struct {
	AgentID   string
	AgentName string
	Tool      agenttools.Name
	Arguments json.RawMessage
}

// Answer is what the agent reads.
type Answer struct {
	Text string
	// IsError tells that the whole call failed. An item that failed is in the text alone.
	IsError bool
}

// refusal is an error in words for the agent.
type refusal string

func (r refusal) Error() string { return string(r) }

// Answer answers a call. What takes long goes on after it, for get_batch to tell of.
func (s *Service) Answer(ctx context.Context, call Call) Answer {
	handle, isKnown := s.tools[call.Tool]
	if !isKnown {
		handle = func(context.Context, Call) (any, error) {
			return nil, refusal(fmt.Sprintf("The Maxwell on the owner's Mac has no tool %q. Ask the owner to update Maxwell.", call.Tool))
		}
	}
	body, err := handle(ctx, call)
	if err == nil {
		var text []byte
		if text, err = encode(body); err == nil {
			return Answer{Text: string(text)}
		}
	}
	var refused refusal
	switch {
	case errors.As(err, &refused):
	case errors.Is(err, store.ErrNoContacts):
		refused = "Maxwell is still copying the phone's contacts, so it can't tell who is one. Try again in a few minutes, or without senderKinds."
	default:
		slog.ErrorContext(ctx, "An agent's call failed", "tool", call.Tool, "err", err)
		refused = "Maxwell failed. What the call was to change or send may have happened, so look before you repeat it."
	}
	s.record(ctx, call, "", "Refused, or failed", true)
	return Answer{Text: string(refused), IsError: true}
}

// decode reads a call's arguments, or says to the agent what is wrong with them.
func decode[T any](call Call) (T, error) {
	var input T
	tool, _ := agenttools.Find(call.Tool)
	if err := tool.Decode(call.Arguments, &input); err != nil {
		return input, refusal(err.Error())
	}
	return input, nil
}

// agents answers the store as agents may read it now.
func (s *Service) agents() store.AgentReader { return s.store.ForAgents(s.areCodesShown.Load()) }

// record writes a call down for the owner, and answers what endRecord names it by. A call that can't be written down is
// answered all the same.
func (s *Service) record(ctx context.Context, call Call, details, outcome string, isProblem bool) int64 {
	id, err := s.store.AddAgentActivity(ctx, store.AgentActivity{
		AgentID: call.AgentID, AgentName: call.AgentName, Tool: string(call.Tool), Time: store.Timestamp{Time: time.Now()},
		Details: cutAt(details, maxDetailsRuneCount, "…"), Outcome: outcome, IsProblem: isProblem,
	})
	if err != nil {
		slog.ErrorContext(ctx, "Could not write an agent's call down", "err", err)
	}
	s.notify(ctx, messaging.Event{Kind: EventActivityChanged})
	return id
}

func (s *Service) endRecord(ctx context.Context, id int64, outcome string, isProblem bool) {
	if err := s.store.EndAgentActivity(ctx, id, outcome, isProblem); err != nil {
		slog.ErrorContext(ctx, "Could not write how an agent's call ended", "err", err)
	}
	s.notify(ctx, messaging.Event{Kind: EventActivityChanged})
}

// maxNameCount is how many of the names in a call the owner reads.
const maxNameCount = 3

// nameSome joins the first names, and counts the rest.
func nameSome(names []string, totalCount int) string {
	shown := names[:min(len(names), maxNameCount)]
	if len(shown) == 0 {
		return ""
	}
	if restCount := totalCount - len(shown); restCount > 0 {
		return fmt.Sprintf("%s and %d more", strings.Join(shown, ", "), restCount)
	}
	return strings.Join(shown, ", ")
}

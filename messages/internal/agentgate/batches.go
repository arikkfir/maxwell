package agentgate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"time"
	"uuid"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// What an agent is told of IDs that the store doesn't hold, or that the owner hid.
const (
	errNoConversation refusal = "There is no such conversation."
	errNoMessage      refusal = "There is no such message."
	errNoBatch        refusal = "There is no such batch. A batch's results are kept for a day at most."
)

type batchBody struct {
	// BatchID is there when get_batch has more to tell.
	BatchID    string `json:"batchID,omitempty"`
	IsComplete bool   `json:"isComplete"`
	// Counts are by outcome, over the whole batch.
	Counts     map[store.BatchOutcome]int `json:"counts"`
	Results    []json.RawMessage          `json:"results"`
	NextCursor string                     `json:"nextCursor,omitempty"`
}

type batchItemBody struct {
	ID             string             `json:"id"`
	Outcome        store.BatchOutcome `json:"outcome"`
	Reason         string             `json:"reason,omitempty"`
	ConversationID string             `json:"conversationID,omitempty"`
}

// saveItem writes what became of an item of a batch.
type saveItem func(position int, item store.AgentBatchItem)

// runBatch works on a batch, and answers its results. What isn't done after a while goes on without the call.
func (s *Service) runBatch(
	ctx context.Context, call Call, details string, itemIDs []string, work func(ctx context.Context, save saveItem),
) (any, error) {
	batchID := uuid.New().String()
	var keptIDs []string
	for _, id := range itemIDs {
		// A made-up ID may be of any length.
		keptIDs = append(keptIDs, cutAt(id, maxItemIDRuneCount, "…"))
	}
	if err := s.store.AddAgentBatch(ctx, batchID, keptIDs); err != nil {
		return nil, err
	}
	recordID := s.record(ctx, call, details, "", false)
	ended := make(chan struct{})
	batch := func(ctx context.Context) {
		defer close(ended)
		work(ctx, func(position int, item store.AgentBatchItem) {
			if ctx.Err() != nil {
				// Maxwell quits, and its next run tells what was cut short from what was done.
				return
			}
			if err := s.store.SaveAgentBatchItem(ctx, batchID, position, item); err != nil {
				slog.ErrorContext(ctx, "Could not write what became of an item", "batchID", batchID, "err", err)
			}
		})
		if ctx.Err() == nil {
			s.endBatchRecord(ctx, batchID, recordID)
		}
	}
	select {
	case s.batches <- batch:
	case <-ctx.Done():
		return nil, fmt.Errorf("start batch %s: %w", batchID, ctx.Err())
	}
	select {
	case <-ended:
	case <-time.After(s.maxCallDuration):
	case <-ctx.Done():
	}
	return s.batchBody(ctx, batchID, 0)
}

func (s *Service) endBatchRecord(ctx context.Context, batchID string, recordID int64) {
	items, err := s.store.ListAgentBatchItems(ctx, batchID)
	if err != nil {
		slog.ErrorContext(ctx, "Could not read how a batch ended", "batchID", batchID, "err", err)
		return
	}
	counts := countOutcomes(items)
	var parts []string
	for _, outcome := range []store.BatchOutcome{store.BatchOutcomeDone, store.BatchOutcomeFailed, store.BatchOutcomeUnknown} {
		if counts[outcome] > 0 {
			parts = append(parts, fmt.Sprintf("%d %s", counts[outcome], outcome))
		}
	}
	s.endRecord(ctx, recordID, strings.Join(parts, ", "), counts[store.BatchOutcomeDone] < len(items))
}

func countOutcomes(items []store.AgentBatchItem) map[store.BatchOutcome]int {
	counts := map[store.BatchOutcome]int{}
	for _, item := range items {
		counts[item.Outcome]++
	}
	return counts
}

func (s *Service) getBatch(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.GetBatchInput](call)
	if err != nil {
		return nil, err
	}
	position, err := decodeCursor[int](input.Cursor)
	if err != nil {
		return nil, err
	}
	if position == nil {
		position = new(int)
	}
	body, err := s.batchBody(ctx, input.BatchID.String(), *position)
	if errors.Is(err, store.ErrNotFound) {
		return nil, errNoBatch
	}
	return body, err
}

// batchBody answers a batch's results so far, from a position on.
func (s *Service) batchBody(ctx context.Context, batchID string, position int) (batchBody, error) {
	items, err := s.store.ListAgentBatchItems(ctx, batchID)
	if err != nil {
		return batchBody{}, err
	}
	if position < 0 || position > len(items) {
		return batchBody{}, errOtherCursor
	}
	counts := countOutcomes(items)
	body := batchBody{Counts: counts, IsComplete: counts[store.BatchOutcomeWaiting]+counts[store.BatchOutcomeStarted] == 0}
	p := newPage()
	for index := position; index < len(items); index++ {
		isAdded, err := p.add(batchItemBody(items[index]))
		if err != nil {
			return batchBody{}, err
		}
		if !isAdded {
			body.NextCursor = encodeCursor(index)
			break
		}
	}
	body.Results = p.items
	if !body.IsComplete || body.NextCursor != "" {
		body.BatchID = batchID
	}
	return body, nil
}

// change makes a change to each item, several at a time, and answers the results.
func (s *Service) change(
	ctx context.Context, call Call, details string, ids []string, changeOne func(ctx context.Context, id string) error,
) (any, error) {
	return s.runBatch(ctx, call, details, ids, func(ctx context.Context, save saveItem) {
		s.forEach(ctx, len(ids), func(position int) {
			save(position, store.AgentBatchItem{Outcome: store.BatchOutcomeStarted})
			save(position, s.outcomeOf(ctx, changeOne(ctx, ids[position])))
		})
	})
}

// forEach works on the positions in their order, as many at a time as the phone takes, until the context ends.
func (s *Service) forEach(ctx context.Context, count int, work func(position int)) {
	var workers sync.WaitGroup
	defer workers.Wait()
	for position := range count {
		select {
		case <-ctx.Done():
			return
		case s.changeSlots <- struct{}{}:
		}
		workers.Go(func() {
			defer func() { <-s.changeSlots }()
			work(position)
		})
	}
}

// outcomeOf is done without an error, and failed with one, in words for the agent.
func (s *Service) outcomeOf(ctx context.Context, err error) store.AgentBatchItem {
	var refused refusal
	switch {
	case err == nil:
		return store.AgentBatchItem{Outcome: store.BatchOutcomeDone}
	case errors.As(err, &refused):
	case errors.Is(err, store.ErrNumberHidden):
		refused = "The owner keeps this number from agents."
	default:
		slog.ErrorContext(ctx, "An item of an agent's batch failed", "err", err)
		refused = refusal(s.messages.Explain(err))
	}
	return store.AgentBatchItem{Outcome: store.BatchOutcomeFailed, Reason: string(refused)}
}

func (s *Service) updateConversations(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.UpdateConversationsInput](call)
	if err != nil {
		return nil, err
	}
	if input.ReadState == "" && input.Folder == "" && input.IsMuted == nil {
		return nil, refusal("Say what to change: readState, folder or isMuted.")
	}
	ids := withoutRepeats(input.ConversationIDs)
	details := s.nameConversations(ctx, ids) + ": " + describeUpdate(input)
	return s.change(ctx, call, details, ids, func(ctx context.Context, id string) error {
		conversation, err := s.findConversation(ctx, id)
		if err != nil {
			return err
		}
		for _, change := range changesFor(conversation, input) {
			if err := s.changeConversation(ctx, id, change); err != nil {
				return err
			}
		}
		if input.IsMuted != nil {
			return s.messages.SetMuted(ctx, []string{id}, *input.IsMuted)
		}
		return nil
	})
}

// describeUpdate says to the owner what an update changes.
func describeUpdate(input agenttools.UpdateConversationsInput) string {
	var parts []string
	if input.ReadState != "" {
		parts = append(parts, string(input.ReadState))
	}
	if input.Folder != "" {
		parts = append(parts, map[agenttools.TargetFolder]string{
			agenttools.TargetFolderInbox: "to the inbox", agenttools.TargetFolderArchive: "archived", agenttools.TargetFolderBlocked: "blocked",
		}[input.Folder])
	}
	if input.IsMuted != nil {
		parts = append(parts, map[bool]string{true: "banners hidden", false: "banners shown"}[*input.IsMuted])
	}
	return strings.Join(parts, ", ")
}

// changesFor answers the changes that the phone has yet to make. What is so already takes none, since each takes the
// phone up to seconds.
func changesFor(conversation store.AgentConversation, input agenttools.UpdateConversationsInput) []messaging.Change {
	var changes []messaging.Change
	switch {
	case input.ReadState == agenttools.ReadStateRead && conversation.IsUnread:
		changes = append(changes, messaging.ChangeMarkRead)
	case input.ReadState == agenttools.ReadStateUnread && !conversation.IsUnread:
		changes = append(changes, messaging.ChangeMarkUnread)
	}
	if input.Folder == "" || string(input.Folder) == string(conversation.Folder) {
		return changes
	}
	switch input.Folder {
	case agenttools.TargetFolderInbox:
		changes = append(changes, messaging.ChangeRestore)
	case agenttools.TargetFolderBlocked:
		changes = append(changes, messaging.ChangeBlock)
	case agenttools.TargetFolderArchive:
		if conversation.Folder == store.FolderBlocked || conversation.Folder == store.FolderSpam {
			// Archiving alone would leave the sender blocked.
			changes = append(changes, messaging.ChangeRestore)
		}
		changes = append(changes, messaging.ChangeArchive)
	}
	return changes
}

// changeWords say in a result which of several changes failed.
var changeWords = map[messaging.Change]string{
	messaging.ChangeMarkRead: "mark it read", messaging.ChangeMarkUnread: "mark it unread", messaging.ChangeArchive: "archive it",
	messaging.ChangeRestore: "move it to the inbox", messaging.ChangeBlock: "block it", messaging.ChangeReportSpam: "report it",
	messaging.ChangeDelete: "delete it",
}

func (s *Service) changeConversation(ctx context.Context, id string, change messaging.Change) error {
	if failures := s.messages.ChangeConversations(ctx, []string{id}, change); len(failures) > 0 {
		return refusal(fmt.Sprintf("Could not %s: %s", changeWords[change], failures[0].Reason))
	}
	return nil
}

func (s *Service) findConversation(ctx context.Context, id string) (store.AgentConversation, error) {
	conversation, err := s.agents().GetConversation(ctx, id)
	if errors.Is(err, store.ErrNotFound) {
		return conversation, errNoConversation
	}
	return conversation, err
}

func (s *Service) reportSpam(ctx context.Context, call Call) (any, error) {
	return s.changeEach(ctx, call, func(ctx context.Context, conversation store.AgentConversation) error {
		if conversation.Folder == store.FolderSpam {
			return nil
		}
		return s.changeConversation(ctx, conversation.ID, messaging.ChangeReportSpam)
	})
}

func (s *Service) deleteConversations(ctx context.Context, call Call) (any, error) {
	return s.changeEach(ctx, call, func(ctx context.Context, conversation store.AgentConversation) error {
		return s.changeConversation(ctx, conversation.ID, messaging.ChangeDelete)
	})
}

func (s *Service) changeEach(
	ctx context.Context, call Call, changeOne func(ctx context.Context, conversation store.AgentConversation) error,
) (any, error) {
	input, err := decode[agenttools.ConversationIDsInput](call)
	if err != nil {
		return nil, err
	}
	ids := withoutRepeats(input.ConversationIDs)
	return s.change(ctx, call, s.nameConversations(ctx, ids), ids, func(ctx context.Context, id string) error {
		conversation, err := s.findConversation(ctx, id)
		if err != nil {
			return err
		}
		return changeOne(ctx, conversation)
	})
}

func (s *Service) deleteMessages(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.MessageIDsInput](call)
	if err != nil {
		return nil, err
	}
	ids := withoutRepeats(input.MessageIDs)
	var conversationIDs []string
	for _, id := range ids {
		if message, err := s.agents().GetMessage(ctx, id); err == nil {
			conversationIDs = append(conversationIDs, message.ConversationID)
		}
	}
	details := counted(len(ids), "message") + " of " + s.nameConversations(ctx, withoutRepeats(conversationIDs))
	return s.change(ctx, call, details, ids, func(ctx context.Context, id string) error {
		if _, err := s.agents().GetMessage(ctx, id); errors.Is(err, store.ErrNotFound) {
			return errNoMessage
		} else if err != nil {
			return err
		}
		if failures := s.messages.DeleteMessages(ctx, []string{id}); len(failures) > 0 {
			return refusal(failures[0].Reason)
		}
		return nil
	})
}

// nameConversations names the first conversations for the owner, and counts the rest.
func (s *Service) nameConversations(ctx context.Context, ids []string) string {
	var names []string
	for _, id := range ids {
		if len(names) == maxNameCount {
			break
		}
		// One that can't be named is counted.
		if conversation, err := s.agents().GetConversation(ctx, id); err == nil {
			names = append(names, conversation.Name)
		}
	}
	if len(names) == 0 {
		return counted(len(ids), "conversation")
	}
	return nameSome(names, len(ids))
}

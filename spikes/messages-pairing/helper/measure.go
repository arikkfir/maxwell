package main

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"sync"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

const (
	conversationsPerPage = 100
	conversationPageMax  = 5
	contactPageMax       = 20
	readConversationMax  = 20
	messagesPerRead      = 50
	// The design asks about a hundred changes in a row.
	sequentialChangeCount = 100
	parallelChangeCount   = 50
	parallelSenderCount   = 5
	readRoundCount        = 10
	settleInterval        = 500 * time.Millisecond
	settleTimeout         = 30 * time.Second
	restoreTimeout        = 2 * time.Minute
	// libgm waits this long after it connects before it tells the phone that this session is the active one.
	connectDelay = 5 * time.Second
)

var (
	errNoConversation = errors.New("no plain SMS conversation without unread messages among the newest ones")
	errNotShown       = errors.New("the phone did not show the change in time")
)

// measure times what the design needs to know: listing, reading and changing conversations, one after another and
// five at a time. It changes one conversation alone, between read and unread, and leaves it read, as it was.
func (h *helper) measure(ctx context.Context) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(connectDelay):
	}
	conversations, err := h.measureConversationLists(ctx)
	if err != nil {
		return err
	}
	if err := h.measureContacts(ctx); err != nil {
		return err
	}
	if err := h.measureReads(ctx, conversations); err != nil {
		return err
	}
	conversation := quietConversation(conversations)
	if conversation == nil {
		return errNoConversation
	}
	return h.measureChanges(ctx, conversation)
}

func (h *helper) measureConversationLists(ctx context.Context) ([]*gmproto.Conversation, error) {
	var conversations []*gmproto.Conversation
	var cursor *gmproto.Cursor
	start := time.Now()
	pageCount := 0
	for pageCount < conversationPageMax {
		page, err := h.client.ListConversations(ctx, &gmproto.ListConversationsRequest{
			Count: conversationsPerPage, Folder: gmproto.ListConversationsRequest_INBOX, Cursor: cursor,
		})
		if err != nil {
			return nil, fmt.Errorf("list conversations, page %d: %w", pageCount+1, err)
		}
		pageCount++
		conversations = append(conversations, page.GetConversations()...)
		cursor = page.GetCursor()
		if cursor == nil || len(page.GetConversations()) == 0 {
			break
		}
	}
	h.report(ctx, fmt.Sprintf("Listed %d conversations in %s, %d pages.", len(conversations), rounded(time.Since(start)), pageCount))

	start = time.Now()
	spam, err := h.client.ListConversations(ctx, &gmproto.ListConversationsRequest{
		Count: conversationsPerPage, Folder: gmproto.ListConversationsRequest_SPAM_BLOCKED,
	})
	if err != nil {
		return nil, fmt.Errorf("list the spam folder: %w", err)
	}
	h.report(ctx, fmt.Sprintf("Listed %d conversations of the spam folder in %s.", len(spam.GetConversations()), rounded(time.Since(start))))
	return conversations, nil
}

func (h *helper) measureContacts(ctx context.Context) error {
	start := time.Now()
	contactCount := 0
	pageToken := ""
	for pageIndex := range contactPageMax {
		page, err := h.client.ListContacts(ctx, pageToken)
		if err != nil {
			return fmt.Errorf("list contacts, page %d: %w", pageIndex+1, err)
		}
		contactCount += len(page.GetContacts())
		pageToken = page.GetNextPageToken()
		if pageToken == "" {
			break
		}
	}
	h.report(ctx, fmt.Sprintf("Listed %d contacts in %s.", contactCount, rounded(time.Since(start))))
	return nil
}

func (h *helper) measureReads(ctx context.Context, conversations []*gmproto.Conversation) error {
	conversations = conversations[:min(len(conversations), readConversationMax)]
	messageCount := 0
	durations := make([]time.Duration, 0, len(conversations))
	for index, conversation := range conversations {
		start := time.Now()
		messages, err := h.client.FetchMessages(ctx, conversation.GetConversationID(), messagesPerRead, nil)
		if err != nil {
			return fmt.Errorf("read conversation %d of %d: %w", index+1, len(conversations), err)
		}
		durations = append(durations, time.Since(start))
		messageCount += len(messages.GetMessages())
	}
	h.report(ctx, fmt.Sprintf("Read %d messages of %d conversations: %s.", messageCount, len(conversations), summary(durations)))
	return nil
}

// quietConversation picks the conversation to change: SMS, which has no read receipts to send, with one person,
// already read, and the least recent of those.
func quietConversation(conversations []*gmproto.Conversation) *gmproto.Conversation {
	var quiet *gmproto.Conversation
	for _, conversation := range conversations {
		if conversation.GetType() != gmproto.ConversationType_SMS || conversation.GetUnread() || conversation.GetIsGroupChat() ||
			conversation.GetReadOnly() || conversation.GetLatestMessageID() == "" {
			continue
		}
		if quiet == nil || conversation.GetLastMessageTimestamp() < quiet.GetLastMessageTimestamp() {
			quiet = conversation
		}
	}
	return quiet
}

// measureChanges first makes the changes in a row, which all mark the conversation unread, and then finds out how to mark
// it read, which the first run of this test could not.
func (h *helper) measureChanges(ctx context.Context, conversation *gmproto.Conversation) error {
	defer h.restore(ctx, conversation)
	if err := h.markUnreadAndCheck(ctx, conversation); err != nil {
		return err
	}
	durations := make([]time.Duration, 0, sequentialChangeCount)
	start := time.Now()
	for index := range sequentialChangeCount {
		changeStart := time.Now()
		if err := h.markUnread(ctx, conversation); err != nil {
			return fmt.Errorf("change %d of %d: %w", index+1, sequentialChangeCount, err)
		}
		durations = append(durations, time.Since(changeStart))
	}
	h.report(ctx, fmt.Sprintf("%d changes in a row took %s: %s.", sequentialChangeCount, rounded(time.Since(start)), summary(durations)))
	if err := h.measureParallelChanges(ctx, conversation); err != nil {
		return err
	}
	return h.measureMarkingRead(ctx, conversation)
}

// measureParallelChanges marks the conversation unread again and again, which changes nothing after the first.
func (h *helper) measureParallelChanges(ctx context.Context, conversation *gmproto.Conversation) error {
	start := time.Now()
	changes := make(chan struct{})
	errs := make(chan error, parallelSenderCount)
	var senders sync.WaitGroup
	for range parallelSenderCount {
		senders.Go(func() {
			var senderErr error
			for range changes {
				if senderErr == nil {
					senderErr = h.markUnread(ctx, conversation)
				}
			}
			errs <- senderErr
		})
	}
	for range parallelChangeCount {
		changes <- struct{}{}
	}
	close(changes)
	senders.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			return fmt.Errorf("change %d at a time: %w", parallelSenderCount, err)
		}
	}
	h.report(ctx, fmt.Sprintf("%d changes, %d at a time, took %s.", parallelChangeCount, parallelSenderCount, rounded(time.Since(start))))
	return nil
}

// measureMarkingRead tries each way to mark the conversation read, and then repeats the one that works.
func (h *helper) measureMarkingRead(ctx context.Context, conversation *gmproto.Conversation) error {
	markRead := func(ctx context.Context) error {
		return h.client.MarkRead(ctx, conversation.GetConversationID(), conversation.GetLatestMessageID())
	}
	for _, way := range []struct {
		name     string
		markRead func(ctx context.Context) error
	}{
		{"by the conversation's latest message", markRead},
		{"by the newest message of its history", func(ctx context.Context) error { return h.markReadByHistory(ctx, conversation) }},
		{"after asking the phone to serve this Mac", func(ctx context.Context) error {
			if err := h.client.SetActiveSession(ctx); err != nil {
				return err
			}
			return markRead(ctx)
		}},
	} {
		duration, err := h.changeAndWait(ctx, conversation, false, way.markRead)
		if errors.Is(err, errNotShown) {
			h.report(ctx, fmt.Sprintf("Marking it read %s: the phone did not show it within %s.", way.name, settleTimeout))
			continue
		}
		if err != nil {
			return fmt.Errorf("mark the conversation read %s: %w", way.name, err)
		}
		h.report(ctx, fmt.Sprintf("Marking it read %s: the phone showed it after %s.", way.name, rounded(duration)))
		return h.repeatMarkingRead(ctx, conversation, way.markRead)
	}
	return errNotShown
}

func (h *helper) markReadByHistory(ctx context.Context, conversation *gmproto.Conversation) error {
	page, err := h.client.FetchMessages(ctx, conversation.GetConversationID(), 1, nil)
	if err != nil {
		return err
	}
	if len(page.GetMessages()) == 0 {
		return errors.New("the conversation has no messages")
	}
	messageID := page.GetMessages()[0].GetMessageID()
	h.report(ctx, fmt.Sprintf("The newest message of its history is the conversation's latest message: %t.", messageID == conversation.GetLatestMessageID()))
	return h.client.MarkRead(ctx, conversation.GetConversationID(), messageID)
}

func (h *helper) repeatMarkingRead(
	ctx context.Context, conversation *gmproto.Conversation, markRead func(ctx context.Context) error,
) error {
	durations := make([]time.Duration, 0, readRoundCount)
	for round := range readRoundCount {
		if err := h.markUnreadAndCheck(ctx, conversation); err != nil {
			return fmt.Errorf("round %d of %d: %w", round+1, readRoundCount, err)
		}
		duration, err := h.changeAndWait(ctx, conversation, false, markRead)
		if err != nil {
			return fmt.Errorf("round %d of %d, mark the conversation read: %w", round+1, readRoundCount, err)
		}
		durations = append(durations, duration)
	}
	h.report(ctx, fmt.Sprintf("Marked it unread and read %d times. Until the phone showed it read: %s.", readRoundCount, summary(durations)))
	return nil
}

// restore leaves the conversation read, as it was, even if the window asked to stop.
func (h *helper) restore(ctx context.Context, conversation *gmproto.Conversation) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), restoreTimeout)
	defer cancel()
	current, err := h.client.GetConversation(ctx, conversation.GetConversationID())
	if err == nil && current.GetLatestMessageID() != conversation.GetLatestMessageID() {
		h.report(ctx, "A message arrived in the conversation used for the test, so that conversation is left as it is, for you to read.")
		return
	}
	if err == nil && current.GetUnread() {
		_, err = h.changeAndWait(ctx, conversation, false, func(ctx context.Context) error {
			return h.client.MarkRead(ctx, conversation.GetConversationID(), conversation.GetLatestMessageID())
		})
	}
	if err != nil {
		h.fail(ctx, "The conversation used for the test may still show as unread on the Pixel. It is your oldest SMS conversation with one person", err)
		return
	}
	h.report(ctx, "The conversation used for the test is read again, as it was.")
}

func (h *helper) markUnreadAndCheck(ctx context.Context, conversation *gmproto.Conversation) error {
	_, err := h.changeAndWait(ctx, conversation, true, func(ctx context.Context) error { return h.markUnread(ctx, conversation) })
	if err != nil {
		return fmt.Errorf("mark the conversation unread: %w", err)
	}
	return nil
}

// changeAndWait makes a change, and answers how long it took until the phone showed it, or errNotShown.
func (h *helper) changeAndWait(
	ctx context.Context, conversation *gmproto.Conversation, unread bool, change func(ctx context.Context) error,
) (time.Duration, error) {
	start := time.Now()
	if err := change(ctx); err != nil {
		return 0, err
	}
	for time.Since(start) < settleTimeout {
		current, err := h.client.GetConversation(ctx, conversation.GetConversationID())
		if err != nil {
			return 0, fmt.Errorf("ask for the conversation after a change: %w", err)
		}
		if current.GetUnread() == unread {
			return time.Since(start), nil
		}
		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-time.After(settleInterval):
		}
	}
	return 0, errNotShown
}

func (h *helper) markUnread(ctx context.Context, conversation *gmproto.Conversation) error {
	conversationID := conversation.GetConversationID()
	result, err := h.client.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
		Action:         gmproto.ConversationActionStatus_MARK_UNREAD,
		ConversationID: conversationID,
		// Google's own web client sends the conversation's ID in the field for a deletion with every action.
		Data: &gmproto.UpdateConversationRequest_DeleteData{DeleteData: &gmproto.DeleteConversationData{ConversationID: conversationID}},
	})
	if err != nil {
		return fmt.Errorf("ask for it: %w", err)
	}
	if !result.GetSuccess() {
		return errors.New("the phone refused")
	}
	return nil
}

func summary(durations []time.Duration) string {
	if len(durations) == 0 {
		return "nothing to time"
	}
	sorted := slices.Sorted(slices.Values(durations))
	return fmt.Sprintf("%s in the middle, %s at the slowest", rounded(sorted[len(sorted)/2]), rounded(sorted[len(sorted)-1]))
}

func rounded(duration time.Duration) time.Duration {
	return duration.Round(10 * time.Millisecond)
}

package messaging

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

const (
	minCopyRetryInterval = time.Minute
	maxCopyRetryInterval = 30 * time.Minute
	// The contacts are copied, and every conversation is listed, once in this long. In between, only what changed is.
	fullCopyInterval = 24 * time.Hour
	// The phone's clock and the Mac's differ by less than this.
	maxClockDifference = 10 * time.Minute
	// Leaves the phone room to answer the window while it answers for the history.
	historyPageInterval = 500 * time.Millisecond
	// One conversation that can't be copied doesn't hold up the others. This many in a row mean that the phone is gone.
	maxFailureCount = 3
)

// RequestCopy has Run bring the store in step with the phone, as is due after each connection. It doesn't block.
func (s *Service) RequestCopy() {
	select {
	case s.copyRequests <- struct{}{}:
	default:
		// One is due already.
	}
}

// runCopying copies what the phone holds into the store, each time a copy is due, until its context ends. A copy that
// fails is tried again, and goes on where it stopped.
func (s *Service) runCopying(ctx context.Context) {
	retryInterval := minCopyRetryInterval
	var retryTimes <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-s.copyRequests:
			retryInterval = minCopyRetryInterval
		case <-retryTimes:
		}
		retryTimes = nil
		err := s.copyAll(ctx)
		if err == nil || ctx.Err() != nil {
			continue
		}
		if errors.Is(err, store.ErrPhoneChanged) {
			// The copy of the next phone comes with a request of its own.
			slog.InfoContext(ctx, "The phone changed during a copy")
			continue
		}
		slog.ErrorContext(ctx, "Could not copy the phone's messages", "retryIn", retryInterval, "err", err)
		retryTimes = time.After(retryInterval)
		retryInterval = min(2*retryInterval, maxCopyRetryInterval)
	}
}

func (s *Service) copyAll(ctx context.Context) error {
	ctx = s.store.ForPhone(ctx)
	contactsTime, err := s.store.ContactsTime(ctx)
	if err != nil {
		return err
	}
	isFull := time.Since(contactsTime) > fullCopyInterval
	if isFull {
		s.listTime = time.Time{}
	}
	if err := s.copyConversations(ctx); err != nil {
		return err
	}
	// Contacts that can't be listed don't hold up the messages.
	var contactsErr error
	if isFull {
		contactsErr = s.copyContacts(ctx)
	}
	return errors.Join(contactsErr, s.copyMessages(ctx))
}

func (s *Service) copyContacts(ctx context.Context) error {
	contacts, err := s.phone.ListContacts(ctx)
	if err != nil {
		return fmt.Errorf("list the phone's contacts: %w", err)
	}
	return s.store.ReplaceContacts(ctx, contacts, time.Now())
}

// copyMessages copies the messages that the store lacks, the newest ones first.
func (s *Service) copyMessages(ctx context.Context) error {
	progresses, err := s.store.ListCopyProgress(ctx)
	if err != nil {
		return err
	}
	if err := forEach(ctx, progresses, s.fillGap); err != nil {
		return err
	}
	return s.copyHistory(ctx)
}

// forEach goes on past a conversation that fails, until too many in a row do, and answers every failure. One that was
// deleted meanwhile has nothing left to copy.
func forEach(
	ctx context.Context, progresses []store.CopyProgress, copyOne func(context.Context, store.CopyProgress) error,
) error {
	var errs []error
	failureCount := 0
	for _, progress := range progresses {
		err := copyOne(ctx, progress)
		if err == nil || errors.Is(err, store.ErrNotFound) {
			failureCount = 0
			continue
		}
		errs = append(errs, err)
		if failureCount++; failureCount == maxFailureCount || ctx.Err() != nil {
			break
		}
	}
	return errors.Join(errs...)
}

// copyConversations lists the phone's conversations into the store: all of them the first time, and later those that
// had a message since.
func (s *Service) copyConversations(ctx context.Context) error {
	listStartTime := time.Now()
	listedIDs := map[string]bool{}
	for _, folder := range []store.Folder{store.FolderInbox, store.FolderArchive, store.FolderSpam} {
		pageToken := ""
		for {
			ctx := s.store.ForPhone(ctx)
			conversations, nextPageToken, err := s.phone.ListConversations(ctx, folder, pageToken)
			if err != nil {
				return fmt.Errorf("list the phone's conversations in %s: %w", folder, err)
			}
			if err := s.store.SaveConversations(ctx, conversations); err != nil {
				return err
			}
			s.notify(ctx, Event{Kind: EventConversationsChanged})
			hasNews := false
			for _, conversation := range conversations {
				listedIDs[conversation.ID] = true
				hasNews = hasNews || conversation.LastMessage.Time.After(s.listTime.Add(-maxClockDifference))
			}
			// A page may hold nothing but conversations that are deleted on the phone.
			if nextPageToken == "" || len(conversations) > 0 && !hasNews {
				break
			}
			pageToken = nextPageToken
		}
	}
	if s.listTime.IsZero() {
		if err := s.removeUnlisted(ctx, listedIDs); err != nil {
			return err
		}
	}
	s.listTime = listStartTime
	return nil
}

// removeUnlisted deletes the conversations that the phone's whole list lacks, once the phone confirms that each is gone.
func (s *Service) removeUnlisted(ctx context.Context, listedIDs map[string]bool) error {
	progresses, err := s.store.ListCopyProgress(ctx)
	if err != nil {
		return err
	}
	for _, progress := range progresses {
		if listedIDs[progress.ConversationID] {
			continue
		}
		ctx := s.store.ForPhone(ctx)
		_, err := s.phone.GetConversation(ctx, progress.ConversationID)
		if err == nil {
			continue
		}
		if !errors.Is(err, store.ErrNotFound) {
			return fmt.Errorf("ask the phone for unlisted conversation %s: %w", progress.ConversationID, err)
		}
		if err := s.HandleConversationRemoved(ctx, progress.ConversationID); err != nil {
			return err
		}
	}
	return nil
}

// CopyConversation copies a conversation's newest messages if the store lacks them, ahead of Run, for the window that
// opened it.
func (s *Service) CopyConversation(ctx context.Context, conversationID string) error {
	ctx = s.store.ForPhone(ctx)
	progress, err := s.store.GetCopyProgress(ctx, conversationID)
	if err != nil {
		return err
	}
	return s.fillGap(ctx, progress)
}

// fillGap copies the messages between the newest one on the phone and the time up to which the store has no gap. For a
// conversation new to the store that is one page, and its history goes on from there.
func (s *Service) fillGap(ctx context.Context, progress store.CopyProgress) error {
	if !progress.LastMessageTime.After(progress.FilledTime) {
		return nil
	}
	ctx = s.store.ForPhone(ctx)
	isNew := progress.FilledTime.IsZero()
	filledTime := progress.LastMessageTime
	var messages []store.Message
	var next store.HistoryPosition
	for {
		page, nextPosition, err := s.phone.ListMessages(ctx, progress.ConversationID, next)
		if err != nil {
			return fmt.Errorf("list the newest messages of conversation %s: %w", progress.ConversationID, err)
		}
		messages, next = append(messages, page...), nextPosition
		if isNew || next.IsComplete {
			break
		}
		if len(messages) > 0 && !messages[len(messages)-1].SentTime.After(progress.FilledTime) {
			break
		}
	}
	if len(messages) > 0 && messages[0].SentTime.After(filledTime) {
		filledTime = messages[0].SentTime.Time
	}
	messages, err := s.withoutDeleted(ctx, messages)
	if err != nil {
		return err
	}
	var history *store.HistoryPosition
	if isNew {
		history = &next
	}
	if err := s.store.SaveNewestMessages(ctx, progress.ConversationID, messages, filledTime, history); err != nil {
		return err
	}
	s.notify(ctx, Event{Kind: EventMessagesChanged, ConversationID: progress.ConversationID})
	return nil
}

// copyHistory copies every conversation's older messages, the latest conversation first. It gives way to a copy that
// became due, which comes back to it.
func (s *Service) copyHistory(ctx context.Context) error {
	progresses, err := s.store.ListCopyProgress(ctx)
	if err != nil {
		return err
	}
	copied := Copy{ConversationCount: len(progresses)}
	var incomplete []store.CopyProgress
	for _, progress := range progresses {
		if progress.History.IsComplete {
			copied.CompleteCount++
		} else {
			incomplete = append(incomplete, progress)
		}
	}
	atStart := copied
	s.notify(ctx, Event{Kind: EventCopyChanged, Copy: &atStart})
	return forEach(ctx, incomplete, func(ctx context.Context, progress store.CopyProgress) error {
		isComplete, err := s.copyHistoryOf(ctx, progress)
		switch {
		case errors.Is(err, store.ErrNotFound):
			copied.ConversationCount--
		case err != nil || !isComplete:
			return err
		default:
			copied.CompleteCount++
		}
		latest := copied
		s.notify(ctx, Event{Kind: EventCopyChanged, Copy: &latest})
		return nil
	})
}

// copyHistoryOf copies a conversation's older messages, and answers whether it got to the first.
func (s *Service) copyHistoryOf(ctx context.Context, progress store.CopyProgress) (bool, error) {
	position := progress.History
	for !position.IsComplete {
		if len(s.copyRequests) > 0 {
			return false, nil
		}
		ctx := s.store.ForPhone(ctx)
		messages, next, err := s.phone.ListMessages(ctx, progress.ConversationID, position)
		if err != nil {
			return false, fmt.Errorf("list the older messages of conversation %s: %w", progress.ConversationID, err)
		}
		if messages, err = s.withoutDeleted(ctx, messages); err != nil {
			return false, err
		}
		if err := s.store.SaveOlderMessages(ctx, progress.ConversationID, messages, next); err != nil {
			return false, err
		}
		position = next
		s.notify(ctx, Event{Kind: EventMessagesChanged, ConversationID: progress.ConversationID})
		if err := sleep(ctx, historyPageInterval); err != nil {
			return false, err
		}
	}
	return true, nil
}

func sleep(ctx context.Context, interval time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(interval):
		return nil
	}
}

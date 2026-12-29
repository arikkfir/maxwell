// Package messaging is what Maxwell does with the owner's messages: it keeps the store in step with the phone, answers
// the Messages window from the store alone, and has the phone send and change what the window asks. The program's
// transport calls it, and the package gmessages is the phone behind it.
package messaging

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

const (
	maxPageItemCount = 1000
	// A message older than this, even by a phone's clock that is behind, was not waited for: it is one the Mac missed.
	maxArrivalAge = maxClockDifference + 5*time.Minute
)

// Service is the domain. One serves the whole program.
type Service struct {
	store *store.Store
	phone Phone
	// notify must not block.
	notify func(ctx context.Context, event Event)
	// outgoingMessages wait for the phone to send them.
	outgoingMessages chan OutgoingMessage
	// copyRequests holds a request while a copy is due.
	copyRequests chan struct{}
	// requestedAttachments holds an attachmentKey for each whole file that this run asked the phone to upload.
	requestedAttachments sync.Map
	// listTime is when runCopying last listed the phone's conversations. Zero makes it list them all.
	listTime time.Time
}

// NewService makes the domain, and puts the store right after an earlier run that was cut short.
func NewService(
	ctx context.Context, messageStore *store.Store, phone Phone, notify func(ctx context.Context, event Event),
) (*Service, error) {
	if err := messageStore.EndInterruptedMessages(ctx); err != nil {
		return nil, fmt.Errorf("start messaging: %w", err)
	}
	return &Service{
		store: messageStore, phone: phone, notify: notify,
		outgoingMessages: make(chan OutgoingMessage, maxWaitingMessageCount), copyRequests: make(chan struct{}, 1),
	}, nil
}

// Run sends what waits to be sent, and keeps the store in step with the phone, until its context ends.
func (s *Service) Run(ctx context.Context) {
	var runs sync.WaitGroup
	runs.Go(func() { s.runSending(ctx) })
	runs.Go(func() { s.runCopying(ctx) })
	runs.Wait()
}

// ListConversations answers the first conversations of a folder, or of all of them, that match the text, and how many
// match in all.
func (s *Service) ListConversations(ctx context.Context, filter store.ConversationFilter, limit int) ([]store.Conversation, int, error) {
	return s.store.ListConversations(ctx, filter, min(limit, maxPageItemCount))
}

// GetConversation answers one conversation, or store.ErrNotFound.
func (s *Service) GetConversation(ctx context.Context, conversationID string) (store.Conversation, error) {
	return s.store.GetConversation(ctx, conversationID)
}

// ListMessages answers a conversation's newest messages, oldest first, and at least those since throughID, if it isn't
// empty.
func (s *Service) ListMessages(ctx context.Context, conversationID string, limit int, throughID string) ([]store.Message, error) {
	return s.store.ListMessages(ctx, conversationID, min(limit, maxPageItemCount), throughID)
}

// SearchMessages answers the newest messages that hold every word of the text, and the conversations they are in.
func (s *Service) SearchMessages(
	ctx context.Context, text string, folder store.Folder, limit int,
) ([]store.Message, []store.Conversation, error) {
	messages, err := s.store.SearchMessages(ctx, text, folder, min(limit, maxPageItemCount))
	if err != nil {
		return nil, nil, err
	}
	conversations := []store.Conversation{}
	knownIDs := map[string]bool{}
	for _, message := range messages {
		if knownIDs[message.ConversationID] {
			continue
		}
		knownIDs[message.ConversationID] = true
		conversation, err := s.store.GetConversation(ctx, message.ConversationID)
		if err != nil {
			return nil, nil, err
		}
		conversations = append(conversations, conversation)
	}
	return messages, conversations, nil
}

// ListContacts answers the first contacts whose name or number holds the text.
func (s *Service) ListContacts(ctx context.Context, text string, limit int) ([]store.Contact, error) {
	return s.store.ListContacts(ctx, text, min(limit, maxPageItemCount))
}

// Failure is an item of a batch that failed, and why.
type Failure struct {
	ID     string `json:"id"`
	Reason string `json:"reason"`
}

// ChangeConversations makes a change to many conversations, past the ones that fail, which it answers.
func (s *Service) ChangeConversations(ctx context.Context, conversationIDs []string, change Change) []Failure {
	return s.forEachID(ctx, conversationIDs, func(ctx context.Context, conversationID string) error {
		return s.changeConversation(ctx, conversationID, change)
	})
}

// DeleteMessages deletes many messages, past the ones that fail, which it answers.
func (s *Service) DeleteMessages(ctx context.Context, messageIDs []string) []Failure {
	return s.forEachID(ctx, messageIDs, s.deleteMessage)
}

func (s *Service) forEachID(ctx context.Context, ids []string, do func(ctx context.Context, id string) error) []Failure {
	failures := []Failure{}
	for _, id := range ids {
		if err := do(ctx, id); err != nil {
			slog.ErrorContext(ctx, "An item of a batch failed", "err", err)
			failures = append(failures, Failure{ID: id, Reason: s.phone.Explain(err)})
		}
	}
	return failures
}

// changeConversation has the phone make a change, and then makes it in the store.
func (s *Service) changeConversation(ctx context.Context, conversationID string, change Change) error {
	ctx = s.store.ForPhone(ctx)
	conversation, err := s.store.GetConversation(ctx, conversationID)
	if err != nil {
		return err
	}
	if err := s.phone.ChangeConversation(ctx, conversation, change); err != nil {
		return fmt.Errorf("have the phone %s conversation %s: %w", change, conversationID, err)
	}
	if change == ChangeDelete {
		return s.HandleConversationRemoved(s.store.ForPhone(ctx), conversationID)
	}
	if err := s.store.ChangeConversation(ctx, conversationID, change.apply); err != nil {
		return err
	}
	s.notify(ctx, Event{Kind: EventConversationsChanged})
	return nil
}

// apply makes the change to a conversation as the store holds it. ChangeDelete leaves none to make it to.
func (change Change) apply(conversation *store.Conversation) {
	switch change {
	case ChangeMarkRead, ChangeMarkUnread:
		conversation.IsUnread = change == ChangeMarkUnread
	case ChangeArchive:
		conversation.Folder = store.FolderArchive
	case ChangeRestore:
		conversation.Folder = store.FolderInbox
	case ChangeBlock:
		conversation.Folder = store.FolderBlocked
	case ChangeReportSpam:
		conversation.Folder = store.FolderSpam
	}
}

// deleteMessage deletes a message on the phone and in the store. One that the phone hasn't copied back is only in the
// store, and withoutDeleted deletes the copy if it still comes.
func (s *Service) deleteMessage(ctx context.Context, messageID string) error {
	ctx = s.store.ForPhone(ctx)
	message, err := s.store.GetMessage(ctx, messageID)
	if err != nil {
		return err
	}
	if !message.IsPending() {
		if err := s.phone.DeleteMessage(ctx, messageID); err != nil {
			return fmt.Errorf("have the phone delete message %s: %w", messageID, err)
		}
	}
	return s.HandleMessageRemoved(s.store.ForPhone(ctx), message.ConversationID, messageID)
}

// Forget empties the store, once the phone is no longer paired.
func (s *Service) Forget(ctx context.Context) error {
	if err := s.store.Clear(ctx); err != nil {
		return err
	}
	s.requestedAttachments.Clear()
	s.notify(ctx, Event{Kind: EventConversationsChanged})
	return nil
}

// ForPhone gives the context that a handler takes. A connection takes one when it starts, which ties it to the phone that
// is paired then: once that phone is forgotten or replaced, the handlers refuse it with store.ErrPhoneChanged. Of that one
// it takes another for each thing the phone tells, as soon as it comes, before it waits for its turn: then a handler
// doesn't bring back what was deleted meanwhile.
func (s *Service) ForPhone(ctx context.Context) context.Context {
	return s.store.ForPhone(ctx)
}

// HandlePhone takes the ID of the phone that is paired. Another phone than before begins with an empty store, to which
// the connection that names it is tied from then on.
func (s *Service) HandlePhone(ctx context.Context, phoneID string) error {
	isEmptied, err := s.store.SetPhone(ctx, phoneID)
	if err != nil {
		return err
	}
	if isEmptied {
		slog.InfoContext(ctx, "Another phone is paired, so the store begins anew")
		s.requestedAttachments.Clear()
		s.notify(ctx, Event{Kind: EventConversationsChanged})
		s.RequestCopy()
	}
	return nil
}

// HandleConversation takes a conversation that changed on the phone.
func (s *Service) HandleConversation(ctx context.Context, conversation store.Conversation) error {
	if err := s.store.SaveConversations(ctx, []store.Conversation{conversation}); err != nil {
		return err
	}
	s.notify(ctx, Event{Kind: EventConversationsChanged})
	return nil
}

// HandleConversationRemoved takes the end of a conversation on the phone.
func (s *Service) HandleConversationRemoved(ctx context.Context, conversationID string) error {
	if err := s.store.RemoveConversations(ctx, []string{conversationID}); err != nil {
		return err
	}
	s.notify(ctx, Event{Kind: EventConversationsChanged})
	return nil
}

// HandleMessage takes a message that arrived or changed on the phone. isOld tells that the phone repeats it.
func (s *Service) HandleMessage(ctx context.Context, message store.Message, isOld bool) error {
	kept, err := s.withoutDeleted(ctx, []store.Message{message})
	if err != nil || len(kept) == 0 {
		return err
	}
	hasArrived := false
	conversation, err := s.conversationOf(ctx, message)
	if err == nil {
		hasArrived, err = s.store.SaveMessage(ctx, message)
	}
	if errors.Is(err, store.ErrNotFound) {
		slog.InfoContext(ctx, "A message's conversation was deleted meanwhile", "messageID", message.ID)
		return nil
	}
	if err != nil {
		return err
	}
	s.notifyOfMessage(ctx, message.ConversationID)
	isWanted := conversation.Folder == store.FolderInbox || conversation.Folder == store.FolderArchive
	isRecent := time.Since(message.SentTime.Time) < maxArrivalAge
	if hasArrived && !isOld && isRecent && isWanted && message.State == store.MessageStateReceived {
		s.notify(ctx, Event{Kind: EventMessageArrived, Conversation: &conversation, Message: &message})
	}
	return nil
}

// HandleMessageRemoved takes the end of a message on the phone.
func (s *Service) HandleMessageRemoved(ctx context.Context, conversationID, messageID string) error {
	if err := s.store.RemoveMessages(ctx, []string{messageID}); err != nil {
		return err
	}
	s.notifyOfMessage(ctx, conversationID)
	return nil
}

// withoutDeleted answers the phone's messages but for those that the owner deleted here before the phone's copy came,
// which it has the phone delete.
func (s *Service) withoutDeleted(ctx context.Context, messages []store.Message) ([]store.Message, error) {
	kept := make([]store.Message, 0, len(messages))
	for _, message := range messages {
		isDeleted := false
		if message.RequestID != "" {
			var err error
			if isDeleted, err = s.store.IsRequestDeleted(ctx, message.RequestID); err != nil {
				return nil, err
			}
		}
		if !isDeleted {
			kept = append(kept, message)
			continue
		}
		if err := s.phone.DeleteMessage(ctx, message.ID); err != nil {
			// It stays on the phone alone, until the phone sends it again.
			slog.ErrorContext(ctx, "Could not have the phone delete a message", "messageID", message.ID, "err", err)
		}
		// The copy may have come while the owner was deleting.
		if err := s.HandleMessageRemoved(ctx, message.ConversationID, message.ID); err != nil {
			return nil, err
		}
	}
	return kept, nil
}

// conversationOf answers a message's conversation, which the phone may tell of only after its first message.
func (s *Service) conversationOf(ctx context.Context, message store.Message) (store.Conversation, error) {
	conversation, err := s.store.GetConversation(ctx, message.ConversationID)
	if !errors.Is(err, store.ErrNotFound) {
		return conversation, err
	}
	if conversation, err = s.phone.GetConversation(ctx, message.ConversationID); err != nil {
		return conversation, fmt.Errorf("get the conversation of message %s: %w", message.ID, err)
	}
	slog.InfoContext(ctx, "A message arrived before its conversation", "conversationID", conversation.ID)
	return conversation, s.store.SaveConversations(ctx, []store.Conversation{conversation})
}

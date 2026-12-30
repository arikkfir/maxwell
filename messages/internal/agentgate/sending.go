package agentgate

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

const (
	// The phone sends one message after another, and says so for each. After this, a batch stops waiting to hear.
	maxSendingDuration = 10 * time.Minute
	sentCheckInterval  = 200 * time.Millisecond
)

func (s *Service) sendMessages(ctx context.Context, call Call) (any, error) {
	input, err := decode[agenttools.SendMessagesInput](call)
	if err != nil {
		return nil, err
	}
	var requestIDs, recipients []string
	for _, message := range input.Messages {
		requestIDs = append(requestIDs, message.RequestID.String())
		recipient := strings.Join(message.Numbers, ", ")
		if message.ConversationID != "" {
			recipient = s.nameConversations(ctx, []string{message.ConversationID})
		}
		recipients = append(recipients, recipient)
	}
	if len(withoutRepeats(requestIDs)) < len(requestIDs) {
		return nil, refusal("Two of the messages have the same requestID. Make a new one for each message. Nothing was sent.")
	}
	recipients = withoutRepeats(recipients)
	return s.runBatch(ctx, call, nameSome(recipients, len(recipients)), requestIDs, func(ctx context.Context, save saveItem) {
		s.send(ctx, input.Messages, save)
	})
}

// sending is a message on its way.
type sending struct {
	message        agenttools.OutgoingMessage
	contentSHA256  []byte
	conversationID string
	// isRepeated tells that an earlier call had the message sent, so that only its result is due.
	isRepeated bool
	err        error
}

// send finds out where the messages go, has them sent in their order, and waits for the phone to say how each ended.
func (s *Service) send(ctx context.Context, messages []agenttools.OutgoingMessage, save saveItem) {
	sendings := make([]sending, len(messages))
	s.forEach(ctx, len(messages), func(position int) { sendings[position] = s.prepare(ctx, messages[position]) })
	if ctx.Err() != nil {
		return
	}
	for position := range sendings {
		sent := &sendings[position]
		if sent.err == nil && !sent.isRepeated {
			save(position, store.AgentBatchItem{Outcome: store.BatchOutcomeStarted, ConversationID: sent.conversationID})
			sent.err = s.lineUp(ctx, sent)
		}
		if sent.err != nil {
			item := s.outcomeOf(ctx, sent.err)
			item.ConversationID = sent.conversationID
			save(position, item)
		}
	}
	ctx, cancel := context.WithTimeout(ctx, maxSendingDuration)
	defer cancel()
	for position, sent := range sendings {
		if sent.err == nil {
			save(position, s.awaitSent(ctx, sent))
		}
	}
}

// prepare finds a message's conversation, and whether it was sent before.
func (s *Service) prepare(ctx context.Context, message agenttools.OutgoingMessage) sending {
	prepared := sending{message: message}
	content := message
	content.RequestID = uuid.UUID{}
	contentJSON, err := json.Marshal(content)
	if err != nil {
		prepared.err = fmt.Errorf("hash the message of request %s: %w", message.RequestID, err)
		return prepared
	}
	contentSHA256 := sha256.Sum256(contentJSON)
	prepared.contentSHA256 = contentSHA256[:]
	prepared.isRepeated, prepared.err = s.store.HasAgentMessage(ctx, message.RequestID.String(), prepared.contentSHA256)
	if errors.Is(prepared.err, store.ErrOtherMessage) {
		prepared.err = errRepeatedRequestID
	}
	if prepared.err != nil || prepared.isRepeated {
		return prepared
	}
	prepared.conversationID, prepared.err = s.findRecipient(ctx, message)
	return prepared
}

const errRepeatedRequestID refusal = "This requestID was used for another message. Make a new one for each message."

// findRecipient answers the conversation that a message goes to, if agents may write in it.
func (s *Service) findRecipient(ctx context.Context, message agenttools.OutgoingMessage) (string, error) {
	if (message.ConversationID == "") == (len(message.Numbers) == 0) {
		return "", refusal("Give either a conversationID or numbers.")
	}
	if strings.TrimSpace(message.Text) == "" {
		return "", refusal("The text is empty.")
	}
	conversationID := message.ConversationID
	if conversationID == "" {
		if err := s.agents().CheckNumbers(ctx, message.Numbers); err != nil {
			return "", err
		}
		started, err := s.messages.StartConversation(ctx, message.Numbers)
		if err != nil {
			return "", err
		}
		conversationID = started.ID
	} else if _, err := s.findConversation(ctx, conversationID); err != nil {
		return "", err
	}
	if err := s.agents().CheckRecipient(ctx, conversationID); err != nil {
		return "", err
	}
	conversation, err := s.findConversation(ctx, conversationID)
	if err != nil {
		return "", err
	}
	if conversation.IsReadOnly {
		return "", refusal("Nobody can answer in this conversation.")
	}
	if message.ReplyToID == "" {
		return conversationID, nil
	}
	answered, err := s.agents().GetMessage(ctx, message.ReplyToID)
	if errors.Is(err, store.ErrNotFound) || err == nil && answered.ConversationID != conversationID {
		return "", refusal("The message that replyToID names isn't in this conversation.")
	}
	return conversationID, err
}

// lineUp writes the request down, and only then has the message sent. If Maxwell ends in between, the message is lost
// and reported as unknown, which does less harm than one sent twice.
func (s *Service) lineUp(ctx context.Context, sent *sending) error {
	requestID := sent.message.RequestID.String()
	isNew, err := s.store.AddAgentMessage(ctx, requestID, sent.contentSHA256)
	if errors.Is(err, store.ErrOtherMessage) {
		return errRepeatedRequestID
	}
	if err != nil || !isNew {
		return err
	}
	return s.messages.SendMessage(ctx, messaging.OutgoingMessage{
		RequestID: requestID, ConversationID: sent.conversationID, Text: sent.message.Text, ReplyToID: sent.message.ReplyToID,
	})
}

// awaitSent waits for the phone to say how the sending of a message ended.
func (s *Service) awaitSent(ctx context.Context, sent sending) store.AgentBatchItem {
	unknown := store.AgentBatchItem{Outcome: store.BatchOutcomeUnknown, ConversationID: sent.conversationID}
	for {
		message, err := s.agents().GetRequestedMessage(ctx, sent.message.RequestID.String())
		switch {
		case ctx.Err() != nil:
			unknown.Reason = "The phone hasn't said yet whether it sent the message."
			return unknown
		case errors.Is(err, store.ErrNotFound):
			unknown.Reason = "The message isn't on the Mac any more."
			return unknown
		case err != nil:
			return s.outcomeOf(ctx, err)
		}
		item := store.AgentBatchItem{Reason: message.StateText, ConversationID: message.ConversationID}
		switch message.State {
		case store.MessageStateSending:
		case store.MessageStateFailed:
			item.Outcome = store.BatchOutcomeFailed
			return item
		case store.MessageStateUnknown:
			item.Outcome = store.BatchOutcomeUnknown
			return item
		default:
			item.Outcome, item.Reason = store.BatchOutcomeDone, ""
			return item
		}
		select {
		case <-ctx.Done():
		case <-time.After(sentCheckInterval):
		}
	}
}

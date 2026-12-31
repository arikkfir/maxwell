package messaging

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"uuid"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

const (
	maxWaitingMessageCount = 1000
	// What http.DetectContentType looks at.
	sniffedByteCount = 512
)

var errTooManyWaiting = errors.New("too many messages wait to be sent")

// StartConversation answers the conversation with these numbers, and has the phone start one if there is none.
func (s *Service) StartConversation(ctx context.Context, numbers []string) (store.Conversation, error) {
	ctx = s.store.ForPhone(ctx)
	conversation, err := s.phone.StartConversation(ctx, numbers)
	if err != nil {
		return store.Conversation{}, fmt.Errorf("start a conversation with %d numbers: %w", len(numbers), err)
	}
	return conversation, s.HandleConversation(ctx, conversation)
}

// SendMessage puts a message in line for the phone to send. The window sees it at once, as one that is being sent, and
// later how that ended. Messages go out in the order they came.
func (s *Service) SendMessage(ctx context.Context, outgoing OutgoingMessage) error {
	if _, err := uuid.Parse(outgoing.RequestID); err != nil {
		return fmt.Errorf("send a message with request ID %q: %w", outgoing.RequestID, err)
	}
	pending, err := pendingMessage(outgoing)
	if err != nil {
		return err
	}
	if _, err := s.store.SavePendingMessage(ctx, pending); err != nil {
		return err
	}
	s.notifyOfMessage(ctx, outgoing.ConversationID)
	select {
	case s.outgoingMessages <- outgoing:
		return nil
	default:
		return s.endSending(ctx, outgoing, errTooManyWaiting)
	}
}

// runSending has the phone send one message after another, until its context ends.
func (s *Service) runSending(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case outgoing := <-s.outgoingMessages:
			err := s.send(ctx, outgoing)
			if err == nil {
				// The phone's copy of it says the rest.
				continue
			}
			slog.ErrorContext(ctx, "Could not send a message", "requestID", outgoing.RequestID, "err", err)
			if err := s.endSending(ctx, outgoing, err); err != nil {
				slog.ErrorContext(ctx, "Could not write how a message ended", "requestID", outgoing.RequestID, "err", err)
			}
		}
	}
}

// send has the phone send a message, unless the owner deleted it while it waited.
func (s *Service) send(ctx context.Context, outgoing OutgoingMessage) error {
	isWaiting, err := s.store.HasPendingMessage(ctx, outgoing.RequestID)
	if err != nil || !isWaiting {
		return err
	}
	return s.phone.SendMessage(ctx, outgoing)
}

// endSending writes that a message failed, or that nobody knows its fate. It is not sent again by itself.
func (s *Service) endSending(ctx context.Context, outgoing OutgoingMessage, sendErr error) error {
	state := store.MessageStateFailed
	if errors.Is(sendErr, ErrOutcomeUnknown) {
		state = store.MessageStateUnknown
	}
	// The program may be ending, but the message still ended.
	err := s.store.EndPendingMessage(context.WithoutCancel(ctx), outgoing.RequestID, state, s.phone.Explain(sendErr))
	s.notifyOfMessage(ctx, outgoing.ConversationID)
	return err
}

func pendingMessage(outgoing OutgoingMessage) (store.Message, error) {
	pending := store.Message{
		ConversationID: outgoing.ConversationID,
		RequestID:      outgoing.RequestID,
		ReplyToID:      outgoing.ReplyToID,
		Text:           outgoing.Text,
		SentTime:       store.Timestamp{Time: time.Now()},
	}
	if outgoing.FilePath == "" {
		return pending, nil
	}
	info, err := os.Stat(outgoing.FilePath)
	if err != nil {
		return store.Message{}, fmt.Errorf("look at the file to send: %w", err)
	}
	mediaType, err := FileMediaType(outgoing.FilePath)
	if err != nil {
		return store.Message{}, err
	}
	pending.Attachments = []store.Attachment{{
		Name: filepath.Base(outgoing.FilePath), MediaType: mediaType, ByteCount: info.Size(),
	}}
	return pending, nil
}

// FileMediaType answers the media type of a file to send, by its name, or by its content when the name doesn't tell.
func FileMediaType(path string) (mediaType string, err error) {
	mediaType, _, _ = strings.Cut(mime.TypeByExtension(filepath.Ext(path)), ";")
	if mediaType != "" {
		return mediaType, nil
	}
	file, err := os.Open(path)
	if err != nil {
		return "", fmt.Errorf("open the file to send: %w", err)
	}
	start, err := io.ReadAll(io.LimitReader(file, sniffedByteCount))
	if err = errors.Join(err, file.Close()); err != nil {
		return "", fmt.Errorf("read the start of the file to send: %w", err)
	}
	mediaType, _, _ = strings.Cut(http.DetectContentType(start), ";")
	return mediaType, nil
}

func (s *Service) notifyOfMessage(ctx context.Context, conversationID string) {
	s.notify(ctx, Event{Kind: EventMessagesChanged, ConversationID: conversationID})
	s.notify(ctx, Event{Kind: EventConversationsChanged})
}

// FetchAttachment answers the path of an attachment's file, which it fetches the first time. While the phone has
// uploaded only the thumbnail, that is what it answers, and the path is empty while the phone has uploaded nothing. The
// message arrives again once there is more.
func (s *Service) FetchAttachment(ctx context.Context, messageID, partID string) (string, error) {
	ctx = s.store.ForPhone(ctx)
	message, err := s.store.GetMessage(ctx, messageID)
	if err != nil {
		return "", err
	}
	for _, attachment := range message.Attachments {
		if attachment.PartID == partID {
			return s.fetchAttachment(ctx, messageID, attachment)
		}
	}
	return "", fmt.Errorf("message %s has no attachment %q: %w", messageID, partID, store.ErrNotFound)
}

func (s *Service) fetchAttachment(ctx context.Context, messageID string, attachment store.Attachment) (string, error) {
	if attachment.MediaID == "" {
		if err := s.requestAttachment(ctx, attachmentKey{messageID, attachment.PartID}); err != nil {
			return "", err
		}
	}
	path := s.store.AttachmentPath(attachment)
	if path == "" {
		return "", nil
	}
	_, err := os.Stat(path)
	if !errors.Is(err, os.ErrNotExist) {
		return path, err
	}
	content, err := s.phone.FetchAttachment(ctx, attachment)
	if err != nil {
		return "", fmt.Errorf("fetch attachment %q of message %s: %w", attachment.PartID, messageID, err)
	}
	return s.store.SaveAttachmentFile(ctx, messageID, attachment, content)
}

type attachmentKey struct{ messageID, partID string }

// requestAttachment asks the phone once to upload the whole of an attachment. The next run asks again, in case the
// phone's answer never came.
func (s *Service) requestAttachment(ctx context.Context, key attachmentKey) error {
	if _, isRequested := s.requestedAttachments.LoadOrStore(key, true); isRequested {
		return nil
	}
	if err := s.phone.RequestAttachment(ctx, key.messageID, key.partID); err != nil {
		s.requestedAttachments.Delete(key)
		return fmt.Errorf("ask the phone for the whole of attachment %q of message %s: %w", key.partID, key.messageID, err)
	}
	return nil
}

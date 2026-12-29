package messaging

import (
	"context"
	"errors"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// ErrOutcomeUnknown is returned by a send that the phone may still carry out, or have carried out.
var ErrOutcomeUnknown = errors.New("nobody knows whether the phone did it")

// Phone is the paired phone's Google Messages. Its methods block until the phone answers. What happens on the phone by
// itself reaches the Service through its Handle methods.
type Phone interface {
	// ListConversations answers a page of a folder, latest first, and where the next page starts: empty after the last.
	ListConversations(ctx context.Context, folder store.Folder, pageToken string) ([]store.Conversation, string, error)
	// GetConversation answers one conversation, or store.ErrNotFound.
	GetConversation(ctx context.Context, conversationID string) (store.Conversation, error)
	// StartConversation answers the conversation with these numbers, a new one if there is none.
	StartConversation(ctx context.Context, numbers []string) (store.Conversation, error)
	// ChangeConversation makes one change to a conversation. Several may run at a time.
	ChangeConversation(ctx context.Context, conversation store.Conversation, change Change) error
	// ListMessages answers a page of a conversation, newest first, from before the position, or from the newest message
	// if the position's message ID is empty. It also answers where the next page starts.
	ListMessages(ctx context.Context, conversationID string, before store.HistoryPosition) ([]store.Message, store.HistoryPosition, error)
	// SendMessage has the phone send a message. The phone's copy of it then arrives with its request ID.
	SendMessage(ctx context.Context, message OutgoingMessage) error
	// DeleteMessage deletes a message. Several may run at a time.
	DeleteMessage(ctx context.Context, messageID string) error
	// FetchAttachment answers an attachment's content, or that of its thumbnail while the phone has uploaded no more.
	FetchAttachment(ctx context.Context, attachment store.Attachment) ([]byte, error)
	// RequestAttachment asks the phone to upload the whole of an attachment, whose message then arrives again.
	RequestAttachment(ctx context.Context, messageID, partID string) error
	ListContacts(ctx context.Context) ([]store.Contact, error)
	// Explain says to the owner, in a sentence, why any of this failed.
	Explain(err error) string
}

// OutgoingMessage is a message to send.
type OutgoingMessage struct {
	// RequestID is a UUID its sender makes for it.
	RequestID      string
	ConversationID string
	Text           string
	ReplyToID      string
	// FilePath is a file to send along, or empty.
	FilePath string
}

// Change is something the owner can do to a conversation.
type Change string

const (
	ChangeMarkRead   Change = "markRead"
	ChangeMarkUnread Change = "markUnread"
	ChangeArchive    Change = "archive"
	// ChangeRestore moves a conversation from any other folder to the inbox.
	ChangeRestore    Change = "restore"
	ChangeBlock      Change = "block"
	ChangeReportSpam Change = "reportSpam"
	ChangeDelete     Change = "delete"
)

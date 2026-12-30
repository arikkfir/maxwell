package agenttools

import (
	"time"

	"github.com/google/uuid"
)

// How many items a call may name. A larger job takes several calls.
const (
	MaxReadConversationCount   = 100
	MaxMessagesPerConversation = 200
	MaxSurroundingCount        = 10
	MaxOutgoingMessageCount    = 50
	MaxChangeCount             = 500
)

// Folder is where a conversation is kept.
type Folder string

// The folders of Google Messages.
const (
	FolderInbox   Folder = "inbox"
	FolderArchive Folder = "archive"
	FolderSpam    Folder = "spam"
	FolderBlocked Folder = "blocked"
)

// TargetFolder is a folder that update_conversations moves a conversation to. Only a report moves one to the spam.
type TargetFolder string

// Every folder but the spam.
const (
	TargetFolderInbox   TargetFolder = "inbox"
	TargetFolderArchive TargetFolder = "archive"
	TargetFolderBlocked TargetFolder = "blocked"
)

// SenderKind is what the other side of a conversation is to the owner.
type SenderKind string

// Every sender is of one kind. A name is what a business sends under in place of a number, such as a bank's.
const (
	SenderKindContact   SenderKind = "contact"
	SenderKindNumber    SenderKind = "unknown_number"
	SenderKindShortCode SenderKind = "short_code"
	SenderKindName      SenderKind = "name"
)

// Protocol is what a conversation's messages travel by.
type Protocol string

// SMS stands for MMS too.
const (
	ProtocolSMS Protocol = "sms"
	ProtocolRCS Protocol = "rcs"
)

// Order is how a list of conversations is sorted.
type Order string

// The first is the default.
const (
	OrderNewest       Order = "newest"
	OrderOldest       Order = "oldest"
	OrderMostMessages Order = "most_messages"
)

// Direction is who sent a message.
type Direction string

// Sent is by the owner, received by the other side.
const (
	DirectionSent     Direction = "sent"
	DirectionReceived Direction = "received"
)

// ReadState is what a conversation is marked as. Google Messages keeps no such mark on a single message.
type ReadState string

// The two marks.
const (
	ReadStateRead   ReadState = "read"
	ReadStateUnread ReadState = "unread"
)

// ConversationFilter picks the conversations that match every field given.
type ConversationFilter struct {
	Folders           []Folder       `json:"folders,omitempty" jsonschema:"In any of these folders. Left out, in the inbox"`
	IsUnread          *bool          `json:"isUnread,omitempty"`
	IsGroup           *bool          `json:"isGroup,omitempty"`
	Protocol          Protocol       `json:"protocol,omitempty"`
	Participants      []string       `json:"participants,omitempty" jsonschema:"With any of these people: part of a name, a number, or a contact's ID. Part of a group's name matches too"`
	SenderKinds       []SenderKind   `json:"senderKinds,omitempty" jsonschema:"The other side is of any of these kinds. A name is a business that sends under a name instead of a number"`
	IsAnswered        *bool          `json:"isAnswered,omitempty" jsonschema:"Whether the owner ever wrote in it"`
	LastMessageAfter  *time.Time     `json:"lastMessageAfter,omitempty"`
	LastMessageBefore *time.Time     `json:"lastMessageBefore,omitempty"`
	MinMessageCount   *int           `json:"minMessageCount,omitempty"`
	MaxMessageCount   *int           `json:"maxMessageCount,omitempty"`
	AnyMessage        *MessageFilter `json:"anyMessage,omitempty" jsonschema:"At least one of its messages matches this"`
}

// MessageFilter picks the messages that match every field given.
type MessageFilter struct {
	Text          string     `json:"text,omitempty" jsonschema:"Words the message holds, in any order. A part of a word matches too, from three letters on"`
	Direction     Direction  `json:"direction,omitempty" jsonschema:"Sent by the owner, or received"`
	Senders       []string   `json:"senders,omitempty" jsonschema:"From any of these: part of a name, a number, or a contact's ID"`
	After         *time.Time `json:"after,omitempty"`
	Before        *time.Time `json:"before,omitempty"`
	HasLink       *bool      `json:"hasLink,omitempty"`
	HasAttachment *bool      `json:"hasAttachment,omitempty"`
}

// ListConversationsInput is what list_conversations takes.
type ListConversationsInput struct {
	Filter *ConversationFilter `json:"filter,omitempty"`
	Order  Order               `json:"order,omitempty" jsonschema:"By the last message's time, or by how many messages. Left out, newest"`
	Cursor string              `json:"cursor,omitempty"`
}

// ReadConversationsInput is what read_conversations takes: IDs or a filter.
type ReadConversationsInput struct {
	ConversationIDs         []string            `json:"conversationIDs,omitempty" jsonschema:"The conversations to read. Give these or a filter"`
	Filter                  *ConversationFilter `json:"filter,omitempty"`
	After                   *time.Time          `json:"after,omitempty" jsonschema:"Only messages after this time"`
	Before                  *time.Time          `json:"before,omitempty" jsonschema:"Only messages before this time"`
	MessagesPerConversation int                 `json:"messagesPerConversation,omitempty" jsonschema:"The newest so many of each. Left out, 20"`
	Cursor                  string              `json:"cursor,omitempty"`
}

// SearchMessagesInput is what search_messages takes.
type SearchMessagesInput struct {
	Messages         MessageFilter       `json:"messages"`
	Conversations    *ConversationFilter `json:"conversations,omitempty" jsonschema:"Only in conversations that match this. Left out, in every folder"`
	SurroundingCount int                 `json:"surroundingCount,omitempty" jsonschema:"How many messages to return from before and from after each match. Left out, none"`
	Cursor           string              `json:"cursor,omitempty"`
}

// ListContactsInput is what list_contacts takes.
type ListContactsInput struct {
	Queries []string `json:"queries,omitempty" jsonschema:"Parts of names, numbers or contacts' IDs. A contact that matches any is listed. Left out, all are"`
	Cursor  string   `json:"cursor,omitempty"`
}

// SendMessagesInput is what send_messages takes.
type SendMessagesInput struct {
	Messages []OutgoingMessage `json:"messages"`
}

// OutgoingMessage is a message to send, to a conversation or to numbers.
type OutgoingMessage struct {
	RequestID      uuid.UUID `json:"requestID" jsonschema:"A new random UUID that you make for this message"`
	ConversationID string    `json:"conversationID,omitempty" jsonschema:"The conversation to send to. Give this or numbers"`
	Numbers        []string  `json:"numbers,omitempty" jsonschema:"The phone numbers to send to, with their country codes. More than one makes a group"`
	Text           string    `json:"text"`
	ReplyToID      string    `json:"replyToID,omitempty" jsonschema:"The ID of the message it answers"`
}

// UpdateConversationsInput is what update_conversations takes. A field left out changes nothing.
type UpdateConversationsInput struct {
	ConversationIDs []string     `json:"conversationIDs"`
	ReadState       ReadState    `json:"readState,omitempty" jsonschema:"Marks them as read or unread, on the phone too"`
	Folder          TargetFolder `json:"folder,omitempty" jsonschema:"Moves them to the inbox or the archive, or blocks them. The inbox unblocks"`
	IsMuted         *bool        `json:"isMuted,omitempty" jsonschema:"Whether the Mac shows no banner for their new messages"`
}

// ConversationIDsInput is what report_spam and delete_conversations take.
type ConversationIDsInput struct {
	ConversationIDs []string `json:"conversationIDs"`
}

// MessageIDsInput is what delete_messages takes.
type MessageIDsInput struct {
	MessageIDs []string `json:"messageIDs"`
}

// GetBatchInput is what get_batch takes.
type GetBatchInput struct {
	BatchID uuid.UUID `json:"batchID"`
	Cursor  string    `json:"cursor,omitempty"`
}

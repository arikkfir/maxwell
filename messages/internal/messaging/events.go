package messaging

import "cobranch.app/kfirs/maxwell/messages/internal/store"

// EventKind names what an event tells of.
type EventKind string

const (
	// EventConversationsChanged tells that the lists of conversations are out of date.
	EventConversationsChanged EventKind = "conversationsChanged"
	// EventStoreEmptied tells that the store holds no phone's messages anymore.
	EventStoreEmptied EventKind = "storeEmptied"
	// EventMessagesChanged tells that a conversation's messages are out of date.
	EventMessagesChanged EventKind = "messagesChanged"
	// EventMessageArrived tells of a message the owner may want to hear of now.
	EventMessageArrived EventKind = "messageArrived"
	// EventCopyChanged tells how far the copy of the phone's messages got.
	EventCopyChanged EventKind = "copyChanged"
)

// Event is something the window may want to show. Only the fields its kind needs are set.
type Event struct {
	Kind           EventKind           `json:"kind"`
	ConversationID string              `json:"conversationID,omitempty"`
	Conversation   *store.Conversation `json:"conversation,omitempty"`
	Message        *store.Message      `json:"message,omitempty"`
	Copy           *Copy               `json:"copy,omitempty"`
}

// Copy is how far the copy of the phone's messages got.
type Copy struct {
	ConversationCount int `json:"conversationCount"`
	// CompleteCount is how many of them the store holds from their first message.
	CompleteCount int `json:"completeCount"`
}

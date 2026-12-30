package store

import (
	"strconv"
	"time"
)

// Timestamp is a time that leaves the helper as milliseconds since 1970, which Swift's decoder reads by itself.
type Timestamp struct{ time.Time }

// MarshalJSON writes the milliseconds.
func (t Timestamp) MarshalJSON() ([]byte, error) {
	return strconv.AppendInt(nil, t.UnixMilli(), 10), nil
}

// Folder is where Google Messages keeps a conversation.
type Folder string

const (
	FolderInbox   Folder = "inbox"
	FolderArchive Folder = "archive"
	FolderSpam    Folder = "spam"
	FolderBlocked Folder = "blocked"
)

// Protocol is what a conversation's messages travel by. SMS stands for MMS too.
type Protocol string

const (
	ProtocolSMS Protocol = "sms"
	ProtocolRCS Protocol = "rcs"
)

// MessageState is how far a message got.
type MessageState string

const (
	// Outgoing. Unknown is a message whose sending was cut short, so nobody knows whether it left.
	MessageStateSending   MessageState = "sending"
	MessageStateUnknown   MessageState = "unknown"
	MessageStateFailed    MessageState = "failed"
	MessageStateSent      MessageState = "sent"
	MessageStateDelivered MessageState = "delivered"
	MessageStateRead      MessageState = "read"
	// Incoming. The phone has yet to fetch the first two, which are MMS.
	MessageStateDownloading  MessageState = "downloading"
	MessageStateUndownloaded MessageState = "undownloaded"
	MessageStateReceived     MessageState = "received"
	// A line of Google Messages' own, such as "Dana left".
	MessageStateNotice MessageState = "notice"
)

// Conversation is a thread of messages with one person or a group, as the phone lists it.
type Conversation struct {
	ID       string   `json:"id"`
	Name     string   `json:"name"`
	IsGroup  bool     `json:"isGroup"`
	Protocol Protocol `json:"protocol"`
	Folder   Folder   `json:"folder"`
	IsUnread bool     `json:"isUnread"`
	IsPinned bool     `json:"isPinned"`
	// IsReadOnly tells that nobody can answer, as in a group the owner left.
	IsReadOnly   bool          `json:"isReadOnly"`
	LastMessage  LastMessage   `json:"lastMessage"`
	Participants []Participant `json:"participants"`
	// The owner chooses these on the Mac, through SetHiddenFromAgents and SetMuted alone.
	IsHiddenFromAgents bool `json:"isHiddenFromAgents"`
	IsMuted            bool `json:"isMuted"`
}

// LastMessage is what a list of conversations shows of a conversation's newest message.
type LastMessage struct {
	ID         string    `json:"id"`
	Time       Timestamp `json:"time"`
	Text       string    `json:"text"`
	IsOutgoing bool      `json:"isOutgoing"`
}

// Participant is one side of a conversation, the owner included.
type Participant struct {
	ID              string `json:"id"`
	ContactID       string `json:"contactID,omitempty"`
	Name            string `json:"name"`
	Number          string `json:"number"`
	FormattedNumber string `json:"formattedNumber"`
	IsSelf          bool   `json:"isSelf"`
}

// Message is one message, or a notice of Google Messages in its place.
type Message struct {
	ID             string       `json:"id"`
	ConversationID string       `json:"conversationID"`
	SenderID       string       `json:"senderID"`
	IsOutgoing     bool         `json:"isOutgoing"`
	State          MessageState `json:"state"`
	// StateText says more, in the phone's words, such as why a message failed or who read it.
	StateText string    `json:"stateText,omitempty"`
	SentTime  Timestamp `json:"sentTime"`
	Subject   string    `json:"subject,omitempty"`
	Text      string    `json:"text"`
	ReplyToID string    `json:"replyToID,omitempty"`
	// RequestID is the UUID that the device it was sent from gave it. Empty for a message from the phone itself.
	RequestID   string       `json:"requestID,omitempty"`
	Link        *Link        `json:"link,omitempty"`
	Attachments []Attachment `json:"attachments,omitempty"`
	Reactions   []Reaction   `json:"reactions,omitempty"`
}

// Link is the preview of a link in a message.
type Link struct {
	URL         string `json:"url"`
	Title       string `json:"title"`
	Description string `json:"description"`
}

// Attachment is a picture or another file of a message. The keys never leave the helper.
type Attachment struct {
	// PartID is what the phone names it by within its message.
	PartID    string `json:"partID"`
	Name      string `json:"name"`
	MediaType string `json:"mediaType"`
	ByteCount int64  `json:"byteCount"`
	Width     int64  `json:"width"`
	Height    int64  `json:"height"`
	// IsUploaded tells that the phone uploaded the whole file. Until then only a thumbnail can be fetched, if that.
	IsUploaded bool `json:"isUploaded"`
	// MediaID is empty until the phone uploads the file, which it may do only when asked.
	MediaID      string `json:"-"`
	MediaKey     []byte `json:"-"`
	ThumbnailID  string `json:"-"`
	ThumbnailKey []byte `json:"-"`
}

// Reaction is an emoji that a participant put on a message.
type Reaction struct {
	SenderID string `json:"senderID"`
	Emoji    string `json:"emoji"`
}

// Contact is a person of the phone's address book, once for each number they have.
type Contact struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	Number          string `json:"number"`
	FormattedNumber string `json:"formattedNumber"`
}

// HistoryPosition is where the copy of a conversation's older messages goes on.
type HistoryPosition struct {
	// MessageID is empty before the copy starts.
	MessageID  string
	Time       time.Time
	IsComplete bool
}

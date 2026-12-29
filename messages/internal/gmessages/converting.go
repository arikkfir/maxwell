package gmessages

import (
	"strings"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// conversationDetails is what requests and messages of a conversation need, beyond what the store keeps.
type conversationDetails struct {
	isGroup         bool
	isRCS           bool
	latestMessageID string
	// outgoingID is the owner's own ID in it, which names the SIM too.
	outgoingID string
	simPayload *gmproto.SIMPayload
	// number is the other side's, in a conversation with one person.
	number string
	// visibleIDs maps the ID of a participant that Google Messages keeps hidden to that of the same person shown.
	visibleIDs map[string]string
}

func convertDetails(c *gmproto.Conversation) conversationDetails {
	details := conversationDetails{
		isGroup:         c.GetIsGroupChat(),
		isRCS:           c.GetType() == gmproto.ConversationType_RCS,
		latestMessageID: c.GetLatestMessageID(),
		outgoingID:      c.GetDefaultOutgoingID(),
		simPayload:      c.GetSimCard().GetSIMData().GetSIMPayload(),
		visibleIDs:      map[string]string{},
	}
	shownIDs := map[string]string{}
	for _, p := range c.GetParticipants() {
		if p.GetIsVisible() && p.GetID().GetNumber() != "" {
			shownIDs[p.GetID().GetNumber()] = p.GetID().GetParticipantID()
			if !p.GetIsMe() && !details.isGroup && details.number == "" {
				details.number = p.GetID().GetNumber()
			}
		}
	}
	for _, p := range c.GetParticipants() {
		if shownID := shownIDs[p.GetID().GetNumber()]; !p.GetIsVisible() && shownID != "" {
			details.visibleIDs[p.GetID().GetParticipantID()] = shownID
		}
	}
	return details
}

// convertConversation answers false for a conversation that the phone deleted.
func convertConversation(c *gmproto.Conversation) (conversation store.Conversation, exists bool) {
	folder := store.FolderInbox
	switch c.GetStatus() {
	case gmproto.ConversationStatus_DELETED, gmproto.ConversationStatus_TRASH_FOLDER:
		return store.Conversation{}, false
	case gmproto.ConversationStatus_ARCHIVED, gmproto.ConversationStatus_KEEP_ARCHIVED:
		folder = store.FolderArchive
	case gmproto.ConversationStatus_SPAM_FOLDER, gmproto.ConversationStatus_CROSS_COUNTRY_FOLDER:
		folder = store.FolderSpam
	case gmproto.ConversationStatus_BLOCKED_FOLDER:
		folder = store.FolderBlocked
	}
	protocol := store.ProtocolSMS
	if c.GetType() == gmproto.ConversationType_RCS {
		protocol = store.ProtocolRCS
	}
	conversation = store.Conversation{
		ID: c.GetConversationID(), Name: c.GetName(), IsGroup: c.GetIsGroupChat(), Protocol: protocol, Folder: folder,
		IsUnread: c.GetUnread(), IsPinned: c.GetPinned(), IsReadOnly: c.GetReadOnly(),
		LastMessage: store.LastMessage{
			ID: c.GetLatestMessageID(), Time: store.Timestamp{Time: time.UnixMicro(c.GetLastMessageTimestamp())},
			Text: c.GetLatestMessage().GetDisplayContent(), IsOutgoing: c.GetLatestMessage().GetFromMe() != 0,
		},
		Participants: []store.Participant{},
	}
	for _, p := range c.GetParticipants() {
		if !p.GetIsVisible() && !p.GetIsMe() {
			continue
		}
		name := p.GetFullName()
		if name == "" {
			name = p.GetFirstName()
		}
		conversation.Participants = append(conversation.Participants, store.Participant{
			ID: p.GetID().GetParticipantID(), ContactID: p.GetContactID(), Name: name, Number: p.GetID().GetNumber(),
			FormattedNumber: p.GetFormattedNumber(), IsSelf: p.GetIsMe(),
		})
	}
	return conversation, true
}

// convertMessage answers false for what Google Messages doesn't show in the conversation, or shows only while it is
// being written.
func convertMessage(m *gmproto.Message, details conversationDetails) (message store.Message, isShown bool) {
	status := m.GetMessageStatus().GetStatus()
	if isDeleted(status) || isHiddenNotice(status, details.isGroup) || status == gmproto.MessageStatusType_OUTGOING_DRAFT {
		return store.Message{}, false
	}
	state, stateText := convertStatus(status)
	if stateText == "" {
		stateText = m.GetMessageStatus().GetStatusText()
	}
	message = store.Message{
		ID: m.GetMessageID(), ConversationID: m.GetConversationID(), SenderID: details.visibleID(m.GetParticipantID()),
		IsOutgoing: isOutgoing(status), State: state, StateText: stateText,
		SentTime: store.Timestamp{Time: time.UnixMicro(m.GetTimestamp())}, Subject: m.GetSubject(),
		ReplyToID: m.GetReplyMessage().GetMessageID(), RequestID: m.GetTmpID(),
	}
	if link := m.GetLinkPreview(); link.GetURL() != "" {
		message.Link = &store.Link{URL: link.GetURL(), Title: link.GetTitle(), Description: link.GetDescription()}
	}
	var texts []string
	for _, info := range m.GetMessageInfo() {
		if media := info.GetMediaContent(); media != nil {
			message.Attachments = append(message.Attachments, convertMedia(info.GetActionMessageID(), media))
		}
		for _, text := range []string{
			info.GetMessageContent().GetContent(), info.GetLocationContent().GetMessageContent().GetContent(),
		} {
			if text != "" {
				texts = append(texts, text)
			}
		}
	}
	message.Text = strings.Join(texts, "\n")
	for _, reaction := range m.GetReactions() {
		emoji := reaction.GetData().GetUnicode()
		if emoji == "" {
			emoji = reaction.GetData().GetType().Unicode()
		}
		if emoji == "" {
			// A picture of Google's own, which the protocol only links to.
			continue
		}
		for _, participantID := range reaction.GetParticipantIDs() {
			message.Reactions = append(message.Reactions, store.Reaction{SenderID: details.visibleID(participantID), Emoji: emoji})
		}
	}
	return message, true
}

func (d conversationDetails) visibleID(participantID string) string {
	if visibleID := d.visibleIDs[participantID]; visibleID != "" {
		return visibleID
	}
	return participantID
}

func convertMedia(partID string, media *gmproto.MediaContent) store.Attachment {
	mediaType := libgm.FormatToMediaType[media.GetFormat()].Format
	if mediaType == "" {
		mediaType = media.GetMimeType()
	}
	return store.Attachment{
		PartID: partID, Name: media.GetMediaName(), MediaType: mediaType, ByteCount: media.GetSize(),
		Width: media.GetDimensions().GetWidth(), Height: media.GetDimensions().GetHeight(),
		MediaID: media.GetMediaID(), MediaKey: media.GetDecryptionKey(),
		ThumbnailID: media.GetThumbnailMediaID(), ThumbnailKey: media.GetThumbnailDecryptionKey(),
	}
}

func convertContact(c *gmproto.Contact) store.Contact {
	id := c.GetContactID()
	if id == "" {
		id = c.GetParticipantID()
	}
	number := c.GetNumber()
	formattedNumber := number.GetFormattedNumber()
	if formattedNumber == "" {
		formattedNumber = number.GetNumber()
	}
	return store.Contact{ID: id, Name: c.GetName(), Number: number.GetNumber(), FormattedNumber: formattedNumber}
}

package store

import (
	"context"
	"database/sql/driver"
	"regexp"
	"slices"
	"strings"
	"time"

	"modernc.org/sqlite"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/onetimecode"
)

const (
	// messageCountExpression counts a conversation's messages but for notices.
	messageCountExpression = "(SELECT count(*) FROM message WHERE conversation_id = conversation.id AND state <> 'notice')"
	// isPersonHiddenExpression tells whether the owner keeps the number of a conversation's person from agents. It looks
	// each number up by itself, since the join of the two views reads every conversation.
	isPersonHiddenExpression = `EXISTS (SELECT 1 FROM person_number WHERE person_number.conversation_id = conversation.id
		AND EXISTS (SELECT 1 FROM hidden_number WHERE hidden_number.number = person_number.number))`
	// senderKindExpression tells what a participant is to the owner. A business sends under a name in place of a number.
	senderKindExpression = `CASE
		WHEN EXISTS (SELECT 1 FROM contact WHERE contact.number = participant.number
			OR contact.id = participant.contact_id AND participant.contact_id <> '') THEN 'contact'
		WHEN participant.number GLOB '*[^-0-9+*#() ]*' THEN 'name'
		WHEN length(participant.number) BETWEEN 1 AND 6 AND participant.number NOT GLOB '*[^0-9*#]*' THEN 'short_code'
		ELSE 'unknown_number' END`
)

// linkPattern finds links as people write them, with or without https. The endings are those that a link without it has in
// practice, so that "ok.thanks" isn't one.
var linkPattern = regexp.MustCompile(`(?i)\bhttps?://\S|\bwww\.\w|\b(?:[\w-]+\.)+(?:com|net|org|io|co|me|ly|link|app|il|gl|info|biz|online|site|shop|top|xyz|page|cc|to|in|us|uk|eu)(?:/|\b)`)

func init() {
	sqlite.MustRegisterDeterministicScalarFunction("has_link", 1,
		func(_ *sqlite.FunctionContext, arguments []driver.Value) (driver.Value, error) {
			text, _ := arguments[0].(string)
			return linkPattern.MatchString(text), nil
		})
	sqlite.MustRegisterDeterministicScalarFunction("is_word_shown", 6,
		func(_ *sqlite.FunctionContext, arguments []driver.Value) (driver.Value, error) {
			texts := make([]string, len(arguments))
			for index, argument := range arguments {
				texts[index], _ = argument.(string)
			}
			return isWordShown(texts[0], texts[1:]), nil
		})
}

// isWordShown tells whether a word that a message's subject or text holds is still there once its one-time codes are
// hidden, so that a search can't find out a code. It takes the message's texts as textsOf answers them.
func isWordShown(word string, texts []string) bool {
	shown := onetimecode.Hide(texts...)
	if slices.Equal(shown[:2], texts[:2]) {
		return true
	}
	return strings.Contains(strings.ToLower(shown[0]+"\n"+shown[1]), strings.ToLower(word))
}

func (c *conditions) addTimes(column string, after, before *time.Time) {
	if after != nil {
		c.add(column+" > ?", after.UnixMicro())
	}
	if before != nil {
		c.add(column+" < ?", before.UnixMicro())
	}
}

// conversationConditions are met by the conversations that match the filter, never by a hidden one. It answers
// ErrNoContacts when it can't tell yet who is a contact.
func (r AgentReader) conversationConditions(ctx context.Context, filter agenttools.ConversationFilter) (conditions, error) {
	var c conditions
	c.add("NOT conversation.is_hidden_from_agents")
	folders := filter.Folders
	if len(folders) == 0 {
		folders = []agenttools.Folder{agenttools.FolderInbox}
	}
	addIn(&c, "conversation.folder", folders)
	c.addWanted("conversation.is_unread", filter.IsUnread)
	c.addWanted("conversation.is_group", filter.IsGroup)
	if filter.Protocol != "" {
		c.add("conversation.protocol = ?", filter.Protocol)
	}
	c.addTimes("conversation.last_message_time_us", filter.LastMessageAfter, filter.LastMessageBefore)
	if filter.MinMessageCount != nil {
		c.add(messageCountExpression+" >= ?", *filter.MinMessageCount)
	}
	if filter.MaxMessageCount != nil {
		c.add(messageCountExpression+" <= ?", *filter.MaxMessageCount)
	}
	c.addWanted(`EXISTS (SELECT 1 FROM message WHERE message.conversation_id = conversation.id AND message.is_outgoing
		AND message.state NOT IN ('failed', 'notice'))`, filter.IsAnswered)
	c.addParticipants(filter.Participants)
	if len(filter.SenderKinds) > 0 {
		if err := r.checkContacts(ctx); err != nil {
			return conditions{}, err
		}
		var kinds conditions
		addIn(&kinds, senderKindExpression, filter.SenderKinds)
		c.add("EXISTS (SELECT 1 FROM participant WHERE participant.conversation_id = conversation.id AND NOT participant.is_self AND "+
			kinds.where()+")", kinds.arguments...)
	}
	if filter.AnyMessage != nil {
		var message conditions
		r.addMessageConditions(&message, *filter.AnyMessage)
		c.add("EXISTS (SELECT 1 FROM message WHERE message.conversation_id = conversation.id AND "+message.where()+")", message.arguments...)
	}
	return c, nil
}

// addParticipants adds the condition that any of the people takes part. A group's own name will do too.
func (c *conditions) addParticipants(people []string) {
	var matches conditions
	for _, person := range people {
		term, arguments := personTerm(person, "participant.contact_id")
		matches.add(`conversation.name LIKE ? ESCAPE '\' OR EXISTS (SELECT 1 FROM participant
			WHERE participant.conversation_id = conversation.id AND NOT participant.is_self AND `+term+")",
			append([]any{containsPattern(person)}, arguments...)...)
	}
	c.addAny(matches)
}

// addMessageConditions adds what a message meets to match the filter.
func (r AgentReader) addMessageConditions(c *conditions, filter agenttools.MessageFilter) {
	c.add("message.state <> 'notice'")
	words := strings.Fields(filter.Text)
	c.addWords(words)
	if !r.areCodesShown {
		for _, word := range words {
			c.add("is_word_shown(?, message.subject, message.text, message.link_url, message.link_title, message.link_description)", word)
		}
	}
	if filter.Direction != "" {
		c.add("message.is_outgoing = ?", filter.Direction == agenttools.DirectionSent)
	}
	var senders conditions
	for _, sender := range filter.Senders {
		term, arguments := personTerm(sender, "participant.contact_id")
		senders.add(`EXISTS (SELECT 1 FROM participant WHERE participant.conversation_id = message.conversation_id
			AND participant.id = message.sender_id AND NOT participant.is_self AND `+term+")", arguments...)
	}
	c.addAny(senders)
	c.addTimes("message.sent_time_us", filter.After, filter.Before)
	c.addWanted("message.link_url <> '' OR has_link(message.text)", filter.HasLink)
	c.addWanted("EXISTS (SELECT 1 FROM attachment WHERE attachment.message_row_number = message.row_number)", filter.HasAttachment)
}

// personTerm is met by a participant or a contact that a part of a name, a number or an ID names.
func personTerm(person, idColumn string) (string, []any) {
	pattern := containsPattern(person)
	term, arguments := `name LIKE ? ESCAPE '\' OR number LIKE ? ESCAPE '\' OR `+idColumn+" = ?", []any{pattern, pattern, person}
	if digits := numberDigits(person); digits != "" {
		term, arguments = term+" OR number LIKE ?", append(arguments, "%"+digits+"%")
	}
	return "(" + term + ")", arguments
}

// numberDigits answers the digits of a number as people write it, or nothing for what isn't one. Without its leading
// zeros, a number that is written as it is dialled in its country is a part of the one the phone holds.
func numberDigits(number string) string {
	if strings.Trim(number, "0123456789+-().* ") != "" {
		return ""
	}
	digits := strings.Map(func(r rune) rune {
		if r < '0' || r > '9' {
			return -1
		}
		return r
	}, number)
	return strings.TrimLeft(digits, "0")
}

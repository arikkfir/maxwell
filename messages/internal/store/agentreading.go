package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/messages/internal/onetimecode"
)

var (
	// ErrNoContacts is returned by what needs the phone's contacts, before their first copy is in the store.
	ErrNoContacts = errors.New("the phone's contacts were not copied yet")
	// ErrNumberHidden is returned for a conversation with a number that the owner keeps from agents.
	ErrNumberHidden = errors.New("the owner keeps this number from agents")
)

// minLocalDigitCount is how much two numbers must share at their ends to be one, when either lacks its country code.
const minLocalDigitCount = 7

// AgentReader reads the store as agents may: without the conversations that the owner hid, and without one-time codes.
// Nothing else reads the store for agents.
type AgentReader struct {
	store *Store
	// areCodesShown is the owner's choice to let agents read one-time codes.
	areCodesShown bool
}

// ForAgents answers a reader for an agent's call.
func (s *Store) ForAgents(areCodesShown bool) AgentReader {
	return AgentReader{s, areCodesShown}
}

// PageKey is an item's place in a list that is read in pages: what the list is sorted by, and the item's ID.
type PageKey struct {
	Value int64  `json:"value"`
	ID    string `json:"id"`
}

// AgentConversation is a conversation, with what agents sort by.
type AgentConversation struct {
	Conversation
	MessageCount int
}

// Key answers the conversation's place in a list in the order.
func (c AgentConversation) Key(order agenttools.Order) PageKey {
	if order == agenttools.OrderMostMessages {
		return PageKey{int64(c.MessageCount), c.ID}
	}
	return PageKey{c.LastMessage.Time.UnixMicro(), c.ID}
}

// CountConversations answers how many conversations match the filter.
func (r AgentReader) CountConversations(ctx context.Context, filter agenttools.ConversationFilter) (int, error) {
	c, err := r.conversationConditions(ctx, filter)
	if err != nil {
		return 0, err
	}
	var count int
	err = r.store.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRowContext(ctx, "SELECT count(*) FROM conversation WHERE "+c.where(), c.arguments...).Scan(&count)
	})
	if err != nil {
		return 0, fmt.Errorf("count conversations for an agent: %w", err)
	}
	return count, nil
}

// ListConversations answers the first conversations that match the filter, or the first ones after the key.
func (r AgentReader) ListConversations(
	ctx context.Context, filter agenttools.ConversationFilter, order agenttools.Order, after *PageKey, limit int,
) ([]AgentConversation, error) {
	c, err := r.conversationConditions(ctx, filter)
	if err != nil {
		return nil, err
	}
	column, direction, comparison := "last_message_time_us", "DESC", "<"
	switch order {
	case agenttools.OrderOldest:
		direction, comparison = "ASC", ">"
	case agenttools.OrderMostMessages:
		column = messageCountExpression
	}
	if after != nil {
		c.add("("+column+", id) "+comparison+" (?, ?)", after.Value, after.ID)
	}
	return r.queryConversations(ctx, c.where()+" ORDER BY "+column+" "+direction+", id "+direction+" LIMIT ?", append(c.arguments, limit)...)
}

// GetConversation answers a conversation, or ErrNotFound for one that isn't there or is hidden, which an agent isn't told
// apart.
func (r AgentReader) GetConversation(ctx context.Context, id string) (AgentConversation, error) {
	conversations, err := r.queryConversations(ctx, "NOT is_hidden_from_agents AND id = ?", id)
	if err == nil && len(conversations) == 0 {
		err = fmt.Errorf("get conversation %s for an agent: %w", id, ErrNotFound)
	}
	if err != nil {
		return AgentConversation{}, err
	}
	return conversations[0], nil
}

// CheckNumbers answers ErrNumberHidden if the owner keeps any of the numbers from agents. The numbers are as people write
// them, so one that it doesn't recognize may still lead to a conversation that CheckRecipient refuses.
func (r AgentReader) CheckNumbers(ctx context.Context, numbers []string) error {
	var hiddenNumbers []string
	err := r.store.read(ctx, func(tx *sql.Tx) error {
		var err error
		hiddenNumbers, err = queryStrings(ctx, tx, "SELECT number FROM hidden_number")
		return err
	})
	if err != nil {
		return fmt.Errorf("check whether agents may write to %d numbers: %w", len(numbers), err)
	}
	for _, number := range numbers {
		if slices.ContainsFunc(hiddenNumbers, func(hiddenNumber string) bool { return isSameNumber(number, hiddenNumber) }) {
			return ErrNumberHidden
		}
	}
	return nil
}

// isSameNumber compares two numbers as people write them, of which either may lack its country code.
func isSameNumber(one, other string) bool {
	shorter, longer := numberDigits(one), numberDigits(other)
	if shorter == "" || longer == "" {
		return strings.EqualFold(strings.TrimSpace(one), strings.TrimSpace(other))
	}
	if len(shorter) > len(longer) {
		shorter, longer = longer, shorter
	}
	return shorter == longer || len(shorter) >= minLocalDigitCount && strings.HasSuffix(longer, shorter)
}

// CheckRecipient answers ErrNumberHidden for a conversation that agents may not write to: the owner hid it, or hid
// another one with the same person, which may be gone.
func (r AgentReader) CheckRecipient(ctx context.Context, conversationID string) error {
	var isHidden bool
	err := r.store.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM conversation WHERE id = ? AND is_hidden_from_agents)
			OR EXISTS (SELECT 1 FROM conversation WHERE id = ? AND `+isPersonHiddenExpression+")", conversationID, conversationID).Scan(&isHidden)
	})
	if err == nil && isHidden {
		err = ErrNumberHidden
	}
	if err != nil {
		return fmt.Errorf("check whether agents may write in conversation %s: %w", conversationID, err)
	}
	return nil
}

// queryConversations answers conversations as agents see them. The condition leaves out the hidden ones.
func (r AgentReader) queryConversations(ctx context.Context, where string, arguments ...any) ([]AgentConversation, error) {
	var conversations []AgentConversation
	err := r.store.read(ctx, func(tx *sql.Tx) error {
		rows, err := queryConversations(ctx, tx, where, arguments...)
		if err != nil {
			return err
		}
		for _, conversation := range rows {
			row := AgentConversation{Conversation: conversation}
			err := tx.QueryRowContext(ctx, "SELECT "+messageCountExpression+" FROM conversation WHERE id = ?", row.ID).Scan(&row.MessageCount)
			if err != nil {
				return fmt.Errorf("count the messages of conversation %s: %w", row.ID, err)
			}
			if !r.areCodesShown {
				if err := hideLastCode(ctx, tx, &row.LastMessage); err != nil {
					return fmt.Errorf("hide the code in the last message of conversation %s: %w", row.ID, err)
				}
			}
			conversations = append(conversations, row)
		}
		return nil
	})
	if err != nil {
		return nil, fmt.Errorf("list conversations for an agent: %w", err)
	}
	return conversations, nil
}

// hideLastCode takes the one-time codes out of what a conversation tells of its last message. The word that gives one away
// may be in the message alone.
func hideLastCode(ctx context.Context, tx *sql.Tx, last *LastMessage) error {
	messages, err := queryMessages(ctx, tx, "message WHERE id = ?", last.ID)
	if err != nil {
		return err
	}
	texts := []string{last.Text}
	for _, message := range messages {
		texts = append(texts, textsOf(message)...)
	}
	if len(messages) == 0 {
		// A conversation is copied before its messages. Until this one is there to tell, all that looks like a code is one.
		texts = append(texts, "code")
	}
	last.Text = onetimecode.Hide(texts...)[0]
	return nil
}

// MessageKey answers a message's place in a list of messages.
func MessageKey(message Message) PageKey {
	return PageKey{message.SentTime.UnixMicro(), message.ID}
}

// ListMessages answers a conversation's newest messages between two times, newest first, or the newest ones before the
// key. Notices are among them.
func (r AgentReader) ListMessages(
	ctx context.Context, conversationID string, after, before *time.Time, beforeKey *PageKey, limit int,
) ([]Message, error) {
	var c conditions
	c.add("message.conversation_id = ?", conversationID)
	c.addTimes("message.sent_time_us", after, before)
	return r.listNewest(ctx, "message", c, beforeKey, limit)
}

// SearchMessages answers the newest messages that match the filter, newest first, or the newest ones before the key.
// Without a filter for conversations, they are of any folder.
func (r AgentReader) SearchMessages(
	ctx context.Context, filter agenttools.MessageFilter, conversations *agenttools.ConversationFilter, beforeKey *PageKey, limit int,
) ([]Message, error) {
	var c conditions
	if conversations != nil {
		var err error
		if c, err = r.conversationConditions(ctx, *conversations); err != nil {
			return nil, err
		}
	}
	r.addMessageConditions(&c, filter)
	// From the newest one on until the page is full, since telling whether a word is a code takes long for a common word.
	return r.listNewest(ctx, "message INDEXED BY message_by_sent_time", c, beforeKey, limit)
}

// GetMessage answers a message, or ErrNotFound for one that isn't there or whose conversation is hidden.
func (r AgentReader) GetMessage(ctx context.Context, id string) (Message, error) {
	messages, err := r.queryMessages(ctx, "message", "message.id = ?", id)
	if err == nil && len(messages) == 0 {
		err = fmt.Errorf("get message %s for an agent: %w", id, ErrNotFound)
	}
	if err != nil {
		return Message{}, err
	}
	return messages[0], nil
}

// GetRequestedMessage answers the message of a request, whichever ID it has by now, or ErrNotFound.
func (r AgentReader) GetRequestedMessage(ctx context.Context, requestID string) (Message, error) {
	messages, err := r.queryMessages(ctx, "message", "message.request_id = ? AND message.request_id <> ''", requestID)
	if err == nil && len(messages) == 0 {
		err = fmt.Errorf("get the message of request %s for an agent: %w", requestID, ErrNotFound)
	}
	if err != nil {
		return Message{}, err
	}
	return messages[0], nil
}

// ListSurroundingMessages answers as many messages from before a message and from after it, each list newest first.
func (r AgentReader) ListSurroundingMessages(ctx context.Context, message Message, count int) (before, after []Message, err error) {
	key := MessageKey(message)
	if before, err = r.ListMessages(ctx, message.ConversationID, nil, nil, &key, count); err != nil {
		return nil, nil, err
	}
	after, err = r.queryMessages(ctx, "message", `message.conversation_id = ? AND (message.sent_time_us, message.id) > (?, ?)
		ORDER BY message.sent_time_us, message.id LIMIT ?`, message.ConversationID, key.Value, key.ID, count)
	slices.Reverse(after)
	return before, after, err
}

func (r AgentReader) listNewest(
	ctx context.Context, source string, c conditions, beforeKey *PageKey, limit int,
) ([]Message, error) {
	if beforeKey != nil {
		c.add("(message.sent_time_us, message.id) < (?, ?)", beforeKey.Value, beforeKey.ID)
	}
	return r.queryMessages(ctx, source, c.where()+" ORDER BY message.sent_time_us DESC, message.id DESC LIMIT ?", append(c.arguments, limit)...)
}

// queryMessages answers messages as agents see them, never one of a hidden conversation. Its source is the table message,
// or that table by one of its indexes.
func (r AgentReader) queryMessages(ctx context.Context, source, where string, arguments ...any) ([]Message, error) {
	var messages []Message
	err := r.store.read(ctx, func(tx *sql.Tx) error {
		var err error
		messages, err = queryMessages(ctx, tx, source+` JOIN conversation ON conversation.id = message.conversation_id
			WHERE NOT conversation.is_hidden_from_agents AND `+where, arguments...)
		return err
	})
	if err != nil {
		return nil, fmt.Errorf("list messages for an agent: %w", err)
	}
	if !r.areCodesShown {
		for index := range messages {
			hideCodes(&messages[index])
		}
	}
	return messages, nil
}

// hideCodes takes the one-time codes out of a message.
func hideCodes(m *Message) {
	shown := onetimecode.Hide(textsOf(*m)...)
	m.Subject, m.Text = shown[0], shown[1]
	if m.Link != nil {
		m.Link = &Link{URL: shown[2], Title: shown[3], Description: shown[4]}
	}
}

// textsOf answers all that a message says: its subject, its text, and its link's address, title and description.
func textsOf(m Message) []string {
	var link Link
	if m.Link != nil {
		link = *m.Link
	}
	return []string{m.Subject, m.Text, link.URL, link.Title, link.Description}
}

// AgentContact is a person of the phone's address book, with all their numbers.
type AgentContact struct {
	ID      string
	Name    string
	Numbers []string
	// ConversationIDs are of the conversations that they take part in, the latest one first.
	ConversationIDs []string
}

// ContactKey is a contact's place in the list of contacts.
type ContactKey struct {
	Name string `json:"name"`
	ID   string `json:"id"`
}

// ListContacts answers the first contacts, by name, that any of the queries matches, or the first ones after the key.
// Without a query, any contact will do.
func (r AgentReader) ListContacts(ctx context.Context, queries []string, after *ContactKey, limit int) ([]AgentContact, error) {
	if err := r.checkContacts(ctx); err != nil {
		return nil, err
	}
	var matches, c conditions
	for _, query := range queries {
		term, arguments := personTerm(query, "id")
		matches.add(term, arguments...)
	}
	c.addAny(matches)
	having := "TRUE"
	if after != nil {
		having = "(contact_name COLLATE NOCASE, id) > (?, ?)"
		c.arguments = append(c.arguments, after.Name, after.ID)
	}
	var contacts []AgentContact
	err := r.store.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.QueryContext(ctx, `SELECT id, min(name) AS contact_name FROM contact
			WHERE id IN (SELECT id FROM contact WHERE `+c.where()+`) GROUP BY id HAVING `+having+`
			ORDER BY contact_name COLLATE NOCASE, id LIMIT ?`, append(c.arguments, limit)...)
		if err != nil {
			return fmt.Errorf("query contacts: %w", err)
		}
		contacts, err = collect(rows, func(rows *sql.Rows) (AgentContact, error) {
			var contact AgentContact
			err := rows.Scan(&contact.ID, &contact.Name)
			return contact, err
		})
		if err != nil {
			return fmt.Errorf("read contacts: %w", err)
		}
		for index := range contacts {
			if err := fillContact(ctx, tx, &contacts[index]); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, fmt.Errorf("list contacts for an agent: %w", err)
	}
	return contacts, nil
}

func fillContact(ctx context.Context, tx *sql.Tx, contact *AgentContact) error {
	var err error
	if contact.Numbers, err = queryStrings(ctx, tx, "SELECT number FROM contact WHERE id = ? ORDER BY number", contact.ID); err != nil {
		return err
	}
	contact.ConversationIDs, err = queryStrings(ctx, tx, `SELECT id FROM conversation WHERE NOT is_hidden_from_agents AND id IN (
			SELECT conversation_id FROM participant WHERE NOT is_self
			AND (contact_id = ? OR number IN (SELECT number FROM contact WHERE id = ?)))
		ORDER BY last_message_time_us DESC, id`, contact.ID, contact.ID)
	return err
}

func queryStrings(ctx context.Context, tx *sql.Tx, query string, arguments ...any) ([]string, error) {
	rows, err := tx.QueryContext(ctx, query, arguments...)
	if err != nil {
		return nil, fmt.Errorf("query a column: %w", err)
	}
	return collect(rows, func(rows *sql.Rows) (string, error) {
		var value string
		err := rows.Scan(&value)
		return value, err
	})
}

// checkContacts answers ErrNoContacts until the phone's contacts are in the store.
func (r AgentReader) checkContacts(ctx context.Context) error {
	contactsTime, err := r.store.ContactsTime(ctx)
	if err == nil && contactsTime.IsZero() {
		err = ErrNoContacts
	}
	return err
}

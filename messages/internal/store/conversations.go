package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

// ErrNotFound is returned for an ID the store doesn't hold.
var ErrNotFound = errors.New("not found")

const conversationColumns = `id, name, is_group, protocol, folder, is_unread, is_pinned, is_read_only,
	last_message_id, last_message_time_us, last_message_text, last_message_is_outgoing`

// choiceColumns are what the owner chose on this Mac, which saving what the phone says leaves as it is.
const choiceColumns = "is_hidden_from_agents, is_muted"

// ConversationFilter says which conversations to list. Its fields all have to match, and an empty one matches any.
type ConversationFilter struct {
	Folder Folder
	// Text is part of the name of the conversation, or of the name or number of someone in it.
	Text string
	// OnlyUnread leaves out the conversations that the owner has read.
	OnlyUnread bool
}

// where answers the filter's condition and its arguments.
func (f ConversationFilter) where() (string, []any) {
	conditions, arguments := []string{"TRUE"}, []any{}
	if f.Folder != "" {
		conditions, arguments = append(conditions, "folder = ?"), append(arguments, f.Folder)
	}
	if f.Text != "" {
		pattern := containsPattern(f.Text)
		conditions = append(conditions, `(name LIKE ? ESCAPE '\' OR EXISTS (
			SELECT 1 FROM participant WHERE conversation_id = conversation.id AND NOT is_self
			AND (participant.name LIKE ? ESCAPE '\' OR number LIKE ? ESCAPE '\' OR formatted_number LIKE ? ESCAPE '\')))`)
		arguments = append(arguments, pattern, pattern, pattern, pattern)
	}
	if f.OnlyUnread {
		conditions = append(conditions, "is_unread")
	}
	return strings.Join(conditions, " AND "), arguments
}

// containsPattern is the LIKE pattern, with \ as its escape, of every text that holds this one.
func containsPattern(text string) string {
	return "%" + strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(text) + "%"
}

// ListConversations answers the first matching conversations, pinned ones first and then by their last message, and how
// many match in all.
func (s *Store) ListConversations(ctx context.Context, filter ConversationFilter, limit int) ([]Conversation, int, error) {
	where, arguments := filter.where()
	var conversations []Conversation
	var totalCount int
	err := s.read(ctx, func(tx *sql.Tx) error {
		if err := tx.QueryRowContext(ctx, "SELECT count(*) FROM conversation WHERE "+where, arguments...).Scan(&totalCount); err != nil {
			return fmt.Errorf("count conversations: %w", err)
		}
		var err error
		conversations, err = queryConversations(ctx, tx,
			where+" ORDER BY is_pinned DESC, last_message_time_us DESC, id LIMIT ?", append(arguments, limit)...)
		return err
	})
	if err != nil {
		return nil, 0, fmt.Errorf("list conversations in folder %q: %w", filter.Folder, err)
	}
	return conversations, totalCount, nil
}

// GetConversation answers one conversation, or ErrNotFound.
func (s *Store) GetConversation(ctx context.Context, id string) (Conversation, error) {
	var conversations []Conversation
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		conversations, err = queryConversations(ctx, tx, "id = ?", id)
		return err
	})
	if err == nil && len(conversations) == 0 {
		err = ErrNotFound
	}
	if err != nil {
		return Conversation{}, fmt.Errorf("get conversation %s: %w", id, err)
	}
	return conversations[0], nil
}

// SaveConversations writes the conversations as the phone lists them, over what the store held of them, but for those
// that it knows a later word on.
func (s *Store) SaveConversations(ctx context.Context, conversations []Conversation) error {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	err := s.writeLocked(ctx, func(tx *sql.Tx) error {
		for _, conversation := range conversations {
			if isOutdated(ctx, s.conversationMoments, conversation.ID) {
				continue
			}
			if err := saveConversation(ctx, tx, conversation); err != nil {
				return fmt.Errorf("save conversation %s: %w", conversation.ID, err)
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, conversation := range conversations {
		keepMoment(ctx, s.conversationMoments, conversation.ID)
	}
	return nil
}

// ChangeConversation makes a change to what the store holds of a conversation, or answers ErrNotFound.
func (s *Store) ChangeConversation(ctx context.Context, id string, change func(conversation *Conversation)) error {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	err := s.writeLocked(ctx, func(tx *sql.Tx) error {
		conversations, err := queryConversations(ctx, tx, "id = ?", id)
		if err == nil && len(conversations) == 0 {
			err = ErrNotFound
		}
		if err != nil {
			return err
		}
		change(&conversations[0])
		return saveConversation(ctx, tx, conversations[0])
	})
	if err != nil {
		return fmt.Errorf("change conversation %s: %w", id, err)
	}
	keepMoment(ctx, s.conversationMoments, id)
	return nil
}

// RemoveConversations deletes conversations with all they hold. An ID the store doesn't hold is ignored.
func (s *Store) RemoveConversations(ctx context.Context, ids []string) error {
	return s.remove(ctx, s.conversationMoments, ids, func(tx *sql.Tx, id string) ([]string, error) {
		unusedFileNames, err := queryAttachmentFileNames(ctx, tx, "message.conversation_id = ?", id)
		if err != nil {
			return nil, err
		}
		if err := keepChoices(ctx, tx, id); err != nil {
			return nil, err
		}
		if _, err := tx.ExecContext(ctx, "DELETE FROM conversation WHERE id = ?", id); err != nil {
			return nil, fmt.Errorf("delete conversation %s: %w", id, err)
		}
		return unusedFileNames, nil
	})
}

// keepChoices keeps what the owner chose for a conversation that is about to go.
func keepChoices(ctx context.Context, tx *sql.Tx, conversationID string) error {
	_, err := tx.ExecContext(ctx, `INSERT INTO removed_conversation_choice (conversation_id, number, is_hidden_from_agents, is_muted)
		SELECT id, coalesce((SELECT number FROM person_number WHERE conversation_id = conversation.id), ''), is_hidden_from_agents, is_muted
		FROM conversation WHERE id = ? AND (is_hidden_from_agents OR is_muted)`, conversationID)
	if err != nil {
		return fmt.Errorf("keep the owner's choices for conversation %s: %w", conversationID, err)
	}
	return nil
}

// takeUpChoices has a conversation that just came start with what the owner chose for it before it went, and hidden if
// they keep its person from agents.
func takeUpChoices(ctx context.Context, tx *sql.Tx, conversationID string) error {
	_, err := tx.ExecContext(ctx, `UPDATE conversation SET
			is_hidden_from_agents = EXISTS (SELECT 1 FROM removed_conversation_choice AS choice
					WHERE choice.conversation_id = conversation.id AND choice.is_hidden_from_agents)
				OR `+isPersonHiddenExpression+`,
			is_muted = EXISTS (SELECT 1 FROM removed_conversation_choice AS choice
				WHERE choice.conversation_id = conversation.id AND choice.is_muted)
		WHERE id = ?`, conversationID)
	if err != nil {
		return fmt.Errorf("take up the owner's choices: %w", err)
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM removed_conversation_choice WHERE conversation_id = ?", conversationID); err != nil {
		return fmt.Errorf("clear the choices that were taken up: %w", err)
	}
	return nil
}

// checkConversation answers ErrNotFound for a conversation that the store doesn't hold.
func checkConversation(ctx context.Context, tx *sql.Tx, id string) error {
	var isHeld bool
	err := tx.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM conversation WHERE id = ?)", id).Scan(&isHeld)
	if err == nil && !isHeld {
		err = ErrNotFound
	}
	if err != nil {
		return fmt.Errorf("look for conversation %s: %w", id, err)
	}
	return nil
}

func queryConversations(ctx context.Context, tx *sql.Tx, where string, arguments ...any) ([]Conversation, error) {
	rows, err := tx.QueryContext(ctx, "SELECT "+conversationColumns+", "+choiceColumns+" FROM conversation WHERE "+where, arguments...)
	if err != nil {
		return nil, fmt.Errorf("query conversations: %w", err)
	}
	conversations, err := collect(rows, func(rows *sql.Rows) (Conversation, error) {
		var c Conversation
		var lastMessageTimeUS int64
		err := rows.Scan(&c.ID, &c.Name, &c.IsGroup, &c.Protocol, &c.Folder, &c.IsUnread, &c.IsPinned, &c.IsReadOnly,
			&c.LastMessage.ID, &lastMessageTimeUS, &c.LastMessage.Text, &c.LastMessage.IsOutgoing, &c.IsHiddenFromAgents, &c.IsMuted)
		c.LastMessage.Time = Timestamp{time.UnixMicro(lastMessageTimeUS)}
		return c, err
	})
	if err != nil {
		return nil, fmt.Errorf("read conversations: %w", err)
	}
	for index := range conversations {
		if conversations[index].Participants, err = queryParticipants(ctx, tx, conversations[index].ID); err != nil {
			return nil, err
		}
	}
	return conversations, nil
}

func queryParticipants(ctx context.Context, tx *sql.Tx, conversationID string) ([]Participant, error) {
	rows, err := tx.QueryContext(ctx, `SELECT id, contact_id, name, number, formatted_number, is_self
		FROM participant WHERE conversation_id = ? ORDER BY is_self, id`, conversationID)
	if err != nil {
		return nil, fmt.Errorf("query the participants of conversation %s: %w", conversationID, err)
	}
	participants, err := collect(rows, func(rows *sql.Rows) (Participant, error) {
		var p Participant
		err := rows.Scan(&p.ID, &p.ContactID, &p.Name, &p.Number, &p.FormattedNumber, &p.IsSelf)
		return p, err
	})
	if err != nil {
		return nil, fmt.Errorf("read the participants of conversation %s: %w", conversationID, err)
	}
	return participants, nil
}

func saveConversation(ctx context.Context, tx *sql.Tx, c Conversation) error {
	var isHeld bool
	if err := tx.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM conversation WHERE id = ?)", c.ID).Scan(&isHeld); err != nil {
		return fmt.Errorf("look for the conversation: %w", err)
	}
	_, err := tx.ExecContext(ctx, `INSERT INTO conversation (`+conversationColumns+`)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (id) DO UPDATE SET name = excluded.name, is_group = excluded.is_group, protocol = excluded.protocol,
			folder = excluded.folder, is_unread = excluded.is_unread, is_pinned = excluded.is_pinned,
			is_read_only = excluded.is_read_only, last_message_id = excluded.last_message_id,
			last_message_time_us = excluded.last_message_time_us, last_message_text = excluded.last_message_text,
			last_message_is_outgoing = excluded.last_message_is_outgoing`,
		c.ID, c.Name, c.IsGroup, c.Protocol, c.Folder, c.IsUnread, c.IsPinned, c.IsReadOnly,
		c.LastMessage.ID, c.LastMessage.Time.UnixMicro(), c.LastMessage.Text, c.LastMessage.IsOutgoing)
	if err != nil {
		return fmt.Errorf("write the conversation: %w", err)
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM participant WHERE conversation_id = ?", c.ID); err != nil {
		return fmt.Errorf("clear the participants: %w", err)
	}
	for _, p := range c.Participants {
		_, err := tx.ExecContext(ctx, `INSERT INTO participant
			(conversation_id, id, contact_id, name, number, formatted_number, is_self) VALUES (?, ?, ?, ?, ?, ?, ?)`,
			c.ID, p.ID, p.ContactID, p.Name, p.Number, p.FormattedNumber, p.IsSelf)
		if err != nil {
			return fmt.Errorf("write participant %s: %w", p.ID, err)
		}
	}
	if !isHeld {
		return takeUpChoices(ctx, tx, c.ID)
	}
	return nil
}

// collect reads every row, and closes them.
func collect[T any](rows *sql.Rows, scan func(rows *sql.Rows) (T, error)) ([]T, error) {
	// rows.Err has already told of any failure that closing would repeat.
	defer func() { _ = rows.Close() }()
	items := []T{}
	for rows.Next() {
		item, err := scan(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

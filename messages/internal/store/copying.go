package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// CopyProgress is how much of a conversation the store holds.
type CopyProgress struct {
	ConversationID  string
	LastMessageTime time.Time
	// FilledTime is the time up to which the store holds the conversation without a gap. Zero before the first copy.
	FilledTime time.Time
	History    HistoryPosition
}

// SetPhone names the phone the store is a copy of. Its IDs mean nothing on another phone, so naming another one empties
// the store, which it then answers, even if deleting its files fails. The context's own tie moves on to the phone it
// names.
func (s *Store) SetPhone(ctx context.Context, phoneID string) (isEmptied bool, err error) {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	err = s.writeLocked(ctx, func(tx *sql.Tx) error {
		var heldPhoneID string
		if err := tx.QueryRowContext(ctx, "SELECT id FROM phone").Scan(&heldPhoneID); err != nil {
			return fmt.Errorf("read the phone's ID: %w", err)
		}
		if isEmptied = heldPhoneID != "" && heldPhoneID != phoneID; isEmptied {
			if err := empty(ctx, tx); err != nil {
				return err
			}
		}
		if _, err := tx.ExecContext(ctx, "UPDATE phone SET id = ?", phoneID); err != nil {
			return fmt.Errorf("write the phone's ID: %w", err)
		}
		return nil
	})
	if err != nil || !isEmptied {
		return false, err
	}
	s.generation++
	if tie, isTied := ctx.Value(phoneTieKey{}).(phoneTie); isTied {
		*tie.generation = s.generation
	}
	return true, errors.Join(s.removeAllAttachmentFiles(), s.truncateLog(ctx))
}

// Clear empties the store.
func (s *Store) Clear(ctx context.Context) error {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	if err := s.writeLocked(ctx, func(tx *sql.Tx) error { return empty(ctx, tx) }); err != nil {
		return err
	}
	s.generation++
	return errors.Join(s.removeAllAttachmentFiles(), s.truncateLog(ctx))
}

func empty(ctx context.Context, tx *sql.Tx) error {
	for _, statement := range []string{
		// The choices come after the conversations, whose removal keeps them.
		"DELETE FROM conversation", "DELETE FROM removed_conversation_choice", "DELETE FROM contact", "DELETE FROM deleted_request",
		"DELETE FROM agent_message", "DELETE FROM agent_batch", "DELETE FROM agent_activity", "UPDATE phone SET id = '', contacts_time_us = 0",
	} {
		if _, err := tx.ExecContext(ctx, statement); err != nil {
			return fmt.Errorf("empty the store: %s: %w", statement, err)
		}
	}
	return nil
}

// ListCopyProgress answers how much the store holds of each conversation, the latest one first.
func (s *Store) ListCopyProgress(ctx context.Context) ([]CopyProgress, error) {
	return s.queryCopyProgress(ctx, "TRUE")
}

// GetCopyProgress answers how much the store holds of one conversation, or ErrNotFound.
func (s *Store) GetCopyProgress(ctx context.Context, conversationID string) (CopyProgress, error) {
	progresses, err := s.queryCopyProgress(ctx, "id = ?", conversationID)
	if err == nil && len(progresses) == 0 {
		err = fmt.Errorf("conversation %s: %w", conversationID, ErrNotFound)
	}
	if err != nil {
		return CopyProgress{}, err
	}
	return progresses[0], nil
}

func (s *Store) queryCopyProgress(ctx context.Context, where string, arguments ...any) ([]CopyProgress, error) {
	var progresses []CopyProgress
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.QueryContext(ctx, `SELECT id, last_message_time_us, filled_time_us, history_message_id,
			history_time_ms, is_history_complete FROM conversation WHERE `+where+`
			ORDER BY last_message_time_us DESC, id`, arguments...)
		if err != nil {
			return fmt.Errorf("query conversations: %w", err)
		}
		progresses, err = collect(rows, scanCopyProgress)
		return err
	})
	if err != nil {
		return nil, fmt.Errorf("read the progress of the copy: %w", err)
	}
	return progresses, nil
}

func scanCopyProgress(rows *sql.Rows) (CopyProgress, error) {
	var p CopyProgress
	var lastMessageTimeUS, filledTimeUS, historyTimeMS int64
	err := rows.Scan(&p.ConversationID, &lastMessageTimeUS, &filledTimeUS, &p.History.MessageID, &historyTimeMS,
		&p.History.IsComplete)
	p.LastMessageTime = time.UnixMicro(lastMessageTimeUS)
	if filledTimeUS != 0 {
		p.FilledTime = time.UnixMicro(filledTimeUS)
	}
	p.History.Time = time.UnixMilli(historyTimeMS)
	return p, err
}

// SaveNewestMessages writes the messages that close a conversation's gap, and that it has none before the time given.
// history is where the copy of the older ones goes on, for a conversation that had no message in the store, or nil.
func (s *Store) SaveNewestMessages(
	ctx context.Context, conversationID string, messages []Message, filledTime time.Time, history *HistoryPosition,
) error {
	return s.writeMessages(ctx, conversationID, messages, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, "UPDATE conversation SET filled_time_us = max(filled_time_us, ?) WHERE id = ?",
			filledTime.UnixMicro(), conversationID)
		if err != nil {
			return fmt.Errorf("write how far conversation %s is filled: %w", conversationID, err)
		}
		if history == nil {
			return nil
		}
		return saveHistoryPosition(ctx, tx, conversationID, *history)
	})
}

// SaveOlderMessages writes a page of a conversation's history, and where the next page starts.
func (s *Store) SaveOlderMessages(ctx context.Context, conversationID string, messages []Message, next HistoryPosition) error {
	return s.writeMessages(ctx, conversationID, messages, func(tx *sql.Tx) error {
		return saveHistoryPosition(ctx, tx, conversationID, next)
	})
}

// writeMessages writes a conversation's messages but for the unwanted ones, together with how far that brings the copy.
// Once the conversation is gone, it answers ErrNotFound.
func (s *Store) writeMessages(
	ctx context.Context, conversationID string, messages []Message, saveProgress func(tx *sql.Tx) error,
) error {
	var unusedFileNames []string
	err := s.write(ctx, func(tx *sql.Tx) error {
		if err := checkConversation(ctx, tx, conversationID); err != nil {
			return err
		}
		for _, message := range messages {
			isUnwanted, err := s.isUnwanted(ctx, tx, message)
			if err != nil {
				return err
			}
			if isUnwanted {
				continue
			}
			_, fileNames, err := saveMessage(ctx, tx, message)
			if err != nil {
				return fmt.Errorf("save message %s of conversation %s: %w", message.ID, message.ConversationID, err)
			}
			unusedFileNames = append(unusedFileNames, fileNames...)
		}
		return saveProgress(tx)
	})
	if err != nil {
		return err
	}
	return s.removeAttachmentFiles(unusedFileNames)
}

func saveHistoryPosition(ctx context.Context, tx *sql.Tx, conversationID string, position HistoryPosition) error {
	_, err := tx.ExecContext(ctx, `UPDATE conversation SET history_message_id = ?, history_time_ms = ?, is_history_complete = ?
		WHERE id = ?`, position.MessageID, position.Time.UnixMilli(), position.IsComplete, conversationID)
	if err != nil {
		return fmt.Errorf("write how far the history of conversation %s was copied: %w", conversationID, err)
	}
	return nil
}

package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	messageColumns = `message.row_number, message.id, message.conversation_id, message.sender_id, message.is_outgoing,
		message.state, message.state_text, message.sent_time_us, message.subject, message.text, message.reply_to_id,
		message.request_id, message.link_url, message.link_title, message.link_description`
	// The search index holds each text's trigrams, so it can't find a shorter word.
	minIndexedRuneCount = 3
	// An outgoing message has this and its request's ID for an ID, until the phone gives it one of its own.
	pendingIDPrefix = "pending-"
)

// IsPending tells whether the message is one that this Mac sent, or tried to, and that the phone hasn't copied back.
func (m Message) IsPending() bool {
	return strings.HasPrefix(m.ID, pendingIDPrefix)
}

// messageRow is a message with the number that its attachments and reactions name it by.
type messageRow struct {
	rowNumber int64
	message   Message
}

// ListMessages answers a conversation's newest messages, oldest first: as many as the limit, or as it takes to reach the
// message named by throughID, if it isn't empty.
func (s *Store) ListMessages(ctx context.Context, conversationID string, limit int, throughID string) ([]Message, error) {
	var messages []Message
	err := s.read(ctx, func(tx *sql.Tx) error {
		if throughID != "" {
			var countThrough int
			err := tx.QueryRowContext(ctx, `SELECT count(*) FROM message JOIN message AS through ON through.id = ?
				WHERE message.conversation_id = ? AND message.sent_time_us >= through.sent_time_us`,
				throughID, conversationID).Scan(&countThrough)
			if err != nil {
				return fmt.Errorf("count the messages through %s: %w", throughID, err)
			}
			limit = max(limit, countThrough)
		}
		var err error
		messages, err = queryMessages(ctx, tx, `message WHERE conversation_id = ?
			ORDER BY sent_time_us DESC, row_number DESC LIMIT ?`, conversationID, limit)
		return err
	})
	if err != nil {
		return nil, fmt.Errorf("list the messages of conversation %s: %w", conversationID, err)
	}
	slices.Reverse(messages)
	return messages, nil
}

// GetMessage answers one message, or ErrNotFound.
func (s *Store) GetMessage(ctx context.Context, id string) (Message, error) {
	var messages []Message
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		messages, err = queryMessages(ctx, tx, "message WHERE id = ?", id)
		return err
	})
	if err == nil && len(messages) == 0 {
		err = ErrNotFound
	}
	if err != nil {
		return Message{}, fmt.Errorf("get message %s: %w", id, err)
	}
	return messages[0], nil
}

// SearchMessages answers the newest messages that hold every word of the text, anywhere in them, newest first. Spam and
// blocked conversations are searched only when their folder is named.
func (s *Store) SearchMessages(ctx context.Context, text string, folder Folder, limit int) ([]Message, error) {
	words := strings.Fields(text)
	if len(words) == 0 {
		return []Message{}, nil
	}
	source := `message JOIN conversation ON conversation.id = message.conversation_id WHERE message.state <> 'notice'`
	arguments := []any{}
	if folder == "" {
		source += " AND conversation.folder IN ('inbox', 'archive')"
	} else {
		source, arguments = source+" AND conversation.folder = ?", append(arguments, folder)
	}
	var phrases []string
	for _, word := range words {
		if utf8.RuneCountInString(word) >= minIndexedRuneCount {
			phrases = append(phrases, `"`+strings.ReplaceAll(word, `"`, `""`)+`"`)
			continue
		}
		pattern := containsPattern(word)
		source += ` AND (message.text LIKE ? ESCAPE '\' OR message.subject LIKE ? ESCAPE '\')`
		arguments = append(arguments, pattern, pattern)
	}
	if len(phrases) > 0 {
		source += " AND message.row_number IN (SELECT rowid FROM message_text WHERE message_text MATCH ?)"
		arguments = append(arguments, strings.Join(phrases, " "))
	}
	var messages []Message
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		messages, err = queryMessages(ctx, tx,
			source+" ORDER BY message.sent_time_us DESC, message.row_number DESC LIMIT ?", append(arguments, limit)...)
		return err
	})
	if err != nil {
		return nil, fmt.Errorf("search messages: %w", err)
	}
	return messages, nil
}

// SaveMessage writes a message over what the store held of it, unless the message is unwanted. It answers whether the
// message has only now arrived: the store didn't hold it, or held it without what the phone had yet to download. Without
// its conversation in the store, it answers ErrNotFound.
func (s *Store) SaveMessage(ctx context.Context, message Message) (hasArrived bool, err error) {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	var unusedFileNames []string
	err = s.writeLocked(ctx, func(tx *sql.Tx) error {
		if isUnwanted, err := s.isUnwanted(ctx, tx, message); err != nil || isUnwanted {
			return err
		}
		if err := checkConversation(ctx, tx, message.ConversationID); err != nil {
			return err
		}
		var err error
		hasArrived, unusedFileNames, err = saveMessage(ctx, tx, message)
		return err
	})
	if err != nil {
		return false, fmt.Errorf("save message %s of conversation %s: %w", message.ID, message.ConversationID, err)
	}
	keepMoment(ctx, s.messageMoments, message.ID)
	return hasArrived, s.removeAttachmentFiles(unusedFileNames)
}

// isUnwanted tells whether a message of the phone's is not to be written: the store knows a later word on it, or the owner
// deleted it before this copy of it came.
func (s *Store) isUnwanted(ctx context.Context, tx *sql.Tx, message Message) (bool, error) {
	if message.IsPending() {
		return false, nil
	}
	if isOutdated(ctx, s.messageMoments, message.ID) {
		return true, nil
	}
	return isRequestDeleted(ctx, tx, message.RequestID)
}

// SavePendingMessage writes a message that is about to be sent, under an ID of the store's own. The phone's copy of it
// takes its place, once it arrives with the same request ID.
func (s *Store) SavePendingMessage(ctx context.Context, message Message) (Message, error) {
	message.ID = pendingIDPrefix + message.RequestID
	message.State = MessageStateSending
	message.IsOutgoing = true
	_, err := s.SaveMessage(ctx, message)
	return message, err
}

// HasPendingMessage tells whether a message still waits for the phone's copy: nobody deleted it.
func (s *Store) HasPendingMessage(ctx context.Context, requestID string) (bool, error) {
	var isHeld bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM message WHERE id = ?)", pendingIDPrefix+requestID).Scan(&isHeld)
	})
	if err != nil {
		return false, fmt.Errorf("look for the message of request %s: %w", requestID, err)
	}
	return isHeld, nil
}

// IsRequestDeleted tells whether the owner deleted a request's message before the phone's copy of it came.
func (s *Store) IsRequestDeleted(ctx context.Context, requestID string) (bool, error) {
	var isDeleted bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		isDeleted, err = isRequestDeleted(ctx, tx, requestID)
		return err
	})
	return isDeleted, err
}

func isRequestDeleted(ctx context.Context, tx *sql.Tx, requestID string) (bool, error) {
	var isDeleted bool
	err := tx.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM deleted_request WHERE id = ?)", requestID).Scan(&isDeleted)
	if err != nil {
		return false, fmt.Errorf("look for deleted request %s: %w", requestID, err)
	}
	return isDeleted, nil
}

// EndPendingMessage writes how the sending of a message ended, if the phone's copy hasn't taken its place.
func (s *Store) EndPendingMessage(ctx context.Context, requestID string, state MessageState, stateText string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, "UPDATE message SET state = ?, state_text = ? WHERE id = ?",
			state, stateText, pendingIDPrefix+requestID)
		if err != nil {
			return fmt.Errorf("end the sending of request %s: %w", requestID, err)
		}
		return nil
	})
}

// EndInterruptedMessages marks the messages that an earlier run was sending when it ended: nobody knows whether they left.
func (s *Store) EndInterruptedMessages(ctx context.Context) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, "UPDATE message SET state = ? WHERE state = ? AND id LIKE ?",
			MessageStateUnknown, MessageStateSending, pendingIDPrefix+"%")
		if err != nil {
			return fmt.Errorf("mark the interrupted messages: %w", err)
		}
		return nil
	})
}

// RemoveMessages deletes messages with their attachments. An ID the store doesn't hold is ignored.
func (s *Store) RemoveMessages(ctx context.Context, ids []string) error {
	return s.remove(ctx, s.messageMoments, ids, func(tx *sql.Tx, id string) ([]string, error) {
		unusedFileNames, err := removeMessage(ctx, tx, id)
		if err != nil {
			return nil, fmt.Errorf("delete message %s: %w", id, err)
		}
		return unusedFileNames, nil
	})
}

// removeMessage deletes a message, and names the files it leaves behind.
func removeMessage(ctx context.Context, tx *sql.Tx, id string) (unusedFileNames []string, err error) {
	if requestID, isPending := strings.CutPrefix(id, pendingIDPrefix); isPending {
		if _, err := tx.ExecContext(ctx, "INSERT OR IGNORE INTO deleted_request (id) VALUES (?)", requestID); err != nil {
			return nil, fmt.Errorf("write that request %s is deleted: %w", requestID, err)
		}
	}
	unusedFileNames, err = queryAttachmentFileNames(ctx, tx, "message.id = ?", id)
	if err != nil {
		return nil, err
	}
	var conversationID string
	err = tx.QueryRowContext(ctx, "DELETE FROM message WHERE id = ? RETURNING conversation_id", id).Scan(&conversationID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("delete its row: %w", err)
	}
	wasLast, err := clearLastMessage(ctx, tx, conversationID, id)
	if err != nil {
		return nil, err
	}
	return unusedFileNames, saveLastMessage(ctx, tx, conversationID, wasLast)
}

// queryMessages reads the messages of a FROM clause, with their attachments and reactions.
func queryMessages(ctx context.Context, tx *sql.Tx, source string, arguments ...any) ([]Message, error) {
	rows, err := tx.QueryContext(ctx, "SELECT "+messageColumns+" FROM "+source, arguments...)
	if err != nil {
		return nil, fmt.Errorf("query messages: %w", err)
	}
	messageRows, err := collect(rows, scanMessage)
	if err != nil {
		return nil, fmt.Errorf("read messages: %w", err)
	}
	messages := make([]Message, 0, len(messageRows))
	for _, row := range messageRows {
		attachments, err := queryAttachments(ctx, tx, "message.row_number = ?", row.rowNumber)
		if err != nil {
			return nil, err
		}
		row.message.Attachments = attachments[row.rowNumber]
		if row.message.Reactions, err = queryReactions(ctx, tx, row.rowNumber); err != nil {
			return nil, err
		}
		messages = append(messages, row.message)
	}
	return messages, nil
}

func scanMessage(rows *sql.Rows) (messageRow, error) {
	var row messageRow
	var sentTimeUS int64
	var link Link
	m := &row.message
	err := rows.Scan(&row.rowNumber, &m.ID, &m.ConversationID, &m.SenderID, &m.IsOutgoing, &m.State, &m.StateText, &sentTimeUS,
		&m.Subject, &m.Text, &m.ReplyToID, &m.RequestID, &link.URL, &link.Title, &link.Description)
	m.SentTime = Timestamp{time.UnixMicro(sentTimeUS)}
	if link.URL != "" {
		m.Link = &link
	}
	return row, err
}

func queryReactions(ctx context.Context, tx *sql.Tx, messageRowNumber int64) ([]Reaction, error) {
	rows, err := tx.QueryContext(ctx,
		"SELECT sender_id, emoji FROM reaction WHERE message_row_number = ? ORDER BY emoji, sender_id", messageRowNumber)
	if err != nil {
		return nil, fmt.Errorf("query reactions: %w", err)
	}
	reactions, err := collect(rows, func(rows *sql.Rows) (Reaction, error) {
		var r Reaction
		err := rows.Scan(&r.SenderID, &r.Emoji)
		return r, err
	})
	if err != nil {
		return nil, fmt.Errorf("read reactions: %w", err)
	}
	return reactions, nil
}

// saveMessage writes a message, and names the files that its attachments no longer have.
func saveMessage(ctx context.Context, tx *sql.Tx, m Message) (hasArrived bool, unusedFileNames []string, err error) {
	wasLast := false
	if m.RequestID != "" && !m.IsPending() {
		if wasLast, err = replacePending(ctx, tx, m); err != nil {
			return false, nil, err
		}
	}
	var heldState MessageState
	err = tx.QueryRowContext(ctx, "SELECT state FROM message WHERE id = ?", m.ID).Scan(&heldState)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, nil, fmt.Errorf("look for the message: %w", err)
	}
	hasArrived = heldState == "" || heldState == MessageStateDownloading || heldState == MessageStateUndownloaded
	link := Link{}
	if m.Link != nil {
		link = *m.Link
	}
	var rowNumber int64
	err = tx.QueryRowContext(ctx, `INSERT INTO message (id, conversation_id, sender_id, is_outgoing, state, state_text,
			sent_time_us, subject, text, reply_to_id, request_id, link_url, link_title, link_description)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (id) DO UPDATE SET conversation_id = excluded.conversation_id, sender_id = excluded.sender_id,
			is_outgoing = excluded.is_outgoing, state = excluded.state, state_text = excluded.state_text,
			sent_time_us = excluded.sent_time_us, subject = excluded.subject, text = excluded.text,
			reply_to_id = excluded.reply_to_id, request_id = iif(excluded.request_id <> '', excluded.request_id, request_id),
			link_url = excluded.link_url, link_title = excluded.link_title, link_description = excluded.link_description
		RETURNING row_number`,
		m.ID, m.ConversationID, m.SenderID, m.IsOutgoing, m.State, m.StateText, m.SentTime.UnixMicro(), m.Subject, m.Text,
		m.ReplyToID, m.RequestID, link.URL, link.Title, link.Description).Scan(&rowNumber)
	if err != nil {
		return false, nil, fmt.Errorf("write the message: %w", err)
	}
	if unusedFileNames, err = saveAttachments(ctx, tx, rowNumber, m.Attachments); err != nil {
		return false, nil, err
	}
	if err := saveReactions(ctx, tx, rowNumber, m.Reactions); err != nil {
		return false, nil, err
	}
	return hasArrived, unusedFileNames, saveLastMessage(ctx, tx, m.ConversationID, wasLast)
}

// replacePending gives the message that this Mac was sending the ID the phone gave it. It answers whether that was its
// conversation's last message.
func replacePending(ctx context.Context, tx *sql.Tx, m Message) (wasLast bool, err error) {
	pendingID := pendingIDPrefix + m.RequestID
	_, err = tx.ExecContext(ctx, "UPDATE message SET id = ? WHERE id = ? AND NOT EXISTS (SELECT 1 FROM message WHERE id = ?)",
		m.ID, pendingID, m.ID)
	if err != nil {
		return false, fmt.Errorf("name the pending message: %w", err)
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM message WHERE id = ?", pendingID); err != nil {
		return false, fmt.Errorf("delete the pending message: %w", err)
	}
	return clearLastMessage(ctx, tx, m.ConversationID, pendingID)
}

func saveReactions(ctx context.Context, tx *sql.Tx, messageRowNumber int64, reactions []Reaction) error {
	if _, err := tx.ExecContext(ctx, "DELETE FROM reaction WHERE message_row_number = ?", messageRowNumber); err != nil {
		return fmt.Errorf("clear the reactions: %w", err)
	}
	for _, r := range reactions {
		_, err := tx.ExecContext(ctx, "INSERT OR IGNORE INTO reaction (message_row_number, sender_id, emoji) VALUES (?, ?, ?)",
			messageRowNumber, r.SenderID, r.Emoji)
		if err != nil {
			return fmt.Errorf("write a reaction: %w", err)
		}
	}
	return nil
}

// clearLastMessage takes a message that is gone, or has another ID, off its conversation. It answers whether that was the
// conversation's last one. The time stays, so that a conversation without messages keeps its place in the list.
func clearLastMessage(ctx context.Context, tx *sql.Tx, conversationID, messageID string) (wasLast bool, err error) {
	result, err := tx.ExecContext(ctx, `UPDATE conversation
		SET last_message_id = '', last_message_text = '', last_message_is_outgoing = 0
		WHERE id = ? AND last_message_id = ?`, conversationID, messageID)
	if err != nil {
		return false, fmt.Errorf("clear the conversation's last message: %w", err)
	}
	clearedCount, err := result.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("count the conversations without a last message: %w", err)
	}
	return clearedCount > 0, nil
}

// saveLastMessage has a conversation name its newest message in the store, if it names none or that one is later: a
// message may arrive before its conversation does, and the phone's clock may be behind the Mac's.
func saveLastMessage(ctx context.Context, tx *sql.Tx, conversationID string, isCleared bool) error {
	_, err := tx.ExecContext(ctx, `UPDATE conversation SET last_message_id = newest.id,
			last_message_time_us = newest.sent_time_us, last_message_text = newest.text,
			last_message_is_outgoing = newest.is_outgoing
		FROM (SELECT id, sent_time_us, text, is_outgoing FROM message WHERE conversation_id = ? AND state <> 'notice'
			ORDER BY sent_time_us DESC, row_number DESC LIMIT 1) AS newest
		WHERE conversation.id = ? AND (? OR last_message_time_us < newest.sent_time_us)`,
		conversationID, conversationID, isCleared)
	if err != nil {
		return fmt.Errorf("write the conversation's last message: %w", err)
	}
	return nil
}

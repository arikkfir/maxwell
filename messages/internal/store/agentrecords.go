package store

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

const (
	// For so long, a request that comes again is known.
	agentMessageLifetime  = 30 * 24 * time.Hour
	agentBatchLifetime    = 24 * time.Hour
	agentActivityLifetime = 30 * 24 * time.Hour
	// An agent that reads all day long doesn't fill the store.
	maxAgentActivityCount = 1000
	maxAgentBatchCount    = 200
)

// ErrOtherMessage is returned for a request ID that an agent has used for another message.
var ErrOtherMessage = errors.New("this request ID was used for another message")

// SetHiddenFromAgents hides conversations from agents, or shows them again, their person's earlier ones that are gone
// included. An ID the store doesn't hold is ignored.
func (s *Store) SetHiddenFromAgents(ctx context.Context, conversationIDs []string, isHidden bool) error {
	return s.choose(ctx, conversationIDs, isHidden, "UPDATE conversation SET is_hidden_from_agents = ? WHERE id = ?",
		`UPDATE removed_conversation_choice SET is_hidden_from_agents = FALSE
			WHERE NOT ? AND number IN (SELECT number FROM person_number WHERE conversation_id = ?)`)
}

// SetMuted keeps the banners of conversations from showing, or has them show again. The choice for one that the store
// doesn't hold is kept until it comes back.
func (s *Store) SetMuted(ctx context.Context, conversationIDs []string, isMuted bool) error {
	return s.choose(ctx, conversationIDs, isMuted, "UPDATE conversation SET is_muted = ? WHERE id = ?",
		`INSERT INTO removed_conversation_choice (is_muted, conversation_id, number, is_hidden_from_agents)
			SELECT ?1, ?2, '', FALSE WHERE NOT EXISTS (SELECT 1 FROM conversation WHERE id = ?2)
			ON CONFLICT (conversation_id) DO UPDATE SET is_muted = excluded.is_muted`)
}

// choose writes a choice with statements that each take it and a conversation's ID.
func (s *Store) choose(ctx context.Context, conversationIDs []string, choice bool, statements ...string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		for _, id := range conversationIDs {
			for _, statement := range statements {
				if _, err := tx.ExecContext(ctx, statement, choice, id); err != nil {
					return fmt.Errorf("write the owner's choice for conversation %s: %w", id, err)
				}
			}
		}
		return nil
	})
}

// HasAgentMessage tells whether an agent's request was taken on before, or answers ErrOtherMessage if that was for a
// message with another hash.
func (s *Store) HasAgentMessage(ctx context.Context, requestID string, contentSHA256 []byte) (bool, error) {
	var isKnown bool
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		isKnown, err = hasAgentMessage(ctx, tx, requestID, contentSHA256)
		return err
	})
	return isKnown, err
}

func hasAgentMessage(ctx context.Context, tx *sql.Tx, requestID string, contentSHA256 []byte) (bool, error) {
	var knownSHA256 []byte
	err := tx.QueryRowContext(ctx, "SELECT content_sha256 FROM agent_message WHERE request_id = ? AND create_time_us > ?",
		requestID, time.Now().Add(-agentMessageLifetime).UnixMicro()).Scan(&knownSHA256)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		return false, nil
	case err != nil:
		return false, fmt.Errorf("look for request %s of an agent: %w", requestID, err)
	case !bytes.Equal(knownSHA256, contentSHA256):
		return false, fmt.Errorf("request %s of an agent: %w", requestID, ErrOtherMessage)
	}
	return true, nil
}

// AddAgentMessage takes on an agent's request, before its message is sent. It answers false for one that was taken on
// before, whose message must not be sent again.
func (s *Store) AddAgentMessage(ctx context.Context, requestID string, contentSHA256 []byte) (isNew bool, err error) {
	err = s.write(ctx, func(tx *sql.Tx) error {
		isKnown, err := hasAgentMessage(ctx, tx, requestID, contentSHA256)
		if err != nil || isKnown {
			return err
		}
		if err := deleteBefore(ctx, tx, "DELETE FROM agent_message WHERE create_time_us <= ?", agentMessageLifetime); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, "INSERT INTO agent_message (request_id, content_sha256, create_time_us) VALUES (?, ?, ?)",
			requestID, contentSHA256, time.Now().UnixMicro())
		if err != nil {
			return fmt.Errorf("write request %s of an agent: %w", requestID, err)
		}
		isNew = true
		return nil
	})
	return isNew && err == nil, err
}

func deleteBefore(ctx context.Context, tx *sql.Tx, statement string, lifetime time.Duration) error {
	if _, err := tx.ExecContext(ctx, statement, time.Now().Add(-lifetime).UnixMicro()); err != nil {
		return fmt.Errorf("delete the agents' records that are too old: %w", err)
	}
	return nil
}

// BatchOutcome is what became of an item of an agent's batch.
type BatchOutcome string

const (
	BatchOutcomeWaiting BatchOutcome = "waiting"
	BatchOutcomeStarted BatchOutcome = "started"
	BatchOutcomeDone    BatchOutcome = "done"
	BatchOutcomeFailed  BatchOutcome = "failed"
	// Unknown is an item that may be done, such as one that the helper's end cut short.
	BatchOutcomeUnknown BatchOutcome = "unknown"
	// NotDone is an item that the helper's end came before.
	BatchOutcomeNotDone BatchOutcome = "not_done"
)

// AgentBatchItem is one item of an agent's batch.
type AgentBatchItem struct {
	// ID is what the agent named the item by.
	ID      string
	Outcome BatchOutcome
	Reason  string
	// ConversationID is where a message was sent, or empty.
	ConversationID string
}

// AddAgentBatch keeps a batch for a day, with every item waiting, unless many more come after it.
func (s *Store) AddAgentBatch(ctx context.Context, batchID string, itemIDs []string) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if err := deleteBefore(ctx, tx, "DELETE FROM agent_batch WHERE create_time_us <= ?", agentBatchLifetime); err != nil {
			return err
		}
		_, err := tx.ExecContext(ctx, "INSERT INTO agent_batch (id, create_time_us) VALUES (?, ?)", batchID, time.Now().UnixMicro())
		if err != nil {
			return fmt.Errorf("write batch %s: %w", batchID, err)
		}
		for position, itemID := range itemIDs {
			_, err := tx.ExecContext(ctx, `INSERT INTO agent_batch_item (batch_id, position, id, outcome, reason, conversation_id)
				VALUES (?, ?, ?, ?, '', '')`, batchID, position, itemID, BatchOutcomeWaiting)
			if err != nil {
				return fmt.Errorf("write item %d of batch %s: %w", position, batchID, err)
			}
		}
		_, err = tx.ExecContext(ctx, `DELETE FROM agent_batch WHERE id NOT IN (
			SELECT id FROM agent_batch ORDER BY create_time_us DESC LIMIT ?)`, maxAgentBatchCount)
		if err != nil {
			return fmt.Errorf("delete the oldest batches: %w", err)
		}
		return nil
	})
}

// SaveAgentBatchItem writes what became of an item, unless its batch is gone.
func (s *Store) SaveAgentBatchItem(ctx context.Context, batchID string, position int, item AgentBatchItem) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, "UPDATE agent_batch_item SET outcome = ?, reason = ?, conversation_id = ? WHERE batch_id = ? AND position = ?",
			item.Outcome, item.Reason, item.ConversationID, batchID, position)
		if err != nil {
			return fmt.Errorf("write the outcome of item %d of batch %s: %w", position, batchID, err)
		}
		return nil
	})
}

// ListAgentBatchItems answers a batch's items in their order, or ErrNotFound once it is over a day old.
func (s *Store) ListAgentBatchItems(ctx context.Context, batchID string) ([]AgentBatchItem, error) {
	var items []AgentBatchItem
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.QueryContext(ctx, `SELECT agent_batch_item.id, outcome, reason, conversation_id
			FROM agent_batch JOIN agent_batch_item ON batch_id = agent_batch.id
			WHERE agent_batch.id = ? AND create_time_us > ? ORDER BY position`, batchID, time.Now().Add(-agentBatchLifetime).UnixMicro())
		if err != nil {
			return fmt.Errorf("query its items: %w", err)
		}
		items, err = collect(rows, func(rows *sql.Rows) (AgentBatchItem, error) {
			var item AgentBatchItem
			err := rows.Scan(&item.ID, &item.Outcome, &item.Reason, &item.ConversationID)
			return item, err
		})
		return err
	})
	if err == nil && len(items) == 0 {
		err = ErrNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("read batch %s: %w", batchID, err)
	}
	return items, nil
}

// AgentActivity is a call that an agent made, as the owner reads of it.
type AgentActivity struct {
	ID        int64     `json:"id"`
	AgentID   string    `json:"agentID"`
	AgentName string    `json:"agentName"`
	Tool      string    `json:"tool"`
	Time      Timestamp `json:"time"`
	// Details say what the call was about, such as the names of the conversations it changed.
	Details string `json:"details"`
	// Outcome is empty while the call runs.
	Outcome   string `json:"outcome"`
	IsProblem bool   `json:"isProblem"`
}

// AddAgentActivity writes a call down, and answers its ID.
func (s *Store) AddAgentActivity(ctx context.Context, a AgentActivity) (int64, error) {
	var id int64
	err := s.write(ctx, func(tx *sql.Tx) error {
		err := tx.QueryRowContext(ctx, `INSERT INTO agent_activity (agent_id, agent_name, tool, time_us, details, outcome, is_problem)
			VALUES (?, ?, ?, ?, ?, ?, ?) RETURNING row_number`,
			a.AgentID, a.AgentName, a.Tool, a.Time.UnixMicro(), a.Details, a.Outcome, a.IsProblem).Scan(&id)
		if err != nil {
			return fmt.Errorf("write an agent's call: %w", err)
		}
		if _, err := tx.ExecContext(ctx, "DELETE FROM agent_activity WHERE row_number <= ?", id-maxAgentActivityCount); err != nil {
			return fmt.Errorf("delete the oldest calls: %w", err)
		}
		return deleteBefore(ctx, tx, "DELETE FROM agent_activity WHERE time_us <= ?", agentActivityLifetime)
	})
	return id, err
}

// EndAgentActivity writes how a call ended.
func (s *Store) EndAgentActivity(ctx context.Context, id int64, outcome string, isProblem bool) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, "UPDATE agent_activity SET outcome = ?, is_problem = ? WHERE row_number = ?", outcome, isProblem, id)
		if err != nil {
			return fmt.Errorf("write how an agent's call ended: %w", err)
		}
		return nil
	})
}

// ListAgentActivity answers the latest calls, the latest one first.
func (s *Store) ListAgentActivity(ctx context.Context, limit int) ([]AgentActivity, error) {
	var activities []AgentActivity
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.QueryContext(ctx, `SELECT row_number, agent_id, agent_name, tool, time_us, details, outcome, is_problem
			FROM agent_activity ORDER BY row_number DESC LIMIT ?`, limit)
		if err != nil {
			return fmt.Errorf("query them: %w", err)
		}
		activities, err = collect(rows, func(rows *sql.Rows) (AgentActivity, error) {
			var a AgentActivity
			var timeUS int64
			err := rows.Scan(&a.ID, &a.AgentID, &a.AgentName, &a.Tool, &timeUS, &a.Details, &a.Outcome, &a.IsProblem)
			a.Time = Timestamp{time.UnixMicro(timeUS)}
			return a, err
		})
		return err
	})
	if err != nil {
		return nil, fmt.Errorf("list the agents' calls: %w", err)
	}
	return activities, nil
}

// EndInterruptedAgentCalls marks what an earlier run was doing for agents when it ended. None of it goes on by itself.
func (s *Store) EndInterruptedAgentCalls(ctx context.Context) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, `UPDATE agent_batch_item SET outcome = iif(outcome = 'waiting', 'not_done', 'unknown')
			WHERE outcome IN ('waiting', 'started')`)
		if err != nil {
			return fmt.Errorf("mark the interrupted items of batches: %w", err)
		}
		_, err = tx.ExecContext(ctx, "UPDATE agent_activity SET outcome = 'Cut short when Maxwell quit', is_problem = 1 WHERE outcome = ''")
		if err != nil {
			return fmt.Errorf("mark the interrupted calls: %w", err)
		}
		return nil
	})
}

-- What the owner chose for a conversation on this Mac. The phone knows of neither.
ALTER TABLE conversation ADD COLUMN is_hidden_from_agents INTEGER NOT NULL DEFAULT 0;
ALTER TABLE conversation ADD COLUMN is_muted INTEGER NOT NULL DEFAULT 0;

CREATE INDEX message_by_request ON message (request_id) WHERE request_id <> '';
CREATE INDEX message_by_sent_time ON message (sent_time_us DESC, id DESC);

-- The messages that agents had sent, which outlive the messages, so that a repeated request never sends twice.
CREATE TABLE agent_message (
    request_id TEXT PRIMARY KEY,
    content_sha256 BLOB NOT NULL,
    create_time_us INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

CREATE TABLE agent_batch (
    id TEXT PRIMARY KEY,
    create_time_us INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

CREATE TABLE agent_batch_item (
    batch_id TEXT NOT NULL REFERENCES agent_batch (id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    -- What the agent named the item by: a conversation's or a message's ID, or a request's.
    id TEXT NOT NULL,
    outcome TEXT NOT NULL CHECK (outcome IN ('waiting', 'started', 'done', 'failed', 'unknown', 'not_done')),
    reason TEXT NOT NULL,
    -- Where a message was sent, or empty.
    conversation_id TEXT NOT NULL,
    PRIMARY KEY (batch_id, position)
) STRICT, WITHOUT ROWID;

-- What the Agent activity window lists.
CREATE TABLE agent_activity (
    row_number INTEGER PRIMARY KEY,
    agent_id TEXT NOT NULL,
    agent_name TEXT NOT NULL,
    tool TEXT NOT NULL,
    time_us INTEGER NOT NULL,
    details TEXT NOT NULL,
    -- Empty while the call runs.
    outcome TEXT NOT NULL,
    is_problem INTEGER NOT NULL
) STRICT;

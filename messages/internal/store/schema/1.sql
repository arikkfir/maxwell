CREATE TABLE conversation (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    is_group INTEGER NOT NULL,
    protocol TEXT NOT NULL CHECK (protocol IN ('sms', 'rcs')),
    folder TEXT NOT NULL CHECK (folder IN ('inbox', 'archive', 'spam', 'blocked')),
    is_unread INTEGER NOT NULL,
    is_pinned INTEGER NOT NULL,
    is_read_only INTEGER NOT NULL,
    last_message_id TEXT NOT NULL,
    last_message_time_us INTEGER NOT NULL,
    last_message_text TEXT NOT NULL,
    last_message_is_outgoing INTEGER NOT NULL,
    -- Up to this time the store holds what the phone holds. Messages that arrive live may lie beyond a gap.
    filled_time_us INTEGER NOT NULL DEFAULT 0,
    -- Where the copy of older messages goes on. Both are empty before it starts.
    history_message_id TEXT NOT NULL DEFAULT '',
    history_time_ms INTEGER NOT NULL DEFAULT 0,
    is_history_complete INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE INDEX conversation_by_folder ON conversation (folder, last_message_time_us DESC, id);

CREATE TABLE participant (
    conversation_id TEXT NOT NULL REFERENCES conversation (id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    contact_id TEXT NOT NULL,
    name TEXT NOT NULL,
    number TEXT NOT NULL,
    formatted_number TEXT NOT NULL,
    is_self INTEGER NOT NULL,
    PRIMARY KEY (conversation_id, id)
) STRICT, WITHOUT ROWID;

CREATE INDEX participant_by_number ON participant (number);

CREATE TABLE message (
    -- What the search index names a message by.
    row_number INTEGER PRIMARY KEY,
    id TEXT NOT NULL UNIQUE,
    conversation_id TEXT NOT NULL REFERENCES conversation (id) ON DELETE CASCADE,
    sender_id TEXT NOT NULL,
    is_outgoing INTEGER NOT NULL,
    state TEXT NOT NULL CHECK (state IN
        ('sending', 'unknown', 'failed', 'sent', 'delivered', 'read', 'downloading', 'undownloaded', 'received', 'notice')),
    state_text TEXT NOT NULL,
    sent_time_us INTEGER NOT NULL,
    subject TEXT NOT NULL,
    text TEXT NOT NULL,
    reply_to_id TEXT NOT NULL,
    -- The UUID that the device it was sent from gave it, or empty.
    request_id TEXT NOT NULL,
    link_url TEXT NOT NULL,
    link_title TEXT NOT NULL,
    link_description TEXT NOT NULL
) STRICT;

CREATE INDEX message_by_time ON message (conversation_id, sent_time_us DESC, row_number DESC);

-- The request IDs of messages that the owner deleted before the phone's copy of them came. It may still come.
CREATE TABLE deleted_request (
    id TEXT PRIMARY KEY
) STRICT, WITHOUT ROWID;

CREATE TABLE attachment (
    message_row_number INTEGER NOT NULL REFERENCES message (row_number) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    part_id TEXT NOT NULL,
    name TEXT NOT NULL,
    media_type TEXT NOT NULL,
    byte_count INTEGER NOT NULL,
    width INTEGER NOT NULL,
    height INTEGER NOT NULL,
    media_id TEXT NOT NULL,
    media_key BLOB NOT NULL,
    thumbnail_id TEXT NOT NULL,
    thumbnail_key BLOB NOT NULL,
    PRIMARY KEY (message_row_number, position)
) STRICT, WITHOUT ROWID;

CREATE TABLE reaction (
    message_row_number INTEGER NOT NULL REFERENCES message (row_number) ON DELETE CASCADE,
    sender_id TEXT NOT NULL,
    emoji TEXT NOT NULL,
    PRIMARY KEY (message_row_number, sender_id, emoji)
) STRICT, WITHOUT ROWID;

-- Trigrams find a word inside another, as Hebrew needs, whose prefixes are written onto the word.
CREATE VIRTUAL TABLE message_text USING fts5 (
    subject, text, content = 'message', content_rowid = 'row_number', tokenize = 'trigram remove_diacritics 1'
);
-- Takes a deleted message's text out of the index at once.
INSERT INTO message_text (message_text, rank) VALUES ('secure-delete', 1);

CREATE TRIGGER message_text_insert AFTER INSERT ON message BEGIN
    INSERT INTO message_text (rowid, subject, text) VALUES (new.row_number, new.subject, new.text);
END;
CREATE TRIGGER message_text_delete AFTER DELETE ON message BEGIN
    INSERT INTO message_text (message_text, rowid, subject, text) VALUES ('delete', old.row_number, old.subject, old.text);
END;
CREATE TRIGGER message_text_update AFTER UPDATE OF subject, text ON message
WHEN old.subject <> new.subject OR old.text <> new.text BEGIN
    INSERT INTO message_text (message_text, rowid, subject, text) VALUES ('delete', old.row_number, old.subject, old.text);
    INSERT INTO message_text (rowid, subject, text) VALUES (new.row_number, new.subject, new.text);
END;

CREATE TABLE contact (
    id TEXT NOT NULL,
    number TEXT NOT NULL,
    name TEXT NOT NULL,
    formatted_number TEXT NOT NULL,
    PRIMARY KEY (id, number)
) STRICT, WITHOUT ROWID;

CREATE INDEX contact_by_number ON contact (number);

-- One row: the phone the store is a copy of, and when its contacts were last copied.
CREATE TABLE phone (
    row_number INTEGER PRIMARY KEY CHECK (row_number = 1),
    id TEXT NOT NULL,
    contacts_time_us INTEGER NOT NULL
) STRICT;
INSERT INTO phone (row_number, id, contacts_time_us) VALUES (1, '', 0);

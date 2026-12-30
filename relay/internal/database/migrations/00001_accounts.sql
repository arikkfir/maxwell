-- +goose Up

-- What the relay keeps of an account. An account has no row of its own: its ID is made of the owner's Google identity, so
-- once its Mac disconnects and its agents are signed out, nothing of it is left.
--
-- Row-level security holds every row to the account that the transaction names (package database), for the tables' owner
-- too, which is who the relay connects as.

-- +goose StatementBegin
CREATE FUNCTION current_account_id() RETURNS uuid LANGUAGE sql STABLE
    RETURN nullif(current_setting('maxwell.account_id', true), '')::uuid;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION bump_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.version := OLD.version + 1;
    RETURN NEW;
END
$$;
-- +goose StatementEnd

-- The Mac that answers for an account. Another that joins replaces it.
CREATE TABLE mac (
    account_id uuid PRIMARY KEY,
    id uuid NOT NULL UNIQUE,
    name text NOT NULL,
    public_key bytea NOT NULL CHECK (octet_length(public_key) = 32),
    join_time timestamptz NOT NULL,
    version bigint NOT NULL DEFAULT 1
);
CREATE TRIGGER mac_version BEFORE UPDATE ON mac FOR EACH ROW EXECUTE FUNCTION bump_version();
ALTER TABLE mac ENABLE ROW LEVEL SECURITY;
ALTER TABLE mac FORCE ROW LEVEL SECURITY;
CREATE POLICY mac_of_account ON mac USING (account_id = current_account_id());

-- An agent that is signed in to an account.
CREATE TABLE agent (
    id uuid PRIMARY KEY,
    account_id uuid NOT NULL,
    client_id text NOT NULL,
    name text NOT NULL,
    sign_in_time timestamptz NOT NULL,
    -- When its last refresh token expires: every refresh moves it.
    expiry_time timestamptz NOT NULL,
    version bigint NOT NULL DEFAULT 1
);
CREATE INDEX agent_by_account ON agent (account_id, expiry_time);
CREATE INDEX agent_by_expiry ON agent (expiry_time);
CREATE TRIGGER agent_version BEFORE UPDATE ON agent FOR EACH ROW EXECUTE FUNCTION bump_version();
ALTER TABLE agent ENABLE ROW LEVEL SECURITY;
ALTER TABLE agent FORCE ROW LEVEL SECURITY;
CREATE POLICY agent_of_account ON agent USING (account_id = current_account_id());
-- The hourly cleanup names no account, and sees only what no longer works.
CREATE POLICY agent_expired ON agent USING (current_account_id() IS NULL AND expiry_time < now());

-- A token that the relay gave an agent, by its hash: what is in this table signs nobody in.
CREATE TABLE token (
    hash bytea PRIMARY KEY,
    account_id uuid NOT NULL,
    agent_id uuid NOT NULL REFERENCES agent (id) ON DELETE CASCADE,
    kind text NOT NULL CHECK (kind IN ('access', 'refresh')),
    expiry_time timestamptz NOT NULL,
    -- When a refresh token was traded. One that comes back after that was copied, and ends the agent's sign-in.
    use_time timestamptz,
    version bigint NOT NULL DEFAULT 1
);
CREATE INDEX token_by_agent ON token (agent_id);
CREATE TRIGGER token_version BEFORE UPDATE ON token FOR EACH ROW EXECUTE FUNCTION bump_version();
ALTER TABLE token ENABLE ROW LEVEL SECURITY;
ALTER TABLE token FORCE ROW LEVEL SECURITY;
CREATE POLICY token_of_account ON token USING (account_id = current_account_id());

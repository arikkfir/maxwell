-- name: UpsertMac :one
INSERT INTO mac (account_id, id, name, public_key, join_time) VALUES ($1, $2, $3, $4, $5)
ON CONFLICT (account_id) DO UPDATE SET id = EXCLUDED.id, name = EXCLUDED.name, public_key = EXCLUDED.public_key, join_time = EXCLUDED.join_time
RETURNING *;

-- name: GetMac :one
SELECT * FROM mac;

-- name: DeleteMac :execrows
DELETE FROM mac WHERE id = $1;

-- name: InsertAgent :exec
INSERT INTO agent (id, account_id, client_id, name, sign_in_time, expiry_time) VALUES ($1, $2, $3, $4, $5, $6);

-- name: ExtendAgent :exec
UPDATE agent SET expiry_time = $2 WHERE id = $1;

-- name: ListAgents :many
SELECT * FROM agent WHERE expiry_time > sqlc.arg(now) ORDER BY sign_in_time DESC, id;

-- name: GetAgent :one
SELECT * FROM agent WHERE id = $1 FOR UPDATE;

-- name: DeleteAgent :execrows
DELETE FROM agent WHERE id = $1;

-- name: DeleteAgents :exec
DELETE FROM agent;

-- name: DeleteSurplusAgents :exec
-- Keeps the agents that were used last.
DELETE FROM agent WHERE id NOT IN (SELECT kept.id FROM agent AS kept ORDER BY kept.expiry_time DESC, kept.id LIMIT sqlc.arg(kept_count));

-- name: DeleteExpiredAgents :execrows
DELETE FROM agent WHERE expiry_time < sqlc.arg(now);

-- name: InsertToken :exec
INSERT INTO token (hash, account_id, agent_id, kind, expiry_time) VALUES ($1, $2, $3, $4, $5);

-- name: GetToken :one
SELECT sqlc.embed(token), sqlc.embed(agent) FROM token JOIN agent ON agent.id = token.agent_id WHERE token.hash = $1;

-- name: UseToken :execrows
UPDATE token SET use_time = $2 WHERE hash = $1 AND use_time IS NULL;

-- name: DeleteExpiredTokens :exec
DELETE FROM token WHERE agent_id = $1 AND expiry_time < sqlc.arg(now);

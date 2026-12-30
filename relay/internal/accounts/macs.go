package accounts

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
	"cobranch.app/kfirs/maxwell/relay/internal/database/queries"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

// ErrInvalidMac is a Mac whose key or name can't be used.
var ErrInvalidMac = errors.New("a Mac joins with an Ed25519 public key and a name")

// Mac is the Mac that answers for an account.
type Mac struct {
	ID        uuid.UUID
	AccountID uuid.UUID
	Name      string
	JoinTime  time.Time
	Version   int64
}

func macOf(row queries.Mac) Mac {
	return Mac{ID: row.ID, AccountID: row.AccountID, Name: row.Name, JoinTime: row.JoinTime, Version: row.Version}
}

// JoiningMac is what Maxwell joins with: the code its owner's yes gave it, and the public half of a key pair it just made.
type JoiningMac struct {
	Code         string
	CodeVerifier string
	PublicKey    ed25519.PublicKey
	Name         string
}

// JoinMac makes a Mac the one that answers for the owner's account, and answers it with the owner's address at Google,
// which the relay doesn't keep. A code that is no good is a *TokenError. One that comes twice takes away the Mac that it
// joined.
func (s *Service) JoinMac(ctx context.Context, joining JoiningMac) (_ Mac, email string, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.JoinMac")
	defer func() { end(err) }()
	name := truncate(strings.TrimSpace(joining.Name), maxNameLength)
	if len(joining.PublicKey) != ed25519.PublicKeySize || name == "" {
		return Mac{}, "", ErrInvalidMac
	}
	var mac Mac
	macID := uuid.New()
	trade := TokenRequest{ClientID: macClientID, Code: joining.Code, CodeVerifier: joining.CodeVerifier}
	err = s.useCode(ctx, trade, func(signIn signInState) (undo, error) {
		email = signIn.Email
		err := s.database.InTransaction(ctx, signIn.AccountID, "join a Mac", func(ctx context.Context, q *queries.Queries) error {
			row, err := q.UpsertMac(ctx, queries.UpsertMacParams{
				AccountID: signIn.AccountID, ID: macID, Name: name, PublicKey: joining.PublicKey, JoinTime: s.now(),
			})
			if err != nil {
				return fmt.Errorf("write the account's Mac: %w", err)
			}
			mac = macOf(row)
			return nil
		})
		return func(ctx context.Context) error { return s.deleteMac(ctx, signIn.AccountID, macID) }, err
	})
	return mac, email, err
}

// deleteMac forgets a Mac, but not its account's agents.
func (s *Service) deleteMac(ctx context.Context, accountID, macID uuid.UUID) error {
	return s.database.InTransaction(ctx, accountID, "delete a Mac", func(ctx context.Context, q *queries.Queries) error {
		return deleteMac(ctx, q, macID)
	})
}

func deleteMac(ctx context.Context, q *queries.Queries, macID uuid.UUID) error {
	deletedCount, err := q.DeleteMac(ctx, macID)
	if err == nil && deletedCount == 0 {
		err = ErrNotFound
	}
	if err != nil {
		return fmt.Errorf("delete Mac %s: %w", macID, err)
	}
	return nil
}

// AuthenticateMac answers the Mac that signed a request, or ErrUnauthenticated. Every other method that takes a Mac takes
// one from here: a Mac may do everything to its own account, and nothing to another.
func (s *Service) AuthenticateMac(ctx context.Context, token string, request tunnelauth.Request) (_ Mac, err error) {
	claimed, err := tunnelauth.Claimed(token)
	if err != nil {
		return Mac{}, fmt.Errorf("%w: %w", ErrUnauthenticated, err)
	}
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.AuthenticateMac", telemetry.OfAccount(claimed.AccountID))
	defer func() { end(err) }()
	var row queries.Mac
	err = s.database.InTransaction(ctx, claimed.AccountID, "authenticate a Mac", func(ctx context.Context, q *queries.Queries) error {
		found, err := q.GetMac(ctx)
		if errors.Is(err, pgx.ErrNoRows) || err == nil && found.ID != claimed.ID {
			return fmt.Errorf("%w: another Mac answers for the account, or none", ErrUnauthenticated)
		}
		row = found
		return err //nolint:wrapcheck // InTransaction wraps it
	})
	if err != nil {
		return Mac{}, err
	}
	if err := tunnelauth.Verify(token, row.PublicKey, claimed, s.issuerURL, s.now(), request); err != nil {
		return Mac{}, fmt.Errorf("%w: %w", ErrUnauthenticated, err)
	}
	return macOf(row), nil
}

// HasMac tells whether an account has a Mac to answer its agents.
func (s *Service) HasMac(ctx context.Context, accountID uuid.UUID) (hasMac bool, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.HasMac", telemetry.OfAccount(accountID))
	defer func() { end(err) }()
	err = s.database.InTransaction(ctx, accountID, "find the account's Mac", func(ctx context.Context, q *queries.Queries) error {
		_, err := q.GetMac(ctx)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		hasMac = err == nil
		return err //nolint:wrapcheck // InTransaction wraps it
	})
	return hasMac, err
}

// DisconnectMac forgets a Mac and signs out its account's agents, which leaves nothing of the account.
func (s *Service) DisconnectMac(ctx context.Context, mac Mac) (err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.DisconnectMac", telemetry.OfAccount(mac.AccountID))
	defer func() { end(err) }()
	return s.database.InTransaction(ctx, mac.AccountID, "disconnect a Mac", func(ctx context.Context, q *queries.Queries) error {
		if err := deleteMac(ctx, q, mac.ID); err != nil {
			return err
		}
		if err := q.DeleteAgents(ctx); err != nil {
			return fmt.Errorf("sign out the agents: %w", err)
		}
		return nil
	})
}

// ListAgents answers the agents that are signed in to a Mac's account, newest first.
func (s *Service) ListAgents(ctx context.Context, mac Mac) (_ []Agent, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.ListAgents", telemetry.OfAccount(mac.AccountID))
	defer func() { end(err) }()
	agents := []Agent{}
	err = s.database.InTransaction(ctx, mac.AccountID, "list the agents", func(ctx context.Context, q *queries.Queries) error {
		rows, err := q.ListAgents(ctx, s.now())
		for _, row := range rows {
			agents = append(agents, agentOf(row))
		}
		return err //nolint:wrapcheck // InTransaction wraps it
	})
	return agents, err
}

// SignOutAgent ends an agent's sign-in to a Mac's account, if isExpected takes the version it has: ErrChanged otherwise.
func (s *Service) SignOutAgent(ctx context.Context, mac Mac, agentID uuid.UUID, isExpected func(version int64) bool) (err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.SignOutAgent", telemetry.OfAccount(mac.AccountID))
	defer func() { end(err) }()
	return s.deleteAgent(ctx, mac.AccountID, agentID, isExpected)
}

// deleteAgent signs an agent out, at any version if isExpected is nil.
func (s *Service) deleteAgent(ctx context.Context, accountID, agentID uuid.UUID, isExpected func(version int64) bool) error {
	return s.database.InTransaction(ctx, accountID, "sign an agent out", func(ctx context.Context, q *queries.Queries) error {
		agent, err := q.GetAgent(ctx, agentID)
		if errors.Is(err, pgx.ErrNoRows) {
			return fmt.Errorf("agent %s: %w", agentID, ErrNotFound)
		}
		if err != nil {
			return fmt.Errorf("find agent %s: %w", agentID, err)
		}
		if isExpected != nil && !isExpected(agent.Version) {
			return fmt.Errorf("agent %s: %w", agentID, ErrChanged)
		}
		if _, err := q.DeleteAgent(ctx, agentID); err != nil {
			return fmt.Errorf("delete agent %s: %w", agentID, err)
		}
		return nil
	})
}

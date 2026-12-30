package accounts

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"cobranch.app/kfirs/maxwell/relay/internal/database/queries"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

const (
	// AccessTokenTTL is how long an access token works.
	AccessTokenTTL = time.Hour
	// refreshTokenTTL is how long an agent stays signed in without a call.
	refreshTokenTTL = 30 * 24 * time.Hour
	// maxAgentCount is how many agents an account has signed in. The one unused for longest makes room for another.
	maxAgentCount = 50
	secretLength  = 32
)

// tokenKind is what a token does, as the database names it.
type tokenKind string

const (
	tokenKindAccess  tokenKind = "access"
	tokenKindRefresh tokenKind = "refresh"
)

// tokenPrefixes name a token's kind to whoever finds one, such as a scanner for leaked secrets.
var tokenPrefixes = map[tokenKind]string{tokenKindAccess: "maxwell_access_", tokenKindRefresh: "maxwell_refresh_"}

// Agent is an app that an owner let in.
type Agent struct {
	ID         uuid.UUID
	AccountID  uuid.UUID
	Client     Client
	SignInTime time.Time
	ExpiryTime time.Time
	Version    int64
}

func agentOf(row queries.Agent) Agent {
	return Agent{
		ID: row.ID, AccountID: row.AccountID, Client: Client{ID: row.ClientID, Name: row.Name},
		SignInTime: row.SignInTime, ExpiryTime: row.ExpiryTime, Version: row.Version,
	}
}

// TokenRequest is what an app sends to OAuth's token endpoint, to trade a code or a refresh token.
type TokenRequest struct {
	GrantType    string
	ClientID     string
	Code         string
	CodeVerifier string
	RedirectURI  string
	RefreshToken string
	Resource     string
}

// TokenPair is what it gets for it.
type TokenPair struct {
	Access  string
	Refresh string
}

// TokenError refuses a TokenRequest, with a code of OAuth's.
type TokenError struct {
	Code        string
	Description string
	// EndedAccountID is the account whose agent or Mac was signed out, as its code or token came twice, or zero.
	EndedAccountID uuid.UUID
}

func (e *TokenError) Error() string { return e.Code + ": " + e.Description }

func invalidGrant(description string) error {
	return &TokenError{Code: "invalid_grant", Description: description}
}

// Trade gives an app its tokens for a code or a refresh token, each of which is good once. One that comes twice is in two
// hands, so it signs the agent out. Refusals are *TokenError.
func (s *Service) Trade(ctx context.Context, request TokenRequest) (_ TokenPair, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.Trade")
	defer func() { end(err) }()
	if request.Resource != "" && request.Resource != s.resourceURL {
		return TokenPair{}, &TokenError{Code: "invalid_target", Description: "the relay gives tokens for " + s.resourceURL}
	}
	switch request.GrantType {
	case "authorization_code":
		return s.tradeCode(ctx, request)
	case "refresh_token":
		return s.refresh(ctx, request)
	}
	return TokenPair{}, &TokenError{Code: "unsupported_grant_type", Description: "the relay takes authorization_code and refresh_token"}
}

// tradeCode signs an agent in with the code that its owner's yes gave it.
func (s *Service) tradeCode(ctx context.Context, request TokenRequest) (TokenPair, error) {
	if request.ClientID == macClientID {
		return TokenPair{}, &TokenError{Code: "unauthorized_client", Description: "a Mac's code joins the Mac, and gives no tokens"}
	}
	agentID := uuid.New()
	var pair TokenPair
	err := s.useCode(ctx, request, func(signIn signInState) (undo, error) {
		now := s.now()
		err := s.database.InTransaction(ctx, signIn.AccountID, "sign an agent in", func(ctx context.Context, q *queries.Queries) error {
			err := q.InsertAgent(ctx, queries.InsertAgentParams{
				ID: agentID, AccountID: signIn.AccountID, ClientID: signIn.Client.ID, Name: signIn.Client.Name,
				SignInTime: now, ExpiryTime: now.Add(refreshTokenTTL),
			})
			if err != nil {
				return fmt.Errorf("write agent %s: %w", agentID, err)
			}
			if err := q.DeleteSurplusAgents(ctx, maxAgentCount); err != nil {
				return fmt.Errorf("make room for agent %s: %w", agentID, err)
			}
			pair, err = issueTokens(ctx, q, signIn.AccountID, agentID, now)
			return err
		})
		return func(ctx context.Context) error { return s.deleteAgent(ctx, signIn.AccountID, agentID, nil) }, err
	})
	return pair, err
}

// undo signs out whoever a code signed in: ErrNotFound if that happened already.
type undo func(ctx context.Context) error

// useCode checks who trades a code, and does what it is good for, once. A second trade undoes the first.
func (s *Service) useCode(ctx context.Context, request TokenRequest, do func(signInState) (undo, error)) error {
	s.mutex.Lock()
	code := s.codes[string(hashOf(request.Code))]
	s.mutex.Unlock()
	if code == nil || s.now().After(code.expiryTime) {
		return invalidGrant("the code is unknown or expired")
	}
	signIn := code.signIn
	challenge := sha256.Sum256([]byte(request.CodeVerifier))
	switch {
	case request.ClientID != signIn.Client.ID:
		return invalidGrant("the code was given to another client")
	case request.RedirectURI != "" && request.RedirectURI != signIn.RedirectURI:
		return invalidGrant("the code was sent to another redirect_uri")
	case subtle.ConstantTimeCompare([]byte(base64.RawURLEncoding.EncodeToString(challenge[:])), []byte(signIn.CodeChallenge)) != 1:
		return invalidGrant("the code_verifier doesn't match the code's challenge")
	}
	code.tradeMutex.Lock()
	defer code.tradeMutex.Unlock()
	if code.undoTrade != nil {
		return endReused(ctx, signIn.AccountID, code.undoTrade, "the code was traded already")
	}
	undoTrade, err := do(signIn)
	if err != nil {
		return err
	}
	code.undoTrade = undoTrade
	return nil
}

// refresh gives an agent new tokens for its refresh token.
func (s *Service) refresh(ctx context.Context, request TokenRequest) (TokenPair, error) {
	unknown := invalidGrant("the refresh token is unknown or expired")
	accountID, err := accountOf(tokenKindRefresh, request.RefreshToken)
	if err != nil {
		return TokenPair{}, unknown
	}
	var pair TokenPair
	var reusedAgentID uuid.UUID
	err = s.database.InTransaction(ctx, accountID, "refresh an agent's tokens", func(ctx context.Context, q *queries.Queries) error {
		now := s.now()
		found, err := q.GetToken(ctx, hashOf(request.RefreshToken))
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			return unknown
		case err != nil:
			return fmt.Errorf("find a refresh token: %w", err)
		case found.Token.Kind != string(tokenKindRefresh) || now.After(found.Token.ExpiryTime):
			return unknown
		case found.Agent.ClientID != request.ClientID:
			return invalidGrant("the refresh token was given to another client")
		}
		// Of two requests at once, the second waits here for the first, and then finds the token used.
		usedCount, err := q.UseToken(ctx, queries.UseTokenParams{Hash: found.Token.Hash, UseTime: &now})
		if err != nil {
			return fmt.Errorf("use a refresh token: %w", err)
		}
		if usedCount == 0 {
			reusedAgentID = found.Agent.ID
			return nil
		}
		if err := q.ExtendAgent(ctx, queries.ExtendAgentParams{ID: found.Agent.ID, ExpiryTime: now.Add(refreshTokenTTL)}); err != nil {
			return fmt.Errorf("extend agent %s: %w", found.Agent.ID, err)
		}
		if err := q.DeleteExpiredTokens(ctx, queries.DeleteExpiredTokensParams{AgentID: found.Agent.ID, Now: now}); err != nil {
			return fmt.Errorf("delete expired tokens of agent %s: %w", found.Agent.ID, err)
		}
		pair, err = issueTokens(ctx, q, accountID, found.Agent.ID, now)
		return err
	})
	if err == nil && reusedAgentID != uuid.Nil {
		signOut := func(ctx context.Context) error { return s.deleteAgent(ctx, accountID, reusedAgentID, nil) }
		return TokenPair{}, endReused(ctx, accountID, signOut, "the refresh token was used already")
	}
	return pair, err
}

// endReused signs out the agent or the Mac whose code or refresh token came twice, and refuses the second.
func endReused(ctx context.Context, accountID uuid.UUID, signOut undo, description string) error {
	if err := signOut(ctx); err != nil && !errors.Is(err, ErrNotFound) {
		return fmt.Errorf("sign out who used a code or token that came twice, of account %s: %w", accountID, err)
	}
	return &TokenError{Code: "invalid_grant", Description: description, EndedAccountID: accountID}
}

func issueTokens(ctx context.Context, q *queries.Queries, accountID, agentID uuid.UUID, now time.Time) (TokenPair, error) {
	pair := TokenPair{Access: newToken(tokenKindAccess, accountID), Refresh: newToken(tokenKindRefresh, accountID)}
	for _, token := range []queries.InsertTokenParams{
		{Hash: hashOf(pair.Access), Kind: string(tokenKindAccess), ExpiryTime: now.Add(AccessTokenTTL)},
		{Hash: hashOf(pair.Refresh), Kind: string(tokenKindRefresh), ExpiryTime: now.Add(refreshTokenTTL)},
	} {
		token.AccountID, token.AgentID = accountID, agentID
		if err := q.InsertToken(ctx, token); err != nil {
			return TokenPair{}, fmt.Errorf("write the %s token of agent %s: %w", token.Kind, agentID, err)
		}
	}
	return pair, nil
}

// newToken makes a token that names its account in the clear, so that even the search for it runs as that account, under
// row-level security.
func newToken(kind tokenKind, accountID uuid.UUID) string {
	secret := make([]byte, secretLength)
	_, _ = rand.Read(secret) // never fails
	return tokenPrefixes[kind] + base64.RawURLEncoding.EncodeToString(append(accountID[:], secret...))
}

// accountOf answers the account that a token names. Only the database says whether the token is real.
func accountOf(kind tokenKind, token string) (uuid.UUID, error) {
	encoded, hasPrefix := strings.CutPrefix(token, tokenPrefixes[kind])
	content, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil || !hasPrefix || len(content) != len(uuid.UUID{})+secretLength {
		return uuid.Nil, ErrUnauthenticated
	}
	return uuid.UUID(bytes.Clone(content[:16])), nil
}

// AuthenticateAgent answers the agent of an access token and until when the token works, or ErrUnauthenticated.
func (s *Service) AuthenticateAgent(ctx context.Context, accessToken string) (_ Agent, expiryTime time.Time, err error) {
	accountID, err := accountOf(tokenKindAccess, accessToken)
	if err != nil {
		return Agent{}, time.Time{}, err
	}
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.AuthenticateAgent", telemetry.OfAccount(accountID))
	defer func() { end(err) }()
	var agent Agent
	err = s.database.InTransaction(ctx, accountID, "authenticate an agent", func(ctx context.Context, q *queries.Queries) error {
		found, err := q.GetToken(ctx, hashOf(accessToken))
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrUnauthenticated
		}
		if err != nil {
			return fmt.Errorf("find an access token: %w", err)
		}
		if found.Token.Kind != string(tokenKindAccess) || s.now().After(found.Token.ExpiryTime) {
			return ErrUnauthenticated
		}
		agent, expiryTime = agentOf(found.Agent), found.Token.ExpiryTime
		return nil
	})
	return agent, expiryTime, err
}

// Revoke signs out the agent of a token, when its app asks. A token that is unknown, or another app's, is no error
// (RFC 7009).
func (s *Service) Revoke(ctx context.Context, token, clientID string) (err error) {
	kind := tokenKindRefresh
	if strings.HasPrefix(token, tokenPrefixes[tokenKindAccess]) {
		kind = tokenKindAccess
	}
	accountID, err := accountOf(kind, token)
	if err != nil {
		return nil //nolint:nilerr // such a token signs nobody in
	}
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.Revoke", telemetry.OfAccount(accountID))
	defer func() { end(err) }()
	return s.database.InTransaction(ctx, accountID, "revoke a token", func(ctx context.Context, q *queries.Queries) error {
		found, err := q.GetToken(ctx, hashOf(token))
		if errors.Is(err, pgx.ErrNoRows) || err == nil && found.Agent.ClientID != clientID {
			return nil
		}
		if err != nil {
			return fmt.Errorf("find a token to revoke: %w", err)
		}
		if _, err := q.DeleteAgent(ctx, found.Agent.ID); err != nil {
			return fmt.Errorf("sign out agent %s: %w", found.Agent.ID, err)
		}
		return nil
	})
}

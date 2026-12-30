package accounts

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/relay/internal/database/databasetest"
	"cobranch.app/kfirs/maxwell/relay/internal/database/queries"
)

func newTestService(t *testing.T) *Service {
	t.Helper()
	s, err := New(databasetest.Open(t), nil, nil, "https://relay.example", "https://relay.example/mcp")
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// signIn puts an agent in an account as an owner's yes does, and answers its tokens.
func signIn(t *testing.T, s *Service, accountID uuid.UUID) TokenPair {
	t.Helper()
	client := Client{ID: "https://agent.example/client", Name: "Agent"}
	s.codes[string(hashOf("code"))] = &authorizationCode{
		expiryTime: s.now().Add(codeTTL),
		signIn: signInState{
			Client: client, AccountID: accountID, CodeChallenge: "n4bQgYhMfWWaL-qgxVrQFaO_TxsrC4Is0V1sFbDwCgg", // "test"
		},
	}
	pair, err := s.Trade(t.Context(), TokenRequest{GrantType: "authorization_code", ClientID: client.ID, Code: "code", CodeVerifier: "test"})
	if err != nil {
		t.Fatal(err)
	}
	return pair
}

func (s *Service) isSignedIn(ctx context.Context, t *testing.T, pair TokenPair) bool {
	t.Helper()
	_, _, err := s.AuthenticateAgent(ctx, pair.Access)
	if err != nil && !errors.Is(err, ErrUnauthenticated) {
		t.Fatal(err)
	}
	return err == nil
}

func TestTokensExpire(t *testing.T) {
	s, accountID, now := newTestService(t), uuid.New(), time.Now()
	s.now = func() time.Time { return now }
	pair := signIn(t, s, accountID)
	now = now.Add(AccessTokenTTL + time.Second)
	if s.isSignedIn(t.Context(), t, pair) {
		t.Error("the access token outlived its hour")
	}
	refresh := TokenRequest{GrantType: "refresh_token", ClientID: "https://agent.example/client", RefreshToken: pair.Refresh}
	pair, err := s.Trade(t.Context(), refresh)
	if err != nil || !s.isSignedIn(t.Context(), t, pair) {
		t.Errorf("the refresh: %v", err)
	}
	now = now.Add(refreshTokenTTL + time.Second)
	refresh.RefreshToken = pair.Refresh
	var tokenErr *TokenError
	if _, err := s.Trade(t.Context(), refresh); !errors.As(err, &tokenErr) || tokenErr.Code != "invalid_grant" {
		t.Errorf("a refresh after a month without one: %v", err)
	}
}

func TestRefreshTokenThatComesTwiceSignsTheAgentOut(t *testing.T) {
	s, accountID := newTestService(t), uuid.New()
	first := signIn(t, s, accountID)
	refresh := TokenRequest{GrantType: "refresh_token", ClientID: "https://agent.example/client", RefreshToken: first.Refresh}
	second, err := s.Trade(t.Context(), refresh)
	if err != nil {
		t.Fatal(err)
	}
	var tokenErr *TokenError
	if _, err := s.Trade(t.Context(), refresh); !errors.As(err, &tokenErr) || tokenErr.Code != "invalid_grant" {
		t.Errorf("the second refresh with the same token: %v", err)
	}
	if s.isSignedIn(t.Context(), t, second) {
		t.Error("the agent whose refresh token came twice is still signed in")
	}
	refresh.RefreshToken = second.Refresh
	if _, err := s.Trade(t.Context(), refresh); !errors.As(err, &tokenErr) {
		t.Errorf("a refresh with the newest token: %v", err)
	}
}

func TestCleanupDeletesOnlyWhatExpired(t *testing.T) {
	s, idleID, activeID := newTestService(t), uuid.New(), uuid.New()
	s.now = func() time.Time { return time.Now().Add(-refreshTokenTTL - time.Minute) }
	signIn(t, s, idleID)
	s.now = time.Now
	active := signIn(t, s, activeID)
	if err := s.deleteExpired(t.Context()); err != nil {
		t.Fatal(err)
	}
	if !s.isSignedIn(t.Context(), t, active) {
		t.Error("the cleanup signed out an agent in use")
	}
	err := s.database.InTransaction(t.Context(), idleID, "list the agents", func(ctx context.Context, q *queries.Queries) error {
		agents, err := q.ListAgents(ctx, time.Time{})
		if len(agents) != 0 {
			t.Errorf("the cleanup left %+v", agents)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestAgentUnusedForLongestMakesRoom(t *testing.T) {
	s, accountID, now := newTestService(t), uuid.New(), time.Now()
	s.now = func() time.Time { return now }
	otherAccounts, first, second := signIn(t, s, uuid.New()), signIn(t, s, accountID), TokenPair{}
	for i := range maxAgentCount {
		now = now.Add(time.Second)
		if pair := signIn(t, s, accountID); i == 0 {
			second = pair
		}
	}
	if s.isSignedIn(t.Context(), t, first) {
		t.Error("the agent unused for longest is still signed in")
	}
	if !s.isSignedIn(t.Context(), t, second) || !s.isSignedIn(t.Context(), t, otherAccounts) {
		t.Error("an agent that there was room for is signed out")
	}
}

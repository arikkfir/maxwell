package accounts

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"net/http"
	"net/url"
	"testing"
	"time"

	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
	"cobranch.app/kfirs/maxwell/relay/internal/database/databasetest"
)

const (
	testClientID = "https://agent.example/client"
	testRedirect = "https://agent.example/callback"
	testVerifier = "the app's own secret"
)

// signedInOwner is a Google that signs in whoever its code names.
type signedInOwner struct{}

func (signedInOwner) AuthorizationURL(_ context.Context, state, _, _ string) (string, error) {
	return "https://google.example/?state=" + state, nil
}

func (signedInOwner) Exchange(_ context.Context, code, _, _ string) (Identity, error) {
	return Identity{Issuer: "https://google.example", Subject: code, Email: code + "@example.com"}, nil
}

// testDocuments are the documents of the one agent that the tests know.
type testDocuments struct{}

func (testDocuments) Fetch(_ context.Context, clientID string) ([]byte, error) {
	if clientID != testClientID {
		return nil, errors.New("no such document")
	}
	return []byte(`{"client_id":"` + testClientID + `","client_name":"Agent","redirect_uris":["` + testRedirect + `"]}`), nil
}

func newSignInService(t *testing.T) *Service {
	t.Helper()
	s, err := New(databasetest.Open(t), signedInOwner{}, testDocuments{}, "https://relay.example", "https://relay.example/mcp")
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func requestOf(clientID, redirectURI string) AuthorizationRequest {
	challenge := sha256.Sum256([]byte(testVerifier))
	return AuthorizationRequest{
		ResponseType: "code", ClientID: clientID, RedirectURI: redirectURI, State: "the app's state",
		CodeChallenge: base64.RawURLEncoding.EncodeToString(challenge[:]), CodeChallengeMethod: "S256",
	}
}

// askConsent takes an owner to the question whether to let an app in.
func askConsent(t *testing.T, s *Service, subject string, request AuthorizationRequest) PendingSignIn {
	t.Helper()
	pending, _, err := s.StartSignIn(t.Context(), request)
	if err != nil {
		t.Fatal(err)
	}
	if pending, err = s.IdentifyOwner(t.Context(), pending, subject); err != nil {
		t.Fatal(err)
	}
	return pending
}

// allow answers the code that an owner's yes gives an app.
func allow(t *testing.T, s *Service, subject string, request AuthorizationRequest) string {
	t.Helper()
	location, err := s.AnswerConsent(t.Context(), askConsent(t, s, subject, request), true)
	if err != nil {
		t.Fatal(err)
	}
	u, err := url.Parse(location)
	if err != nil {
		t.Fatal(err)
	}
	if u.Query().Get("state") != "the app's state" || u.Query().Get("iss") != "https://relay.example" {
		t.Errorf("the app was sent %s", location)
	}
	return u.Query().Get("code")
}

func TestOwnerLetsAnAgentInOnce(t *testing.T) {
	s := newSignInService(t)
	consent, err := s.ReadConsent(t.Context(), askConsent(t, s, "dana", requestOf(testClientID, testRedirect)))
	if err != nil || consent.Email != "dana@example.com" || consent.Client.Name != "Agent" || consent.ClientHost != "agent.example" {
		t.Fatalf("the owner is asked %+v, %v", consent, err)
	}
	trade := TokenRequest{
		GrantType: "authorization_code", ClientID: testClientID, CodeVerifier: testVerifier,
		Code: allow(t, s, "dana", requestOf(testClientID, testRedirect)),
	}
	pair, err := s.Trade(t.Context(), trade)
	if err != nil || !s.isSignedIn(t.Context(), t, pair) {
		t.Fatalf("the code's trade: %v", err)
	}
	var tokenErr *TokenError
	if _, err := s.Trade(t.Context(), trade); !errors.As(err, &tokenErr) || tokenErr.Code != "invalid_grant" {
		t.Errorf("the code's second trade: %v", err)
	}
	if s.isSignedIn(t.Context(), t, pair) {
		t.Error("the agent whose code came twice is still signed in")
	}
}

func TestSignInIsRefused(t *testing.T) {
	s := newSignInService(t)
	var clientErr *ClientError
	if _, _, err := s.StartSignIn(t.Context(), requestOf(testClientID, "https://evil.example/callback")); !errors.As(err, &clientErr) {
		t.Errorf("a redirect that isn't listed: %v", err)
	}
	plain := requestOf(testClientID, testRedirect)
	plain.CodeChallengeMethod = "plain"
	var authorizationErr *AuthorizationError
	if _, _, err := s.StartSignIn(t.Context(), plain); !errors.As(err, &authorizationErr) || authorizationErr.Code != "invalid_request" {
		t.Errorf("a plain challenge: %v", err)
	}
	unidentified, _, err := s.StartSignIn(t.Context(), requestOf(testClientID, testRedirect))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.AnswerConsent(t.Context(), unidentified, true); !errors.Is(err, ErrSignInOver) {
		t.Errorf("an answer before Google said who it is: %v", err)
	}
	pending := askConsent(t, s, "dana", requestOf(testClientID, testRedirect))
	pending.ID = unidentified.ID
	if _, err := s.AnswerConsent(t.Context(), pending, true); !errors.Is(err, ErrSignInOver) {
		t.Errorf("a sign-in under another's ID: %v", err)
	}
	late := askConsent(t, s, "dana", requestOf(testClientID, testRedirect))
	s.now = func() time.Time { return time.Now().Add(SignInTTL + time.Second) }
	if _, err := s.AnswerConsent(t.Context(), late, true); !errors.Is(err, ErrSignInOver) {
		t.Errorf("an answer after the sign-in's time: %v", err)
	}
}

func TestMacWhoseCodeComesTwiceIsForgotten(t *testing.T) {
	s := newSignInService(t)
	joining := JoiningMac{
		Code: allow(t, s, "dana", requestOf(macClientID, macRedirectURI)), CodeVerifier: testVerifier,
		PublicKey: make(ed25519.PublicKey, ed25519.PublicKeySize), Name: "The first to come",
	}
	first, _, err := s.JoinMac(t.Context(), joining)
	if err != nil {
		t.Fatal(err)
	}
	var tokenErr *TokenError
	if _, _, err := s.JoinMac(t.Context(), joining); !errors.As(err, &tokenErr) || tokenErr.EndedAccountID != first.AccountID {
		t.Errorf("the second Mac with the same code: %v", err)
	}
	if hasMac, err := s.HasMac(t.Context(), first.AccountID); err != nil || hasMac {
		t.Errorf("the account still has a Mac: %t, %v", hasMac, err)
	}
	joining.Code = allow(t, s, "dana", requestOf(macClientID, macRedirectURI))
	if _, _, err := s.JoinMac(t.Context(), joining); err != nil {
		t.Errorf("a Mac with a new code: %v", err)
	}
}

func TestMacJoinsAndDisconnects(t *testing.T) {
	s := newSignInService(t)
	publicKey, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	mac, email, err := s.JoinMac(t.Context(), JoiningMac{
		Code: allow(t, s, "dana", requestOf(macClientID, macRedirectURI)), CodeVerifier: testVerifier, PublicKey: publicKey, Name: " Dana's Mac ",
	})
	if err != nil || email != "dana@example.com" || mac.Name != "Dana's Mac" {
		t.Fatalf("the Mac joined as %+v of %q, %v", mac, email, err)
	}
	request := tunnelauth.Request{Method: http.MethodPost, Path: "/v1/tunnel/next"}
	token, err := tunnelauth.Sign(key, tunnelauth.Mac{AccountID: mac.AccountID, ID: mac.ID}, "https://relay.example", time.Now(), request)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := s.AuthenticateMac(t.Context(), token, request); err != nil || got.ID != mac.ID {
		t.Errorf("the Mac's own request: %+v, %v", got, err)
	}
	request.Path = "/v1/agents"
	if _, err := s.AuthenticateMac(t.Context(), token, request); !errors.Is(err, ErrUnauthenticated) {
		t.Errorf("a request that its token wasn't signed for: %v", err)
	}
	if err := s.DisconnectMac(t.Context(), mac); err != nil {
		t.Fatal(err)
	}
	if hasMac, err := s.HasMac(t.Context(), mac.AccountID); err != nil || hasMac {
		t.Errorf("after disconnecting the account has a Mac: %t, %v", hasMac, err)
	}
}

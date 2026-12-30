package accounts

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"cobranch.app/kfirs/maxwell/relay/internal/database/queries"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

const (
	// SignInTTL is how long an owner may take to sign in.
	SignInTTL = 10 * time.Minute
	codeTTL   = time.Minute
	// maxStateLength keeps a sign-in small enough for a cookie.
	maxStateLength = 1024
)

// AuthorizationRequest is what an app asks for at OAuth's authorization endpoint.
type AuthorizationRequest struct {
	ResponseType        string
	ClientID            string
	RedirectURI         string
	State               string
	CodeChallenge       string
	CodeChallengeMethod string
	Resource            string
}

// AuthorizationError goes back to the app, by the owner's browser.
type AuthorizationError struct {
	Code        string
	Description string
	// Location is where the browser takes it.
	Location string
}

func (e *AuthorizationError) Error() string { return e.Code + ": " + e.Description }

// PendingSignIn is a sign-in on its way. The browser keeps it as a cookie, sealed, so that only the browser it started in
// goes on with it, and so that nobody fills the relay's memory with sign-ins they never finish.
type PendingSignIn struct {
	// ID is the state that Google sends back, and what the owner's answer names.
	ID     string
	Sealed string
}

// signInState is what PendingSignIn seals.
type signInState struct {
	ID            string    `json:"id"`
	Client        Client    `json:"client"`
	RedirectURI   string    `json:"redirectURI"`
	State         string    `json:"state"`
	CodeChallenge string    `json:"codeChallenge"`
	Nonce         string    `json:"nonce"`
	CodeVerifier  string    `json:"codeVerifier"`
	ExpiryTime    time.Time `json:"expiryTime"`
	// Set once Google said who the owner is.
	AccountID uuid.UUID `json:"accountID"`
	Email     string    `json:"email"`
}

// authorizationCode is what an owner's yes gives the app, to trade for tokens, or for Maxwell to join a Mac with.
type authorizationCode struct {
	signIn     signInState
	expiryTime time.Time
	// tradeMutex has a second trade of the code wait for the first, so that it finds what to undo.
	tradeMutex sync.Mutex
	// undoTrade is nil until the code is traded.
	undoTrade undo
}

// StartSignIn checks an app's request, and answers the sign-in with the address at Google where the browser goes next. It
// answers a *ClientError or an *AuthorizationError for a request that it refuses.
func (s *Service) StartSignIn(ctx context.Context, request AuthorizationRequest) (_ PendingSignIn, googleURL string, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.StartSignIn")
	defer func() { end(err) }()
	client, listed, err := s.client(ctx, request.ClientID)
	if err != nil {
		return PendingSignIn{}, "", err
	}
	redirectURI, isListed := matchRedirectURI(request.RedirectURI, listed)
	if !isListed {
		return PendingSignIn{}, "", &ClientError{ClientID: client.ID, Err: fmt.Errorf("its document doesn't list redirect %q", request.RedirectURI)}
	}
	signIn := signInState{
		ID: rand.Text(), Client: client, RedirectURI: redirectURI, State: request.State, CodeChallenge: request.CodeChallenge,
		Nonce: rand.Text(), CodeVerifier: rand.Text() + rand.Text(), ExpiryTime: s.now().Add(SignInTTL),
	}
	switch {
	case len(request.State) > maxStateLength:
		signIn.State = ""
		return PendingSignIn{}, "", s.refuse(signIn, "invalid_request", "state is too long")
	case request.ResponseType != "code":
		return PendingSignIn{}, "", s.refuse(signIn, "unsupported_response_type", "response_type is code")
	case request.CodeChallengeMethod != "S256" || len(request.CodeChallenge) != 43:
		return PendingSignIn{}, "", s.refuse(signIn, "invalid_request", "code_challenge is a SHA-256 in base64url, and code_challenge_method S256")
	case request.Resource != "" && request.Resource != s.resourceURL:
		return PendingSignIn{}, "", s.refuse(signIn, "invalid_target", "the relay gives tokens for "+s.resourceURL)
	}
	googleURL, err = s.identity.AuthorizationURL(ctx, signIn.ID, signIn.Nonce, signIn.CodeVerifier)
	if err != nil {
		return PendingSignIn{}, "", fmt.Errorf("start a sign-in with Google: %w", err)
	}
	pending, err := s.sealSignIn(signIn)
	return pending, googleURL, err
}

// IdentifyOwner goes on with a sign-in that came back from Google with a code, which says who the owner is.
func (s *Service) IdentifyOwner(ctx context.Context, pending PendingSignIn, googleCode string) (_ PendingSignIn, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.IdentifyOwner")
	defer func() { end(err) }()
	signIn, err := s.openSignIn(pending)
	if err != nil {
		return PendingSignIn{}, err
	}
	identity, err := s.identity.Exchange(ctx, googleCode, signIn.CodeVerifier, signIn.Nonce)
	if err != nil {
		return PendingSignIn{}, fmt.Errorf("learn from Google who signed in: %w", err)
	}
	signIn.AccountID, signIn.Email = identity.accountID(), identity.Email
	return s.sealSignIn(signIn)
}

// Consent is what the owner is asked, once they are signed in with Google.
type Consent struct {
	Client Client
	Email  string
	// ClientHost says whose the app is, and RedirectHost where the answer goes.
	ClientHost   string
	RedirectHost string
	// IsRedirectLocal tells that the answer goes to an app on the owner's own computer, whose name nobody vouches for.
	IsRedirectLocal bool
	// ReplacedMacName is the Mac that stops answering for the account when this one joins, if any.
	ReplacedMacName string
	// RedirectURI is where the page may send the browser.
	RedirectURI string
}

// ReadConsent answers what to ask the owner about a sign-in.
func (s *Service) ReadConsent(ctx context.Context, pending PendingSignIn) (_ Consent, err error) {
	signIn, err := s.openIdentified(pending)
	if err != nil {
		return Consent{}, err
	}
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.ReadConsent", telemetry.OfAccount(signIn.AccountID))
	defer func() { end(err) }()
	redirectHost := hostOf(signIn.RedirectURI)
	consent := Consent{
		Client: signIn.Client, Email: signIn.Email, ClientHost: hostOf(signIn.Client.ID), RedirectHost: redirectHost,
		IsRedirectLocal: isLoopback(redirectHost), RedirectURI: signIn.RedirectURI,
	}
	if !signIn.Client.IsMac() {
		return consent, nil
	}
	err = s.database.InTransaction(ctx, signIn.AccountID, "find the account's Mac", func(ctx context.Context, q *queries.Queries) error {
		mac, err := q.GetMac(ctx)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		consent.ReplacedMacName = mac.Name
		return err //nolint:wrapcheck // InTransaction wraps it
	})
	return consent, err
}

// AnswerConsent answers where the owner's browser goes with their answer: back to the app, with a code if they let it in.
func (s *Service) AnswerConsent(ctx context.Context, pending PendingSignIn, isAllowed bool) (location string, err error) {
	signIn, err := s.openIdentified(pending)
	if err != nil {
		return "", err
	}
	_, end := telemetry.StartSpan(ctx, tracer, "accounts.AnswerConsent", telemetry.OfAccount(signIn.AccountID))
	defer func() { end(err) }()
	if !isAllowed {
		return s.refuse(signIn, "access_denied", "the owner refused").Location, nil
	}
	code := rand.Text() + rand.Text()
	s.mutex.Lock()
	defer s.mutex.Unlock()
	for hash, old := range s.codes {
		if s.now().After(old.expiryTime) {
			delete(s.codes, hash)
		}
	}
	s.codes[string(hashOf(code))] = &authorizationCode{signIn: signIn, expiryTime: s.now().Add(codeTTL)}
	return s.locationOf(signIn, url.Values{"code": {code}}), nil
}

// CancelSignIn answers where the browser goes when the owner gave up at Google: back to the app.
func (s *Service) CancelSignIn(pending PendingSignIn) (location string, err error) {
	signIn, err := s.openSignIn(pending)
	if err != nil {
		return "", err
	}
	return s.refuse(signIn, "access_denied", "the owner didn't sign in").Location, nil
}

// refuse is the error that the app of a sign-in is sent.
func (s *Service) refuse(signIn signInState, code, description string) *AuthorizationError {
	return &AuthorizationError{
		Code: code, Description: description,
		Location: s.locationOf(signIn, url.Values{"error": {code}, "error_description": {description}}),
	}
}

// locationOf is the app's redirect with an answer, the state it asked for, and who answers (RFC 9207).
func (s *Service) locationOf(signIn signInState, answer url.Values) string {
	u, err := url.Parse(signIn.RedirectURI)
	if err != nil {
		return signIn.RedirectURI // never: validateRedirectURI parsed it
	}
	query := u.Query()
	for name, values := range answer {
		query[name] = values
	}
	query.Set("iss", s.issuerURL)
	if signIn.State != "" {
		query.Set("state", signIn.State)
	}
	u.RawQuery = query.Encode()
	return u.String()
}

func (s *Service) sealSignIn(signIn signInState) (PendingSignIn, error) {
	content, err := json.Marshal(signIn)
	if err != nil {
		return PendingSignIn{}, fmt.Errorf("write a sign-in: %w", err)
	}
	sealed := s.seal.Seal(nil, nil, content, []byte(signIn.ID))
	return PendingSignIn{ID: signIn.ID, Sealed: base64.RawURLEncoding.EncodeToString(sealed)}, nil
}

// openSignIn answers ErrSignInOver for a sign-in that this process didn't seal under this ID, or that expired.
func (s *Service) openSignIn(pending PendingSignIn) (signInState, error) {
	sealed, err := base64.RawURLEncoding.DecodeString(pending.Sealed)
	if err != nil {
		return signInState{}, ErrSignInOver
	}
	content, err := s.seal.Open(nil, nil, sealed, []byte(pending.ID))
	if err != nil {
		return signInState{}, ErrSignInOver
	}
	var signIn signInState
	if err := json.Unmarshal(content, &signIn); err != nil {
		return signInState{}, fmt.Errorf("read a sign-in: %w", err)
	}
	if s.now().After(signIn.ExpiryTime) {
		return signInState{}, ErrSignInOver
	}
	return signIn, nil
}

// openIdentified opens a sign-in whose owner Google named.
func (s *Service) openIdentified(pending PendingSignIn) (signInState, error) {
	signIn, err := s.openSignIn(pending)
	if err == nil && signIn.AccountID == uuid.Nil {
		return signInState{}, ErrSignInOver
	}
	return signIn, err
}

func hashOf(secret string) []byte {
	hash := sha256.Sum256([]byte(secret))
	return hash[:]
}

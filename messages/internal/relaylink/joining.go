package relaylink

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/messages/internal/relayapi"
	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
)

const (
	// The relay knows Maxwell by these, and gives a code of this client to nothing but the app that macOS opens for the
	// address.
	clientID    = "maxwell-mac"
	redirectURL = "app.maxwell.mac:/connected"
)

// signIn is the owner's sign-in in the browser, on its way.
type signIn struct {
	state, codeVerifier, macName string
}

// StartJoining answers the address where the owner signs in and lets this Mac answer their agents. The browser then goes to
// app.maxwell.mac:/connected, which FinishJoining takes. A sign-in that started before no longer counts.
func (l *Link) StartJoining(macName string) string {
	started := &signIn{state: rand.Text(), codeVerifier: rand.Text() + rand.Text(), macName: macName}
	l.lock.Lock()
	l.signIn = started
	l.lock.Unlock()
	challenge := sha256.Sum256([]byte(started.codeVerifier))
	return l.relayURL + "/oauth/authorize?" + url.Values{
		"response_type": {"code"}, "client_id": {clientID}, "redirect_uri": {redirectURL}, "state": {started.state},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(challenge[:])}, "code_challenge_method": {"S256"},
	}.Encode()
}

// FinishJoining takes the address that the browser came back with, and makes this Mac the one that answers the agents of
// the owner's account.
func (l *Link) FinishJoining(ctx context.Context, callbackURL string) error {
	code, started, err := l.endSignIn(callbackURL)
	if err != nil {
		return err
	}
	publicKey, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		return fmt.Errorf("make the Mac's key: %w", err)
	}
	client, err := relayapi.NewClientWithResponses(l.relayURL, relayapi.WithHTTPClient(&http.Client{Transport: l.transport}))
	if err != nil {
		return fmt.Errorf("make a client of the relay at %s: %w", l.relayURL, err)
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	response, err := client.JoinMacWithResponse(ctx, relayapi.JoiningMac{
		Code: code, CodeVerifier: started.codeVerifier, PublicKey: publicKey, Name: started.macName,
	})
	if err != nil {
		return offline("join this Mac", err)
	}
	answer, err := contentOf("join this Mac", response, http.StatusCreated, response.JSON201)
	if err != nil {
		return err
	}
	joined, err := l.newSession(keptSession{
		AccountID: answer.Mac.AccountID, MacID: answer.Mac.Id, KeySeed: key.Seed(), Email: answer.Email,
	})
	if err != nil {
		return err
	}
	content, err := json.Marshal(joined.keptSession)
	if err != nil {
		return fmt.Errorf("write the session with the relay: %w", err)
	}
	l.saveSession(ctx, content)
	l.change(func() { l.session, l.isReplaced = joined, false })
	return nil
}

// endSignIn checks that the browser comes back from the sign-in that this Mac started, and answers its code. Another
// one's would connect this Mac's messages to the agents of somebody else.
func (l *Link) endSignIn(callbackURL string) (code string, started *signIn, err error) {
	callback, err := url.Parse(callbackURL)
	if err != nil {
		return "", nil, fmt.Errorf("read the address that the browser came back with: %w", err)
	}
	query := callback.Query()
	l.lock.Lock()
	defer l.lock.Unlock()
	if l.signIn == nil || query.Get("state") != l.signIn.state {
		return "", nil, errSignInOver
	}
	started, l.signIn = l.signIn, nil
	switch {
	case query.Get("error") == "access_denied":
		return "", nil, errSignInCancelled
	case query.Get("error") != "":
		return "", nil, fmt.Errorf("sign in at the relay: %w (%s, %s)", errRefused, query.Get("error"), query.Get("error_description"))
	}
	return query.Get("code"), started, nil
}

// keptSession is what the app keeps in the Keychain of a Mac that joined.
type keptSession struct {
	AccountID uuid.UUID `json:"accountID"`
	MacID     uuid.UUID `json:"macID"`
	KeySeed   []byte    `json:"keySeed"`
	Email     string    `json:"email"`
}

// session is a Mac that joined, with a client that signs its requests.
type session struct {
	keptSession
	client *relayapi.ClientWithResponses
}

func (l *Link) newSession(kept keptSession) (*session, error) {
	if len(kept.KeySeed) != ed25519.SeedSize {
		return nil, fmt.Errorf("the session's key has %d bytes", len(kept.KeySeed))
	}
	client, err := relayapi.NewClientWithResponses(l.relayURL, relayapi.WithHTTPClient(&signer{
		client: &http.Client{Transport: l.transport}, key: ed25519.NewKeyFromSeed(kept.KeySeed),
		mac: tunnelauth.Mac{AccountID: kept.AccountID, ID: kept.MacID}, relayURL: l.relayURL,
	}))
	if err != nil {
		return nil, fmt.Errorf("make a client of the relay at %s: %w", l.relayURL, err)
	}
	return &session{kept, client}, nil
}

// Connect takes the session that an earlier run had the app keep.
func (l *Link) Connect(content []byte) error {
	var kept keptSession
	if err := json.Unmarshal(content, &kept); err != nil {
		return fmt.Errorf("read the session with the relay: %w", err)
	}
	s, err := l.newSession(kept)
	if err != nil {
		return err
	}
	l.change(func() { l.session, l.isReplaced = s, false })
	return nil
}

// Disconnect has the relay forget this Mac and sign every agent out. The Mac forgets the relay in any case, and an error
// says that the relay wasn't told.
func (l *Link) Disconnect(ctx context.Context) error {
	s, err := l.joined()
	if err != nil {
		return err
	}
	l.forget(ctx, s, false)
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	// Whichever version of the Mac the relay holds.
	eTag := "*"
	response, err := s.client.DisconnectMacWithResponse(ctx, s.MacID, &relayapi.DisconnectMacParams{IfMatch: &eTag})
	if err != nil {
		return offline("disconnect this Mac", err)
	}
	if response.StatusCode() == http.StatusUnauthorized {
		// The relay forgot it already.
		return nil
	}
	return checkStatus("disconnect this Mac", response, http.StatusNoContent)
}

// forget drops a session, unless another one took its place.
func (l *Link) forget(ctx context.Context, s *session, isReplaced bool) {
	l.change(func() {
		if l.session == s {
			l.session, l.isReplaced = nil, isReplaced
			l.saveSession(ctx, nil)
		}
	})
}

package gmessages

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
)

// libgm itself gives the phone 20 seconds of this to answer.
const pairingStartTimeout = 90 * time.Second

var errPairingStartTimeout = fmt.Errorf("no answer from Google within %s", pairingStartTimeout)

// BrowserCheckError is returned by a pairing that Google wants a browser check for: running the script in a page of
// Google Messages, signed in, answers the token to pair with.
type BrowserCheckError struct{ Script string }

func (e *BrowserCheckError) Error() string { return "Google asked for a browser check" }

// Pair pairs with the Pixel of a Google account, by the cookies of its sign-in, or goes on with a pairing by the token
// that a BrowserCheckError asked for. It shows the emoji to tap on the Pixel, waits for that, and answers the session.
func (p *Phone) Pair(ctx context.Context, cookies map[string]string, token string, showEmoji func(emoji string)) ([]byte, error) {
	authData, botGuardToken, err := p.pairingState(cookies, token)
	if err != nil {
		return nil, err
	}
	client := newClient(authData)
	defer client.Disconnect()
	if err := client.FetchConfig(ctx); err != nil {
		return nil, fmt.Errorf("get Google Messages' configuration: %w", err)
	}
	emoji, pairing, err := startPairing(ctx, client, botGuardToken)
	if errors.Is(err, events.ErrAttestationRequired) && botGuardToken == nil {
		p.mutex.Lock()
		p.pairingAuthData = authData
		p.mutex.Unlock()
		return nil, &BrowserCheckError{Script: libgm.BotGuardExtractJS}
	}
	if err != nil {
		return nil, fmt.Errorf("start to pair: %w", err)
	}
	showEmoji(emoji)
	if _, err := client.FinishGaiaPairing(ctx, pairing); err != nil {
		return nil, fmt.Errorf("wait for the emoji on the phone: %w", err)
	}
	session, err := json.Marshal(authData)
	if err != nil {
		return nil, fmt.Errorf("write the session: %w", err)
	}
	return session, nil
}

func (p *Phone) pairingState(cookies map[string]string, token string) (*libgm.AuthData, *libgm.BotGuardToken, error) {
	if token == "" {
		authData := libgm.NewAuthData()
		authData.Cookies = cookies
		return authData, nil, nil
	}
	botGuardToken, err := libgm.ParseBotGuardToken(token)
	if err != nil || botGuardToken == nil {
		return nil, nil, fmt.Errorf("read the token of the browser check: %w", errors.Join(err, errors.New("no token")))
	}
	botGuardToken.Token.IsRetry = 1
	p.mutex.Lock()
	defer p.mutex.Unlock()
	if p.pairingAuthData == nil {
		return nil, nil, errors.New("no pairing waits for a browser check")
	}
	authData := p.pairingAuthData
	p.pairingAuthData = nil
	return authData, botGuardToken, nil
}

// startPairing has libgm ask the phone to pair, and bounds it: libgm waits without end for a connection that Google
// refuses, whatever happens to its context. A start that is given up may so stay in memory until the program ends, which
// takes little, as the owner pairs seldom.
func startPairing(
	ctx context.Context, client *libgm.Client, token *libgm.BotGuardToken,
) (string, *libgm.PairingSession, error) {
	type start struct {
		emoji   string
		pairing *libgm.PairingSession
		err     error
	}
	starts := make(chan start, 1)
	go func() {
		// The connection has to outlast the request, to tell the phone when the window gives up.
		emoji, pairing, err := client.StartGaiaPairing(ctx, context.WithoutCancel(ctx), token)
		starts <- start{emoji, pairing, err}
	}()
	select {
	case started := <-starts:
		return started.emoji, started.pairing, started.err
	case <-ctx.Done():
		return "", nil, ctx.Err()
	case <-time.After(pairingStartTimeout):
		return "", nil, errPairingStartTimeout
	}
}

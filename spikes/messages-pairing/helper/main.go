// messages-pairing-helper pairs with the phone's Google Messages through libgm, and measures how fast the phone
// answers. The window beside it, window.swift, starts it, signs in to Google and shows what it answers. They talk
// over stdin and stdout, one JSON object a line. Stderr is the log, which names no person, number or message.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"sync"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/util/exhttp"
)

const (
	// The longest line is the one with the BotGuard token.
	maxRequestByteCount = 1 << 20
	// libgm itself gives the phone 20 seconds of this to answer.
	pairingStartTimeout = 90 * time.Second
)

// request is a line the window sends.
type request struct {
	// Kind is cookies, botGuardToken or unpair.
	Kind          string            `json:"kind"`
	Cookies       map[string]string `json:"cookies,omitempty"`
	BotGuardToken string            `json:"botGuardToken,omitempty"`
}

// answer is a line the window gets.
type answer struct {
	// Kind is needBotGuardToken, emoji, paired, result, failed, measured or unpaired.
	Kind   string `json:"kind"`
	Text   string `json:"text,omitempty"`
	Script string `json:"script,omitempty"`
}

// helper is one run: a sign-in, a pairing and its measurement.
type helper struct {
	answersLock sync.Mutex
	answers     *json.Encoder

	authData *libgm.AuthData
	// Set once paired.
	client *libgm.Client
	// The pairing and its measurement, one at a time.
	work sync.WaitGroup
}

func main() {
	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, nil)))
	ctx := context.Background()
	h := &helper{answers: json.NewEncoder(os.Stdout)}
	if err := h.serve(ctx, os.Stdin); err != nil {
		slog.ErrorContext(ctx, "The helper ended", "err", err)
		os.Exit(1)
	}
}

// serve handles the window's lines until it asks to unpair or goes away, and never leaves the phone paired.
func (h *helper) serve(ctx context.Context, requests io.Reader) error {
	workCtx, stopWork := context.WithCancel(ctx)
	defer func() {
		stopWork()
		// The measurement first puts the conversation it used back as it was.
		h.work.Wait()
		h.unpair(ctx)
	}()
	scanner := bufio.NewScanner(requests)
	scanner.Buffer(nil, maxRequestByteCount)
	for scanner.Scan() {
		var line request
		if err := json.Unmarshal(scanner.Bytes(), &line); err != nil {
			return fmt.Errorf("read a line of the window: %w", err)
		}
		switch line.Kind {
		case "cookies":
			h.authData = libgm.NewAuthData()
			h.authData.Cookies = line.Cookies
			h.work.Go(func() { h.pair(workCtx, nil) })
		case "botGuardToken":
			token, err := libgm.ParseBotGuardToken(line.BotGuardToken)
			if err != nil || token == nil {
				h.fail(ctx, "Google asked for a browser check, and the web view could not make it", err)
				continue
			}
			token.Token.IsRetry = 1
			h.work.Go(func() { h.pair(workCtx, token) })
		case "unpair":
			return nil
		default:
			return fmt.Errorf("the window sent a line of unknown kind %q", line.Kind)
		}
	}
	if err := scanner.Err(); err != nil {
		return fmt.Errorf("read the window's lines: %w", err)
	}
	return nil
}

// pair signs in with the cookies, shows the emoji to tap on the phone, and measures once the phone agrees.
func (h *helper) pair(ctx context.Context, token *libgm.BotGuardToken) {
	pairingClient := h.newClient()
	if err := pairingClient.FetchConfig(ctx); err != nil {
		h.fail(ctx, "Google Messages did not answer", err)
		return
	}
	emoji, session, err := startPairing(ctx, pairingClient, token)
	if err != nil {
		pairingClient.Disconnect()
		if token == nil && errors.Is(err, events.ErrAttestationRequired) {
			slog.InfoContext(ctx, "Google asked for a BotGuard token")
			h.answer(ctx, answer{Kind: "needBotGuardToken", Script: libgm.BotGuardExtractJS})
			return
		}
		h.fail(ctx, "The pairing did not start", err)
		return
	}
	slog.InfoContext(ctx, "The phone was asked to pair", "withBotGuardToken", token != nil)
	h.answer(ctx, answer{Kind: "emoji", Text: emoji})
	_, err = pairingClient.FinishGaiaPairing(ctx, session)
	pairingClient.Disconnect()
	if err != nil {
		h.fail(ctx, "The phone did not agree to pair", err)
		return
	}
	slog.InfoContext(ctx, "Paired")
	h.answer(ctx, answer{Kind: "paired"})
	h.connectAndMeasure(ctx)
}

// startPairing has libgm ask the phone to pair, and bounds it: libgm waits without end for a connection that Google
// refuses, whatever happens to its context. An abandoned start ends with this process.
func startPairing(ctx context.Context, client *libgm.Client, token *libgm.BotGuardToken) (string, *libgm.PairingSession, error) {
	type start struct {
		emoji   string
		session *libgm.PairingSession
		err     error
	}
	starts := make(chan start, 1)
	go func() {
		// The connection has to outlast the request, to tell the phone when the window gives up.
		emoji, session, err := client.StartGaiaPairing(ctx, context.WithoutCancel(ctx), token)
		starts <- start{emoji, session, err}
	}()
	select {
	case started := <-starts:
		return started.emoji, started.session, started.err
	case <-ctx.Done():
		return "", nil, ctx.Err()
	case <-time.After(pairingStartTimeout):
		return "", nil, fmt.Errorf("no answer from Google within %s", pairingStartTimeout)
	}
}

// connectAndMeasure connects as a paired client does, and measures.
func (h *helper) connectAndMeasure(ctx context.Context) {
	h.client = h.newClient()
	h.client.SetEventHandler(func(event any) { h.handleEvent(ctx, event) })
	// The connection outlasts a measurement that is stopped, which still has to clean up and unpair.
	if err := h.client.Connect(context.WithoutCancel(ctx)); err != nil {
		h.fail(ctx, "Paired, but could not connect", err)
		return
	}
	if err := h.measure(ctx); err != nil {
		h.fail(ctx, "The measurement stopped", err)
		return
	}
	h.answer(ctx, answer{Kind: "measured"})
}

// handleEvent reports what limits or ends the pairing. The rest, messages included, is dropped unread.
func (h *helper) handleEvent(ctx context.Context, event any) {
	switch event := event.(type) {
	case *gmproto.UserAlertEvent:
		slog.InfoContext(ctx, "The phone sent an alert", "alert", event.GetAlertType().String())
	case *events.PhoneNotResponding:
		h.report(ctx, "The phone stopped answering.")
	case *events.PhoneRespondingAgain:
		h.report(ctx, "The phone answers again.")
	case *events.GaiaLoggedOut, *gmproto.RevokePairData:
		h.report(ctx, "The phone ended the pairing.")
	case *events.ListenFatalError:
		h.fail(ctx, "The connection to Google ended", event.Error)
	}
}

func (h *helper) unpair(ctx context.Context) {
	if h.client == nil {
		return
	}
	if err := h.client.Unpair(ctx); err != nil {
		h.fail(ctx, "Could not unpair. On the Pixel, open Google Messages, your picture, Device pairing, and remove it there", err)
	} else {
		slog.InfoContext(ctx, "Unpaired")
		h.answer(ctx, answer{Kind: "unpaired"})
	}
	h.client.Disconnect()
}

func (h *helper) newClient() *libgm.Client {
	// Below warning, libgm logs what it exchanges with the phone.
	logger := zerolog.New(os.Stderr).Level(zerolog.WarnLevel).With().Timestamp().Str("component", "libgm").Logger()
	client := libgm.NewClient(h.authData, nil, logger, exhttp.SensibleClientSettings)
	client.BrowserDetails = &gmproto.BrowserDetails{
		UserAgent:   client.BrowserDetails.GetUserAgent(),
		BrowserType: gmproto.BrowserType_OTHER,
		OS:          "Maxwell test",
		DeviceType:  gmproto.DeviceType_TABLET,
	}
	client.SetEventHandler(func(any) {})
	return client
}

func (h *helper) report(ctx context.Context, text string) {
	slog.InfoContext(ctx, "Result", "text", text)
	h.answer(ctx, answer{Kind: "result", Text: text})
}

// fail tells the window what went wrong, unless it is that the window asked to stop.
func (h *helper) fail(ctx context.Context, text string, err error) {
	if errors.Is(ctx.Err(), context.Canceled) {
		slog.InfoContext(ctx, "Stopped by the window", "during", text, "err", err)
		return
	}
	slog.ErrorContext(ctx, text, "err", err)
	h.answer(ctx, answer{Kind: "failed", Text: fmt.Sprintf("%s (%v).", text, err)})
}

func (h *helper) answer(ctx context.Context, line answer) {
	h.answersLock.Lock()
	defer h.answersLock.Unlock()
	if err := h.answers.Encode(line); err != nil {
		slog.ErrorContext(ctx, "Could not answer the window", "kind", line.Kind, "err", err)
	}
}

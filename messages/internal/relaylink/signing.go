package relaylink

import (
	"crypto/ed25519"
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"

	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
)

// maxClockError is within what the relay takes.
const maxClockError = 10 * time.Second

// signer signs each request to the relay, by the relay's clock when the Mac's is wrong.
type signer struct {
	client   *http.Client
	key      ed25519.PrivateKey
	mac      tunnelauth.Mac
	relayURL string

	lock sync.Mutex
	// clockOffset is how far the relay's clock is ahead of the Mac's.
	clockOffset time.Duration
}

// Do implements relayapi.HttpRequestDoer.
func (s *signer) Do(request *http.Request) (*http.Response, error) {
	s.lock.Lock()
	clockOffset := s.clockOffset
	s.lock.Unlock()
	response, err := s.send(request, clockOffset)
	if err != nil || response.StatusCode != http.StatusUnauthorized {
		return response, err
	}
	relayTime, err := http.ParseTime(response.Header.Get("Date"))
	relayClockOffset := time.Until(relayTime)
	if err != nil || (relayClockOffset-clockOffset).Abs() < maxClockError {
		// The clock isn't why the relay refused.
		return response, nil
	}
	s.lock.Lock()
	s.clockOffset = relayClockOffset
	s.lock.Unlock()
	// Its connection is used again only once it is read.
	_, _ = io.Copy(io.Discard, response.Body)
	_ = response.Body.Close()
	return s.send(request, relayClockOffset)
}

func (s *signer) send(request *http.Request, clockOffset time.Duration) (*http.Response, error) {
	var body []byte
	if request.GetBody != nil {
		reader, err := request.GetBody()
		if err != nil {
			return nil, fmt.Errorf("read the request's body: %w", err)
		}
		if body, err = io.ReadAll(reader); err != nil {
			return nil, fmt.Errorf("read the request's body: %w", err)
		}
		if request.Body, err = request.GetBody(); err != nil {
			return nil, fmt.Errorf("read the request's body: %w", err)
		}
	}
	token, err := tunnelauth.Sign(s.key, s.mac, s.relayURL, time.Now().Add(clockOffset),
		tunnelauth.Request{Method: request.Method, Path: request.URL.Path, Body: body})
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+token)
	return s.client.Do(request)
}

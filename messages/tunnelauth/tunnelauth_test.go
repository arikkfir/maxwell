package tunnelauth

import (
	"crypto/ed25519"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
)

const relayURL = "https://relay.example"

func TestVerifyTakesOnlyTheRequestThatWasSigned(t *testing.T) {
	publicKey, privateKey, _ := ed25519.GenerateKey(nil)
	otherKey, _, _ := ed25519.GenerateKey(nil)
	mac, now := Mac{AccountID: uuid.New(), ID: uuid.New()}, time.Now()
	request := Request{Method: "POST", Path: "/v1/tunnel/answers/1", Body: []byte(`{"text":"a"}`)}
	token, err := Sign(privateKey, mac, relayURL, now, request)
	if err != nil {
		t.Fatal(err)
	}
	if claimed, err := Claimed(token); err != nil || claimed != mac {
		t.Fatalf("claimed %+v, %v", claimed, err)
	}
	if err := Verify(token, publicKey, mac, relayURL, now, request); err != nil {
		t.Fatalf("refused the request it was signed for: %v", err)
	}
	for name, err := range map[string]error{
		"another key":    Verify(token, otherKey, mac, relayURL, now, request),
		"another Mac":    Verify(token, publicKey, Mac{AccountID: mac.AccountID, ID: uuid.New()}, relayURL, now, request),
		"another relay":  Verify(token, publicKey, mac, "https://other.example", now, request),
		"later":          Verify(token, publicKey, mac, relayURL, now.Add(2*time.Minute), request),
		"earlier":        Verify(token, publicKey, mac, relayURL, now.Add(-2*time.Minute), request),
		"another method": Verify(token, publicKey, mac, relayURL, now, Request{Method: "PUT", Path: request.Path, Body: request.Body}),
		"another path":   Verify(token, publicKey, mac, relayURL, now, Request{Method: "POST", Path: "/v1/tunnel/answers/2", Body: request.Body}),
		"another body":   Verify(token, publicKey, mac, relayURL, now, Request{Method: "POST", Path: request.Path, Body: []byte("{}")}),
	} {
		if !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: answered %v", name, err)
		}
	}
}

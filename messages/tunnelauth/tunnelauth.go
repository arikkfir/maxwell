// Package tunnelauth signs a Mac's requests to the relay, and checks them there. Each request carries a JWT of its own,
// signed with the key pair that the Mac made when it joined, whose private half never leaves its Keychain. The token
// holds for that one request, by its method, path and body, and for a minute.
package tunnelauth

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"time"

	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"
	"github.com/google/uuid"
)

const (
	tokenTTL = time.Minute
	// clockLeeway is how far the Mac's clock may be from the relay's.
	clockLeeway = 30 * time.Second
)

// ErrInvalid is a token that doesn't prove that its Mac sent the request.
var ErrInvalid = errors.New("the request is not signed by its Mac")

// Request is what a token is signed over.
type Request struct {
	Method string
	Path   string
	Body   []byte
}

// Mac is who signs: a Mac, for the account it joined.
type Mac struct {
	AccountID uuid.UUID
	ID        uuid.UUID
}

// claims are what a token says: the Mac is its issuer, and the account its subject.
type claims struct {
	jwt.Claims
	Method     string `json:"method"`
	Path       string `json:"path"`
	BodySHA256 string `json:"bodySHA256"`
}

// Sign answers the token that a request carries to the relay at an address, such as https://mcp.getmaxwell.app.
func Sign(key ed25519.PrivateKey, mac Mac, relayURL string, now time.Time, request Request) (string, error) {
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.EdDSA, Key: key}, nil)
	if err != nil {
		return "", fmt.Errorf("make a signer of the Mac's key: %w", err)
	}
	token, err := jwt.Signed(signer).Claims(claims{
		Claims: jwt.Claims{
			Issuer: mac.ID.String(), Subject: mac.AccountID.String(), Audience: jwt.Audience{relayURL},
			IssuedAt: jwt.NewNumericDate(now), Expiry: jwt.NewNumericDate(now.Add(tokenTTL)),
		},
		Method: request.Method, Path: request.Path, BodySHA256: bodySHA256(request.Body),
	}).Serialize()
	if err != nil {
		return "", fmt.Errorf("sign a request to %s: %w", request.Path, err)
	}
	return token, nil
}

// Claimed answers the Mac that a token says it is from. Nothing is proven until Verify.
func Claimed(token string) (Mac, error) {
	parsed, err := jwt.ParseSigned(token, []jose.SignatureAlgorithm{jose.EdDSA})
	if err != nil {
		return Mac{}, fmt.Errorf("%w: %w", ErrInvalid, err)
	}
	var claimed claims
	if err := parsed.UnsafeClaimsWithoutVerification(&claimed); err != nil {
		return Mac{}, fmt.Errorf("%w: %w", ErrInvalid, err)
	}
	macID, macErr := uuid.Parse(claimed.Issuer)
	accountID, accountErr := uuid.Parse(claimed.Subject)
	if err := errors.Join(macErr, accountErr); err != nil {
		return Mac{}, fmt.Errorf("%w: %w", ErrInvalid, err)
	}
	return Mac{AccountID: accountID, ID: macID}, nil
}

// Verify checks that the Mac, whose public key this is, signed the token for this request to the relay, just now.
func Verify(token string, key ed25519.PublicKey, mac Mac, relayURL string, now time.Time, request Request) error {
	parsed, err := jwt.ParseSigned(token, []jose.SignatureAlgorithm{jose.EdDSA})
	if err != nil {
		return fmt.Errorf("%w: %w", ErrInvalid, err)
	}
	var signed claims
	if err := parsed.Claims(key, &signed); err != nil {
		return fmt.Errorf("%w: %w", ErrInvalid, err)
	}
	expected := jwt.Expected{Issuer: mac.ID.String(), Subject: mac.AccountID.String(), AnyAudience: jwt.Audience{relayURL}, Time: now}
	if err := signed.ValidateWithLeeway(expected, clockLeeway); err != nil {
		return fmt.Errorf("%w: %w", ErrInvalid, err)
	}
	// The Mac sets the expiry, so a token that says it lasts longer is refused.
	if signed.Expiry == nil || signed.Expiry.Time().After(now.Add(tokenTTL+clockLeeway)) {
		return fmt.Errorf("%w: it lasts over %s", ErrInvalid, tokenTTL)
	}
	if signed.Method != request.Method || signed.Path != request.Path || signed.BodySHA256 != bodySHA256(request.Body) {
		return fmt.Errorf("%w: the token is for another request", ErrInvalid)
	}
	return nil
}

func bodySHA256(body []byte) string {
	hash := sha256.Sum256(body)
	return base64.RawURLEncoding.EncodeToString(hash[:])
}

// Package google signs owners in with their Google account, by OpenID Connect's authorization code flow with PKCE and a
// nonce. It asks Google only who the owner is.
package google

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"sync/atomic"

	"github.com/coreos/go-oidc/v3/oidc"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/trace"
	"golang.org/x/oauth2"

	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

var tracer = otel.Tracer("cobranch.app/kfirs/maxwell/relay/internal/google")

// Issuer is Google's, whose discovery document says the rest.
const Issuer = "https://accounts.google.com"

// Provider is Google, for one OAuth client.
type Provider struct {
	issuer      string
	clientID    string
	secret      string
	redirectURL string
	httpClient  *http.Client

	// discovered is nil until the first sign-in, so that Google's trouble fails sign-ins and not the relay's start. The
	// first few may each ask Google, so that none waits for another's answer.
	discovered atomic.Pointer[oidc.Provider]
}

// New answers the provider at an issuer, for the client that the owner registered there with this redirect URL.
func New(issuer, clientID, secret, redirectURL string, httpClient *http.Client) *Provider {
	return &Provider{issuer: issuer, clientID: clientID, secret: secret, redirectURL: redirectURL, httpClient: httpClient}
}

func (p *Provider) discover(ctx context.Context) (*oidc.Provider, *oauth2.Config, error) {
	provider := p.discovered.Load()
	if provider == nil {
		var err error
		if provider, err = oidc.NewProvider(oidc.ClientContext(ctx, p.httpClient), p.issuer); err != nil {
			return nil, nil, fmt.Errorf("discover %s: %w", p.issuer, err)
		}
		p.discovered.Store(provider)
	}
	return provider, &oauth2.Config{
		ClientID: p.clientID, ClientSecret: p.secret, Endpoint: provider.Endpoint(), RedirectURL: p.redirectURL,
		Scopes: []string{oidc.ScopeOpenID, "email"},
	}, nil
}

// AuthorizationURL is where the browser goes to sign in. Google asks which account, even when only one is signed in there.
func (p *Provider) AuthorizationURL(ctx context.Context, state, nonce, codeVerifier string) (string, error) {
	_, config, err := p.discover(ctx)
	if err != nil {
		return "", err
	}
	return config.AuthCodeURL(state, oidc.Nonce(nonce), oauth2.S256ChallengeOption(codeVerifier),
		oauth2.SetAuthURLParam("prompt", "select_account")), nil
}

// Exchange answers who signed in, for the code that the browser came back with.
func (p *Provider) Exchange(ctx context.Context, code, codeVerifier, nonce string) (_ accounts.Identity, err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "google.Exchange", trace.WithSpanKind(trace.SpanKindClient))
	defer func() { end(err) }()
	provider, config, err := p.discover(ctx)
	if err != nil {
		return accounts.Identity{}, err
	}
	ctx = oidc.ClientContext(ctx, p.httpClient)
	token, err := config.Exchange(ctx, code, oauth2.VerifierOption(codeVerifier))
	if err != nil {
		return accounts.Identity{}, fmt.Errorf("trade the code at %s: %w", p.issuer, err)
	}
	rawIDToken, _ := token.Extra("id_token").(string)
	idToken, err := provider.VerifierContext(ctx, &oidc.Config{ClientID: p.clientID}).Verify(ctx, rawIDToken)
	if err != nil {
		return accounts.Identity{}, fmt.Errorf("verify the ID token of %s: %w", p.issuer, err)
	}
	if idToken.Nonce != nonce {
		return accounts.Identity{}, errors.New("the ID token was made for another sign-in")
	}
	var claims struct {
		Email string `json:"email"`
	}
	if err := idToken.Claims(&claims); err != nil {
		return accounts.Identity{}, fmt.Errorf("read the ID token of %s: %w", p.issuer, err)
	}
	return accounts.Identity{Issuer: idToken.Issuer, Subject: idToken.Subject, Email: claims.Email}, nil
}

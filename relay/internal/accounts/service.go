// Package accounts is who may use the relay: the agents that owners let in with their Google account, and the one Mac of
// each account that answers them. An account is only an ID made of the owner's Google identity. The relay keeps for it
// the Mac's public key and the agents' tokens, hashed, and nothing else.
package accounts

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/google/uuid"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"cobranch.app/kfirs/maxwell/relay/internal/database"
	"cobranch.app/kfirs/maxwell/relay/internal/database/queries"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

var tracer = otel.Tracer("cobranch.app/kfirs/maxwell/relay/internal/accounts")

var (
	// ErrUnauthenticated is a token that signs nobody in, or no longer.
	ErrUnauthenticated = errors.New("the token signs nobody in")
	// ErrNotFound is something that the account doesn't have.
	ErrNotFound = errors.New("not found")
	// ErrChanged is a change decided on a version that isn't the current one.
	ErrChanged = errors.New("it changed meanwhile")
	// ErrSignInOver is a sign-in that expired, was answered, or started in another browser.
	ErrSignInOver = errors.New("the sign-in is over")
)

// IdentityProvider signs an owner in: Google.
type IdentityProvider interface {
	// AuthorizationURL is where the browser goes to sign in.
	AuthorizationURL(ctx context.Context, state, nonce, codeVerifier string) (string, error)
	// Exchange answers who signed in, for the code that the browser came back with.
	Exchange(ctx context.Context, code, codeVerifier, nonce string) (Identity, error)
}

// Identity is an owner, as their identity provider names them.
type Identity struct {
	Issuer  string
	Subject string
	Email   string
}

// accountID is the same for each sign-in of an identity.
func (i Identity) accountID() uuid.UUID {
	return uuid.NewSHA1(uuid.NameSpaceURL, []byte(i.Issuer+"#"+i.Subject))
}

// ClientDocuments fetches the document that describes an agent's app, from the URL that is the app's ID.
type ClientDocuments interface {
	Fetch(ctx context.Context, clientID string) ([]byte, error)
}

// Service signs agents and Macs in and out.
type Service struct {
	database  *database.Database
	identity  IdentityProvider
	documents ClientDocuments
	// issuerURL is the relay's own address, and resourceURL that of its MCP endpoint, which agents' tokens are for.
	issuerURL   string
	resourceURL string
	now         func() time.Time
	// seal encrypts sign-ins on their way, with a key that ends with the process.
	seal cipher.AEAD

	mutex sync.Mutex
	// codes are the authorization codes of the last minute, by their hash. They are in memory, as the tunnel's queue is:
	// a restart costs whoever signs in at that moment another try.
	codes map[string]*authorizationCode
}

// New answers a Service of the relay at issuerURL.
func New(db *database.Database, identity IdentityProvider, documents ClientDocuments, issuerURL, resourceURL string) (*Service, error) {
	key := make([]byte, 32)
	_, _ = rand.Read(key) // never fails
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("make the sign-ins' cipher: %w", err)
	}
	seal, err := cipher.NewGCMWithRandomNonce(block)
	if err != nil {
		return nil, fmt.Errorf("make the sign-ins' cipher: %w", err)
	}
	return &Service{
		database: db, identity: identity, documents: documents, issuerURL: issuerURL, resourceURL: resourceURL,
		now: time.Now, seal: seal, codes: map[string]*authorizationCode{},
	}, nil
}

// RunCleanup deletes, every hour until the context ends, the sign-ins of agents that went unused for a month.
func (s *Service) RunCleanup(ctx context.Context) {
	for {
		if err := s.deleteExpired(ctx); err != nil && ctx.Err() == nil {
			slog.ErrorContext(ctx, "Deleting expired sign-ins failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Hour):
		}
	}
}

func (s *Service) deleteExpired(ctx context.Context) (err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "accounts.deleteExpired")
	defer func() { end(err) }()
	return s.database.InTransaction(ctx, uuid.Nil, "delete what expired", func(ctx context.Context, q *queries.Queries) error {
		agentCount, err := q.DeleteExpiredAgents(ctx, s.now())
		if err != nil {
			return fmt.Errorf("delete expired agents: %w", err)
		}
		trace.SpanFromContext(ctx).SetAttributes(attribute.Int64("maxwell.deleted_agent_count", agentCount))
		return nil
	})
}

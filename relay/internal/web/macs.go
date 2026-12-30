package web

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"

	"github.com/google/uuid"
	"go.opentelemetry.io/otel/trace"

	"cobranch.app/kfirs/maxwell/messages/tunnelauth"
	"cobranch.app/kfirs/maxwell/relay/api"
	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
	"cobranch.app/kfirs/maxwell/relay/internal/tunnel"
)

const (
	// maxAnswerLength is the longest text that a Mac answers with. Pages of 80 KB fit many times over.
	maxAnswerLength = 1_000_000
	// maxMacAnswerByteCount leaves room for a text's escapes in JSON.
	maxMacAnswerByteCount = 4 << 20
	// maxMacRequestByteCount is for every other request, since anyone can make the relay read one.
	maxMacRequestByteCount = 64 << 10
)

var (
	errNoPrecondition = errors.New("a change names what it was decided on in If-Match")
	errTooLong        = errors.New("an answer's text is at most 1 MB, and any other request 64 KB")
)

// macAPI is the API that Macs use (api/openapi.yaml).
type macAPI struct{ *handler }

var _ api.StrictServerInterface = macAPI{}

type macKey struct{}

// authenticateMac lets in the requests that a joined Mac signed. Only joining takes none: a Mac has no key before it.
func (h *handler) authenticateMac(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		isJoining := r.Pattern == "POST /v1/macs"
		token, isSigned := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !isSigned && !isJoining {
			writeProblem(w, r, accounts.ErrUnauthenticated)
			return
		}
		maxByteCount := int64(maxMacRequestByteCount)
		if r.Pattern == "POST /v1/tunnel/answers/{requestID}" {
			maxByteCount = maxMacAnswerByteCount
		}
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxByteCount))
		if _, isTooLong := errors.AsType[*http.MaxBytesError](err); isTooLong {
			writeProblem(w, r, errTooLong)
			return
		}
		if err != nil {
			writeBadRequest(w, r, fmt.Errorf("read the request: %w", err))
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))
		if isJoining {
			next.ServeHTTP(w, r)
			return
		}
		mac, err := h.accounts.AuthenticateMac(r.Context(), token, tunnelauth.Request{Method: r.Method, Path: r.URL.Path, Body: body})
		if err != nil {
			writeProblem(w, r, err)
			return
		}
		w.Header().Set("Cache-Control", "private, no-cache")
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), macKey{}, mac)))
	})
}

// macFrom answers who asks. Every operation but joinMac has one.
func macFrom(ctx context.Context) accounts.Mac {
	mac, _ := ctx.Value(macKey{}).(accounts.Mac)
	return mac
}

// JoinMac makes a Mac the one that answers for an account.
func (m macAPI) JoinMac(ctx context.Context, request api.JoinMacRequestObject) (api.JoinMacResponseObject, error) {
	mac, email, err := m.accounts.JoinMac(ctx, accounts.JoiningMac{
		Code: request.Body.Code, CodeVerifier: request.Body.CodeVerifier, PublicKey: request.Body.PublicKey, Name: request.Body.Name,
	})
	if err != nil {
		if tokenErr, isTokenErr := errors.AsType[*accounts.TokenError](err); isTokenErr && tokenErr.EndedAccountID != uuid.Nil {
			m.tunnel.Drop(tokenErr.EndedAccountID)
		}
		return nil, err //nolint:wrapcheck // writeProblem reads the domain's errors
	}
	m.tunnel.Drop(mac.AccountID)
	slog.InfoContext(ctx, "A Mac joined", "account_id", mac.AccountID, "mac_id", mac.ID)
	location, eTag := "/v1/macs/"+mac.ID.String(), eTagOf(mac.Version)
	return api.JoinMac201JSONResponse{
		Body: api.JoinedMac{Mac: macBody(mac), Email: email}, Headers: api.JoinMac201ResponseHeaders{Location: &location, ETag: &eTag},
	}, nil
}

// GetMac answers the Mac that asks.
func (m macAPI) GetMac(ctx context.Context, request api.GetMacRequestObject) (api.GetMacResponseObject, error) {
	mac := macFrom(ctx)
	if request.MacID != mac.ID {
		return nil, accounts.ErrNotFound
	}
	eTag := eTagOf(mac.Version)
	if matches(request.Params.IfNoneMatch, eTag) {
		return api.GetMac304Response{Headers: api.GetMac304ResponseHeaders{ETag: &eTag}}, nil
	}
	return api.GetMac200JSONResponse{Body: macBody(mac), Headers: api.GetMac200ResponseHeaders{ETag: &eTag}}, nil
}

// DisconnectMac forgets the Mac that asks, and signs its account's agents out.
func (m macAPI) DisconnectMac(ctx context.Context, request api.DisconnectMacRequestObject) (api.DisconnectMacResponseObject, error) {
	mac := macFrom(ctx)
	switch {
	case request.MacID != mac.ID:
		return nil, accounts.ErrNotFound
	case request.Params.IfMatch == nil:
		return nil, errNoPrecondition
	case !matches(request.Params.IfMatch, eTagOf(mac.Version)):
		return nil, accounts.ErrChanged
	}
	if err := m.accounts.DisconnectMac(ctx, mac); err != nil {
		return nil, err //nolint:wrapcheck // writeProblem reads the domain's errors
	}
	m.tunnel.Drop(mac.AccountID)
	slog.InfoContext(ctx, "A Mac disconnected", "account_id", mac.AccountID, "mac_id", mac.ID)
	return api.DisconnectMac204Response{}, nil
}

// ListAgents answers the agents that are signed in.
func (m macAPI) ListAgents(ctx context.Context, request api.ListAgentsRequestObject) (api.ListAgentsResponseObject, error) {
	agents, err := m.accounts.ListAgents(ctx, macFrom(ctx))
	if err != nil {
		return nil, err //nolint:wrapcheck // writeProblem reads the domain's errors
	}
	bodies := make([]api.Agent, 0, len(agents))
	for _, agent := range agents {
		bodies = append(bodies, api.Agent{
			Id: agent.ID, Name: agent.Client.Name, ClientID: agent.Client.ID, SignInTime: agent.SignInTime.UTC(),
			ExpiryTime: agent.ExpiryTime.UTC(), ETag: eTagOf(agent.Version),
		})
	}
	content, err := json.Marshal(bodies)
	if err != nil {
		return nil, fmt.Errorf("write the agents: %w", err)
	}
	hash := sha256.Sum256(content)
	eTag := `"` + base64.RawURLEncoding.EncodeToString(hash[:]) + `"`
	if matches(request.Params.IfNoneMatch, eTag) {
		return api.ListAgents304Response{Headers: api.ListAgents304ResponseHeaders{ETag: &eTag}}, nil
	}
	return api.ListAgents200JSONResponse{Body: bodies, Headers: api.ListAgents200ResponseHeaders{ETag: &eTag}}, nil
}

// SignOutAgent ends an agent's sign-in.
func (m macAPI) SignOutAgent(ctx context.Context, request api.SignOutAgentRequestObject) (api.SignOutAgentResponseObject, error) {
	if request.Params.IfMatch == nil {
		return nil, errNoPrecondition
	}
	err := m.accounts.SignOutAgent(ctx, macFrom(ctx), request.AgentID, func(version int64) bool {
		return matches(request.Params.IfMatch, eTagOf(version))
	})
	if err != nil {
		return nil, err //nolint:wrapcheck // writeProblem reads the domain's errors
	}
	return api.SignOutAgent204Response{}, nil
}

// NextRequest waits for an agent's request.
func (m macAPI) NextRequest(ctx context.Context, _ api.NextRequestRequestObject) (api.NextRequestResponseObject, error) {
	next, isFound := m.tunnel.Next(ctx, macFrom(ctx).AccountID)
	if !isFound {
		return api.NextRequest204Response{}, nil
	}
	return api.NextRequest200JSONResponse{
		Id: next.ID, AgentID: next.AgentID, AgentName: next.AgentName, Tool: next.Tool, Arguments: next.Arguments,
	}, nil
}

// AnswerRequest takes the Mac's answer to an agent's request.
func (m macAPI) AnswerRequest(ctx context.Context, request api.AnswerRequestRequestObject) (api.AnswerRequestResponseObject, error) {
	if len(request.Body.Text) > maxAnswerLength {
		return nil, errTooLong
	}
	answer := tunnel.Answer{Text: request.Body.Text, IsError: request.Body.IsError}
	if err := m.tunnel.Answer(ctx, macFrom(ctx).AccountID, request.RequestID, answer); err != nil {
		return nil, err //nolint:wrapcheck // writeProblem reads the domain's errors
	}
	return api.AnswerRequest204Response{}, nil
}

func macBody(mac accounts.Mac) api.Mac {
	return api.Mac{Id: mac.ID, AccountID: mac.AccountID, Name: mac.Name, JoinTime: mac.JoinTime.UTC()}
}

func eTagOf(version int64) string { return strconv.Quote(strconv.FormatInt(version, 10)) }

// matches tells whether a condition, such as If-Match, names the ETag.
func matches(condition *string, eTag string) bool {
	if condition == nil {
		return false
	}
	for candidate := range strings.SplitSeq(*condition, ",") {
		if candidate = strings.TrimSpace(candidate); candidate == "*" || candidate == eTag {
			return true
		}
	}
	return false
}

// problemKinds are the errors that a Mac is told of, and how. The rest are the relay's own fault.
var problemKinds = []struct {
	err    error
	status int
	name   string
	title  string
}{
	{accounts.ErrUnauthenticated, http.StatusUnauthorized, "unauthenticated", "The request isn't signed by the Mac that answers for the account"},
	{accounts.ErrNotFound, http.StatusNotFound, "not-found", "The account has no such thing"},
	{accounts.ErrChanged, http.StatusPreconditionFailed, "changed", "It changed since it was read"},
	{accounts.ErrInvalidMac, http.StatusBadRequest, "invalid-mac", "The Mac's key or name can't be used"},
	{errNoPrecondition, http.StatusPreconditionRequired, "no-precondition", "The change needs If-Match"},
	{errTooLong, http.StatusRequestEntityTooLarge, "too-long", "The request is too long"},
	{tunnel.ErrNotAwaited, http.StatusNotFound, "not-awaited", "No agent waits for this answer any more"},
}

// writeProblem answers an error of a domain.
func writeProblem(w http.ResponseWriter, r *http.Request, err error) {
	for _, kind := range problemKinds {
		if errors.Is(err, kind.err) {
			writeProblemBody(w, r, kind.status, kind.name, kind.title, "")
			return
		}
	}
	var tokenErr *accounts.TokenError
	if errors.As(err, &tokenErr) {
		writeProblemBody(w, r, http.StatusBadRequest, "invalid-code", "The sign-in's code can't be used", tokenErr.Description)
		return
	}
	slog.ErrorContext(r.Context(), "A Mac's request failed", "error", err)
	writeProblemBody(w, r, http.StatusInternalServerError, "internal", "The relay failed", "")
}

// writeBadRequest answers a request that isn't what the contract says.
func writeBadRequest(w http.ResponseWriter, r *http.Request, err error) {
	writeProblemBody(w, r, http.StatusBadRequest, "bad-request", "The request isn't what the API takes", err.Error())
}

func writeProblemBody(w http.ResponseWriter, r *http.Request, status int, name, title, detail string) {
	problem := api.Problem{Type: "https://getmaxwell.app/problems/" + name, Title: title, Status: status}
	if detail != "" {
		problem.Detail = &detail
	}
	if span := trace.SpanContextFromContext(r.Context()); span.HasTraceID() {
		traceID := span.TraceID().String()
		problem.TraceID = &traceID
	}
	if status == http.StatusUnauthorized {
		w.Header().Set("WWW-Authenticate", "Bearer")
	}
	w.Header().Set("Content-Type", "application/problem+json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(problem) // the Mac is gone
}

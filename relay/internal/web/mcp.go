package web

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"

	"github.com/google/uuid"
	"github.com/modelcontextprotocol/go-sdk/auth"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/modelcontextprotocol/go-sdk/oauthex"

	"cobranch.app/kfirs/maxwell/messages/agenttools"
	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
	"cobranch.app/kfirs/maxwell/relay/internal/tunnel"
)

// maxCallByteCount is the largest call of an agent: 50 long messages to send fit many times over.
const maxCallByteCount = 1 << 20

// agentKey is where a verified token keeps its agent.
const agentKey = "agent"

func (h *handler) addMCP(mux *http.ServeMux) {
	server := mcp.NewServer(&mcp.Implementation{
		Name: "maxwell", Title: "Maxwell", Description: "The owner's text messages, through their Mac", Version: h.config.Version, WebsiteURL: websiteURL,
	}, &mcp.ServerOptions{Instructions: agenttools.Instructions})
	for _, tool := range agenttools.Tools {
		server.AddTool(&mcp.Tool{
			Name: string(tool.Name), Title: tool.Title, Description: tool.Description, InputSchema: tool.InputSchema,
			Annotations: &mcp.ToolAnnotations{
				ReadOnlyHint: tool.IsReadOnly, IdempotentHint: tool.IsIdempotent,
				DestructiveHint: &tool.IsDestructive, OpenWorldHint: &tool.IsOpenWorld,
			},
		}, h.callTool)
	}
	transport := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server { return server }, &mcp.StreamableHTTPOptions{
		Stateless: true, JSONResponse: true, MaxRequestBodyBytes: maxCallByteCount,
	})
	authenticated := auth.RequireBearerToken(h.verifyAccessToken, &auth.RequireBearerTokenOptions{
		ResourceMetadataURL: h.config.URL + resourceMetadataPath + MCPPath,
	})(transport)
	mux.HandleFunc(MCPPath, func(w http.ResponseWriter, r *http.Request) {
		// Agents call from their own servers and programs. A page in a browser has no business here.
		if r.Header.Get("Origin") != "" {
			http.Error(w, "the relay takes no calls from web pages", http.StatusForbidden)
			return
		}
		authenticated.ServeHTTP(w, r)
	})
	metadata := auth.ProtectedResourceMetadataHandler(&oauthex.ProtectedResourceMetadata{
		Resource: h.config.URL + MCPPath, AuthorizationServers: []string{h.config.URL},
		BearerMethodsSupported: []string{"header"}, ResourceName: "Maxwell",
	})
	mux.Handle("GET "+resourceMetadataPath+MCPPath, metadata)
	mux.Handle("GET "+resourceMetadataPath, metadata)
}

// verifyAccessToken is the MCP library's hook to who calls.
func (h *handler) verifyAccessToken(ctx context.Context, token string, _ *http.Request) (*auth.TokenInfo, error) {
	agent, expiryTime, err := h.accounts.AuthenticateAgent(ctx, token)
	if errors.Is(err, accounts.ErrUnauthenticated) {
		return nil, fmt.Errorf("%w: %w", auth.ErrInvalidToken, err)
	}
	if err != nil {
		slog.ErrorContext(ctx, "Checking an agent's token failed", "error", err)
		return nil, errors.New("the token could not be checked")
	}
	return &auth.TokenInfo{UserID: agent.AccountID.String(), Expiration: expiryTime, Extra: map[string]any{agentKey: agent}}, nil
}

// callTool has the agent's Mac answer a call. What fails is told to the agent as the tool's error, for it to act on.
func (h *handler) callTool(ctx context.Context, call *mcp.CallToolRequest) (*mcp.CallToolResult, error) {
	agent, isAgent := call.Extra.TokenInfo.Extra[agentKey].(accounts.Agent)
	if !isAgent {
		return nil, errors.New("the call has no agent")
	}
	arguments := call.Params.Arguments
	if len(arguments) == 0 {
		arguments = json.RawMessage("{}")
	}
	answer, err := h.tunnel.Ask(ctx, agent.AccountID, tunnel.Request{
		ID: uuid.New(), AgentID: agent.ID, AgentName: agent.Client.Name, Tool: call.Params.Name, Arguments: arguments,
	})
	if err != nil {
		answer = tunnel.Answer{Text: h.explain(ctx, agent.AccountID, err), IsError: true}
	}
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: answer.Text}}, IsError: answer.IsError}, nil
}

// explain tells an agent why its call has no answer, and whether it may repeat it.
func (h *handler) explain(ctx context.Context, accountID uuid.UUID, err error) string {
	switch {
	case errors.Is(err, tunnel.ErrOffline):
		if hasMac, err := h.accounts.HasMac(ctx, accountID); err == nil && !hasMac {
			return "No Mac answers for this account yet. The owner connects theirs in Maxwell's menu, with Connect agents, " +
				"and signs in with the same Google account."
		}
		return "The owner's Mac is offline: it sleeps, has no network, or Maxwell doesn't run. Nothing was read, changed or sent, " +
			"and nothing waits for the Mac. Try again later."
	case errors.Is(err, tunnel.ErrUnanswered):
		return "The owner's Mac took the call, but didn't answer in time. What it was to change or send may have happened, so " +
			"look before you repeat it."
	case errors.Is(err, tunnel.ErrBusy):
		return "Too many calls to this Mac wait already. Nothing was read, changed or sent. Try again once some of them end."
	case ctx.Err() == nil:
		slog.ErrorContext(ctx, "A tool's call failed", "error", err)
	}
	return "The relay failed. What the call was to change or send may have happened, so look before you repeat it."
}

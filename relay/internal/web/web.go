// Package web is what the relay serves: MCP and OAuth to agents, pages to the owner who signs in, and the API that Macs
// pull requests from. It only translates between HTTP and the domains: accounts, which says who asks, and tunnel, which
// carries requests to Macs.
package web

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"

	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"

	"cobranch.app/kfirs/maxwell/relay/api"
	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
	"cobranch.app/kfirs/maxwell/relay/internal/tunnel"
)

const (
	// MCPPath is where agents reach the tools. Their tokens are for this address.
	MCPPath = "/mcp"
	// GoogleCallbackPath is where Google sends the owner's browser back.
	GoogleCallbackPath = "/oauth/google/callback"

	resourceMetadataPath = "/.well-known/oauth-protected-resource"
	websiteURL           = "https://getmaxwell.app"
)

// Config says who the relay is.
type Config struct {
	// URL is the relay's own address, such as https://mcp.getmaxwell.app.
	URL     string
	Version string
}

// handler holds what the routes share.
type handler struct {
	config   Config
	accounts *accounts.Service
	tunnel   *tunnel.Service
}

// New answers the relay's routes. isReady says why the relay can't serve, or nil.
func New(config Config, accountsService *accounts.Service, tunnelService *tunnel.Service, isReady func(context.Context) error) http.Handler {
	h := &handler{config: config, accounts: accountsService, tunnel: tunnelService}
	mux := http.NewServeMux()
	mux.Handle("GET /{$}", http.RedirectHandler(websiteURL, http.StatusFound))
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		if err := isReady(r.Context()); err != nil {
			slog.WarnContext(r.Context(), "The relay is not ready", "error", err)
			http.Error(w, "not ready", http.StatusServiceUnavailable)
		}
	})
	h.addMCP(mux)
	h.addOAuth(mux)
	strict := api.NewStrictHandlerWithOptions(macAPI{h}, nil, api.StrictHTTPServerOptions{
		RequestErrorHandlerFunc: writeBadRequest, ResponseErrorHandlerFunc: writeProblem,
	})
	api.HandlerWithOptions(strict, api.StdHTTPServerOptions{
		BaseRouter: mux, Middlewares: []api.MiddlewareFunc{h.authenticateMac}, ErrorHandlerFunc: writeBadRequest,
	})
	return otelhttp.NewHandler(withSecurityHeaders(mux), "relay",
		// Whoever calls is someone else's program, which doesn't choose the relay's traces.
		otelhttp.WithPublicEndpointFn(func(*http.Request) bool { return true }),
		otelhttp.WithFilter(func(r *http.Request) bool { return r.URL.Path != "/healthz" }))
}

func withSecurityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Strict-Transport-Security", "max-age=31536000")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		next.ServeHTTP(w, r)
	})
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body) // the caller is gone
}

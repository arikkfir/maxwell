// Command relay lets agents reach their owners' Macs, which open no port: agents call it over MCP, each owner's Mac asks
// it for the calls that are theirs, and it passes the answers back and forgets them (docs/maxwell/designs/messages.mdx).
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/kelseyhightower/envconfig"

	"cobranch.app/kfirs/maxwell/relay/internal/accounts"
	"cobranch.app/kfirs/maxwell/relay/internal/clientdocs"
	"cobranch.app/kfirs/maxwell/relay/internal/database"
	"cobranch.app/kfirs/maxwell/relay/internal/google"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
	"cobranch.app/kfirs/maxwell/relay/internal/tunnel"
	"cobranch.app/kfirs/maxwell/relay/internal/web"
)

// version is the commit it was built from.
var version = "dev"

// shutdownTimeout lets requests end that still run. None waits for a Mac any more.
const shutdownTimeout = 10 * time.Second

// config is read from the environment, under MAXWELL_RELAY_.
type config struct {
	ListenAddress string `envconfig:"LISTEN_ADDRESS" default:":8080"`
	// URL is where agents and Macs reach it, with no slash at its end.
	URL                string `envconfig:"URL" required:"true"`
	DatabaseURL        string `envconfig:"DATABASE_URL" required:"true"`
	GoogleClientID     string `envconfig:"GOOGLE_CLIENT_ID" required:"true"`
	GoogleClientSecret string `envconfig:"GOOGLE_CLIENT_SECRET" required:"true"`
	// Namespace and ProjectID are Kubernetes' and Google Cloud's names of where it runs, for its logs and traces.
	Namespace string `envconfig:"NAMESPACE"`
	ProjectID string `envconfig:"PROJECT_ID"`
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx); err != nil {
		slog.ErrorContext(ctx, "The relay ended", "error", err)
		os.Exit(1) //nolint:gocritic // nothing is left for stop to do
	}
}

func run(ctx context.Context) (err error) {
	var c config
	if err := envconfig.Process("MAXWELL_RELAY", &c); err != nil {
		return fmt.Errorf("read the environment: %w", err)
	}
	shutdownTelemetry, err := telemetry.Setup(ctx, telemetry.Config{Version: version, Namespace: c.Namespace, ProjectID: c.ProjectID}, os.Stdout)
	if err != nil {
		return fmt.Errorf("set up telemetry: %w", err)
	}
	defer func() { err = errors.Join(err, shutdownTelemetry(context.WithoutCancel(ctx))) }()
	db, err := database.Open(ctx, c.DatabaseURL)
	if err != nil {
		return fmt.Errorf("open the database: %w", err)
	}
	defer db.Close()
	identity := google.New(google.Issuer, c.GoogleClientID, c.GoogleClientSecret, c.URL+web.GoogleCallbackPath, &http.Client{Timeout: 10 * time.Second})
	accountsService, err := accounts.New(db, identity, clientdocs.New(), c.URL, c.URL+web.MCPPath)
	if err != nil {
		return fmt.Errorf("start the accounts: %w", err)
	}
	go accountsService.RunCleanup(ctx)
	tunnelService := tunnel.New()
	handler := web.New(web.Config{URL: c.URL, Version: version}, accountsService, tunnelService, db.Ping)
	return serve(ctx, c.ListenAddress, handler, tunnelService.Close)
}

// serve answers requests until the context ends, calls stopWaiting, and lets the requests that run end.
func serve(ctx context.Context, address string, handler http.Handler, stopWaiting func()) error {
	server := &http.Server{
		Addr: address, Handler: handler, ReadHeaderTimeout: 10 * time.Second, ReadTimeout: 30 * time.Second,
		// A call waits for its Mac for up to 40 seconds.
		WriteTimeout: time.Minute, IdleTimeout: 2 * time.Minute,
		ErrorLog: slog.NewLogLogger(slog.Default().Handler(), slog.LevelWarn),
	}
	server.RegisterOnShutdown(stopWaiting)
	failure := make(chan error, 1)
	go func() { failure <- server.ListenAndServe() }()
	slog.InfoContext(ctx, "The relay started", "address", address, "version", version)
	select {
	case err := <-failure:
		return fmt.Errorf("listen on %s: %w", address, err)
	case <-ctx.Done():
	}
	shutdownCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), shutdownTimeout)
	defer cancel()
	if err := server.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("stop: %w", err)
	}
	return nil
}

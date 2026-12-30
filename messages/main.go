// maxwell-messages is the helper inside Maxwell.app that holds the owner's messages. It is paired with the Pixel's Google
// Messages through libgm, and copies the messages into a store on this Mac. The app starts it, keeps its sessions in the
// Keychain, and shows the messages. Agents reach the store through the relay, whose calls it answers. Stderr is its log,
// which names no person, number or text.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"sync"

	"github.com/kelseyhightower/envconfig"

	"cobranch.app/kfirs/maxwell/messages/internal/agentgate"
	"cobranch.app/kfirs/maxwell/messages/internal/gmessages"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/relaylink"
	"cobranch.app/kfirs/maxwell/messages/internal/server"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

type configuration struct {
	// DirectoryPath is where the store is, or will be.
	DirectoryPath string `envconfig:"MAXWELL_MESSAGES_DIRECTORY_PATH" required:"true"`
	// RelayURL is the address of the relay through which agents reach this Mac.
	RelayURL string `envconfig:"MAXWELL_RELAY_URL" default:"https://mcp.getmaxwell.app"`
}

func main() {
	ctx := context.Background()
	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, nil)))
	if err := run(ctx); err != nil {
		slog.ErrorContext(ctx, "The helper ended", "err", err)
		os.Exit(1)
	}
}

// run serves the app until the app closes the helper's stdin, as it does when it quits, however it quits.
func run(ctx context.Context) (err error) {
	var c configuration
	if err := envconfig.Process("", &c); err != nil {
		return fmt.Errorf("read the configuration: %w", err)
	}
	messageStore, err := store.Open(ctx, c.DirectoryPath)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, messageStore.Close()) }()
	appServer := server.New(os.Stdout)
	phone := gmessages.NewPhone(appServer.SaveSession, appServer.NotifyConnection)
	service, err := messaging.NewService(ctx, messageStore, phone, appServer.NotifyEvent)
	if err != nil {
		return err
	}
	gate, err := agentgate.NewService(ctx, messageStore, service, appServer.NotifyEvent)
	if err != nil {
		return err
	}
	link := relaylink.New(c.RelayURL, gate, appServer.SaveAgentSession, appServer.NotifyRelayLink)
	ctx, cancel := context.WithCancel(ctx)
	var runs sync.WaitGroup
	runs.Go(func() { service.Run(ctx) })
	runs.Go(func() { phone.Run(ctx, service) })
	runs.Go(func() { gate.Run(ctx) })
	runs.Go(func() { link.Run(ctx) })
	defer func() {
		cancel()
		phone.Disconnect()
		runs.Wait()
	}()
	return appServer.Serve(ctx, server.Domains{Service: service, Phone: phone, Gate: gate, Link: link}, os.Stdin)
}

// maxwell-messages is the helper inside Maxwell.app that holds the owner's messages. It is paired with the Pixel's Google
// Messages through libgm, and copies the messages into a store on this Mac. The app starts it, keeps its session in the
// Keychain, and shows the messages. Stderr is its log, which names no person, number or text.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"sync"

	"github.com/kelseyhightower/envconfig"

	"cobranch.app/kfirs/maxwell/messages/internal/gmessages"
	"cobranch.app/kfirs/maxwell/messages/internal/messaging"
	"cobranch.app/kfirs/maxwell/messages/internal/server"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

type configuration struct {
	// DirectoryPath is where the store is, or will be.
	DirectoryPath string `envconfig:"MAXWELL_MESSAGES_DIRECTORY_PATH" required:"true"`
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
	ctx, cancel := context.WithCancel(ctx)
	var runs sync.WaitGroup
	runs.Go(func() { service.Run(ctx) })
	runs.Go(func() { phone.Run(ctx, service) })
	defer func() {
		cancel()
		phone.Disconnect()
		runs.Wait()
	}()
	return appServer.Serve(ctx, service, phone, os.Stdin)
}

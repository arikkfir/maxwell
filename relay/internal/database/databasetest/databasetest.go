// Package databasetest gives a test a PostgreSQL database of its own, held to row-level security as the relay's is.
package databasetest

import (
	"context"
	"crypto/rand"
	"net/url"
	"os"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"cobranch.app/kfirs/maxwell/relay/internal/database"
)

// serverURLName is the environment variable that names a PostgreSQL to make databases in, as its superuser.
const serverURLName = "MAXWELL_RELAY_TEST_DATABASE_URL"

const defaultServerURL = "postgres://postgres@127.0.0.1:5432/postgres?sslmode=disable"

// Open makes a database that is dropped when the test ends, whose role owns it and nothing else.
func Open(t *testing.T) *database.Database {
	t.Helper()
	serverURL := os.Getenv(serverURLName)
	if serverURL == "" {
		serverURL = defaultServerURL
	}
	name := "relay_" + strings.ToLower(rand.Text())
	execute(t, serverURL, "CREATE ROLE "+name+" LOGIN PASSWORD '"+name+"'", "CREATE DATABASE "+name+" OWNER "+name)
	t.Cleanup(func() { execute(t, serverURL, "DROP DATABASE "+name+" WITH (FORCE)", "DROP ROLE "+name) })
	databaseURL, err := url.Parse(serverURL)
	if err != nil {
		t.Fatal(err)
	}
	databaseURL.User, databaseURL.Path = url.UserPassword(name, name), "/"+name
	db, err := database.Open(t.Context(), databaseURL.String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db
}

func execute(t *testing.T, serverURL string, statements ...string) {
	t.Helper()
	ctx := context.Background() // the test's own has ended when it cleans up
	connection, err := pgx.Connect(ctx, serverURL)
	if err != nil {
		t.Fatalf("no PostgreSQL to test with, start one or name it in %s (relay/README.md): %v", serverURLName, err)
	}
	defer func() { _ = connection.Close(ctx) }() // nothing depends on how it ends
	for _, statement := range statements {
		if _, err := connection.Exec(ctx, statement); err != nil {
			t.Fatalf("%s: %v", statement, err)
		}
	}
}

// Package store keeps the Mac's copy of the phone's conversations, in a SQLite file with the attachments beside it.
// The messaging domain fills it and answers from it. No other package sees the database.
package store

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sync"

	// Registers the driver "sqlite", which needs no C compiler.
	_ "modernc.org/sqlite"
)

const (
	databaseFileName        = "messages.sqlite"
	attachmentDirectoryName = "message-attachments"
)

// Each file moves the schema on by one version, and none changes once released.
//
//go:embed schema
var schemaFiles embed.FS

// ErrPhoneChanged is returned by a write of what another phone said, or of what a phone said that is no longer paired.
var ErrPhoneChanged = errors.New("the store was emptied for another phone")

// Store is an open store.
type Store struct {
	database *sql.DB
	// writeLock lets one change at a time in, and guards the generation and every phoneTie.
	writeLock sync.Mutex
	// generation counts how often the store was emptied.
	generation int64
	// attachmentDirectoryPath holds the files that were fetched, named after their media ID.
	attachmentDirectoryPath string
}

// Open opens the store in the directory, and makes both when they aren't there yet. Only the owner's account can read
// them.
func Open(ctx context.Context, directoryPath string) (*Store, error) {
	attachmentDirectoryPath := filepath.Join(directoryPath, attachmentDirectoryName)
	if err := os.MkdirAll(attachmentDirectoryPath, 0o700); err != nil {
		return nil, fmt.Errorf("make the attachments' directory: %w", err)
	}
	databasePath := filepath.Join(directoryPath, databaseFileName)
	// SQLite would make the file readable by every account, and gives the files beside it this one's permissions.
	file, err := os.OpenFile(databasePath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("make the store's file: %w", err)
	}
	if err := file.Close(); err != nil {
		return nil, fmt.Errorf("make the store's file: %w", err)
	}
	database, err := sql.Open("sqlite", databaseURL(databasePath))
	if err != nil {
		return nil, fmt.Errorf("open the store: %w", err)
	}
	store := &Store{database: database, attachmentDirectoryPath: attachmentDirectoryPath}
	if err := store.migrate(ctx); err != nil {
		return nil, errors.Join(err, database.Close())
	}
	return store, nil
}

// Close closes the store.
func (s *Store) Close() error {
	if err := s.database.Close(); err != nil {
		return fmt.Errorf("close the store: %w", err)
	}
	return nil
}

func databaseURL(path string) string {
	query := url.Values{
		"_pragma": {
			"busy_timeout(10000)",
			"journal_mode(WAL)",
			"synchronous(NORMAL)",
			"foreign_keys(1)",
			// Overwrites what is deleted, so a deleted message leaves no text in the file.
			"secure_delete(1)",
		},
		// A transaction that writes takes its turn at its start, rather than fail halfway.
		"_txlock": {"immediate"},
	}
	return (&url.URL{Scheme: "file", Path: path, RawQuery: query.Encode()}).String()
}

// migrate brings the schema to the newest version this program knows.
func (s *Store) migrate(ctx context.Context) error {
	files, err := schemaFiles.ReadDir("schema")
	if err != nil {
		return fmt.Errorf("list the schema's versions: %w", err)
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		var version int
		if err := tx.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
			return fmt.Errorf("read the store's version: %w", err)
		}
		if version > len(files) {
			return fmt.Errorf("the store has version %d, and this Maxwell knows only %d: install the newest Maxwell", version, len(files))
		}
		for ; version < len(files); version++ {
			statements, err := schemaFiles.ReadFile(fmt.Sprintf("schema/%d.sql", version+1))
			if err != nil {
				return fmt.Errorf("read version %d of the schema: %w", version+1, err)
			}
			if _, err := tx.ExecContext(ctx, string(statements)); err != nil {
				return fmt.Errorf("move the store to version %d: %w", version+1, err)
			}
		}
		// A PRAGMA takes no arguments. This one is a number.
		if _, err := tx.ExecContext(ctx, fmt.Sprintf("PRAGMA user_version = %d", version)); err != nil {
			return fmt.Errorf("write the store's version: %w", err)
		}
		return nil
	})
}

type phoneTieKey struct{}

// phoneTie names a phone by the generation of the store that is its copy.
type phoneTie struct{ generation int64 }

// ForPhone ties what is written with the context to the phone that the store is a copy of now: once the store is
// emptied, such a write is refused with ErrPhoneChanged. Take it before asking the phone for what is to be written. A
// context that is tied already stays as it is.
func (s *Store) ForPhone(ctx context.Context) context.Context {
	if ctx.Value(phoneTieKey{}) != nil {
		return ctx
	}
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	return context.WithValue(ctx, phoneTieKey{}, &phoneTie{s.generation})
}

// write runs a change in a transaction, which it commits only if the change succeeds.
func (s *Store) write(ctx context.Context, change func(tx *sql.Tx) error) error {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	return s.writeLocked(ctx, change)
}

func (s *Store) writeLocked(ctx context.Context, change func(tx *sql.Tx) error) error {
	if tie, isTied := ctx.Value(phoneTieKey{}).(*phoneTie); isTied && tie.generation != s.generation {
		return ErrPhoneChanged
	}
	return s.transact(ctx, nil, change)
}

// read runs queries that see one state of the store.
func (s *Store) read(ctx context.Context, query func(tx *sql.Tx) error) error {
	return s.transact(ctx, &sql.TxOptions{ReadOnly: true}, query)
}

func (s *Store) transact(ctx context.Context, options *sql.TxOptions, work func(tx *sql.Tx) error) error {
	tx, err := s.database.BeginTx(ctx, options)
	if err != nil {
		return fmt.Errorf("begin a transaction: %w", err)
	}
	if err := work(tx); err != nil {
		// A context that ended has rolled it back already.
		if rollbackErr := tx.Rollback(); rollbackErr != nil && !errors.Is(rollbackErr, sql.ErrTxDone) {
			return errors.Join(err, fmt.Errorf("roll back: %w", rollbackErr))
		}
		return err
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit: %w", err)
	}
	return nil
}

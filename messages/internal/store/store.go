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
	"sync/atomic"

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
	// attachmentDirectoryPath holds the files that were fetched, named after their media ID.
	attachmentDirectoryPath string
	// writeLock lets one change at a time in, and guards all below it and every phoneTie.
	writeLock sync.Mutex
	// generation counts how often the store was emptied.
	generation int64
	// These hold, by ID, the moment of the latest word on each that this run changed or removed. The messages of a page
	// aren't among them, and give way to those that are.
	conversationMoments, messageMoments map[string]Moment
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
	store := &Store{
		database: database, attachmentDirectoryPath: attachmentDirectoryPath,
		conversationMoments: map[string]Moment{}, messageMoments: map[string]Moment{},
	}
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
			// Overwrites what is deleted, so a deleted message leaves no text in the file. truncateLog sees to the log.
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

// Moment orders what the phone was asked and what it told: a later one is higher.
type Moment int64

var lastMoment atomic.Int64

// Now answers this moment, which is later than any it answered before. It never blocks.
func Now() Moment { return Moment(lastMoment.Add(1)) }

// phoneTie names a phone by the generation of the store that is its copy, and the moment of its word.
type phoneTie struct {
	// generation is shared with every context that comes of this one.
	generation *int64
	moment     Moment
}

// ForPhone marks the moment at which the phone is asked for something, or tells of something by itself. What is then
// written with the context gives way to what is known as of a later moment, a removal included. It is also tied to the
// phone that the store is a copy of now: once the store is emptied, the write is refused with ErrPhoneChanged. A
// context that is tied already keeps its phone, and gets a new moment.
func (s *Store) ForPhone(ctx context.Context) context.Context {
	if _, isTied := ctx.Value(phoneTieKey{}).(phoneTie); isTied {
		return AsOf(ctx, Now())
	}
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	generation := s.generation
	return context.WithValue(ctx, phoneTieKey{}, phoneTie{&generation, Now()})
}

// AsOf gives a context that ForPhone tied the moment at which the phone told of something, for what waited since.
func AsOf(ctx context.Context, moment Moment) context.Context {
	tie, isTied := ctx.Value(phoneTieKey{}).(phoneTie)
	if !isTied {
		return ctx
	}
	tie.moment = moment
	return context.WithValue(ctx, phoneTieKey{}, tie)
}

// isOutdated tells whether a later word on the ID than the context's was written.
func isOutdated(ctx context.Context, moments map[string]Moment, id string) bool {
	tie, isTied := ctx.Value(phoneTieKey{}).(phoneTie)
	return isTied && tie.moment < moments[id]
}

// keepMoment keeps the context's moment for an ID that was written, unless a later one is known.
func keepMoment(ctx context.Context, moments map[string]Moment, id string) {
	if tie, isTied := ctx.Value(phoneTieKey{}).(phoneTie); isTied {
		moments[id] = max(moments[id], tie.moment)
	}
}

// write runs a change in a transaction, which it commits only if the change succeeds.
func (s *Store) write(ctx context.Context, change func(tx *sql.Tx) error) error {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	return s.writeLocked(ctx, change)
}

func (s *Store) writeLocked(ctx context.Context, change func(tx *sql.Tx) error) error {
	if tie, isTied := ctx.Value(phoneTieKey{}).(phoneTie); isTied && *tie.generation != s.generation {
		return ErrPhoneChanged
	}
	return s.transact(ctx, nil, change)
}

// remove deletes conversations or messages, whose moments it keeps, with their files and what the log holds of them.
func (s *Store) remove(
	ctx context.Context, moments map[string]Moment, ids []string,
	removeOne func(tx *sql.Tx, id string) (unusedFileNames []string, err error),
) error {
	s.writeLock.Lock()
	defer s.writeLock.Unlock()
	var unusedFileNames []string
	err := s.writeLocked(ctx, func(tx *sql.Tx) error {
		for _, id := range ids {
			fileNames, err := removeOne(tx, id)
			if err != nil {
				return err
			}
			unusedFileNames = append(unusedFileNames, fileNames...)
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, id := range ids {
		keepMoment(ctx, moments, id)
	}
	return errors.Join(s.removeAttachmentFiles(unusedFileNames), s.truncateLog(ctx))
}

// truncateLog empties SQLite's write-ahead log, where the text of what was deleted would stay until the log is
// overwritten. It can't run in a transaction.
func (s *Store) truncateLog(ctx context.Context) error {
	var isBusy bool
	var pageCount, copiedPageCount int
	err := s.database.QueryRowContext(ctx, "PRAGMA wal_checkpoint(TRUNCATE)").Scan(&isBusy, &pageCount, &copiedPageCount)
	if err == nil && isBusy {
		err = errors.New("something still reads it")
	}
	if err != nil {
		return fmt.Errorf("empty the store's log: %w", err)
	}
	return nil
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

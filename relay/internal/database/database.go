// Package database is the relay's only way to its PostgreSQL: transactions, each for one account, whose rows are all that
// row-level security lets it see (migrations/00001_accounts.sql).
package database

import (
	"context"
	"embed"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/trace"

	"cobranch.app/kfirs/maxwell/relay/internal/database/queries"
	"cobranch.app/kfirs/maxwell/relay/internal/telemetry"
)

var tracer = otel.Tracer("cobranch.app/kfirs/maxwell/relay/internal/database")

//go:embed migrations/*.sql
var migrations embed.FS

// connectTimeout is how long a new pod waits for a PostgreSQL that starts beside it.
const connectTimeout = time.Minute

// Database is a pool of connections.
type Database struct{ pool *pgxpool.Pool }

// Open connects, once PostgreSQL answers, and brings the schema up to date.
func Open(ctx context.Context, url string) (*Database, error) {
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		return nil, fmt.Errorf("read the database's URL: %w", err)
	}
	d := &Database{pool: pool}
	for _, prepare := range []func(context.Context) error{d.waitUntilReady, d.checkRole, d.migrate} {
		if err := prepare(ctx); err != nil {
			pool.Close()
			return nil, err
		}
	}
	return d, nil
}

// checkRole refuses a role that row-level security doesn't hold, since the queries leave the choice of account to it.
func (d *Database) checkRole(ctx context.Context) error {
	var isHeld bool
	err := d.pool.QueryRow(ctx, "SELECT NOT (rolsuper OR rolbypassrls) FROM pg_roles WHERE rolname = current_user").Scan(&isHeld)
	if err != nil {
		return fmt.Errorf("read the database's role: %w", err)
	}
	if !isHeld {
		return errors.New("the database's role bypasses row-level security, which keeps accounts apart")
	}
	return nil
}

// Close ends the connections.
func (d *Database) Close() { d.pool.Close() }

// Ping answers whether PostgreSQL does.
func (d *Database) Ping(ctx context.Context) error {
	if err := d.pool.Ping(ctx); err != nil {
		return fmt.Errorf("reach the database: %w", err)
	}
	return nil
}

func (d *Database) waitUntilReady(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	for {
		err := d.Ping(ctx)
		if err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("wait %s for the database: %w", connectTimeout, err)
		case <-time.After(time.Second):
		}
	}
}

func (d *Database) migrate(ctx context.Context) error {
	db := stdlib.OpenDBFromPool(d.pool)
	defer func() { _ = db.Close() }() // the pool's own connections stay; nothing to tell
	goose.SetBaseFS(migrations)
	goose.SetLogger(goose.NopLogger())
	if err := goose.SetDialect("postgres"); err != nil {
		return fmt.Errorf("choose the migrations' dialect: %w", err)
	}
	if err := goose.UpContext(ctx, db, "migrations"); err != nil {
		return fmt.Errorf("migrate the database: %w", err)
	}
	return nil
}

// Work is what a transaction does.
type Work func(ctx context.Context, q *queries.Queries) error

// InTransaction does a work in a transaction that sees and writes the account's rows alone, and commits it unless the
// work fails. uuid.Nil names no account: such a transaction sees only what expired. The purpose, such as "join a Mac",
// begins the error.
func (d *Database) InTransaction(ctx context.Context, accountID uuid.UUID, purpose string, work Work) (err error) {
	ctx, end := telemetry.StartSpan(ctx, tracer, "database.InTransaction", telemetry.OfAccount(accountID), trace.WithSpanKind(trace.SpanKindClient))
	defer func() { end(err) }()
	err = pgx.BeginFunc(ctx, d.pool, func(tx pgx.Tx) error {
		account := ""
		if accountID != uuid.Nil {
			account = accountID.String()
		}
		_, err := tx.Exec(ctx, "SELECT set_config('maxwell.account_id', $1, true), set_config('maxwell.trace_id', $2, true)",
			account, trace.SpanContextFromContext(ctx).TraceID().String())
		if err != nil {
			return fmt.Errorf("name the transaction's account: %w", err)
		}
		return work(ctx, queries.New(tx))
	})
	if err != nil {
		return fmt.Errorf("%s, account %s: %w", purpose, accountID, err)
	}
	return nil
}

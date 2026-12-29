package store

import (
	"context"
	"database/sql"
	"fmt"
	"time"
)

// ReplaceContacts makes these the phone's contacts, copied at the time given.
func (s *Store) ReplaceContacts(ctx context.Context, contacts []Contact, copyTime time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, "DELETE FROM contact"); err != nil {
			return fmt.Errorf("clear the contacts: %w", err)
		}
		for _, c := range contacts {
			_, err := tx.ExecContext(ctx, "INSERT OR IGNORE INTO contact (id, number, name, formatted_number) VALUES (?, ?, ?, ?)",
				c.ID, c.Number, c.Name, c.FormattedNumber)
			if err != nil {
				return fmt.Errorf("write a contact: %w", err)
			}
		}
		if _, err := tx.ExecContext(ctx, "UPDATE phone SET contacts_time_us = ?", copyTime.UnixMicro()); err != nil {
			return fmt.Errorf("write when the contacts were copied: %w", err)
		}
		return nil
	})
}

// ListContacts answers the first contacts, by name, whose name or number holds the text. An empty text matches all.
func (s *Store) ListContacts(ctx context.Context, text string, limit int) ([]Contact, error) {
	var contacts []Contact
	err := s.read(ctx, func(tx *sql.Tx) error {
		pattern := containsPattern(text)
		rows, err := tx.QueryContext(ctx, `SELECT id, name, number, formatted_number FROM contact
			WHERE name LIKE ? ESCAPE '\' OR number LIKE ? ESCAPE '\' OR formatted_number LIKE ? ESCAPE '\'
			ORDER BY name COLLATE NOCASE, number LIMIT ?`, pattern, pattern, pattern, limit)
		if err != nil {
			return fmt.Errorf("query contacts: %w", err)
		}
		contacts, err = collect(rows, func(rows *sql.Rows) (Contact, error) {
			var c Contact
			err := rows.Scan(&c.ID, &c.Name, &c.Number, &c.FormattedNumber)
			return c, err
		})
		return err
	})
	if err != nil {
		return nil, fmt.Errorf("list contacts: %w", err)
	}
	return contacts, nil
}

// ContactsTime answers when the contacts were last copied, or the zero time if they never were.
func (s *Store) ContactsTime(ctx context.Context) (time.Time, error) {
	var contactsTimeUS int64
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRowContext(ctx, "SELECT contacts_time_us FROM phone").Scan(&contactsTimeUS)
	})
	if err != nil {
		return time.Time{}, fmt.Errorf("read when the contacts were copied: %w", err)
	}
	if contactsTimeUS == 0 {
		return time.Time{}, nil
	}
	return time.UnixMicro(contactsTimeUS), nil
}

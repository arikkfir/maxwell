package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// AttachmentPath is where an attachment's file belongs, fetched or not. It is empty for one the phone hasn't uploaded.
func (s *Store) AttachmentPath(attachment Attachment) string {
	mediaID := attachment.MediaID
	if mediaID == "" {
		mediaID = attachment.ThumbnailID
	}
	if mediaID == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(mediaID))
	// macOS opens a file by its extension.
	extension := filepath.Ext(filepath.Base(attachment.Name))
	if extension == "" {
		_, subtype, _ := strings.Cut(attachment.MediaType, "/")
		extension = "." + filepath.Base(subtype)
	}
	return filepath.Join(s.attachmentDirectoryPath, hex.EncodeToString(sum[:16])+extension)
}

// SaveAttachmentFile writes an attachment's file, whole or not at all, and answers its path.
func (s *Store) SaveAttachmentFile(attachment Attachment, content []byte) (string, error) {
	path := s.AttachmentPath(attachment)
	if path == "" {
		return "", fmt.Errorf("attachment %q has no media: %w", attachment.PartID, ErrNotFound)
	}
	file, err := os.CreateTemp(s.attachmentDirectoryPath, "partial-*")
	if err != nil {
		return "", fmt.Errorf("make a file for an attachment: %w", err)
	}
	_, err = file.Write(content)
	if err = errors.Join(err, file.Close()); err == nil {
		err = os.Rename(file.Name(), path)
	}
	if err != nil {
		return "", errors.Join(fmt.Errorf("write an attachment: %w", err), os.Remove(file.Name()))
	}
	return path, nil
}

// queryAttachments reads the attachments of the messages that match, by the messages' row numbers.
func queryAttachments(ctx context.Context, tx *sql.Tx, where string, arguments ...any) (map[int64][]Attachment, error) {
	rows, err := tx.QueryContext(ctx, `SELECT message_row_number, part_id, name, media_type, byte_count, width, height,
			media_id, media_key, thumbnail_id, thumbnail_key
		FROM attachment JOIN message ON message.row_number = message_row_number
		WHERE `+where+` ORDER BY message_row_number, position`, arguments...)
	if err != nil {
		return nil, fmt.Errorf("query attachments: %w", err)
	}
	type attachmentRow struct {
		messageRowNumber int64
		attachment       Attachment
	}
	attachmentRows, err := collect(rows, func(rows *sql.Rows) (attachmentRow, error) {
		var row attachmentRow
		a := &row.attachment
		err := rows.Scan(&row.messageRowNumber, &a.PartID, &a.Name, &a.MediaType, &a.ByteCount, &a.Width, &a.Height,
			&a.MediaID, &a.MediaKey, &a.ThumbnailID, &a.ThumbnailKey)
		a.IsUploaded = a.MediaID != ""
		return row, err
	})
	if err != nil {
		return nil, fmt.Errorf("read attachments: %w", err)
	}
	attachments := map[int64][]Attachment{}
	for _, row := range attachmentRows {
		attachments[row.messageRowNumber] = append(attachments[row.messageRowNumber], row.attachment)
	}
	return attachments, nil
}

func saveAttachments(ctx context.Context, tx *sql.Tx, messageRowNumber int64, attachments []Attachment) error {
	if _, err := tx.ExecContext(ctx, "DELETE FROM attachment WHERE message_row_number = ?", messageRowNumber); err != nil {
		return fmt.Errorf("clear the attachments: %w", err)
	}
	for position, a := range attachments {
		_, err := tx.ExecContext(ctx, `INSERT INTO attachment (message_row_number, position, part_id, name, media_type,
				byte_count, width, height, media_id, media_key, thumbnail_id, thumbnail_key)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			messageRowNumber, position, a.PartID, a.Name, a.MediaType, a.ByteCount, a.Width, a.Height,
			a.MediaID, nonNil(a.MediaKey), a.ThumbnailID, nonNil(a.ThumbnailKey))
		if err != nil {
			return fmt.Errorf("write attachment %d: %w", position, err)
		}
	}
	return nil
}

// nonNil keeps an absent key an empty one, since the driver writes nil as NULL.
func nonNil(bytes []byte) []byte {
	if bytes == nil {
		return []byte{}
	}
	return bytes
}

// removeAttachmentFiles deletes the files of attachments whose messages are gone. Most were never fetched.
func (s *Store) removeAttachmentFiles(attachments []Attachment) error {
	var errs []error
	for _, attachment := range attachments {
		path := s.AttachmentPath(attachment)
		if path == "" {
			continue
		}
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			errs = append(errs, fmt.Errorf("delete an attachment: %w", err))
		}
	}
	return errors.Join(errs...)
}

func (s *Store) removeAllAttachmentFiles() error {
	if err := os.RemoveAll(s.attachmentDirectoryPath); err != nil {
		return fmt.Errorf("delete the attachments: %w", err)
	}
	if err := os.Mkdir(s.attachmentDirectoryPath, 0o700); err != nil {
		return fmt.Errorf("make the attachments' directory: %w", err)
	}
	return nil
}

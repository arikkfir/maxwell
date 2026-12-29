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
	"slices"
	"strings"
)

// AttachmentPath is where an attachment's file belongs, fetched or not. It is empty for one the phone hasn't uploaded.
func (s *Store) AttachmentPath(attachment Attachment) string {
	names := attachment.fileNames()
	if len(names) == 0 {
		return ""
	}
	return filepath.Join(s.attachmentDirectoryPath, names[0])
}

// fileNames names the files an attachment may have: the whole one, and the thumbnail that was fetched before it.
func (a Attachment) fileNames() []string {
	// macOS opens a file by its extension.
	extension := filepath.Ext(filepath.Base(a.Name))
	if extension == "" {
		_, subtype, _ := strings.Cut(a.MediaType, "/")
		extension = "." + filepath.Base(subtype)
	}
	var names []string
	for _, mediaID := range []string{a.MediaID, a.ThumbnailID} {
		if mediaID == "" {
			continue
		}
		sum := sha256.Sum256([]byte(mediaID))
		names = append(names, hex.EncodeToString(sum[:16])+extension)
	}
	return names
}

// SaveAttachmentFile writes the file of a message's attachment, whole or not at all, and answers its path. It answers
// ErrNotFound for a message that was deleted meanwhile, whose files are gone too.
func (s *Store) SaveAttachmentFile(ctx context.Context, messageID string, attachment Attachment, content []byte) (string, error) {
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
		err = s.write(ctx, func(tx *sql.Tx) error { return placeAttachmentFile(ctx, tx, messageID, file.Name(), path) })
	}
	if err != nil {
		return "", errors.Join(fmt.Errorf("write an attachment: %w", err), os.Remove(file.Name()))
	}
	return path, nil
}

// placeAttachmentFile gives a file its name while no other transaction can delete its message.
func placeAttachmentFile(ctx context.Context, tx *sql.Tx, messageID, writtenPath, path string) error {
	var isHeld bool
	if err := tx.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM message WHERE id = ?)", messageID).Scan(&isHeld); err != nil {
		return fmt.Errorf("look for message %s: %w", messageID, err)
	}
	if !isHeld {
		return fmt.Errorf("message %s: %w", messageID, ErrNotFound)
	}
	return os.Rename(writtenPath, path)
}

// queryAttachmentFileNames names the files that the attachments of the messages that match may have.
func queryAttachmentFileNames(ctx context.Context, tx *sql.Tx, where string, arguments ...any) ([]string, error) {
	attachments, err := queryAttachments(ctx, tx, where, arguments...)
	if err != nil {
		return nil, err
	}
	var names []string
	for _, ofMessage := range attachments {
		for _, attachment := range ofMessage {
			names = append(names, attachment.fileNames()...)
		}
	}
	return names, nil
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

// saveAttachments writes a message's attachments over those it had, and names the files that none of them has any more.
func saveAttachments(
	ctx context.Context, tx *sql.Tx, messageRowNumber int64, attachments []Attachment,
) (unusedFileNames []string, err error) {
	unusedFileNames, err = queryAttachmentFileNames(ctx, tx, "message_row_number = ?", messageRowNumber)
	if err != nil {
		return nil, err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM attachment WHERE message_row_number = ?", messageRowNumber); err != nil {
		return nil, fmt.Errorf("clear the attachments: %w", err)
	}
	for position, a := range attachments {
		_, err := tx.ExecContext(ctx, `INSERT INTO attachment (message_row_number, position, part_id, name, media_type,
				byte_count, width, height, media_id, media_key, thumbnail_id, thumbnail_key)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			messageRowNumber, position, a.PartID, a.Name, a.MediaType, a.ByteCount, a.Width, a.Height,
			a.MediaID, nonNil(a.MediaKey), a.ThumbnailID, nonNil(a.ThumbnailKey))
		if err != nil {
			return nil, fmt.Errorf("write attachment %d: %w", position, err)
		}
		unusedFileNames = slices.DeleteFunc(unusedFileNames, func(name string) bool { return slices.Contains(a.fileNames(), name) })
	}
	return unusedFileNames, nil
}

// nonNil keeps an absent key an empty one, since the driver writes nil as NULL.
func nonNil(bytes []byte) []byte {
	if bytes == nil {
		return []byte{}
	}
	return bytes
}

// removeAttachmentFiles deletes the files that no attachment has any more. Most were never fetched.
func (s *Store) removeAttachmentFiles(names []string) error {
	var errs []error
	for _, name := range names {
		if err := os.Remove(filepath.Join(s.attachmentDirectoryPath, name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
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

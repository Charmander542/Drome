package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"time"
)

// booksConfig points at the folder Navidrome serves as its "Audiobooks"
// library: one folder per book holding the audiobook files and/or the EPUB
// (as a sidecar, like .lrc lyrics). Book search uses public catalogues.
type booksConfig struct {
	Dir string // library root inside this container (/audiobooks)
	// Incoming is a hidden staging subfolder other tools may use; the shelf
	// scan skips it.
	Incoming       string
	HardcoverToken string
	GoogleBooksKey string
	Language       string // preferred book language (ISO 639-1), "" = any
}

func booksConfigFromEnv() booksConfig {
	return booksConfig{
		Dir:            envOr("DROME_BOOKS_DIR", ""),
		Incoming:       envOr("DROME_BOOKS_INCOMING", ".incoming"),
		HardcoverToken: strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(os.Getenv("DROME_HARDCOVER_TOKEN")), "Bearer ")),
		GoogleBooksKey: os.Getenv("DROME_GOOGLE_BOOKS_API_KEY"),
		Language:       strings.ToLower(envOr("DROME_BOOKS_LANGUAGE", "en")),
	}
}

func envBool(key string, fallback bool) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(key))) {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	}
	return fallback
}

func (c booksConfig) enabled() bool {
	if c.Dir == "" {
		return false
	}
	st, err := os.Stat(c.Dir)
	return err == nil && st.IsDir()
}

// Book wish states. A wish turns inLibrary once a matching book is in the
// folder, and is dropped a week after that.
const (
	bookWishWanted    = "wanted"
	bookWishInLibrary = "inLibrary"
	bookWishKeepFor   = 7 * 24 * time.Hour
)

type bookWish struct {
	ID          int64     `json:"id"`
	Owner       string    `json:"owner"`
	Kind        string    `json:"kind"` // audiobook | ebook
	Book        bookMeta  `json:"book"`
	Status      string    `json:"status"`
	CreatedAt   time.Time `json:"createdAt"`
	InLibraryAt time.Time `json:"-"`
}

var errBookWishNotFound = errors.New("book wish not found")

func (s *wishlistStore) migrateBooks() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS book_wishes (
	id            INTEGER PRIMARY KEY AUTOINCREMENT,
	owner         TEXT NOT NULL,
	kind          TEXT NOT NULL,
	book_key      TEXT NOT NULL,
	book_json     TEXT NOT NULL,
	created_at    TEXT NOT NULL,
	in_library_at TEXT NOT NULL DEFAULT '',
	UNIQUE (owner, kind, book_key)
);`)
	return err
}

// bookWishKey identifies a book across catalogues well enough to stop the
// same wish being added twice.
func bookWishKey(b bookMeta) string {
	author := ""
	if len(b.Authors) > 0 {
		author = b.Authors[0]
	}
	return foldText(b.Title) + "|" + foldText(author)
}

// addBookWish stores a wish, or returns the existing one for the same book.
func (s *wishlistStore) addBookWish(owner, kind string, b bookMeta, now time.Time) (*bookWish, bool, error) {
	raw, err := json.Marshal(b)
	if err != nil {
		return nil, false, err
	}
	key := bookWishKey(b)
	if existing, err := s.findBookWish(owner, kind, key); err == nil {
		return existing, true, nil
	} else if !errors.Is(err, errBookWishNotFound) {
		return nil, false, err
	}
	res, err := s.db.Exec(`INSERT INTO book_wishes (owner, kind, book_key, book_json, created_at) VALUES (?, ?, ?, ?, ?)`,
		strings.ToLower(owner), kind, key, string(raw), now.UTC().Format(time.RFC3339))
	if err != nil {
		return nil, false, err
	}
	id, _ := res.LastInsertId()
	return &bookWish{ID: id, Owner: strings.ToLower(owner), Kind: kind, Book: b, Status: bookWishWanted, CreatedAt: now.UTC()}, false, nil
}

const bookWishCols = `id, owner, kind, book_json, created_at, in_library_at`

func scanBookWish(row interface{ Scan(...any) error }) (*bookWish, error) {
	var w bookWish
	var raw, created, inLib string
	if err := row.Scan(&w.ID, &w.Owner, &w.Kind, &raw, &created, &inLib); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, errBookWishNotFound
		}
		return nil, err
	}
	_ = json.Unmarshal([]byte(raw), &w.Book)
	w.CreatedAt, _ = time.Parse(time.RFC3339, created)
	w.Status = bookWishWanted
	if inLib != "" {
		w.InLibraryAt, _ = time.Parse(time.RFC3339, inLib)
		w.Status = bookWishInLibrary
	}
	return &w, nil
}

func (s *wishlistStore) findBookWish(owner, kind, key string) (*bookWish, error) {
	return scanBookWish(s.db.QueryRow(`SELECT `+bookWishCols+` FROM book_wishes WHERE owner = ? AND kind = ? AND book_key = ?`,
		strings.ToLower(owner), kind, key))
}

func (s *wishlistStore) bookWish(id int64) (*bookWish, error) {
	return scanBookWish(s.db.QueryRow(`SELECT `+bookWishCols+` FROM book_wishes WHERE id = ?`, id))
}

// bookWishes lists one owner's wishes, or everyone's when owner is "".
func (s *wishlistStore) bookWishes(owner string) ([]bookWish, error) {
	q := `SELECT ` + bookWishCols + ` FROM book_wishes`
	var args []any
	if owner != "" {
		q += ` WHERE owner = ?`
		args = append(args, strings.ToLower(owner))
	}
	q += ` ORDER BY id DESC`
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []bookWish
	for rows.Next() {
		w, err := scanBookWish(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *w)
	}
	return out, rows.Err()
}

func (s *wishlistStore) markBookWishInLibrary(id int64, now time.Time) error {
	_, err := s.db.Exec(`UPDATE book_wishes SET in_library_at = ? WHERE id = ? AND in_library_at = ''`,
		now.UTC().Format(time.RFC3339), id)
	return err
}

func (s *wishlistStore) deleteBookWish(id int64) error {
	_, err := s.db.Exec(`DELETE FROM book_wishes WHERE id = ?`, id)
	return err
}

// pruneBookWishes drops wishes that have been in the library for a week.
func (s *wishlistStore) pruneBookWishes(now time.Time) error {
	_, err := s.db.Exec(`DELETE FROM book_wishes WHERE in_library_at != '' AND in_library_at < ?`,
		now.Add(-bookWishKeepFor).UTC().Format(time.RFC3339))
	return err
}

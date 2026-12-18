package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// booksConfig wires book search + download. The library folder is the one
// Navidrome serves as its "Audiobooks" library: one folder per book holding
// the audiobook files and/or the EPUB (as a sidecar, like .lrc lyrics).
type booksConfig struct {
	Dir      string // library root inside this container (/audiobooks)
	HostDir  string // same folder as qBittorrent (on the host) sees it
	Incoming string // staging subfolder under Dir/HostDir (hidden from Navidrome)

	QbitURL      string
	QbitUser     string
	QbitPass     string
	QbitCategory string
	QbitSearch   bool // use qBittorrent's installed search plugins as a source

	ProwlarrURL    string
	ProwlarrKey    string
	JackettURL     string
	JackettKey     string
	TorznabFeeds   []torznabFeed
	HardcoverToken string
	GoogleBooksKey string
	Language       string // preferred book language (ISO 639-1), "" = any
}

type torznabFeed struct {
	Name, URL, Key string
}

func booksConfigFromEnv() booksConfig {
	cfg := booksConfig{
		Dir:            envOr("DROME_BOOKS_DIR", ""),
		HostDir:        envOr("DROME_BOOKS_HOST_DIR", ""),
		Incoming:       envOr("DROME_BOOKS_INCOMING", ".incoming"),
		QbitURL:        envOr("DROME_QBIT_URL", "http://host.docker.internal:8080"),
		QbitUser:       os.Getenv("DROME_QBIT_USER"),
		QbitPass:       os.Getenv("DROME_QBIT_PASS"),
		QbitCategory:   envOr("DROME_QBIT_CATEGORY", "drome-books"),
		QbitSearch:     envBool("DROME_BOOKS_QBIT_SEARCH", true),
		ProwlarrURL:    strings.TrimRight(os.Getenv("DROME_PROWLARR_URL"), "/"),
		ProwlarrKey:    os.Getenv("DROME_PROWLARR_API_KEY"),
		JackettURL:     strings.TrimRight(os.Getenv("DROME_JACKETT_URL"), "/"),
		JackettKey:     os.Getenv("DROME_JACKETT_API_KEY"),
		HardcoverToken: strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(os.Getenv("DROME_HARDCOVER_TOKEN")), "Bearer ")),
		GoogleBooksKey: os.Getenv("DROME_GOOGLE_BOOKS_API_KEY"),
		Language:       strings.ToLower(envOr("DROME_BOOKS_LANGUAGE", "en")),
	}
	if cfg.HostDir == "" {
		cfg.HostDir = cfg.Dir
	}
	// DROME_TORZNAB_FEEDS="Name|https://host/api|apikey;Other|https://…|key"
	for _, part := range strings.Split(os.Getenv("DROME_TORZNAB_FEEDS"), ";") {
		f := strings.Split(strings.TrimSpace(part), "|")
		if len(f) < 2 || strings.TrimSpace(f[1]) == "" {
			continue
		}
		feed := torznabFeed{Name: strings.TrimSpace(f[0]), URL: strings.TrimRight(strings.TrimSpace(f[1]), "/")}
		if len(f) > 2 {
			feed.Key = strings.TrimSpace(f[2])
		}
		if feed.Name == "" {
			feed.Name = "Torznab"
		}
		cfg.TorznabFeeds = append(cfg.TorznabFeeds, feed)
	}
	return cfg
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

func (c booksConfig) incomingDir() string     { return filepath.Join(c.Dir, c.Incoming) }
func (c booksConfig) incomingHostDir() string { return filepath.Join(c.HostDir, c.Incoming) }

// --- persistence -----------------------------------------------------------

const (
	bookJobQueued      = "queued"
	bookJobDownloading = "downloading"
	bookJobImporting   = "importing"
	bookJobDone        = "done"
	bookJobFailed      = "failed"
)

type bookJob struct {
	ID        int64       `json:"id"`
	Owner     string      `json:"owner"`
	Kind      string      `json:"kind"` // audiobook | ebook
	Status    string      `json:"status"`
	Error     string      `json:"error,omitempty"`
	Progress  float64     `json:"progress"`
	Speed     int64       `json:"speed"` // bytes/s
	ETA       int64       `json:"eta"`   // seconds, -1 unknown
	Book      bookMeta    `json:"book"`
	Release   bookRelease `json:"release"`
	InfoHash  string      `json:"-"`
	Link      string      `json:"-"` // magnet/.torrent URL (may carry indexer API keys)
	Dest      string      `json:"dest,omitempty"`
	CreatedAt string      `json:"createdAt"`
	UpdatedAt string      `json:"updatedAt"`
}

func (s *wishlistStore) migrateBooks() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS book_jobs (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	owner      TEXT NOT NULL,
	kind       TEXT NOT NULL,
	status     TEXT NOT NULL,
	error      TEXT NOT NULL DEFAULT '',
	progress   REAL NOT NULL DEFAULT 0,
	book_json  TEXT NOT NULL,
	release_json TEXT NOT NULL,
	link       TEXT NOT NULL,
	info_hash  TEXT NOT NULL DEFAULT '',
	dest       TEXT NOT NULL DEFAULT '',
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS book_jobs_status_idx ON book_jobs(status);`)
	if err != nil {
		return err
	}
	if _, err := s.db.Exec(`ALTER TABLE book_jobs ADD COLUMN remote_wish_id INTEGER NOT NULL DEFAULT 0`); err != nil &&
		!strings.Contains(err.Error(), "duplicate column") {
		return err
	}
	return nil
}

const bookJobCols = `id, owner, kind, status, error, progress, book_json, release_json, link, info_hash, dest, created_at, updated_at`

func scanBookJob(row interface{ Scan(...any) error }) (bookJob, error) {
	var j bookJob
	var bookJSON, relJSON string
	err := row.Scan(&j.ID, &j.Owner, &j.Kind, &j.Status, &j.Error, &j.Progress, &bookJSON, &relJSON, &j.Link, &j.InfoHash, &j.Dest, &j.CreatedAt, &j.UpdatedAt)
	if err != nil {
		return j, err
	}
	_ = json.Unmarshal([]byte(bookJSON), &j.Book)
	_ = json.Unmarshal([]byte(relJSON), &j.Release)
	j.ETA = -1
	return j, nil
}

func (s *wishlistStore) insertBookJob(j *bookJob) error {
	now := time.Now().UTC().Format(time.RFC3339)
	bookJSON, _ := json.Marshal(j.Book)
	relJSON, _ := json.Marshal(j.Release)
	res, err := s.db.Exec(`INSERT INTO book_jobs (owner, kind, status, book_json, release_json, link, info_hash, created_at, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`, j.Owner, j.Kind, bookJobQueued, string(bookJSON), string(relJSON), j.Link, j.InfoHash, now, now)
	if err != nil {
		return err
	}
	j.ID, _ = res.LastInsertId()
	j.Status = bookJobQueued
	j.CreatedAt, j.UpdatedAt = now, now
	return nil
}

func (s *wishlistStore) bookJob(id int64) (bookJob, error) {
	return scanBookJob(s.db.QueryRow(`SELECT `+bookJobCols+` FROM book_jobs WHERE id = ?`, id))
}

func (s *wishlistStore) bookJobs(where string, args ...any) ([]bookJob, error) {
	q := `SELECT ` + bookJobCols + ` FROM book_jobs`
	if where != "" {
		q += " WHERE " + where
	}
	q += " ORDER BY id DESC LIMIT 200"
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []bookJob
	for rows.Next() {
		j, err := scanBookJob(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, j)
	}
	return out, rows.Err()
}

func (s *wishlistStore) updateBookJob(id int64, fields map[string]any) error {
	if len(fields) == 0 {
		return nil
	}
	var sets []string
	var args []any
	for k, v := range fields {
		sets = append(sets, k+" = ?")
		args = append(args, v)
	}
	sets = append(sets, "updated_at = ?")
	args = append(args, time.Now().UTC().Format(time.RFC3339), id)
	res, err := s.db.Exec(`UPDATE book_jobs SET `+strings.Join(sets, ", ")+` WHERE id = ?`, args...)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return sql.ErrNoRows
	}
	return nil
}

func (s *wishlistStore) deleteBookJob(id int64) error {
	_, err := s.db.Exec(`DELETE FROM book_jobs WHERE id = ?`, id)
	return err
}

var errBookJobNotFound = errors.New("download not found")

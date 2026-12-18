package main

import (
	"database/sql"
	"fmt"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

type entry struct {
	ID             int64     `json:"id"`
	Owner          string    `json:"owner"`
	Kind           string    `json:"kind"` // "track", "album", or "playlist"
	SpotifyID      string    `json:"spotifyId"`
	SpotifyURL     string    `json:"spotifyUrl"`
	Title          string    `json:"title"`
	Artist         string    `json:"artist"`
	AlbumArtist    string    `json:"albumArtist,omitempty"` // primary only — for Navidrome album grouping
	Album          string    `json:"album"`
	UPC            string    `json:"upc,omitempty"`
	ISRC           string    `json:"isrc,omitempty"`           // recording identity (same audio across albums)
	SpotifyAlbumID string    `json:"spotifyAlbumId,omitempty"` // release identity
	CoverURL       string    `json:"coverUrl"`
	Acquired       bool      `json:"acquired"`
	Status         string    `json:"status,omitempty"` // queued|downloading|done|failed|skipped
	StatusMsg      string    `json:"statusMessage,omitempty"`
	Attempts       int       `json:"attempts,omitempty"`
	NextRetry      time.Time `json:"nextRetryAt,omitempty"`
	// TransientAttempts counts verification/timeout/network failures, which
	// auto-retry without burning Attempts. Reset on manual retry.
	TransientAttempts int `json:"transientAttempts,omitempty"`
	CreatedAt      time.Time `json:"createdAt"`
	// SourcePlaylistID/Name tag tracks imported from a Spotify playlist.
	SourcePlaylistID   string `json:"sourcePlaylistId,omitempty"`
	SourcePlaylistName string `json:"sourcePlaylistName,omitempty"`
	// SharedWith lists usernames this entry is explicitly shared with
	// (populated for entries the requester owns).
	SharedWith []string `json:"sharedWith,omitempty"`
	// SharedBy is set when the entry belongs to someone else and is visible
	// to the requester through a share.
	SharedBy string `json:"sharedBy,omitempty"`
}

type wishlistStore struct {
	db *sql.DB
}

func openStore(path string) (*wishlistStore, error) {
	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)", path)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	// modernc.org/sqlite is safest with a single writer connection.
	db.SetMaxOpenConns(1)

	schema := `
CREATE TABLE IF NOT EXISTS entries (
	id          INTEGER PRIMARY KEY AUTOINCREMENT,
	owner       TEXT NOT NULL,
	kind        TEXT NOT NULL,
	spotify_id  TEXT NOT NULL,
	spotify_url TEXT NOT NULL,
	title       TEXT NOT NULL,
	artist      TEXT NOT NULL DEFAULT '',
	album       TEXT NOT NULL DEFAULT '',
	cover_url   TEXT NOT NULL DEFAULT '',
	acquired    INTEGER NOT NULL DEFAULT 0,
	status      TEXT NOT NULL DEFAULT '',
	status_msg  TEXT NOT NULL DEFAULT '',
	created_at  TEXT NOT NULL,
	UNIQUE (owner, kind, spotify_id)
);
CREATE TABLE IF NOT EXISTS entry_shares (
	entry_id INTEGER NOT NULL REFERENCES entries(id) ON DELETE CASCADE,
	username TEXT NOT NULL,
	PRIMARY KEY (entry_id, username)
);
CREATE TABLE IF NOT EXISTS list_shares (
	owner    TEXT NOT NULL,
	username TEXT NOT NULL,
	PRIMARY KEY (owner, username)
);
CREATE INDEX IF NOT EXISTS entries_status_idx ON entries(status, id);`
	if _, err := db.Exec(schema); err != nil {
		db.Close()
		return nil, err
	}
	// Migrate DBs created before status / source-playlist / retry / identity columns existed.
	for _, stmt := range []string{
		`ALTER TABLE entries ADD COLUMN status TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN status_msg TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN source_playlist_id TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN source_playlist_name TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE entries ADD COLUMN next_retry_at TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN album_artist TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN upc TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN isrc TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN spotify_album_id TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE entries ADD COLUMN transient_attempts INTEGER NOT NULL DEFAULT 0`,
	} {
		if _, err := db.Exec(stmt); err != nil && !strings.Contains(err.Error(), "duplicate column") {
			db.Close()
			return nil, err
		}
	}
	if _, err := db.Exec(`
CREATE TABLE IF NOT EXISTS track_shares (
	token       TEXT PRIMARY KEY,
	song_id     TEXT NOT NULL,
	title       TEXT NOT NULL,
	artist      TEXT NOT NULL DEFAULT '',
	album       TEXT NOT NULL DEFAULT '',
	accent      TEXT NOT NULL DEFAULT '',
	cover       BLOB,
	cover_type  TEXT NOT NULL DEFAULT 'image/jpeg',
	created_at  TEXT NOT NULL,
	UNIQUE (song_id)
);
`); err != nil {
		db.Close()
		return nil, err
	}
	if _, err := db.Exec(linkSharesSchema); err != nil {
		db.Close()
		return nil, err
	}
	if _, err := db.Exec(`
CREATE TABLE IF NOT EXISTS playlist_mirrors (
	owner         TEXT NOT NULL,
	spotify_id    TEXT NOT NULL,
	navidrome_id  TEXT NOT NULL,
	name          TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (owner, spotify_id)
);
`); err != nil {
		db.Close()
		return nil, err
	}
	store := &wishlistStore{db: db}
	if err := store.migrateConnect(); err != nil {
		db.Close()
		return nil, err
	}
	if err := store.migrateMixes(); err != nil {
		db.Close()
		return nil, err
	}
	if err := store.migrateDiscoverInbox(); err != nil {
		db.Close()
		return nil, err
	}
	if err := store.migrateProfiles(); err != nil {
		db.Close()
		return nil, err
	}
	if err := store.migrateHandoffs(); err != nil {
		db.Close()
		return nil, err
	}
	// Housemates (shared plays) was removed; drop what it stored.
	if _, err := db.Exec(`DROP TABLE IF EXISTS shared_plays; DROP TABLE IF EXISTS shared_plays_hidden`); err != nil {
		db.Close()
		return nil, err
	}
	if err := store.migrateBooks(); err != nil {
		db.Close()
		return nil, err
	}
	if err := store.migrateArrivals(); err != nil {
		db.Close()
		return nil, err
	}
	return store, nil
}

func (s *wishlistStore) Close() error { return s.db.Close() }

// findActiveByTitleArtist returns an existing non-acquired wishlist row with the
// same owner/kind/title/artist (case-insensitive). Used to stop duplicate
// Spotify album/track adds when the Spotify ID differs (deluxe/region).
// When album is non-empty, only matches rows on the same album so a compilation
// add is not swallowed by an active main-album wishlist row.
func (s *wishlistStore) findActiveByTitleArtist(owner, kind, title, artist string) (*entry, error) {
	return s.findActiveByTitleArtistAlbum(owner, kind, title, artist, "")
}

func (s *wishlistStore) findActiveByTitleArtistAlbum(owner, kind, title, artist, album string) (*entry, error) {
	q := `
		SELECT id, owner, kind, spotify_id, spotify_url, title, artist, album, cover_url,
		       acquired, status, status_msg, attempts, next_retry_at,
		       source_playlist_id, source_playlist_name, created_at,
		       album_artist, upc, isrc, spotify_album_id, transient_attempts
		FROM entries
		WHERE owner = ? AND kind = ?
		  AND lower(trim(title)) = lower(trim(?))
		  AND lower(trim(artist)) = lower(trim(?))
		  AND acquired = 0
		  AND status NOT IN ('done')`
	args := []any{owner, kind, title, artist}
	if strings.TrimSpace(album) != "" {
		q += ` AND lower(trim(album)) = lower(trim(?))`
		args = append(args, album)
	}
	q += ` ORDER BY id DESC LIMIT 1`
	row := s.db.QueryRow(q, args...)
	var e entry
	var acquired int
	var createdAt, nextRetry string
	if err := row.Scan(&e.ID, &e.Owner, &e.Kind, &e.SpotifyID, &e.SpotifyURL,
		&e.Title, &e.Artist, &e.Album, &e.CoverURL, &acquired, &e.Status, &e.StatusMsg,
		&e.Attempts, &nextRetry, &e.SourcePlaylistID, &e.SourcePlaylistName, &createdAt,
		&e.AlbumArtist, &e.UPC, &e.ISRC, &e.SpotifyAlbumID, &e.TransientAttempts); err != nil {
		if err == sql.ErrNoRows {
			return nil, nil
		}
		return nil, err
	}
	e.Acquired = acquired != 0
	e.CreatedAt, _ = time.Parse(time.RFC3339, createdAt)
	if nextRetry != "" {
		e.NextRetry, _ = time.Parse(time.RFC3339, nextRetry)
	}
	return &e, nil
}

func (s *wishlistStore) insert(e *entry) error {
	if e.Status == "" {
		e.Status = statusQueued
	}
	res, err := s.db.Exec(`
		INSERT INTO entries (owner, kind, spotify_id, spotify_url, title, artist, album, cover_url, status, status_msg, source_playlist_id, source_playlist_name, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (owner, kind, spotify_id) DO UPDATE SET
			title = excluded.title, artist = excluded.artist,
			album = excluded.album, cover_url = excluded.cover_url,
			source_playlist_id = CASE
				WHEN excluded.source_playlist_id != '' THEN excluded.source_playlist_id
				ELSE entries.source_playlist_id
			END,
			source_playlist_name = CASE
				WHEN excluded.source_playlist_name != '' THEN excluded.source_playlist_name
				ELSE entries.source_playlist_name
			END,
			status = CASE
				WHEN entries.acquired = 1 OR entries.status IN ('done', 'downloading') THEN entries.status
				ELSE excluded.status
			END,
			status_msg = CASE
				WHEN entries.acquired = 1 OR entries.status IN ('done', 'downloading') THEN entries.status_msg
				ELSE excluded.status_msg
			END`,
		e.Owner, e.Kind, e.SpotifyID, e.SpotifyURL, e.Title, e.Artist, e.Album, e.CoverURL,
		e.Status, e.StatusMsg, e.SourcePlaylistID, e.SourcePlaylistName, e.CreatedAt.UTC().Format(time.RFC3339))
	if err != nil {
		return err
	}
	if id, err := res.LastInsertId(); err == nil && id > 0 {
		e.ID = id
	}
	// On upsert LastInsertId can be unreliable; fetch the definitive row id.
	var acquired int
	err = s.db.QueryRow(
		`SELECT id, acquired, status, status_msg, source_playlist_id, source_playlist_name FROM entries WHERE owner = ? AND kind = ? AND spotify_id = ?`,
		e.Owner, e.Kind, e.SpotifyID).Scan(&e.ID, &acquired, &e.Status, &e.StatusMsg, &e.SourcePlaylistID, &e.SourcePlaylistName)
	if err != nil {
		return err
	}
	e.Acquired = acquired != 0
	return nil
}

// listFor returns everything visible to user: their own entries, entries
// individually shared with them, and all entries of owners who shared their
// whole list with them.
func (s *wishlistStore) listFor(user string) ([]entry, error) {
	rows, err := s.db.Query(`
		SELECT DISTINCT e.id, e.owner, e.kind, e.spotify_id, e.spotify_url,
		       e.title, e.artist, e.album, e.cover_url, e.acquired, e.status, e.status_msg,
		       e.attempts, e.next_retry_at,
		       e.source_playlist_id, e.source_playlist_name, e.created_at, e.transient_attempts
		FROM entries e
		LEFT JOIN entry_shares es ON es.entry_id = e.id
		LEFT JOIN list_shares ls ON ls.owner = e.owner
		WHERE (e.owner = ? OR es.username = ? OR ls.username = ?)
		  AND e.acquired = 0
		  AND e.status NOT IN ('done')
		ORDER BY e.created_at DESC, e.id DESC`,
		user, user, user)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var entries []entry
	for rows.Next() {
		var e entry
		var acquired int
		var createdAt, nextRetry string
		if err := rows.Scan(&e.ID, &e.Owner, &e.Kind, &e.SpotifyID, &e.SpotifyURL,
			&e.Title, &e.Artist, &e.Album, &e.CoverURL, &acquired, &e.Status, &e.StatusMsg,
			&e.Attempts, &nextRetry, &e.SourcePlaylistID, &e.SourcePlaylistName, &createdAt, &e.TransientAttempts); err != nil {
			return nil, err
		}
		e.Acquired = acquired != 0
		e.CreatedAt, _ = time.Parse(time.RFC3339, createdAt)
		if nextRetry != "" {
			e.NextRetry, _ = time.Parse(time.RFC3339, nextRetry)
		}
		if e.Owner != user {
			e.SharedBy = e.Owner
		}
		entries = append(entries, e)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	// Close before the next query — MaxOpenConns(1) deadlocks if Rows stays open.
	if err := rows.Close(); err != nil {
		return nil, err
	}

	// Attach explicit share lists to the requester's own entries.
	shareRows, err := s.db.Query(`
		SELECT es.entry_id, es.username FROM entry_shares es
		JOIN entries e ON e.id = es.entry_id WHERE e.owner = ?`, user)
	if err != nil {
		return nil, err
	}
	defer shareRows.Close()
	sharesByEntry := map[int64][]string{}
	for shareRows.Next() {
		var id int64
		var name string
		if err := shareRows.Scan(&id, &name); err != nil {
			return nil, err
		}
		sharesByEntry[id] = append(sharesByEntry[id], name)
	}
	for i := range entries {
		if entries[i].Owner == user {
			entries[i].SharedWith = sharesByEntry[entries[i].ID]
		}
	}
	return entries, nil
}

func (s *wishlistStore) get(id int64) (*entry, error) {
	var e entry
	var acquired int
	var createdAt, nextRetry string
	err := s.db.QueryRow(`
		SELECT id, owner, kind, spotify_id, spotify_url, title, artist, album, cover_url, acquired, status, status_msg,
		       attempts, next_retry_at, source_playlist_id, source_playlist_name, created_at,
		       album_artist, upc, isrc, spotify_album_id, transient_attempts
		FROM entries WHERE id = ?`, id).
		Scan(&e.ID, &e.Owner, &e.Kind, &e.SpotifyID, &e.SpotifyURL,
			&e.Title, &e.Artist, &e.Album, &e.CoverURL, &acquired, &e.Status, &e.StatusMsg,
			&e.Attempts, &nextRetry, &e.SourcePlaylistID, &e.SourcePlaylistName, &createdAt,
			&e.AlbumArtist, &e.UPC, &e.ISRC, &e.SpotifyAlbumID, &e.TransientAttempts)
	if err != nil {
		return nil, err
	}
	e.Acquired = acquired != 0
	e.CreatedAt, _ = time.Parse(time.RFC3339, createdAt)
	if nextRetry != "" {
		e.NextRetry, _ = time.Parse(time.RFC3339, nextRetry)
	}
	return &e, nil
}

func (s *wishlistStore) delete(id int64) error {
	_, err := s.db.Exec(`DELETE FROM entries WHERE id = ?`, id)
	return err
}

func (s *wishlistStore) deleteBySourcePlaylist(owner, playlistID string) (int64, error) {
	res, err := s.db.Exec(
		`DELETE FROM entries WHERE owner = ? AND source_playlist_id = ? AND acquired = 0`,
		owner, playlistID)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// countActiveBySourcePlaylist counts unfinished wishlist rows still tied to a
// Spotify playlist import (queued / downloading / failed-retrying).
func (s *wishlistStore) countActiveBySourcePlaylist(owner, playlistID string) (int, error) {
	if owner == "" || playlistID == "" {
		return 0, nil
	}
	var n int
	err := s.db.QueryRow(`
		SELECT COUNT(*) FROM entries
		WHERE owner = ? AND source_playlist_id = ? AND acquired = 0
		  AND status IN (?, ?, ?)`,
		owner, playlistID, statusQueued, statusDownloading, statusFailed,
	).Scan(&n)
	return n, err
}

func (s *wishlistStore) setAcquired(id int64, acquired bool) error {
	if acquired {
		// “Got it” / downloaded — drop from the active wishlist.
		return s.delete(id)
	}
	_, err := s.db.Exec(`UPDATE entries SET acquired = 0 WHERE id = ?`, id)
	return err
}

// purgeCompleted removes historically acquired / done rows so they no longer
// clutter the wishlist UI after the “leave on download” behavior shipped.
func (s *wishlistStore) purgeCompleted() (int64, error) {
	res, err := s.db.Exec(`DELETE FROM entries WHERE acquired = 1 OR status = 'done'`)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func (s *wishlistStore) updateMetadata(e *entry) error {
	if e == nil || e.ID == 0 {
		return nil
	}
	_, err := s.db.Exec(`
		UPDATE entries SET title = ?, artist = ?, album = ?, cover_url = ?,
		       album_artist = ?, upc = ?, isrc = ?, spotify_album_id = ?
		WHERE id = ?`,
		e.Title, e.Artist, e.Album, e.CoverURL,
		e.AlbumArtist, e.UPC, e.ISRC, e.SpotifyAlbumID, e.ID)
	return err
}

func (s *wishlistStore) setStatus(id int64, status, msg string) error {
	_, err := s.db.Exec(`UPDATE entries SET status = ?, status_msg = ? WHERE id = ?`, status, msg, id)
	return err
}

// resetForRetry clears failure state and attempt budget for a manual re-queue.
func (s *wishlistStore) resetForRetry(id int64) error {
	_, err := s.db.Exec(`
		UPDATE entries SET status = ?, status_msg = '', attempts = 0, transient_attempts = 0, next_retry_at = ''
		WHERE id = ?`, statusQueued, id)
	return err
}

// markFailed increments attempts and either schedules a retry or leaves the
// entry failed permanently once maxAttempts is reached.
func (s *wishlistStore) markFailed(id int64, msg string, attempts, maxAttempts int, retryAfter time.Duration) error {
	if attempts < maxAttempts {
		return s.scheduleRetry(id, msg, attempts, retryAfter)
	}
	_, err := s.db.Exec(`
		UPDATE entries SET status = ?, status_msg = ?, attempts = ?, next_retry_at = ''
		WHERE id = ?`, statusFailed, msg, attempts, id)
	return err
}

// scheduleTransientRetry parks a job for an infrastructure failure
// (verification pause, timeout, Mornye critical error) without burning the
// real attempt budget. transientAttempts is tracked separately so repeated
// blips escalate backoff and eventually escalate to an agent incident.
func (s *wishlistStore) scheduleTransientRetry(id int64, msg string, attempts, transientAttempts int, retryAfter time.Duration) error {
	if retryAfter < time.Second {
		retryAfter = time.Second
	}
	next := time.Now().UTC().Add(retryAfter).Format(time.RFC3339)
	_, err := s.db.Exec(`
		UPDATE entries SET status = ?, status_msg = ?, attempts = ?, transient_attempts = ?, next_retry_at = ?
		WHERE id = ?`, statusFailed, msg, attempts, transientAttempts, next, id)
	return err
}

// scheduleRetry parks a job as failed with a future next_retry_at without
// changing the attempt semantics beyond the provided attempts value. Used for
// provider cooldown waits so we don't burn the attempt budget while paused.
func (s *wishlistStore) scheduleRetry(id int64, msg string, attempts int, retryAfter time.Duration) error {
	if retryAfter < time.Second {
		retryAfter = time.Second
	}
	next := time.Now().UTC().Add(retryAfter).Format(time.RFC3339)
	_, err := s.db.Exec(`
		UPDATE entries SET status = ?, status_msg = ?, attempts = ?, next_retry_at = ?
		WHERE id = ?`, statusFailed, msg, attempts, next, id)
	return err
}

// requeueDueRetries moves failed jobs whose next_retry_at has passed back to queued.
func (s *wishlistStore) requeueDueRetries(maxAttempts int) (int64, error) {
	now := time.Now().UTC().Format(time.RFC3339)
	res, err := s.db.Exec(`
		UPDATE entries SET status = ?, status_msg = '', next_retry_at = ''
		WHERE status = ? AND attempts < ? AND next_retry_at != '' AND next_retry_at <= ?`,
		statusQueued, statusFailed, maxAttempts, now)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// nextQueued returns the oldest queued entry, or nil if the queue is empty.
func (s *wishlistStore) nextQueued() (*entry, error) {
	var id int64
	err := s.db.QueryRow(`SELECT id FROM entries WHERE status = ? ORDER BY id ASC LIMIT 1`, statusQueued).Scan(&id)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return s.get(id)
}

// requeueDownloading resets interrupted downloads back to queued after a restart.
func (s *wishlistStore) requeueDownloading() (int64, error) {
	res, err := s.db.Exec(`UPDATE entries SET status = ?, status_msg = '' WHERE status = ?`, statusQueued, statusDownloading)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func (s *wishlistStore) shareEntry(id int64, username string) error {
	_, err := s.db.Exec(`INSERT OR IGNORE INTO entry_shares (entry_id, username) VALUES (?, ?)`, id, username)
	return err
}

func (s *wishlistStore) unshareEntry(id int64, username string) error {
	_, err := s.db.Exec(`DELETE FROM entry_shares WHERE entry_id = ? AND username = ?`, id, username)
	return err
}

func (s *wishlistStore) shareList(owner, username string) error {
	_, err := s.db.Exec(`INSERT OR IGNORE INTO list_shares (owner, username) VALUES (?, ?)`, owner, username)
	return err
}

func (s *wishlistStore) unshareList(owner, username string) error {
	_, err := s.db.Exec(`DELETE FROM list_shares WHERE owner = ? AND username = ?`, owner, username)
	return err
}

func (s *wishlistStore) upsertPlaylistMirror(owner, spotifyID, navidromeID, name string) error {
	if !isRealSpotifyCatalogID(spotifyID) {
		return fmt.Errorf("refusing non-Spotify playlist mirror id %q", spotifyID)
	}
	_, err := s.db.Exec(`
		INSERT INTO playlist_mirrors (owner, spotify_id, navidrome_id, name)
		VALUES (?, ?, ?, ?)
		ON CONFLICT (owner, spotify_id) DO UPDATE SET
			navidrome_id = excluded.navidrome_id,
			name = excluded.name`,
		owner, spotifyID, navidromeID, name)
	return err
}

func (s *wishlistStore) deletePlaylistMirror(owner, spotifyID string) error {
	_, err := s.db.Exec(`DELETE FROM playlist_mirrors WHERE owner = ? AND spotify_id = ?`, owner, spotifyID)
	return err
}

func (s *wishlistStore) playlistMirror(owner, spotifyID string) (navidromeID, name string, err error) {
	err = s.db.QueryRow(
		`SELECT navidrome_id, name FROM playlist_mirrors WHERE owner = ? AND spotify_id = ?`,
		owner, spotifyID,
	).Scan(&navidromeID, &name)
	if err == sql.ErrNoRows {
		return "", "", nil
	}
	return navidromeID, name, err
}

type playlistMirrorRow struct {
	Owner       string
	SpotifyID   string
	NavidromeID string
	Name        string
}

func (s *wishlistStore) listPlaylistMirrors() ([]playlistMirrorRow, error) {
	rows, err := s.db.Query(`SELECT owner, spotify_id, navidrome_id, name FROM playlist_mirrors ORDER BY name COLLATE NOCASE`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []playlistMirrorRow
	for rows.Next() {
		var m playlistMirrorRow
		if err := rows.Scan(&m.Owner, &m.SpotifyID, &m.NavidromeID, &m.Name); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// downloadQueueStats counts the caller's active download-related wishlist rows.
func (s *wishlistStore) downloadQueueStats(owner string) (downloadQueueStats, error) {
	var st downloadQueueStats
	rows, err := s.db.Query(`
		SELECT status,
		       SUM(CASE WHEN next_retry_at != '' THEN 1 ELSE 0 END) AS retrying,
		       COUNT(*)
		FROM entries
		WHERE owner = ? AND acquired = 0 AND status IN (?, ?, ?)
		GROUP BY status`,
		owner, statusQueued, statusDownloading, statusFailed)
	if err != nil {
		return st, err
	}
	defer rows.Close()
	for rows.Next() {
		var status string
		var retrying, n int
		if err := rows.Scan(&status, &retrying, &n); err != nil {
			return st, err
		}
		switch status {
		case statusQueued:
			st.Queued = n
		case statusDownloading:
			st.Downloading = n
		case statusFailed:
			st.Failed = n
			st.Retrying = retrying
		}
	}
	st.Total = st.Queued + st.Downloading + st.Failed
	return st, rows.Err()
}

// playlistDownloadProgress groups remaining playlist-import tracks by source playlist.
func (s *wishlistStore) playlistDownloadProgress(owner string) ([]playlistDownloadProgress, error) {
	rows, err := s.db.Query(`
		SELECT source_playlist_id, source_playlist_name, status, COUNT(*)
		FROM entries
		WHERE owner = ? AND acquired = 0
		  AND source_playlist_id != ''
		  AND status IN (?, ?, ?)
		GROUP BY source_playlist_id, source_playlist_name, status
		ORDER BY source_playlist_name COLLATE NOCASE, source_playlist_id`,
		owner, statusQueued, statusDownloading, statusFailed)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	byID := map[string]*playlistDownloadProgress{}
	var order []string
	for rows.Next() {
		var id, name, status string
		var n int
		if err := rows.Scan(&id, &name, &status, &n); err != nil {
			return nil, err
		}
		p, ok := byID[id]
		if !ok {
			p = &playlistDownloadProgress{PlaylistID: id, PlaylistName: name}
			byID[id] = p
			order = append(order, id)
		}
		if p.PlaylistName == "" && name != "" {
			p.PlaylistName = name
		}
		switch status {
		case statusQueued:
			p.Queued += n
		case statusDownloading:
			p.Downloading += n
		case statusFailed:
			p.Failed += n
		}
		p.Total = p.Queued + p.Downloading + p.Failed
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	out := make([]playlistDownloadProgress, 0, len(order))
	for _, id := range order {
		p := byID[id]
		// Done rows are deleted, so this is progress through the remaining queue
		// (downloading/failed have left pure “queued”).
		if p.Total > 0 {
			advanced := p.Downloading + p.Failed
			p.Percent = int(float64(advanced) / float64(p.Total) * 100)
			if p.Percent > 100 {
				p.Percent = 100
			}
		}
		out = append(out, *p)
	}
	return out, nil
}

// listDownloadQueue returns the caller's queued / downloading / failed entries
// (oldest first) so the progress page can show what is left to process.
func (s *wishlistStore) listDownloadQueue(owner string) ([]entry, error) {
	rows, err := s.db.Query(`
		SELECT id, owner, kind, spotify_id, spotify_url, title, artist, album, cover_url,
		       acquired, status, status_msg, attempts, next_retry_at,
		       source_playlist_id, source_playlist_name, created_at, transient_attempts
		FROM entries
		WHERE owner = ? AND acquired = 0 AND status IN (?, ?, ?)
		ORDER BY
			CASE status
				WHEN 'downloading' THEN 0
				WHEN 'queued' THEN 1
				ELSE 2
			END,
			id ASC`,
		owner, statusQueued, statusDownloading, statusFailed)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var entries []entry
	for rows.Next() {
		var e entry
		var acquired int
		var createdAt, nextRetry string
		if err := rows.Scan(&e.ID, &e.Owner, &e.Kind, &e.SpotifyID, &e.SpotifyURL,
			&e.Title, &e.Artist, &e.Album, &e.CoverURL, &acquired, &e.Status, &e.StatusMsg,
			&e.Attempts, &nextRetry, &e.SourcePlaylistID, &e.SourcePlaylistName, &createdAt, &e.TransientAttempts); err != nil {
			return nil, err
		}
		e.Acquired = acquired != 0
		e.CreatedAt, _ = time.Parse(time.RFC3339, createdAt)
		if nextRetry != "" {
			e.NextRetry, _ = time.Parse(time.RFC3339, nextRetry)
		}
		entries = append(entries, e)
	}
	return entries, rows.Err()
}

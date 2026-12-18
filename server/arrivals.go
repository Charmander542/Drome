package main

import (
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Arrivals: wished songs that have turned up in the library. The wishlist row
// is deleted when that happens, so without this nothing remembers what landed.
// The app shows these first in "New in your library" — Navidrome's newest-albums
// list misses a song that joins an album you already had.

const (
	arrivalsKeepPerOwner = 300
	arrivalsMaxAge       = 60 * 24 * time.Hour
)

type arrival struct {
	ID          int64     `json:"id"`
	Title       string    `json:"title"`
	Artist      string    `json:"artist"`
	Album       string    `json:"album"`
	AlbumArtist string    `json:"albumArtist,omitempty"`
	CoverURL    string    `json:"coverUrl,omitempty"`
	SpotifyURL  string    `json:"spotifyUrl,omitempty"`
	ArrivedAt   time.Time `json:"arrivedAt"`
}

func (s *wishlistStore) migrateArrivals() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS arrivals (
	id           INTEGER PRIMARY KEY AUTOINCREMENT,
	owner        TEXT NOT NULL,
	title        TEXT NOT NULL,
	artist       TEXT NOT NULL DEFAULT '',
	album        TEXT NOT NULL DEFAULT '',
	album_artist TEXT NOT NULL DEFAULT '',
	cover_url    TEXT NOT NULL DEFAULT '',
	spotify_url  TEXT NOT NULL DEFAULT '',
	arrived_at   TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS arrivals_owner_idx ON arrivals(owner, id);`)
	return err
}

// recordArrival remembers a wished track that reached the library and trims
// old rows.
// Only tracks count (album/playlist rows expand into track rows first).
func (s *wishlistStore) recordArrival(e *entry, at time.Time) error {
	if e == nil || e.Kind != "track" || strings.TrimSpace(e.Owner) == "" || strings.TrimSpace(e.Title) == "" {
		return nil
	}
	if _, err := s.db.Exec(`
		INSERT INTO arrivals (owner, title, artist, album, album_artist, cover_url, spotify_url, arrived_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		e.Owner, e.Title, e.Artist, e.Album, e.AlbumArtist, e.CoverURL, e.SpotifyURL,
		at.UTC().Format(time.RFC3339)); err != nil {
		return err
	}
	if _, err := s.db.Exec(`
		DELETE FROM arrivals WHERE owner = ? AND id NOT IN (
			SELECT id FROM arrivals WHERE owner = ? ORDER BY id DESC LIMIT ?)`,
		e.Owner, e.Owner, arrivalsKeepPerOwner); err != nil {
		return err
	}
	_, err := s.db.Exec(`DELETE FROM arrivals WHERE arrived_at < ?`,
		at.Add(-arrivalsMaxAge).UTC().Format(time.RFC3339))
	return err
}

// recentArrivals lists an owner's arrivals, newest first.
func (s *wishlistStore) recentArrivals(owner string, limit int) ([]arrival, error) {
	if limit <= 0 || limit > arrivalsKeepPerOwner {
		limit = 50
	}
	rows, err := s.db.Query(`
		SELECT id, title, artist, album, album_artist, cover_url, spotify_url, arrived_at
		FROM arrivals WHERE owner = ? ORDER BY id DESC LIMIT ?`, owner, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []arrival{}
	for rows.Next() {
		var a arrival
		var at string
		if err := rows.Scan(&a.ID, &a.Title, &a.Artist, &a.Album, &a.AlbumArtist,
			&a.CoverURL, &a.SpotifyURL, &at); err != nil {
			return nil, err
		}
		a.ArrivedAt, _ = time.Parse(time.RFC3339, at)
		out = append(out, a)
	}
	return out, rows.Err()
}

func (s *server) registerArrivalRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /wishlist/arrivals", s.requireAuth(s.handleArrivals))
}

// GET /wishlist/arrivals?limit=50 — songs from your wishlist that reached the
// library, newest first.
func (s *server) handleArrivals(w http.ResponseWriter, r *http.Request) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	list, err := s.store.recentArrivals(requestUser(r), limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"arrivals": list})
}

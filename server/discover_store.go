package main

import (
	"database/sql"
	"encoding/json"
	"strings"
	"time"
)

// discover_inbox holds companion “review before download” picks — not auto-queued.
func (s *wishlistStore) migrateDiscoverInbox() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS discover_inbox (
	owner       TEXT NOT NULL,
	spotify_id  TEXT NOT NULL,
	payload     TEXT NOT NULL,
	updated_at  TEXT NOT NULL,
	PRIMARY KEY (owner, spotify_id)
);
`)
	return err
}

func (s *wishlistStore) upsertDiscoverPick(owner string, pick outsidePick) error {
	id := strings.TrimSpace(pick.SpotifyID)
	if id == "" {
		return nil
	}
	raw, err := json.Marshal(pick)
	if err != nil {
		return err
	}
	_, err = s.db.Exec(`
INSERT INTO discover_inbox (owner, spotify_id, payload, updated_at)
VALUES (?, ?, ?, ?)
ON CONFLICT(owner, spotify_id) DO UPDATE SET
	payload = excluded.payload,
	updated_at = excluded.updated_at
`, owner, id, string(raw), time.Now().UTC().Format(time.RFC3339))
	return err
}

func (s *wishlistStore) listDiscoverPicks(owner string, limit int) ([]outsidePick, error) {
	if limit < 1 {
		limit = 40
	}
	rows, err := s.db.Query(`
SELECT payload FROM discover_inbox
WHERE owner = ?
ORDER BY updated_at DESC
LIMIT ?`, owner, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []outsidePick
	for rows.Next() {
		var raw string
		if err := rows.Scan(&raw); err != nil {
			return out, err
		}
		var pick outsidePick
		if json.Unmarshal([]byte(raw), &pick) != nil {
			continue
		}
		out = append(out, pick)
	}
	return out, rows.Err()
}

func (s *wishlistStore) clearDiscoverPick(owner, spotifyID string) error {
	_, err := s.db.Exec(
		`DELETE FROM discover_inbox WHERE owner = ? AND spotify_id = ?`,
		owner, strings.TrimSpace(spotifyID))
	if err == sql.ErrNoRows {
		return nil
	}
	return err
}

// clearDiscoverInbox drops every Discover pick for owner (fresh daily batch).
func (s *wishlistStore) clearDiscoverInbox(owner string) error {
	_, err := s.db.Exec(`DELETE FROM discover_inbox WHERE owner = ?`, owner)
	return err
}

// discoverInboxFreshToday is true when owner has at least one pick updated
// since local midnight (so the morning job already ran).
func (s *wishlistStore) discoverInboxFreshToday(owner string, loc *time.Location) bool {
	if loc == nil {
		loc = time.Local
	}
	now := time.Now().In(loc)
	start := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, loc).UTC()
	var n int
	err := s.db.QueryRow(`
SELECT COUNT(*) FROM discover_inbox
WHERE owner = ? AND updated_at >= ?`, owner, start.Format(time.RFC3339)).Scan(&n)
	return err == nil && n > 0
}

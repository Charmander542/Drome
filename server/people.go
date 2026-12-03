package main

import (
	"net/http"
	"strings"
	"time"
)

// profiles lists the Navidrome users who have used this companion. Navidrome's
// own user list is admin-only, so this is how one person finds another (for
// hand-offs). A row appears the first time someone authenticates.
//
// Navidrome matches usernames case-insensitively, so `username` is always
// lowercased; `display_name` keeps the spelling the person last signed in with.
func (s *wishlistStore) migrateProfiles() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS profiles (
	username     TEXT PRIMARY KEY,
	display_name TEXT NOT NULL,
	first_seen   TEXT NOT NULL,
	last_seen    TEXT NOT NULL
);`)
	return err
}

// Fixed width so stored times sort and compare correctly as text.
const dbTimeLayout = "2006-01-02T15:04:05.000000Z"

func dbTime(t time.Time) string { return t.UTC().Format(dbTimeLayout) }

func normalizeUsername(name string) string {
	return strings.ToLower(strings.TrimSpace(name))
}

type profile struct {
	Username    string `json:"username"`
	DisplayName string `json:"displayName"`
	LastSeen    string `json:"lastSeen"`
}

func (s *wishlistStore) touchProfile(name string, now time.Time) error {
	user := normalizeUsername(name)
	if user == "" {
		return nil
	}
	ts := dbTime(now)
	_, err := s.db.Exec(`
INSERT INTO profiles (username, display_name, first_seen, last_seen)
VALUES (?, ?, ?, ?)
ON CONFLICT(username) DO UPDATE SET
	display_name = excluded.display_name,
	last_seen = excluded.last_seen`,
		user, strings.TrimSpace(name), ts, ts)
	return err
}

func (s *wishlistStore) profileExists(name string) (bool, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM profiles WHERE username = ?`, normalizeUsername(name)).Scan(&n)
	return n > 0, err
}

// listPeople returns everyone except `self` seen within `within`.
func (s *wishlistStore) listPeople(self string, within time.Duration, now time.Time) ([]profile, error) {
	rows, err := s.db.Query(`
SELECT username, display_name, last_seen FROM profiles
WHERE username <> ? AND last_seen >= ?
ORDER BY display_name COLLATE NOCASE`,
		normalizeUsername(self), dbTime(now.Add(-within)))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []profile{}
	for rows.Next() {
		var p profile
		if err := rows.Scan(&p.Username, &p.DisplayName, &p.LastSeen); err != nil {
			return out, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// profileTouchInterval throttles last_seen writes; every app request is authed.
const profileTouchInterval = 10 * time.Minute

// noteProfile records that `user` just authenticated, at most once per interval.
func (s *server) noteProfile(user string) {
	if s.store == nil || user == "" {
		return
	}
	key := normalizeUsername(user)
	now := time.Now()
	if last, ok := s.profileTouched.Load(key); ok && now.Sub(last.(time.Time)) < profileTouchInterval {
		return
	}
	s.profileTouched.Store(key, now)
	if err := s.store.touchProfile(user, now); err != nil {
		s.profileTouched.Delete(key)
		logf("profiles: touch %s: %v", key, err)
	}
}

// GET /people — other people on this server who use Drome.
func (s *server) handlePeople(w http.ResponseWriter, r *http.Request) {
	people, err := s.store.listPeople(requestUser(r), 180*24*time.Hour, time.Now())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"people": people})
}

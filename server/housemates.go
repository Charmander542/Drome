package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"
)

// Housemates: people who opt in share what they've been playing with everyone
// else who has opted in. It's reciprocal — you only see others while you're
// sharing yourself — and pausing deletes what you'd shared. Each person keeps
// at most their last 50 plays from the past 7 days, and can hide any song.

const (
	sharedPlaysMax     = 50
	sharedPlaysWindow  = 7 * 24 * time.Hour
	sharedPlaysPerView = 20 // distinct songs shown per housemate
	sharedPlaysUpload  = 50 // plays per upload request
)

func (s *wishlistStore) migrateHousemates() error {
	if _, err := s.db.Exec(`ALTER TABLE profiles ADD COLUMN share_plays INTEGER NOT NULL DEFAULT 0`); err != nil &&
		!strings.Contains(err.Error(), "duplicate column") {
		return err
	}
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS shared_plays (
	username  TEXT NOT NULL,
	song_id   TEXT NOT NULL,
	song_json TEXT NOT NULL,
	played_at TEXT NOT NULL,
	PRIMARY KEY (username, song_id, played_at)
);
CREATE INDEX IF NOT EXISTS shared_plays_user_idx ON shared_plays(username, played_at);
CREATE TABLE IF NOT EXISTS shared_plays_hidden (
	username TEXT NOT NULL,
	song_id  TEXT NOT NULL,
	PRIMARY KEY (username, song_id)
);`)
	return err
}

func (s *wishlistStore) isSharingPlays(user string) (bool, error) {
	var on int
	err := s.db.QueryRow(`SELECT share_plays FROM profiles WHERE username = ?`, normalizeUsername(user)).Scan(&on)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return on == 1, err
}

// setSharingPlays turns sharing on or off. Turning it off deletes every play
// the person had shared; their hidden-songs list is kept.
func (s *wishlistStore) setSharingPlays(user string, on bool, now time.Time) error {
	u := normalizeUsername(user)
	if err := s.touchProfile(user, now); err != nil {
		return err
	}
	flag := 0
	if on {
		flag = 1
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`UPDATE profiles SET share_plays = ? WHERE username = ?`, flag, u); err != nil {
		return err
	}
	if !on {
		if _, err := tx.Exec(`DELETE FROM shared_plays WHERE username = ?`, u); err != nil {
			return err
		}
	}
	return tx.Commit()
}

type sharedPlay struct {
	Song     json.RawMessage `json:"song"`
	PlayedAt string          `json:"playedAt"`
}

// addSharedPlays stores plays for someone who is sharing (no-op otherwise),
// skipping hidden songs, then trims to the last 50 within 7 days.
func (s *wishlistStore) addSharedPlays(user string, plays []sharedPlay, now time.Time) (int, error) {
	u := normalizeUsername(user)
	if on, err := s.isSharingPlays(u); err != nil || !on {
		return 0, err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	stored := 0
	cutoff := now.Add(-sharedPlaysWindow)
	for _, p := range plays {
		at, err := time.Parse(time.RFC3339, p.PlayedAt)
		if err != nil || at.Before(cutoff) || at.After(now.Add(5*time.Minute)) {
			continue
		}
		id, err := handoffSongID(p.Song)
		if err != nil {
			continue
		}
		song, err := stripPersonalSongFields(p.Song)
		if err != nil {
			continue
		}
		res, err := tx.Exec(`
INSERT OR IGNORE INTO shared_plays (username, song_id, song_json, played_at)
SELECT ?, ?, ?, ?
WHERE NOT EXISTS (SELECT 1 FROM shared_plays_hidden WHERE username = ? AND song_id = ?)`,
			u, id, string(song), dbTime(at), u, id)
		if err != nil {
			return stored, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			stored++
		}
	}
	if _, err := tx.Exec(`DELETE FROM shared_plays WHERE username = ? AND played_at < ?`, u, dbTime(cutoff)); err != nil {
		return stored, err
	}
	if _, err := tx.Exec(`
DELETE FROM shared_plays WHERE username = ? AND played_at NOT IN (
	SELECT played_at FROM shared_plays WHERE username = ? ORDER BY played_at DESC LIMIT ?
)`, u, u, sharedPlaysMax); err != nil {
		return stored, err
	}
	return stored, tx.Commit()
}

// recentSharedSongs returns someone's distinct songs, most recently played first.
func (s *wishlistStore) recentSharedSongs(user string, limit int, now time.Time) ([]sharedPlay, error) {
	rows, err := s.db.Query(`
SELECT song_json, MAX(played_at) AS last FROM shared_plays sp
WHERE username = ? AND played_at >= ? AND `+sharedPlayNotHidden+`
GROUP BY song_id
ORDER BY last DESC
LIMIT ?`, normalizeUsername(user), dbTime(now.Add(-sharedPlaysWindow)), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []sharedPlay{}
	for rows.Next() {
		var song, at string
		if err := rows.Scan(&song, &at); err != nil {
			return out, err
		}
		out = append(out, sharedPlay{Song: json.RawMessage(song), PlayedAt: at})
	}
	return out, rows.Err()
}

type housemate struct {
	Username    string       `json:"username"`
	DisplayName string       `json:"displayName"`
	Plays       []sharedPlay `json:"plays"`
}

// housematesFor lists everyone else who is sharing and played something this
// week — but only if `viewer` is sharing too.
func (s *wishlistStore) housematesFor(viewer string, now time.Time) (bool, []housemate, error) {
	on, err := s.isSharingPlays(viewer)
	if err != nil || !on {
		return false, []housemate{}, err
	}
	rows, err := s.db.Query(`
SELECT p.username, p.display_name FROM profiles p
WHERE p.share_plays = 1 AND p.username <> ?
	AND EXISTS (SELECT 1 FROM shared_plays sp WHERE sp.username = p.username AND sp.played_at >= ?
		AND `+sharedPlayNotHidden+`)
ORDER BY (SELECT MAX(played_at) FROM shared_plays sp WHERE sp.username = p.username
		AND `+sharedPlayNotHidden+`) DESC`,
		normalizeUsername(viewer), dbTime(now.Add(-sharedPlaysWindow)))
	if err != nil {
		return true, nil, err
	}
	var people []housemate
	for rows.Next() {
		var h housemate
		if err := rows.Scan(&h.Username, &h.DisplayName); err != nil {
			rows.Close()
			return true, nil, err
		}
		people = append(people, h)
	}
	rows.Close()
	out := []housemate{}
	for _, h := range people {
		plays, err := s.recentSharedSongs(h.Username, sharedPlaysPerView, now)
		if err != nil {
			return true, nil, err
		}
		h.Plays = plays
		out = append(out, h)
	}
	return true, out, nil
}

// sharedPlayNotHidden filters `shared_plays sp` rows down to songs their owner
// hasn't hidden. Hidden plays stay stored (still trimmed by age and count) so
// "Share Hidden Songs Again" brings them straight back.
const sharedPlayNotHidden = `NOT EXISTS (SELECT 1 FROM shared_plays_hidden h
	WHERE h.username = sp.username AND h.song_id = sp.song_id)`

// hideSharedSong removes a song from what the person shares, now and later.
// Its existing plays are kept, out of view, until it's shared again.
func (s *wishlistStore) hideSharedSong(user, songID string) error {
	u, id := normalizeUsername(user), strings.TrimSpace(songID)
	if id == "" {
		return errHandoffBadSong
	}
	_, err := s.db.Exec(`INSERT OR IGNORE INTO shared_plays_hidden (username, song_id) VALUES (?, ?)`, u, id)
	return err
}

func (s *wishlistStore) hiddenSharedCount(user string) (int, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM shared_plays_hidden WHERE username = ?`, normalizeUsername(user)).Scan(&n)
	return n, err
}

func (s *wishlistStore) clearHiddenShared(user string) error {
	_, err := s.db.Exec(`DELETE FROM shared_plays_hidden WHERE username = ?`, normalizeUsername(user))
	return err
}

func (s *server) registerHousemateRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /housemates", s.requireAuth(s.handleHousemates))
	mux.HandleFunc("GET /housemates/settings", s.requireAuth(s.handleHousemateSettings))
	mux.HandleFunc("PUT /housemates/settings", s.requireAuth(s.handlePutHousemateSettings))
	mux.HandleFunc("POST /plays", s.requireAuth(s.handleUploadPlays))
	mux.HandleFunc("GET /plays/mine", s.requireAuth(s.handleMyPlays))
	mux.HandleFunc("POST /plays/hidden", s.requireAuth(s.handleHidePlay))
	mux.HandleFunc("DELETE /plays/hidden", s.requireAuth(s.handleClearHiddenPlays))
}

type housemateSettings struct {
	Sharing bool `json:"sharing"`
	Hidden  int  `json:"hidden"`
}

func (s *server) writeHousemateSettings(w http.ResponseWriter, user string) {
	on, err := s.store.isSharingPlays(user)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	hidden, err := s.store.hiddenSharedCount(user)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, housemateSettings{Sharing: on, Hidden: hidden})
}

// GET /housemates/settings → {"sharing": bool, "hidden": n}
func (s *server) handleHousemateSettings(w http.ResponseWriter, r *http.Request) {
	s.writeHousemateSettings(w, requestUser(r))
}

// PUT /housemates/settings  body: {"sharing": bool}
func (s *server) handlePutHousemateSettings(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Sharing *bool `json:"sharing"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil || body.Sharing == nil {
		writeError(w, http.StatusBadRequest, "body must be JSON with \"sharing\"")
		return
	}
	if err := s.store.setSharingPlays(requestUser(r), *body.Sharing, time.Now()); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.writeHousemateSettings(w, requestUser(r))
}

// POST /plays  body: {"plays": [{"song": {...}, "playedAt": RFC3339}]}
// Ignored (stored: 0) unless the caller is sharing.
func (s *server) handleUploadPlays(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Plays []sharedPlay `json:"plays"`
	}
	limit := int64(sharedPlaysUpload) * (handoffSongMax + 256)
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit)).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, "body must be JSON with \"plays\"")
		return
	}
	if len(body.Plays) > sharedPlaysUpload {
		body.Plays = body.Plays[len(body.Plays)-sharedPlaysUpload:]
	}
	n, err := s.store.addSharedPlays(requestUser(r), body.Plays, time.Now())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]int{"stored": n})
}

// GET /plays/mine → what the caller is currently sharing.
func (s *server) handleMyPlays(w http.ResponseWriter, r *http.Request) {
	plays, err := s.store.recentSharedSongs(requestUser(r), sharedPlaysMax, time.Now())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"plays": plays})
}

// POST /plays/hidden  body: {"songId": "…"}
func (s *server) handleHidePlay(w http.ResponseWriter, r *http.Request) {
	var body struct {
		SongID string `json:"songId"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, "body must be JSON with \"songId\"")
		return
	}
	if err := s.store.hideSharedSong(requestUser(r), body.SongID); err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, errHandoffBadSong) {
			status = http.StatusBadRequest
		}
		writeError(w, status, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// DELETE /plays/hidden — let every song be shared again.
func (s *server) handleClearHiddenPlays(w http.ResponseWriter, r *http.Request) {
	if err := s.store.clearHiddenShared(requestUser(r)); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// GET /housemates?day=YYYY-MM-DD → {"sharing": bool, "housemates": [...], "mixtapes": [...]}
// `day` is the caller's local date, so the daily mixtape turns over at their midnight.
func (s *server) handleHousemates(w http.ResponseWriter, r *http.Request) {
	user, now := requestUser(r), time.Now()
	sharing, people, err := s.store.housematesFor(user, now)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	tapes, err := s.store.mixtapesFor(user, people, mixtapeDay(r.URL.Query().Get("day"), now), now)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sharing": sharing, "housemates": people, "mixtapes": tapes})
}

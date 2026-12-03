package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// Hand-offs: one person sends a song (with an optional note) to another
// person's inbox on Home. Everyone is on the same Navidrome, so the song is
// stored as the sender's Subsonic JSON and the recipient plays it by id with
// their own credentials. The companion never calls Navidrome for this.

const (
	handoffNoteMax     = 280      // runes
	handoffSongMax     = 16 << 10 // bytes of song JSON
	handoffDailyLimit  = 60       // sends per sender per rolling 24h
	handoffInboxWindow = 30 * 24 * time.Hour
	handoffInboxLimit  = 50
	handoffRetention   = 90 * 24 * time.Hour
)

func (s *wishlistStore) migrateHandoffs() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS handoffs (
	id         INTEGER PRIMARY KEY AUTOINCREMENT,
	from_user  TEXT NOT NULL,
	to_user    TEXT NOT NULL,
	song_id    TEXT NOT NULL,
	song_json  TEXT NOT NULL,
	note       TEXT NOT NULL DEFAULT '',
	created_at TEXT NOT NULL,
	seen_at    TEXT NOT NULL DEFAULT '',
	dismissed  INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS handoffs_inbox_idx ON handoffs(to_user, dismissed, created_at);
CREATE INDEX IF NOT EXISTS handoffs_sender_idx ON handoffs(from_user, created_at);`)
	return err
}

type handoff struct {
	ID        int64           `json:"id"`
	From      string          `json:"from"`
	FromName  string          `json:"fromName"`
	Note      string          `json:"note"`
	Song      json.RawMessage `json:"song"`
	CreatedAt string          `json:"createdAt"`
	Seen      bool            `json:"seen"`
}

var (
	errHandoffToSelf      = errors.New("You can't send a song to yourself.")
	errHandoffNoRecipient = errors.New("no such recipient")
	errHandoffNoteTooLong = fmt.Errorf("Notes can be up to %d characters.", handoffNoteMax)
	errHandoffBadSong     = errors.New("song must be a JSON object with an id")
	errHandoffRateLimited = errors.New("You've sent a lot of songs today. Try again tomorrow.")
)

// sendHandoff validates and stores a hand-off. Re-sending the same song to the
// same person replaces the earlier one (new note, back to unseen) instead of
// stacking duplicates in their inbox.
func (s *wishlistStore) sendHandoff(from, to, note string, song json.RawMessage, now time.Time) (int64, error) {
	from, to = normalizeUsername(from), normalizeUsername(to)
	if to == "" {
		return 0, errHandoffNoRecipient
	}
	if from == to {
		return 0, errHandoffToSelf
	}
	note = strings.TrimSpace(note)
	if utf8.RuneCountInString(note) > handoffNoteMax {
		return 0, errHandoffNoteTooLong
	}
	songID, err := handoffSongID(song)
	if err != nil {
		return 0, err
	}
	if song, err = stripPersonalSongFields(song); err != nil {
		return 0, err
	}
	if ok, err := s.profileExists(to); err != nil {
		return 0, err
	} else if !ok {
		return 0, errHandoffNoRecipient
	}
	var sent int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM handoffs WHERE from_user = ? AND created_at >= ?`,
		from, dbTime(now.Add(-24*time.Hour))).Scan(&sent); err != nil {
		return 0, err
	}
	if sent >= handoffDailyLimit {
		return 0, errHandoffRateLimited
	}

	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM handoffs WHERE created_at < ? OR dismissed = 1 AND created_at < ?`,
		dbTime(now.Add(-handoffRetention)), dbTime(now.Add(-handoffInboxWindow))); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(`DELETE FROM handoffs WHERE from_user = ? AND to_user = ? AND song_id = ? AND dismissed = 0`,
		from, to, songID); err != nil {
		return 0, err
	}
	res, err := tx.Exec(`
INSERT INTO handoffs (from_user, to_user, song_id, song_json, note, created_at)
VALUES (?, ?, ?, ?, ?, ?)`, from, to, songID, string(song), note, dbTime(now))
	if err != nil {
		return 0, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return 0, err
	}
	return id, tx.Commit()
}

func handoffSongID(song json.RawMessage) (string, error) {
	if len(song) == 0 || len(song) > handoffSongMax {
		return "", errHandoffBadSong
	}
	var probe struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(song, &probe); err != nil || strings.TrimSpace(probe.ID) == "" {
		return "", errHandoffBadSong
	}
	return strings.TrimSpace(probe.ID), nil
}

// Subsonic song fields that describe the *requesting* user's relationship to
// the song. The recipient must never see the sender's rating, like or plays.
var personalSongFields = []string{"userRating", "starred", "playCount", "played", "bookmarkPosition"}

func stripPersonalSongFields(song json.RawMessage) (json.RawMessage, error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(song, &fields); err != nil {
		return nil, errHandoffBadSong
	}
	for _, k := range personalSongFields {
		delete(fields, k)
	}
	return json.Marshal(fields)
}

// handoffInbox returns the recipient's live hand-offs, newest first, and how
// many of them are unseen.
func (s *wishlistStore) handoffInbox(user string, now time.Time) ([]handoff, int, error) {
	rows, err := s.db.Query(`
SELECT h.id, h.from_user, COALESCE(p.display_name, h.from_user), h.note, h.song_json, h.created_at, h.seen_at
FROM handoffs h
LEFT JOIN profiles p ON p.username = h.from_user
WHERE h.to_user = ? AND h.dismissed = 0 AND h.created_at >= ?
ORDER BY h.created_at DESC, h.id DESC
LIMIT ?`, normalizeUsername(user), dbTime(now.Add(-handoffInboxWindow)), handoffInboxLimit)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	out := []handoff{}
	unseen := 0
	for rows.Next() {
		var h handoff
		var song, seenAt string
		if err := rows.Scan(&h.ID, &h.From, &h.FromName, &h.Note, &song, &h.CreatedAt, &seenAt); err != nil {
			return out, unseen, err
		}
		h.Song = json.RawMessage(song)
		h.Seen = seenAt != ""
		if !h.Seen {
			unseen++
		}
		out = append(out, h)
	}
	return out, unseen, rows.Err()
}

// markHandoffsSeen only touches the recipient's own rows.
func (s *wishlistStore) markHandoffsSeen(user string, ids []int64, now time.Time) error {
	if len(ids) == 0 {
		return nil
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(ids)), ",")
	args := []any{dbTime(now), normalizeUsername(user)}
	for _, id := range ids {
		args = append(args, id)
	}
	_, err := s.db.Exec(`UPDATE handoffs SET seen_at = ? WHERE to_user = ? AND seen_at = '' AND id IN (`+placeholders+`)`, args...)
	return err
}

// dismissHandoff hides one hand-off from the recipient's inbox. Returns
// sql.ErrNoRows when it isn't theirs (or doesn't exist).
func (s *wishlistStore) dismissHandoff(user string, id int64) error {
	res, err := s.db.Exec(`UPDATE handoffs SET dismissed = 1 WHERE id = ? AND to_user = ?`, id, normalizeUsername(user))
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return sql.ErrNoRows
	}
	return nil
}

func (s *server) registerHandoffRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /people", s.requireAuth(s.handlePeople))
	mux.HandleFunc("POST /handoffs", s.requireAuth(s.handleSendHandoff))
	mux.HandleFunc("GET /handoffs/inbox", s.requireAuth(s.handleHandoffInbox))
	mux.HandleFunc("POST /handoffs/seen", s.requireAuth(s.handleHandoffsSeen))
	mux.HandleFunc("DELETE /handoffs/{id}", s.requireAuth(s.handleDismissHandoff))
}

// POST /handoffs  body: {"to": "sam", "note": "…", "song": {Subsonic song}}
func (s *server) handleSendHandoff(w http.ResponseWriter, r *http.Request) {
	var body struct {
		To   string          `json:"to"`
		Note string          `json:"note"`
		Song json.RawMessage `json:"song"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, handoffSongMax+4096)).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, "body must be JSON with \"to\" and \"song\"")
		return
	}
	id, err := s.store.sendHandoff(requestUser(r), body.To, body.Note, body.Song, time.Now())
	switch {
	case err == nil:
		writeJSON(w, http.StatusCreated, map[string]int64{"id": id})
	case errors.Is(err, errHandoffNoRecipient):
		writeError(w, http.StatusNotFound,
			fmt.Sprintf("%s hasn't used Drome on this server yet.", strings.TrimSpace(body.To)))
	case errors.Is(err, errHandoffToSelf), errors.Is(err, errHandoffNoteTooLong), errors.Is(err, errHandoffBadSong):
		writeError(w, http.StatusBadRequest, err.Error())
	case errors.Is(err, errHandoffRateLimited):
		writeError(w, http.StatusTooManyRequests, err.Error())
	default:
		writeError(w, http.StatusInternalServerError, err.Error())
	}
}

// GET /handoffs/inbox → {"handoffs": [...], "unseen": n}
func (s *server) handleHandoffInbox(w http.ResponseWriter, r *http.Request) {
	items, unseen, err := s.store.handoffInbox(requestUser(r), time.Now())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"handoffs": items, "unseen": unseen})
}

// POST /handoffs/seen  body: {"ids": [1, 2]}
func (s *server) handleHandoffsSeen(w http.ResponseWriter, r *http.Request) {
	var body struct {
		IDs []int64 `json:"ids"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, "body must be JSON with \"ids\"")
		return
	}
	if len(body.IDs) > handoffInboxLimit*2 {
		body.IDs = body.IDs[:handoffInboxLimit*2]
	}
	if err := s.store.markHandoffsSeen(requestUser(r), body.IDs, time.Now()); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// DELETE /handoffs/{id} — recipient removes it from their inbox.
func (s *server) handleDismissHandoff(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid id")
		return
	}
	err = s.store.dismissHandoff(requestUser(r), id)
	switch {
	case err == nil:
		w.WriteHeader(http.StatusNoContent)
	case errors.Is(err, sql.ErrNoRows):
		writeError(w, http.StatusNotFound, "hand-off not found")
	default:
		writeError(w, http.StatusInternalServerError, err.Error())
	}
}

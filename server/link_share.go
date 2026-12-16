package main

import (
	"bytes"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Link shares: a web page with a rich preview for anything Boop can open
// that isn't a single song (albums, artists, playlists, radio stations,
// podcasts, books, Arcade challenges). The page sends people with the app
// straight to its drome:// link; previews (Messages, Discord, Slack) read
// the Open Graph tags. Songs keep their own table (track_shares).

const linkSharesSchema = `
CREATE TABLE IF NOT EXISTS link_shares (
	token       TEXT PRIMARY KEY,
	kind        TEXT NOT NULL,
	ref         TEXT NOT NULL,
	owner       TEXT NOT NULL DEFAULT '',
	title       TEXT NOT NULL,
	subtitle    TEXT NOT NULL DEFAULT '',
	detail      TEXT NOT NULL DEFAULT '',
	accent      TEXT NOT NULL DEFAULT '',
	deep        TEXT NOT NULL,
	cover       BLOB,
	cover_type  TEXT NOT NULL DEFAULT 'image/jpeg',
	created_at  TEXT NOT NULL,
	UNIQUE (kind, ref, owner)
);
`

// shareKind is how one kind of link reads on its page.
type shareKind struct {
	Label  string // "Album"
	Action string // button text
	OGType string
	Round  bool // circular art (artists)
	// RefParam names the query parameter that carries the ref in the share
	// URL, so the app can route a universal link without asking the server.
	// Empty for kinds whose ref is long or not an id. "…Id", because song
	// bubbles from iMessage already put names in album= and artist=.
	RefParam string
}

var shareKinds = map[string]shareKind{
	"album":    {Label: "Album", Action: "Open in Boop", OGType: "music.album", RefParam: "albumId"},
	"artist":   {Label: "Artist", Action: "Open in Boop", OGType: "profile", Round: true, RefParam: "artistId"},
	"playlist": {Label: "Playlist", Action: "Open in Boop", OGType: "music.playlist", RefParam: "playlistId"},
	"radio":    {Label: "Radio station", Action: "Listen in Boop", OGType: "music.radio_station"},
	"podcast":  {Label: "Podcast", Action: "Open in Boop", OGType: "website"},
	"episode":  {Label: "Podcast episode", Action: "Listen in Boop", OGType: "website"},
	"book":     {Label: "Audiobook", Action: "Open in Boop", OGType: "book"},
	"game":     {Label: "Boop Arcade", Action: "Take the challenge", OGType: "website"},
}

var hexColor = regexp.MustCompile(`^#[0-9A-Fa-f]{6}$`)

const (
	linkShareMaxDeep  = 4096
	linkShareMaxRef   = 2048
	linkShareMaxText  = 300
	linkShareMaxCover = 900_000
)

type linkShare struct {
	Token     string
	Kind      string
	Ref       string
	Owner     string
	Title     string
	Subtitle  string
	Detail    string
	Accent    string
	Deep      string
	Cover     []byte
	CoverType string
	HasCover  bool
	// CoverLen versions the cover URL: a re-share with a new cover changes
	// it, so link previews don't keep the old one.
	CoverLen  int
	CreatedAt time.Time
}

// upsertLinkShare saves a share, reusing the token when the same person
// shares the same thing again (the page then shows the newest details).
func (s *wishlistStore) upsertLinkShare(in *linkShare) error {
	if in.Token == "" {
		buf := make([]byte, 12)
		if _, err := rand.Read(buf); err != nil {
			return err
		}
		in.Token = hex.EncodeToString(buf)
	}
	if in.CoverType == "" {
		in.CoverType = "image/jpeg"
	}
	in.CreatedAt = time.Now().UTC()
	_, err := s.db.Exec(`
		INSERT INTO link_shares (token, kind, ref, owner, title, subtitle, detail, accent, deep, cover, cover_type, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (kind, ref, owner) DO UPDATE SET
			title = excluded.title,
			subtitle = excluded.subtitle,
			detail = excluded.detail,
			accent = CASE WHEN excluded.accent <> '' THEN excluded.accent ELSE link_shares.accent END,
			deep = excluded.deep,
			cover = CASE WHEN excluded.cover IS NOT NULL AND length(excluded.cover) > 0 THEN excluded.cover ELSE link_shares.cover END,
			cover_type = CASE WHEN excluded.cover IS NOT NULL AND length(excluded.cover) > 0 THEN excluded.cover_type ELSE link_shares.cover_type END
		`,
		in.Token, in.Kind, in.Ref, in.Owner, in.Title, in.Subtitle, in.Detail, in.Accent, in.Deep,
		in.Cover, in.CoverType, in.CreatedAt.Format(time.RFC3339))
	if err != nil {
		return err
	}
	row := s.db.QueryRow(`SELECT token FROM link_shares WHERE kind = ? AND ref = ? AND owner = ?`,
		in.Kind, in.Ref, in.Owner)
	return row.Scan(&in.Token)
}

func (s *wishlistStore) linkShare(token string) (*linkShare, error) {
	row := s.db.QueryRow(`
		SELECT token, kind, ref, owner, title, subtitle, detail, accent, deep,
		       COALESCE(length(cover), 0),
		       created_at
		FROM link_shares WHERE token = ?`, token)
	var sh linkShare
	var created string
	if err := row.Scan(&sh.Token, &sh.Kind, &sh.Ref, &sh.Owner, &sh.Title, &sh.Subtitle, &sh.Detail,
		&sh.Accent, &sh.Deep, &sh.CoverLen, &created); err != nil {
		return nil, err
	}
	sh.CreatedAt, _ = time.Parse(time.RFC3339, created)
	sh.HasCover = sh.CoverLen > 0
	return &sh, nil
}

func (s *wishlistStore) linkShareCoverBytes(token string) (data []byte, ctype string, err error) {
	row := s.db.QueryRow(`SELECT cover, cover_type FROM link_shares WHERE token = ?`, token)
	if err = row.Scan(&data, &ctype); err != nil {
		return nil, "", err
	}
	return data, ctype, nil
}

// linkShareURL is the page address handed back to the app.
// linkShareCoverURL is versioned by the cover's size (see CoverLen).
func linkShareCoverURL(base string, sh *linkShare) string {
	u := base + "/s/" + sh.Token + "/cover"
	if sh.CoverLen > 0 {
		u += "?v=" + strconv.Itoa(sh.CoverLen)
	}
	return u
}

// deepMatchesKind: a share's deep link must open the thing its page names
// ("Album · X" can't hand people to a radio stream), and an id kind must
// open exactly its ref.
func deepMatchesKind(kind, ref, deep string) bool {
	u, err := url.Parse(deep)
	if err != nil || u.Scheme != "drome" || u.Host != kind {
		return false
	}
	switch kind {
	case "album", "artist", "playlist", "book":
		return strings.Trim(u.Path, "/") == ref
	}
	return true
}

func linkShareURL(base string, sh *linkShare) string {
	u := base + "/s/" + sh.Token
	if kind, ok := shareKinds[sh.Kind]; ok && kind.RefParam != "" {
		u += "?" + kind.RefParam + "=" + strings.ReplaceAll(url.QueryEscape(sh.Ref), "+", "%20")
	}
	return u
}

func clipText(s string, max int) string {
	s = strings.TrimSpace(s)
	if len(s) <= max {
		return s
	}
	// Don't cut a UTF-8 sequence in half.
	cut := max
	for cut > 0 && (s[cut]&0xC0) == 0x80 {
		cut--
	}
	return strings.TrimSpace(s[:cut]) + "…"
}

func (s *server) handleCreateLinkShare(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Kind        string `json:"kind"`
		Ref         string `json:"ref"`
		Title       string `json:"title"`
		Subtitle    string `json:"subtitle"`
		Detail      string `json:"detail"`
		Accent      string `json:"accent"`
		Deep        string `json:"deep"`
		CoverBase64 string `json:"coverJpegBase64"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json")
		return
	}
	body.Kind = strings.ToLower(strings.TrimSpace(body.Kind))
	if _, ok := shareKinds[body.Kind]; !ok {
		writeError(w, http.StatusBadRequest, "unknown share kind")
		return
	}
	body.Ref = strings.TrimSpace(body.Ref)
	body.Deep = strings.TrimSpace(body.Deep)
	body.Title = clipText(body.Title, linkShareMaxText)
	switch {
	case body.Ref == "" || body.Title == "" || body.Deep == "":
		writeError(w, http.StatusBadRequest, "kind, ref, title and deep are required")
		return
	case len(body.Ref) > linkShareMaxRef:
		writeError(w, http.StatusBadRequest, "ref is too long")
		return
	case len(body.Deep) > linkShareMaxDeep:
		writeError(w, http.StatusBadRequest, "deep link is too long")
		return
	case !strings.HasPrefix(body.Deep, "drome://"):
		// Only ever hand people to the app, never to another site.
		writeError(w, http.StatusBadRequest, "deep link must open Boop")
		return
	case !deepMatchesKind(body.Kind, body.Ref, body.Deep):
		writeError(w, http.StatusBadRequest, "deep link doesn't open this "+body.Kind)
		return
	}
	accent := strings.TrimSpace(body.Accent)
	if !hexColor.MatchString(accent) {
		accent = ""
	}
	sh := &linkShare{
		Kind:     body.Kind,
		Ref:      body.Ref,
		Owner:    requestUser(r),
		Title:    body.Title,
		Subtitle: clipText(body.Subtitle, linkShareMaxText),
		Detail:   clipText(body.Detail, linkShareMaxText),
		Accent:   accent,
		Deep:     body.Deep,
	}
	if raw := strings.TrimSpace(body.CoverBase64); raw != "" {
		if i := strings.Index(raw, ","); i >= 0 && strings.Contains(raw[:i], "base64") {
			raw = raw[i+1:]
		}
		data, err := decodeBase64(raw)
		if err != nil {
			writeError(w, http.StatusBadRequest, "cover is not valid base64")
			return
		}
		if len(data) > linkShareMaxCover {
			writeError(w, http.StatusRequestEntityTooLarge, "cover is too large")
			return
		}
		if !bytes.HasPrefix(data, []byte{0xFF, 0xD8, 0xFF}) {
			writeError(w, http.StatusBadRequest, "cover must be a JPEG")
			return
		}
		sh.Cover = data
		sh.CoverType = "image/jpeg"
	}
	if err := s.store.upsertLinkShare(sh); err != nil {
		writeError(w, http.StatusInternalServerError, "could not save share")
		return
	}
	base := publicBaseURL(r)
	sh.CoverLen = len(sh.Cover)
	if saved, err := s.store.linkShare(sh.Token); err == nil {
		sh.CoverLen = saved.CoverLen
	}
	writeJSON(w, http.StatusCreated, map[string]string{
		"token":    sh.Token,
		"url":      linkShareURL(base, sh),
		"coverUrl": linkShareCoverURL(base, sh),
		"kind":     sh.Kind,
	})
}

// serveLinkSharePage answers /s/{token} for a link share; false when the
// token isn't one.
func (s *server) serveLinkSharePage(w http.ResponseWriter, r *http.Request, token string) bool {
	sh, err := s.store.linkShare(token)
	if err != nil {
		if !errors.Is(err, sql.ErrNoRows) {
			logf("link share %s: %v", token, err)
		}
		return false
	}
	w.Header().Set("Vary", "Accept")
	if wantsJSON(r) {
		w.Header().Set("Cache-Control", "no-store")
		writeJSON(w, http.StatusOK, map[string]string{
			"kind":     sh.Kind,
			"ref":      sh.Ref,
			"title":    sh.Title,
			"subtitle": sh.Subtitle,
			"deep":     sh.Deep,
			"token":    sh.Token,
		})
		return true
	}
	base := publicBaseURL(r)
	page, err := linkSharePageHTML(linkSharePage{
		Kind:     shareKinds[sh.Kind],
		Title:    sh.Title,
		Subtitle: sh.Subtitle,
		Detail:   sh.Detail,
		PageURL:  linkShareURL(base, sh),
		CoverURL: linkShareCoverURL(base, sh),
		HasCover: sh.HasCover,
		Deep:     sh.Deep,
		Accent:   sh.Accent,
	})
	if err != nil {
		logf("link share page %s: %v", token, err)
		http.Error(w, "could not render share", http.StatusInternalServerError)
		return true
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "public, max-age=300")
	_, _ = io.WriteString(w, page)
	return true
}

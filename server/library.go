package main

import (
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

func md5Hex(s string) string {
	sum := md5.Sum([]byte(s))
	return hex.EncodeToString(sum[:])
}

func envDuration(key string, fallback time.Duration) time.Duration {
	v := os.Getenv(key)
	if v == "" {
		return fallback
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return fallback
	}
	return d
}

func envInt(key string, fallback int) int {
	v := os.Getenv(key)
	if v == "" {
		return fallback
	}
	var n int
	if _, err := fmt.Sscanf(v, "%d", &n); err != nil || n <= 0 {
		return fallback
	}
	return n
}

// libraryWorker is what the companion knows about the shared library: the
// music folder, Navidrome (scans, playlists) and the credentials to reach it
// when no app request is in flight. It also checks the wishlist against the
// library (wishlist_check.go).
type libraryWorker struct {
	cfg       libraryConfig
	store     *wishlistStore
	navidrome *navidromeVerifier
	spotify   *spotifyClient
	baseURL   string
	lyrics    *lyricsSyncer

	// Last verified Subsonic creds from an authenticated app request. Used to
	// update Navidrome playlists when SCAN_USER is unset.
	operatorCredsMu sync.RWMutex
	operatorCreds   subsonicCreds
	operatorOK      bool

	checkMu sync.Mutex
}

type libraryConfig struct {
	MusicDir string
	// CheckInterval is how often wanted items are looked for in the library.
	CheckInterval time.Duration
}

func libraryConfigFromEnv() libraryConfig {
	return libraryConfig{
		MusicDir:      envOr("DROME_MUSIC_DIR", "/music"),
		CheckInterval: envDuration("DROME_WISHLIST_CHECK_INTERVAL", 5*time.Minute),
	}
}

func newLibraryWorker(cfg libraryConfig, store *wishlistStore, navidrome *navidromeVerifier, spotify *spotifyClient, baseURL string) *libraryWorker {
	return &libraryWorker{
		cfg:       cfg,
		store:     store,
		navidrome: navidrome,
		spotify:   spotify,
		baseURL:   baseURL,
	}
}

func (w *libraryWorker) setLyricsSyncer(syncer *lyricsSyncer) {
	if w == nil {
		return
	}
	w.lyrics = syncer
}

func maxDuration(a, b time.Duration) time.Duration {
	if a > b {
		return a
	}
	return b
}

func entryRecordingQuery(e *entry) recordingQuery {
	if e == nil {
		return recordingQuery{}
	}
	return recordingQuery{
		Title:          e.Title,
		Artist:         e.Artist,
		Album:          e.Album,
		AlbumArtist:    e.AlbumArtist,
		UPC:            e.UPC,
		ISRC:           e.ISRC,
		SpotifyAlbumID: e.SpotifyAlbumID,
	}
}

// alreadyHave reports whether the recording already exists under the intended
// album. Cross-album matches return false so the worker can place a tagged copy.
func (w *libraryWorker) alreadyHave(ctx context.Context, title, artist string) bool {
	return w.alreadyHaveOnAlbum(ctx, recordingQuery{Title: title, Artist: artist})
}

func (w *libraryWorker) alreadyHaveOnAlbum(ctx context.Context, q recordingQuery) bool {
	if strings.TrimSpace(q.Title) == "" && strings.TrimSpace(q.ISRC) == "" {
		return false
	}
	if recordingOwnedOnAlbum(w.cfg.MusicDir, q) {
		return true
	}
	// No album context → legacy title+artist ownership (playlist skips, etc.).
	if strings.TrimSpace(q.Album) == "" && strings.TrimSpace(q.UPC) == "" && strings.TrimSpace(q.SpotifyAlbumID) == "" {
		if diskHasTrack(w.cfg.MusicDir, q.Title, q.Artist) {
			return true
		}
		if w.navidrome == nil {
			return false
		}
		creds, ok := w.scanCreds()
		if !ok {
			return false
		}
		return w.navidrome.libraryOwns(ctx, creds.user, creds.token, creds.salt, q.Title, q.Artist)
	}
	return false
}

func (w *libraryWorker) rememberOperatorCreds(creds subsonicCreds) {
	if w == nil || creds.user == "" || creds.token == "" || creds.salt == "" {
		return
	}
	w.operatorCredsMu.Lock()
	first := !w.operatorOK
	w.operatorCreds = creds
	w.operatorOK = true
	w.operatorCredsMu.Unlock()
	persistOperatorCreds(creds)
	// First authenticated app session after boot: catch Navidrome playlists up
	// with files downloaded while SCAN_* / cached creds were unavailable.
	if first {
		go w.refreshAllMirroredPlaylists(context.Background())
	}
}

func (w *libraryWorker) scanCreds() (subsonicCreds, bool) {
	user := os.Getenv("DROME_NAVIDROME_SCAN_USER")
	pass := os.Getenv("DROME_NAVIDROME_SCAN_PASSWORD")
	if user != "" && pass != "" {
		salt := "drome-playlist"
		return subsonicCreds{user: user, token: md5Hex(pass + salt), salt: salt}, true
	}
	if w == nil {
		return subsonicCreds{}, false
	}
	w.operatorCredsMu.RLock()
	if w.operatorOK {
		c := w.operatorCreds
		w.operatorCredsMu.RUnlock()
		return c, true
	}
	w.operatorCredsMu.RUnlock()
	// Survive restarts so the morning Discover job can run without an open app.
	if c, ok := loadPersistedOperatorCreds(); ok {
		w.operatorCredsMu.Lock()
		w.operatorCreds = c
		w.operatorOK = true
		w.operatorCredsMu.Unlock()
		return c, true
	}
	return subsonicCreds{}, false
}

type persistedOperatorCreds struct {
	User  string `json:"user"`
	Token string `json:"token"`
	Salt  string `json:"salt"`
}

func operatorCredsPath() string {
	db := envOr("DROME_DB_PATH", "/data/drome.db")
	return filepath.Join(filepath.Dir(db), "operator-subsonic.json")
}

func persistOperatorCreds(creds subsonicCreds) {
	path := operatorCredsPath()
	raw, err := json.Marshal(persistedOperatorCreds{
		User: creds.user, Token: creds.token, Salt: creds.salt,
	})
	if err != nil {
		return
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return
	}
	_ = os.Rename(tmp, path)
}

func loadPersistedOperatorCreds() (subsonicCreds, bool) {
	raw, err := os.ReadFile(operatorCredsPath())
	if err != nil {
		return subsonicCreds{}, false
	}
	var c persistedOperatorCreds
	if json.Unmarshal(raw, &c) != nil || c.User == "" || c.Token == "" || c.Salt == "" {
		return subsonicCreds{}, false
	}
	return subsonicCreds{user: c.User, token: c.Token, salt: c.Salt}, true
}

// ensurePlaylistMirror creates a Navidrome playlist for the Spotify import
// when one is not mirrored yet. Prefer the scan user (admin) so songs can keep
// being appended during background downloads. Public only when the requester
// is not Charlie (see shareImportedPlaylist).
func (w *libraryWorker) ensurePlaylistMirror(ctx context.Context, owner, spotifyID, name string) {
	if w == nil || w.navidrome == nil || spotifyID == "" || !isRealSpotifyCatalogID(spotifyID) {
		return
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = "Spotify playlist"
	}
	if plID, _, err := w.store.playlistMirror(owner, spotifyID); err == nil && plID != "" {
		return
	}
	creds, ok := w.scanCreds()
	if !ok {
		return
	}
	id, _, err := w.navidrome.ensureNamedPlaylist(ctx, creds, name, owner, shareImportedPlaylist(owner))
	if err != nil {
		logf("ensure navidrome playlist %q: %v", name, err)
		return
	}
	if err := w.store.upsertPlaylistMirror(owner, spotifyID, id, name); err != nil {
		logf("save playlist mirror: %v", err)
	}
}

// syncSourcePlaylist adds a wished song that just turned up in the library to
// the Navidrome playlist mirroring the album or playlist it was wished from.
//
// source carries source_playlist_* / owner; library carries the title/artist
// to look up in Navidrome (often the same row, or a Spotify Singles alternate).
func (w *libraryWorker) syncSourcePlaylist(ctx context.Context, source, library *entry, waitForScan bool) {
	if w == nil || source == nil || source.SourcePlaylistID == "" {
		return
	}
	if library == nil {
		library = source
	}
	name := source.SourcePlaylistName
	if strings.TrimSpace(name) == "" {
		name = "Spotify playlist"
	}
	w.ensurePlaylistMirror(ctx, source.Owner, source.SourcePlaylistID, name)
	w.addEntryToNavidromePlaylist(ctx, source, library, waitForScan)
	w.syncNavidromePlaylistFromSpotify(ctx, source.Owner, source.SourcePlaylistID, name, waitForScan)
}

func (w *libraryWorker) addEntryToNavidromePlaylist(ctx context.Context, source, library *entry, waitForScan bool) {
	if w.navidrome == nil || source == nil || library == nil || source.SourcePlaylistID == "" || strings.TrimSpace(library.Title) == "" {
		return
	}
	creds, ok := w.scanCreds()
	if !ok {
		logf("playlist API sync skipped for %q (no DROME_NAVIDROME_SCAN_* and no cached app credentials yet)", source.SourcePlaylistName)
		return
	}
	plID, name, err := w.store.playlistMirror(source.Owner, source.SourcePlaylistID)
	if err != nil {
		logf("playlist mirror lookup: %v", err)
		return
	}
	if plID == "" {
		name = source.SourcePlaylistName
		if strings.TrimSpace(name) == "" {
			name = "Spotify playlist"
		}
		id, _, perr := w.navidrome.ensureNamedPlaylist(ctx, creds, name, source.Owner, shareImportedPlaylist(source.Owner))
		if perr != nil {
			logf("ensure navidrome playlist %q: %v", name, perr)
			return
		}
		plID = id
		_ = w.store.upsertPlaylistMirror(source.Owner, source.SourcePlaylistID, plID, name)
	}
	attempts := 1
	if waitForScan {
		attempts = 30 // ~60s — Navidrome scans can lag behind startScan
	}
	titles := []string{library.Title}
	artists := []string{library.Artist}
	if source.Title != library.Title || source.Artist != library.Artist {
		titles = append(titles, source.Title)
		artists = append(artists, source.Artist)
	}
	var last error
	for i := 0; i < attempts; i++ {
		for j := range titles {
			last = w.navidrome.addTrackToNamedPlaylist(ctx, creds, plID, titles[j], artists[j])
			if last == nil {
				logf("added %q — %q to navidrome playlist %q", artists[j], titles[j], name)
				return
			}
		}
		if i+1 == attempts {
			break
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(2 * time.Second):
		}
	}
	logf("add %q to playlist: %v", library.Title, last)
}

// syncNavidromePlaylistFromSpotify appends every Spotify playlist track that
// is already findable in Navidrome, so the API playlist catches up with the
// .m3u8 after each download — not only the single track that just finished.
func (w *libraryWorker) syncNavidromePlaylistFromSpotify(ctx context.Context, owner, spotifyID, name string, waitForScan bool) {
	if w == nil || w.navidrome == nil || w.spotify == nil || spotifyID == "" {
		return
	}
	creds, ok := w.scanCreds()
	if !ok {
		return
	}
	plID, mirroredName, err := w.store.playlistMirror(owner, spotifyID)
	if err != nil {
		return
	}
	if strings.TrimSpace(name) == "" {
		name = mirroredName
	}
	if name == "" {
		name = "Spotify playlist"
	}
	if plID == "" {
		id, _, perr := w.navidrome.ensureNamedPlaylist(ctx, creds, name, owner, shareImportedPlaylist(owner))
		if perr != nil {
			logf("ensure navidrome playlist %q: %v", name, perr)
			return
		}
		plID = id
		_ = w.store.upsertPlaylistMirror(owner, spotifyID, plID, name)
	}
	_, tracks, err := w.spotify.playlistTracks(ctx, spotifyID)
	if err != nil || len(tracks) == 0 {
		return
	}
	have, _ := w.navidrome.playlistSongIDs(ctx, creds, plID)
	if have == nil {
		have = map[string]struct{}{}
	}
	rounds := 1
	if waitForScan {
		rounds = 8
	}
	var added int
	for round := 0; round < rounds; round++ {
		var toAdd []string
		for _, t := range tracks {
			sid := w.navidrome.findSongID(ctx, creds.user, creds.token, creds.salt, t.Title, t.Artist)
			if sid == "" {
				continue
			}
			if _, ok := have[sid]; ok {
				continue
			}
			toAdd = append(toAdd, sid)
			have[sid] = struct{}{}
		}
		if len(toAdd) > 0 {
			if err := w.navidrome.addSongsToPlaylist(ctx, creds, plID, toAdd); err != nil {
				logf("sync navidrome playlist %q: %v", name, err)
				return
			}
			added += len(toAdd)
		}
		if round+1 == rounds {
			break
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(2 * time.Second):
		}
	}
	if added > 0 {
		logf("synced %d new track(s) into navidrome playlist %q (now %d known)", added, name, len(have))
	}
}

func (w *libraryWorker) refreshAllMirroredPlaylists(ctx context.Context) {
	if w == nil || w.store == nil {
		return
	}
	mirrors, err := w.store.listPlaylistMirrors()
	if err != nil {
		logf("list playlist mirrors: %v", err)
		return
	}
	for _, m := range mirrors {
		select {
		case <-ctx.Done():
			return
		default:
		}
		if !isRealSpotifyCatalogID(m.SpotifyID) {
			logf("dropping non-Spotify playlist mirror %q (%s)", m.Name, m.SpotifyID)
			_ = w.store.deletePlaylistMirror(m.Owner, m.SpotifyID)
			continue
		}
		name := m.Name
		if strings.TrimSpace(name) == "" {
			name = "Spotify playlist"
		}
		w.syncNavidromePlaylistFromSpotify(ctx, m.Owner, m.SpotifyID, name, false)
	}
}

// triggerScan asks Navidrome to rescan via the OpenSubsonic startScan endpoint
// using optional admin credentials. If unset, we rely on ND_SCANSCHEDULE.
func (w *libraryWorker) triggerScan(ctx context.Context) error {
	user := os.Getenv("DROME_NAVIDROME_SCAN_USER")
	pass := os.Getenv("DROME_NAVIDROME_SCAN_PASSWORD")
	if user == "" || pass == "" {
		return fmt.Errorf("DROME_NAVIDROME_SCAN_USER/PASSWORD not set")
	}

	salt := fmt.Sprintf("drome%d", time.Now().UnixNano())
	sum := md5Hex(pass + salt)

	q := url.Values{}
	q.Set("u", user)
	q.Set("t", sum)
	q.Set("s", salt)
	q.Set("v", "1.16.1")
	q.Set("c", "drome-server")
	q.Set("f", "json")

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, w.baseURL+"/rest/startScan?"+q.Encode(), nil)
	if err != nil {
		return err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	var body struct {
		SubsonicResponse struct {
			Status string `json:"status"`
			Error  struct {
				Message string `json:"message"`
			} `json:"error"`
		} `json:"subsonic-response"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return err
	}
	if body.SubsonicResponse.Status != "ok" {
		return fmt.Errorf("%s", body.SubsonicResponse.Error.Message)
	}
	logf("navidrome library scan started")
	return nil
}

func truncate(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

// Amazon Music stages files as {ASIN}.flac (e.g. B0D16T2QXP.flac); those are
// half-finished copies, not library songs.
var amazonASINBaseNameRe = regexp.MustCompile(`(?i)^B[0-9A-Z]{9}$`)

func IsAmazonASINBaseName(base string) bool {
	base = strings.TrimSpace(base)
	if base == "" {
		return false
	}
	if i := strings.IndexByte(base, '_'); i > 0 {
		base = base[:i]
	}
	return amazonASINBaseNameRe.MatchString(base)
}

package main

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

func md5Hex(s string) string {
	sum := md5.Sum([]byte(s))
	return hex.EncodeToString(sum[:])
}

// download statuses persisted on wishlist entries.
const (
	statusQueued      = "queued"
	statusDownloading = "downloading"
	statusDone        = "done"
	statusFailed      = "failed"
	statusSkipped     = "skipped"
)

type downloadConfig struct {
	Enabled  bool
	MusicDir string
	// RemoteMusicDir is the pre-transcoded MP3 mirror (Funnel guests). When
	// placing a recording under a second album, we copy the matching MP3 too.
	RemoteMusicDir string
	SpotiflacBin   string
	RetagBin       string
	GenreBin       string
	// AudioTagBin writes BPM / ReplayGain / MOOD tags after each download
	// (drome-audio-tag). Empty skips it (DROME_AUDIO_TAG=false).
	AudioTagBin     string
	AudioTagTimeout time.Duration
	Services        []string
	Timeout        time.Duration
	MaxAttempts    int
	RetryBase      time.Duration
	// MaxTransientRetries caps verification/timeout/network auto-retries,
	// which do not burn MaxAttempts. Escalation fires well before this.
	MaxTransientRetries int
	// IncidentDir receives JSON incidents for terminal / repeated failures.
	// A host watcher (scripts/download_incident_agent.py) turns those into a
	// Cursor agent run. Empty disables incident files.
	IncidentDir string
	// EscalationWebhook optionally receives the same incident JSON by POST
	// (e.g. a Cursor Automation webhook trigger).
	EscalationWebhook string
	// SingleAlternates: when a Spotify Singles exclusive fails every provider,
	// search Spotify for the nearest non-exclusive recording and download that.
	SingleAlternates bool
}

func downloadConfigFromEnv() downloadConfig {
	enabled := strings.ToLower(envOr("DROME_AUTO_DOWNLOAD", "true"))
	alts := strings.ToLower(envOr("DROME_SPOTIFY_SINGLE_ALTERNATES", "true"))
	cfg := downloadConfig{
		Enabled:          enabled == "1" || enabled == "true" || enabled == "yes",
		MusicDir:         envOr("DROME_MUSIC_DIR", "/music"),
		RemoteMusicDir:   envOr("DROME_REMOTE_MUSIC_DIR", ""),
		SpotiflacBin:     envOr("DROME_SPOTIFLAC_BIN", "mornye"),
		RetagBin:         envOr("DROME_RETAG_BIN", "drome-retag"),
		GenreBin:         envOr("DROME_GENRE_BIN", "drome-genre-tag"),
		AudioTagBin:      envOr("DROME_AUDIO_TAG_BIN", "drome-audio-tag"),
		AudioTagTimeout:  envDuration("DROME_AUDIO_TAG_TIMEOUT", 20*time.Minute),
		Timeout:             envDuration("DROME_DOWNLOAD_TIMEOUT", 45*time.Minute),
		MaxAttempts:         envInt("DROME_DOWNLOAD_MAX_ATTEMPTS", 5),
		RetryBase:           envDuration("DROME_DOWNLOAD_RETRY_BASE", 2*time.Minute),
		MaxTransientRetries: envInt("DROME_DOWNLOAD_MAX_TRANSIENT_RETRIES", 10),
		IncidentDir:         envOr("DROME_DOWNLOAD_INCIDENT_DIR", "/data/download-incidents"),
		EscalationWebhook:   strings.TrimSpace(os.Getenv("DROME_DOWNLOAD_ESCALATION_WEBHOOK")),
		SingleAlternates:    alts == "1" || alts == "true" || alts == "yes",
	}
	// Default omits youtube: with --quality LOSSLESS --no-fallback, YouTube
	// cannot satisfy the tier and only burns Turnstile time / risk of junk.
	raw := envOr("DROME_SPOTIFLAC_SERVICES", "tidal,qobuz,amazon,deezer")
	for _, part := range strings.Split(raw, ",") {
		part = strings.TrimSpace(part)
		if part != "" {
			cfg.Services = append(cfg.Services, part)
		}
	}
	if len(cfg.Services) == 0 {
		cfg.Services = []string{"tidal", "qobuz", "amazon", "deezer"}
	}
	if cfg.MaxAttempts < 1 {
		cfg.MaxAttempts = 1
	}
	if !envBool("DROME_AUDIO_TAG", true) {
		cfg.AudioTagBin = ""
	}
	return cfg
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

// downloadWorker serializes SpotiFLAC jobs so we don't hammer providers.
// The queue lives in SQLite, so jobs survive process restarts and outages.
type downloadWorker struct {
	cfg       downloadConfig
	store     *wishlistStore
	navidrome *navidromeVerifier
	spotify   *spotifyClient
	baseURL   string
	lyrics    *lyricsSyncer

	mu     sync.Mutex
	wake   chan struct{}
	closed bool

	// Pace Mornye jobs so the signed-session / link-resolver APIs (api.zarz.moe)
	// don't 429 mid-queue and make every subsequent provider look "not found".
	jobGap time.Duration

	// Last verified Subsonic creds from an authenticated app request. Used to
	// update Navidrome playlists after downloads when SCAN_USER is unset.
	operatorCredsMu sync.RWMutex
	operatorCreds   subsonicCreds
	operatorOK      bool

	// Live progress for GET /wishlist/downloads (and status_msg on the active row).
	progress progressState
}

func newDownloadWorker(cfg downloadConfig, store *wishlistStore, navidrome *navidromeVerifier, spotify *spotifyClient, baseURL string) *downloadWorker {
	return &downloadWorker{
		cfg:       cfg,
		store:     store,
		navidrome: navidrome,
		spotify:   spotify,
		baseURL:   baseURL,
		wake:      make(chan struct{}, 1),
		jobGap:    envDuration("DROME_DOWNLOAD_JOB_GAP", 8*time.Second),
	}
}

func (w *downloadWorker) setLyricsSyncer(syncer *lyricsSyncer) {
	if w == nil {
		return
	}
	w.lyrics = syncer
}

func (w *downloadWorker) kick() {
	select {
	case w.wake <- struct{}{}:
	default:
	}
}

func (w *downloadWorker) Close() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return
	}
	w.closed = true
	close(w.wake)
}

func (w *downloadWorker) Run(ctx context.Context) {
	if !w.cfg.Enabled {
		logf("auto-download disabled (DROME_AUTO_DOWNLOAD=false)")
		return
	}
	logf("auto-download enabled → %s via %s (%s); retag=%s maxAttempts=%d",
		w.cfg.MusicDir, w.cfg.SpotiflacBin, strings.Join(w.cfg.Services, ","),
		w.cfg.RetagBin, w.cfg.MaxAttempts)

	// Recover jobs interrupted by a previous restart; re-arm due retries.
	if n, err := w.store.requeueDownloading(); err != nil {
		logf("requeue downloading: %v", err)
	} else if n > 0 {
		logf("re-queued %d interrupted download(s)", n)
	}
	if n, err := w.store.requeueDueRetries(w.cfg.MaxAttempts); err != nil {
		logf("requeue retries: %v", err)
	} else if n > 0 {
		logf("re-queued %d failed download(s) ready for retry", n)
	}
	// Rebuild managed playlist .m3u8s (and Navidrome mirrors when possible)
	// so newly downloaded tracks aren't stuck behind the import-time snapshot.
	go w.refreshAllMirroredPlaylists(ctx)
	w.kick()

	ticker := time.NewTicker(45 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case _, ok := <-w.wake:
			if !ok {
				return
			}
		case <-ticker.C:
			if n, err := w.store.requeueDueRetries(w.cfg.MaxAttempts); err != nil {
				logf("requeue retries: %v", err)
			} else if n > 0 {
				logf("re-queued %d due retry download(s)", n)
			}
		}
		for {
			e, err := w.store.nextQueued()
			if err != nil {
				logf("poll queue: %v", err)
				break
			}
			if e == nil {
				break
			}
			w.process(ctx, e)
			if w.jobGap > 0 {
				select {
				case <-ctx.Done():
					return
				case <-time.After(w.jobGap):
				}
			}
		}
	}
}

func (w *downloadWorker) process(parent context.Context, e *entry) {
	attempt := e.Attempts + 1

	// Legacy whole-album / whole-playlist jobs expand without SpotiFLAC, so do
	// that before provider-cooldown gating (no Turnstile needed to list tracks).
	if e.Kind == "album" || e.Kind == "playlist" {
		logf("download expand id=%d %s %q — %q", e.ID, e.Kind, e.Artist, e.Title)
		_ = w.store.setStatus(e.ID, statusDownloading, "expanding to per-track downloads")
		ctx, cancel := context.WithTimeout(parent, 2*time.Minute)
		defer cancel()
		n, err := w.expandGroupedEntry(ctx, e)
		if err != nil {
			w.fail(e, attempt, err)
			return
		}
		logf("expanded %s id=%d into %d track download(s); removing parent", e.Kind, e.ID, n)
		if err := w.store.delete(e.ID); err != nil {
			_ = w.store.setStatus(e.ID, statusDone, fmt.Sprintf("expanded to %d tracks", n))
		}
		w.kick()
		return
	}

	// Respect SpotiFLAC verification cooldowns before burning an attempt.
	if wait := w.providerCooldownRemaining(); wait > 0 {
		msg := fmt.Sprintf("waiting for SpotiFLAC verification slot (%s)", wait.Round(time.Second))
		logf("download defer id=%d attempt=%d/%d %s — cooldown %s",
			e.ID, e.Attempts, w.cfg.MaxAttempts, e.Title, wait.Round(time.Second))
		if err := w.store.scheduleRetry(e.ID, msg, e.Attempts, wait); err != nil {
			logf("schedule cooldown retry id=%d: %v", e.ID, err)
		}
		return
	}

	logf("download start id=%d attempt=%d/%d %s %q — %q",
		e.ID, attempt, w.cfg.MaxAttempts, e.Kind, e.Artist, e.Title)
	w.beginProgress(e, attempt)
	defer w.endProgress()
	_ = w.store.setStatus(e.ID, statusDownloading, "starting")

	ctx, cancel := context.WithTimeout(parent, w.cfg.Timeout)
	defer cancel()

	started := time.Now()
	if w.spotify != nil && e.Kind != "playlist" {
		w.setPhase("metadata", "resolving Spotify metadata")
		w.spotify.completeEntry(ctx, e)
		if err := w.store.updateMetadata(e); err != nil {
			logf("update metadata id=%d: %v", e.ID, err)
		}
	}

	if e.Kind == "track" {
		q := entryRecordingQuery(e)
		// Always scrub junk first so a WebM-as-opus cannot look like "already have".
		w.removeJunkStubsFor(q)
		if hit := findLibraryRecording(w.cfg.MusicDir, q); hit != nil && hit.SameAlbum {
			if !audioFileLooksLibraryQuality(hit.Path) {
				logf("remove invalid already-have %s for id=%d", hit.Path, e.ID)
				_ = os.Remove(hit.Path)
			} else {
				logf("skip download id=%d already on album %q — %q / %q", e.ID, hit.Album, e.Artist, e.Title)
				// Still retag so leftover Mornye release tags (date/tracktotal/label)
				// cannot leave Navidrome showing two albums for one folder.
				w.setPhase("retag", "unifying existing album tags")
				if err := w.retagExisting(ctx, e, hit.Path); err != nil {
					// Never drop the wishlist row with broken tags — retry retag.
					w.fail(e, attempt, fmt.Errorf("retag existing: %w", err))
					return
				}
				if err := verifyTrackInLibrary(w.cfg.MusicDir, e); err != nil {
					w.fail(e, attempt, fmt.Errorf("accept existing: %w", err))
					return
				}
				w.setPhase("skipped", "already in library")
				w.syncSourcePlaylist(ctx, e, e, false)
				if err := w.triggerScan(parent); err != nil {
					logf("navidrome scan trigger: %v", err)
				}
				if err := w.store.delete(e.ID); err != nil {
					_ = w.store.setStatus(e.ID, statusSkipped, "already in library")
				}
				return
			}
		}
		if hit := recordingExistsElsewhere(w.cfg.MusicDir, q); hit != nil {
			logf("place recording copy id=%d from %s → album %q", e.ID, hit.Rel, e.Album)
			w.setPhase("place-copy", "reusing existing recording under new album")
			res, err := w.placeRecordingCopy(ctx, e, hit.Path)
			if err != nil {
				w.fail(e, attempt, fmt.Errorf("place recording copy: %w", err))
				return
			}
			logf("place recording ok id=%d action=%s dest=%s remote=%s",
				e.ID, res.Action, res.Dest, res.Remote)
			// The copy keeps the source's mtime, so tag it by path.
			w.setPhase("analyze", "measuring tempo, loudness and mood")
			if err := w.tagAudioPaths(parent, res.Dest); err != nil {
				logf("audio tags id=%d: %v", e.ID, err)
			}
			w.setPhase("scan", "triggering Navidrome scan")
			if err := w.triggerScan(parent); err != nil {
				logf("navidrome scan trigger: %v (library will pick up on next scheduled scan)", err)
			}
			w.setPhase("finishing", "syncing playlists")
			w.syncSourcePlaylist(parent, e, e, true)
			if err := w.store.recordArrival(e, time.Now()); err != nil {
				logf("record arrival id=%d: %v", e.ID, err)
			}
			if err := w.store.delete(e.ID); err != nil {
				logf("delete completed wishlist entry id=%d: %v", e.ID, err)
				_ = w.store.setAcquired(e.ID, true)
				_ = w.store.setStatus(e.ID, statusDone, "placed album copy")
			}
			return
		}
	}

	w.setPhase("spotiflac", "running SpotiFLAC")
	retagEntry := *e
	if err := w.runSpotiflac(ctx, e.SpotifyURL); err != nil {
		origErr := err
		alt, altErr := w.trySpotifySingleAlternate(ctx, e, origErr)
		if alt == nil {
			if altErr != nil {
				logf("spotify single alternate id=%d: %v", e.ID, altErr)
			}
			w.fail(e, attempt, origErr)
			return
		}
		logf("download alternate id=%d %q — %q → %q — %q",
			e.ID, e.Artist, e.Title, alt.Artist, alt.Title)
		w.setPhase("spotiflac", fmt.Sprintf("alternate: %s — %s", alt.Artist, alt.Title))
		_ = w.store.setStatus(e.ID, statusDownloading,
			fmt.Sprintf("Spotify Single unavailable; trying alternate %s — %s", alt.Artist, alt.Title))
		if err := w.runSpotiflac(ctx, alt.SpotifyURL); err != nil {
			w.fail(e, attempt, fmt.Errorf("%v; alternate also failed: %w", origErr, err))
			return
		}
		// Tag/file as the alternate recording (honest library metadata).
		retagEntry.SpotifyID = alt.SpotifyID
		retagEntry.SpotifyURL = alt.SpotifyURL
		retagEntry.Title = alt.Title
		retagEntry.Artist = alt.Artist
		retagEntry.Album = alt.Album
		retagEntry.CoverURL = alt.CoverURL
	}

	w.setPhase("retag", "applying Spotify tags")
	if err := w.retagRecent(ctx, &retagEntry, started); err != nil {
		// Audio may already be on disk — still treat as failure so we retry
		// retag rather than deleting the wishlist row with broken tags.
		w.fail(e, attempt, fmt.Errorf("retag: %w", err))
		return
	}

	// Hard accept gate: never clear the wishlist unless the library has a
	// usable file with basic identity tags for this recording.
	w.setPhase("verify", "confirming library audio")
	if err := verifyTrackInLibrary(w.cfg.MusicDir, &retagEntry); err != nil {
		w.removeJunkStubsFor(entryRecordingQuery(&retagEntry))
		w.fail(e, attempt, fmt.Errorf("accept: %w", err))
		return
	}

	w.setPhase("genre", "looking up genre")
	if err := w.tagGenreRecent(ctx, &retagEntry, started); err != nil {
		// Genre is best-effort — don't fail the download over a Discogs blip.
		logf("genre tag id=%d: %v", e.ID, err)
	}

	// Amazon stages as {ASIN}.flac; if rename/embed was soft-failed upstream,
	// drop dupes next to a good file or fail so we don't keep B0… / Unknown tracks.
	w.setPhase("cleanup", "checking for leftover ASINs")
	if err := cleanupRecentASINLeftovers(w.cfg.MusicDir, started); err != nil {
		w.fail(e, attempt, err)
		return
	}

	// Best-effort LRCLIB sidecar (prefer word-synced) before Navidrome scans.
	w.setPhase("lyrics", "fetching synced lyrics")
	if w.lyrics != nil {
		w.lyrics.syncRecentAfterDownload(ctx, retagEntry.Title, retagEntry.Artist, retagEntry.Album, started)
	}

	// Tempo / loudness / mood tags for the Vibe Tuner, before Navidrome scans.
	w.setPhase("analyze", "measuring tempo, loudness and mood")
	if err := w.tagAudioRecent(parent, started); err != nil {
		logf("audio tags id=%d: %v", e.ID, err)
	}

	logf("download done id=%d — removing from wishlist", e.ID)
	w.setPhase("scan", "triggering Navidrome scan")
	if err := w.triggerScan(parent); err != nil {
		logf("navidrome scan trigger: %v (library will pick up on next scheduled scan)", err)
	}
	w.setPhase("finishing", "syncing playlists")
	if e.Kind == "playlist" {
		w.syncWholePlaylist(parent, e)
	} else {
		// Use retagEntry (may be a Spotify Singles alternate) so findSongID
		// matches the file we actually wrote; still refresh the source playlist.
		w.syncSourcePlaylist(parent, e, &retagEntry, true)
	}
	// Tags as written (retagEntry may be a Spotify Singles alternate).
	if err := w.store.recordArrival(&retagEntry, time.Now()); err != nil {
		logf("record arrival id=%d: %v", e.ID, err)
	}
	if err := w.store.delete(e.ID); err != nil {
		logf("delete completed wishlist entry id=%d: %v", e.ID, err)
		_ = w.store.setAcquired(e.ID, true)
		_ = w.store.setStatus(e.ID, statusDone, "")
	}
}

// expandGroupedEntry turns a whole-album / whole-playlist wishlist row into
// per-track queued downloads so each song retries independently.
func (w *downloadWorker) expandGroupedEntry(ctx context.Context, e *entry) (int, error) {
	if w.spotify == nil {
		return 0, fmt.Errorf("spotify client unavailable to expand %s", e.Kind)
	}
	var (
		name        string
		albumArtist string
		cover       string
		tracks      []playlistTrack
		err         error
	)
	switch e.Kind {
	case "album":
		name, albumArtist, cover, tracks, err = w.spotify.albumTracks(ctx, e.SpotifyID)
	case "playlist":
		name, tracks, err = w.spotify.playlistTracks(ctx, e.SpotifyID)
	default:
		return 0, fmt.Errorf("cannot expand kind %q", e.Kind)
	}
	if err != nil {
		return 0, err
	}
	if name == "" {
		name = e.Title
	}
	if name == "" {
		name = "Spotify " + e.Kind
	}
	status := statusQueued
	if !w.cfg.Enabled {
		status = statusSkipped
	}
	now := time.Now()
	added := 0
	for _, t := range tracks {
		if strings.TrimSpace(t.Title) == "" || t.SpotifyID == "" {
			continue
		}
		if t.Album == "" && e.Kind == "album" {
			t.Album = name
		}
		if t.AlbumArtist == "" {
			t.AlbumArtist = albumArtist
		}
		if t.CoverURL == "" {
			t.CoverURL = cover
		}
		te := entry{
			Owner:              e.Owner,
			Kind:               "track",
			SpotifyID:          t.SpotifyID,
			SpotifyURL:         t.SpotifyURL,
			Title:              t.Title,
			Artist:             t.Artist,
			AlbumArtist:        t.AlbumArtist,
			Album:              t.Album,
			UPC:                t.UPC,
			ISRC:               t.ISRC,
			SpotifyAlbumID:     t.SpotifyAlbumID,
			CoverURL:           t.CoverURL,
			Status:             status,
			SourcePlaylistID:   e.SpotifyID,
			SourcePlaylistName: name,
			CreatedAt:          now,
		}
		if recordingOwnedOnAlbum(w.cfg.MusicDir, entryRecordingQuery(&te)) {
			continue
		}
		if existing, err := w.store.findActiveByTitleArtistAlbum(e.Owner, "track", t.Title, t.Artist, t.Album); err == nil && existing != nil {
			continue
		}
		if te.SpotifyURL == "" {
			te.SpotifyURL = "https://open.spotify.com/track/" + t.SpotifyID
		}
		if err := w.store.insert(&te); err != nil {
			logf("expand insert track %s: %v", t.SpotifyID, err)
			continue
		}
		added++
	}
	if e.Kind == "playlist" {
		w.ensurePlaylistMirror(ctx, e.Owner, e.SpotifyID, name)
		if path, err := w.writePlaylistFileNow(ctx, e.Owner, e.SpotifyID, name); err != nil {
			logf("write playlist file %q: %v", name, err)
		} else if path != "" {
			logf("playlist file ready %q → %s", name, path)
		}
	}
	if added == 0 && len(tracks) > 0 {
		// Everything already owned / queued — still treat expand as success.
		return 0, nil
	}
	if added == 0 {
		return 0, fmt.Errorf("%s %s expanded to 0 tracks", e.Kind, e.SpotifyID)
	}
	return added, nil
}

// escalationTransientThreshold is how many infrastructure failures in a row
// before we also file an agent incident (auto-retry keeps going regardless).
const escalationTransientThreshold = 3

func (w *downloadWorker) fail(e *entry, attempt int, err error) {
	msg := truncate(err.Error(), 500)
	class := classifyDownloadError(msg)

	// Infrastructure failures (Turnstile pauses, timeouts, Mornye "Critical
	// error", network/5xx) are not a bad track: auto-retry with escalating
	// backoff WITHOUT burning the real attempt budget, so a flaky hour can
	// never permanently fail a good track. The stored message is friendly —
	// the raw "Critical error" text stays in the server log / incident file.
	if class == errClassVerification || class == errClassTransient {
		count := e.TransientAttempts + 1
		maxTransient := w.cfg.MaxTransientRetries
		if maxTransient < 1 {
			maxTransient = 10
		}
		if count >= maxTransient {
			logf("download failed id=%d transient budget exhausted (%d): %v", e.ID, count, err)
			if markErr := w.store.markFailed(e.ID, msg, w.cfg.MaxAttempts, w.cfg.MaxAttempts, 0); markErr != nil {
				logf("mark failed id=%d: %v", e.ID, markErr)
			}
			w.escalateDownload(e, msg, class, count, true)
			return
		}
		backoff := w.transientBackoff(count, msg)
		friendly := fmt.Sprintf("Auto-retrying — temporary provider error (%s), try %d/%d in %s. No action needed.",
			class, count, maxTransient, backoff.Round(time.Second))
		logf("download defer id=%d attempt=%d/%d %s #%d — %s (retry in %s)",
			e.ID, e.Attempts, w.cfg.MaxAttempts, class, count, truncate(msg, 120), backoff.Round(time.Second))
		if markErr := w.store.scheduleTransientRetry(e.ID, friendly, e.Attempts, count, backoff); markErr != nil {
			logf("schedule transient retry id=%d: %v", e.ID, markErr)
		}
		if count >= escalationTransientThreshold {
			w.escalateDownload(e, msg, class, count, false)
		}
		return
	}

	backoff := w.retryBackoff(attempt, err.Error())
	terminal := attempt >= w.cfg.MaxAttempts
	logf("download failed id=%d attempt=%d: %v (retry in %s)", e.ID, attempt, err, backoff.Round(time.Second))
	if markErr := w.store.markFailed(e.ID, msg, attempt, w.cfg.MaxAttempts, backoff); markErr != nil {
		logf("mark failed id=%d: %v", e.ID, markErr)
	}
	// Terminal failures, and repeat local code/config bugs (retag CLI etc.),
	// are what a Cursor agent can actually fix — file an incident.
	if terminal || (class == errClassConfig && attempt >= 2) {
		w.escalateDownload(e, msg, class, e.TransientAttempts, terminal)
	}
}

// transientBackoff escalates by consecutive transient count (2m, 4m, 8m…,
// capped 2h), honoring any longer provider verification hint.
func (w *downloadWorker) transientBackoff(count int, msg string) time.Duration {
	exp := w.cfg.RetryBase
	if exp <= 0 {
		exp = 2 * time.Minute
	}
	shift := count - 1
	if shift > 5 {
		shift = 5
	}
	if shift > 0 {
		exp *= time.Duration(1 << shift)
	}
	if provider := maxDuration(parseProviderRetryAfter(msg), w.providerCooldownRemaining()); provider > 0 {
		provider += 30 * time.Second
		if provider > exp {
			exp = provider
		}
	}
	if exp > 2*time.Hour {
		exp = 2 * time.Hour
	}
	return exp
}

// trySpotifySingleAlternate returns a nearest non-exclusive Spotify recording
// when the wishlist track looks like a Spotify Single and providers reported
// "not available" / no match. Nil means "don't alternate; fail as usual".
func (w *downloadWorker) trySpotifySingleAlternate(ctx context.Context, e *entry, downloadErr error) (*searchHit, error) {
	if w == nil || e == nil || !w.cfg.SingleAlternates || w.spotify == nil {
		return nil, nil
	}
	if e.Kind != "track" || !isSpotifyExclusiveTitle(e.Title, e.Album) {
		return nil, nil
	}
	msg := strings.ToLower(downloadErr.Error())
	if !strings.Contains(msg, "not available") &&
		!strings.Contains(msg, "providers failed") &&
		!strings.Contains(msg, "not_found") &&
		!strings.Contains(msg, "no verified") &&
		!strings.Contains(msg, "0 successful") {
		return nil, nil
	}
	return w.spotify.findNearestSpotifyAlternate(ctx, e)
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func maxDuration(a, b time.Duration) time.Duration {
	if a > b {
		return a
	}
	return b
}

// retryBackoff picks the later of exponential backoff and any SpotiFLAC
// provider verification cooldown parsed from the error / local backoff files.
func (w *downloadWorker) retryBackoff(attempt int, errMsg string) time.Duration {
	exp := w.cfg.RetryBase * time.Duration(1<<min(attempt-1, 4))
	if exp > 30*time.Minute {
		exp = 30 * time.Minute
	}
	provider := maxDuration(parseProviderRetryAfter(errMsg), w.providerCooldownRemaining())
	if provider > 0 {
		provider += 30 * time.Second // wake slightly after not_before
	}
	if provider > exp {
		if provider > 2*time.Hour {
			provider = 2 * time.Hour
		}
		return provider
	}
	return exp
}

func (w *downloadWorker) spotiflacHome() string {
	// Mornye stores extensions + signed sessions under ~/.mornye (or
	// $MORNYE_DATA_DIR). Fall back to the legacy SpotiFLAC path.
	if d := strings.TrimSpace(os.Getenv("MORNYE_DATA_DIR")); d != "" {
		return d
	}
	if h := strings.TrimSpace(os.Getenv("HOME")); h != "" {
		mornye := filepath.Join(h, ".mornye")
		if st, err := os.Stat(mornye); err == nil && st.IsDir() {
			return mornye
		}
		legacy := filepath.Join(h, ".spotiflac")
		if st, err := os.Stat(legacy); err == nil && st.IsDir() {
			return legacy
		}
		return mornye
	}
	return "/home/drome/.mornye"
}

func (w *downloadWorker) providerCooldownRemaining() time.Duration {
	return spotiflacAuthBackoffRemaining(w.spotiflacHome(), time.Now())
}

var providerRetryAfterRe = regexp.MustCompile(`(?i)(?:next try in|verification paused)\s*(?:after a failed attempt[^0-9]{0,60})?(\d+)\s*(hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b`)

// parseProviderRetryAfter extracts the longest "next try in N min" style delay
// from SpotiFLAC / extension error text.
func parseProviderRetryAfter(msg string) time.Duration {
	clean := stripANSI(msg)
	var best time.Duration
	for _, m := range providerRetryAfterRe.FindAllStringSubmatch(clean, -1) {
		if len(m) < 3 {
			continue
		}
		n, err := strconv.Atoi(m[1])
		if err != nil || n <= 0 {
			continue
		}
		unit := strings.ToLower(m[2])
		var d time.Duration
		switch {
		case strings.HasPrefix(unit, "h"):
			d = time.Duration(n) * time.Hour
		case strings.HasPrefix(unit, "m"):
			d = time.Duration(n) * time.Minute
		default:
			d = time.Duration(n) * time.Second
		}
		if d > best {
			best = d
		}
	}
	return best
}

type authBackoffFile struct {
	Failures  int     `json:"failures"`
	NotBefore float64 `json:"not_before"`
}

// spotiflacAuthBackoffRemaining returns how long until local SpotiFLAC
// signed-session auth backoff files allow another verification attempt.
func spotiflacAuthBackoffRemaining(spotiflacHome string, now time.Time) time.Duration {
	dir := filepath.Join(spotiflacHome, "signed_sessions")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	var best time.Duration
	for _, ent := range entries {
		name := ent.Name()
		if ent.IsDir() || !strings.Contains(name, "auth-backoff") || !strings.HasSuffix(name, ".json") {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			continue
		}
		var ab authBackoffFile
		if err := json.Unmarshal(raw, &ab); err != nil || ab.NotBefore <= 0 {
			continue
		}
		until := time.Unix(int64(ab.NotBefore), int64((ab.NotBefore-float64(int64(ab.NotBefore)))*1e9))
		if rem := until.Sub(now); rem > best {
			best = rem
		}
	}
	if best < 0 {
		return 0
	}
	return best
}

func (w *downloadWorker) runSpotiflac(ctx context.Context, spotifyURL string) error {
	if err := os.MkdirAll(w.cfg.MusicDir, 0o755); err != nil {
		return fmt.Errorf("music dir: %w", err)
	}

	args := []string{
		spotifyURL,
		w.cfg.MusicDir,
		"--service",
	}
	args = append(args, w.cfg.Services...)

	cmd := exec.CommandContext(ctx, w.cfg.SpotiflacBin, args...)
	cmd.Env = append(os.Environ(), "PYTHONUNBUFFERED=1")

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return fmt.Errorf("spotiflac stdout: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return fmt.Errorf("spotiflac stderr: %w", err)
	}

	started := time.Now().Add(-2 * time.Second)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("spotiflac: %w", err)
	}

	var (
		capture   strings.Builder
		captureMu sync.Mutex
		wg        sync.WaitGroup
	)
	wg.Add(2)
	go func() {
		defer wg.Done()
		w.readProgressStream(stdout, &capture, &captureMu)
	}()
	go func() {
		defer wg.Done()
		w.readProgressStream(stderr, &capture, &captureMu)
	}()
	wg.Wait()
	err = cmd.Wait()

	out := strings.TrimSpace(capture.String())
	wroteAudio := recentAudioExists(w.cfg.MusicDir, started)
	if soft := spotiflacSoftFailure(out); soft != "" && !wroteAudio {
		// SpotiFLAC (and older wrappers) often exit 0 after "Successful: 0".
		// Prefer the soft reason; append only the useful tail (not the banner).
		// Mornye 2.2.x can still write a FLAC then print Successful: 0 after a
		// secondary provider Turnstile miss — trust the file when present.
		tail := truncate(spotiflacFailureTail(out), 800)
		if tail != "" {
			return fmt.Errorf("spotiflac: %s\n%s", soft, tail)
		}
		return fmt.Errorf("spotiflac: %s", soft)
	}
	if err != nil && !wroteAudio {
		if out == "" {
			return fmt.Errorf("spotiflac: %w", err)
		}
		return fmt.Errorf("spotiflac: %w\n%s", err, truncate(out, 2000))
	}
	// Silent no-op (no extensions / no summary): treat as failure so retag
	// is not blamed for empty output.
	if !wroteAudio {
		detail := "no audio files written"
		if soft := strings.TrimSpace(out); soft != "" {
			detail = truncate(soft, 500)
		}
		return fmt.Errorf("spotiflac: %s", detail)
	}
	return nil
}

func recentAudioExists(root string, since time.Time) bool {
	cutoff := since.Unix()
	found := false
	_ = filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		ext := strings.ToLower(filepath.Ext(path))
		switch ext {
		case ".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".aiff":
		default:
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		if info.ModTime().Unix() >= cutoff && audioFileLooksValid(path) {
			found = true
			return fs.SkipAll
		}
		return nil
	})
	return found
}

// removeJunkStubsFor deletes tiny/WebM leftovers that match this track so a
// fresh download is not blocked by a fake "already have" file on disk.
func (w *downloadWorker) removeJunkStubsFor(q recordingQuery) {
	if w == nil || w.cfg.MusicDir == "" || strings.TrimSpace(q.Title) == "" {
		return
	}
	_ = filepath.WalkDir(w.cfg.MusicDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			if d != nil && d.IsDir() {
				name := d.Name()
				if strings.HasPrefix(name, ".") || strings.EqualFold(name, "Playlists") {
					if path != w.cfg.MusicDir {
						return filepath.SkipDir
					}
				}
			}
			return nil
		}
		ext := strings.ToLower(filepath.Ext(d.Name()))
		switch ext {
		case ".flac", ".m4a", ".mp3", ".ogg", ".opus", ".wav", ".aiff":
		default:
			return nil
		}
		if audioFileLooksValid(path) {
			return nil
		}
		stem := fileTitleKey(d.Name())
		if !titlesMatch(stem, q.Title) {
			return nil
		}
		rel, _ := filepath.Rel(w.cfg.MusicDir, path)
		parts := strings.Split(rel, string(filepath.Separator))
		dirArtist := ""
		if len(parts) >= 2 {
			dirArtist = parts[0]
		}
		if q.Artist != "" && dirArtist != "" && !isCompilationArtist(dirArtist) && !artistsMatch(dirArtist, q.Artist) {
			return nil
		}
		if err := os.Remove(path); err != nil {
			logf("remove junk stub %s: %v", path, err)
			return nil
		}
		logf("removed junk library stub %s", path)
		return nil
	})
}

// spotiflacSoftFailure detects session summaries where every track failed but
// the process still exited 0. Returns a short reason, or "" if OK / inconclusive.
func spotiflacSoftFailure(out string) string {
	clean := stripANSI(out)
	if !strings.Contains(clean, "Successful") {
		return ""
	}
	for _, line := range strings.Split(clean, "\n") {
		line = strings.TrimSpace(strings.TrimPrefix(line, "║"))
		line = strings.TrimSpace(strings.TrimSuffix(line, "║"))
		if !strings.HasPrefix(line, "Successful") {
			continue
		}
		// "Successful    : 0"
		parts := strings.SplitN(line, ":", 2)
		if len(parts) != 2 {
			continue
		}
		n := strings.TrimSpace(parts[1])
		if n == "0" {
			for _, l := range strings.Split(clean, "\n") {
				l = strings.TrimSpace(l)
				if strings.Contains(l, "All providers failed") || strings.Contains(l, "Failed:") {
					return truncate(l, 400)
				}
			}
			return "0 successful downloads (providers failed)"
		}
	}
	return ""
}

// spotiflacFailureTail keeps the last provider-failure lines from a noisy log.
func spotiflacFailureTail(out string) string {
	clean := stripANSI(out)
	var keep []string
	for _, line := range strings.Split(clean, "\n") {
		l := strings.TrimSpace(line)
		if l == "" {
			continue
		}
		if strings.Contains(l, "All providers failed") ||
			strings.Contains(l, "Failed:") ||
			strings.Contains(l, "Track not available") ||
			strings.Contains(l, "No verified") ||
			strings.Contains(l, "not_found") ||
			strings.Contains(l, "RATE_LIMITED") ||
			strings.Contains(l, "UNAVAILABLE") ||
			strings.Contains(l, "AUTH_FAILED") ||
			strings.Contains(l, "Turnstile") ||
			strings.Contains(l, "verification paused") ||
			strings.Contains(l, "not installed") ||
			strings.Contains(l, "No registry") {
			keep = append(keep, l)
		}
	}
	if len(keep) == 0 {
		return ""
	}
	if len(keep) > 8 {
		keep = keep[len(keep)-8:]
	}
	return strings.Join(keep, "\n")
}

func stripANSI(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == 0x1b && i+1 < len(s) && s[i+1] == '[' {
			i += 2
			for i < len(s) {
				c := s[i]
				if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') {
					break
				}
				i++
			}
			continue
		}
		if s[i] == '\r' {
			continue
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

func (w *downloadWorker) resolveRetagBin() (string, error) {
	bin := w.cfg.RetagBin
	if bin == "" {
		return "", nil
	}
	if _, err := exec.LookPath(bin); err == nil {
		return bin, nil
	}
	candidates := []string{
		"/usr/local/bin/drome-retag",
		filepath.Join(filepath.Dir(w.cfg.SpotiflacBin), "retag.py"),
		"retag.py",
	}
	for _, c := range candidates {
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, nil
		}
	}
	return "", fmt.Errorf("retag binary not found (%s)", bin)
}

// retagRecent applies wishlist Spotify metadata onto files touched by the job
// so Navidrome never indexes Amazon ASINs / hex stubs as titles.
func (w *downloadWorker) retagRecent(ctx context.Context, e *entry, started time.Time) error {
	return w.runRetag(ctx, e, started, nil)
}

// retagExisting retags a known library path (already-have skip) so leftover
// Mornye release tags cannot leave Navidrome with two albums in one folder.
func (w *downloadWorker) retagExisting(ctx context.Context, e *entry, path string) error {
	if strings.TrimSpace(path) == "" {
		return nil
	}
	return w.runRetag(ctx, e, time.Time{}, []string{path})
}

func (w *downloadWorker) runRetag(ctx context.Context, e *entry, started time.Time, files []string) error {
	bin, err := w.resolveRetagBin()
	if err != nil {
		return err
	}
	if bin == "" {
		return nil
	}

	kind := e.Kind
	if kind != "album" && kind != "playlist" {
		kind = "track"
	}
	album := e.Album
	if album == "" && kind == "album" {
		album = e.Title
	}
	title, artist := e.Title, e.Artist
	albumArtist, upc := "", ""
	if kind != "playlist" && w.spotify != nil {
		albumArtist, upc = w.spotify.albumIdentity(ctx, e)
	}
	if albumArtist == "" {
		albumArtist = e.AlbumArtist
	}
	if albumArtist == "" {
		albumArtist = e.Artist
	}
	if kind == "playlist" {
		// SpotiFLAC pulled many albums; never stamp the playlist name on them.
		title, artist, album, albumArtist, upc = "", "", "", "", ""
	}

	since := started.Unix()
	if since <= 0 {
		since = time.Now().Unix()
	}
	args := []string{
		"--music-dir", w.cfg.MusicDir,
		"--kind", kind,
		"--title", title,
		"--artist", artist,
		"--album-artist", albumArtist,
		"--album", album,
		"--upc", upc,
		"--isrc", e.ISRC,
		"--since-epoch", fmt.Sprintf("%d", since),
	}
	if len(files) > 0 {
		payload, err := json.Marshal(files)
		if err != nil {
			return fmt.Errorf("files-json: %w", err)
		}
		args = append(args, "--files-json", string(payload))
	}
	var cmd *exec.Cmd
	if strings.HasSuffix(bin, ".py") {
		cmd = exec.CommandContext(ctx, "python3", append([]string{bin}, args...)...)
	} else {
		cmd = exec.CommandContext(ctx, bin, args...)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		out := strings.TrimSpace(stdout.String() + "\n" + stderr.String())
		return fmt.Errorf("%w: %s", err, truncate(out, 1000))
	}
	logf("retag ok id=%d: %s", e.ID, truncate(strings.TrimSpace(stdout.String()), 300))
	return nil
}

// tagGenreRecent writes curated GENRE tags onto files touched by this download
// using Discogs (primary) / MusicBrainz / Deezer lookups.
func (w *downloadWorker) tagGenreRecent(ctx context.Context, e *entry, started time.Time) error {
	bin := w.cfg.GenreBin
	if bin == "" {
		return nil
	}
	if _, err := exec.LookPath(bin); err != nil {
		candidates := []string{
			"/usr/local/bin/drome-genre-tag",
			filepath.Join(filepath.Dir(w.cfg.SpotiflacBin), "genre_tag.py"),
			"genre_tag.py",
		}
		found := ""
		for _, c := range candidates {
			if st, err := os.Stat(c); err == nil && !st.IsDir() {
				found = c
				break
			}
		}
		if found == "" {
			return fmt.Errorf("genre binary not found (%s)", bin)
		}
		bin = found
	}

	args := []string{
		"--music-dir", w.cfg.MusicDir,
		"--since-epoch", fmt.Sprintf("%d", started.Unix()),
	}
	if artist := strings.TrimSpace(e.AlbumArtist); artist != "" {
		args = append(args, "--artist", artist)
	} else if artist := strings.TrimSpace(e.Artist); artist != "" {
		// Primary only — genre lookup strips feat. credits too.
		if i := strings.Index(strings.ToLower(artist), " feat"); i > 0 {
			artist = strings.TrimSpace(artist[:i])
		}
		args = append(args, "--artist", artist)
	}
	var cmd *exec.Cmd
	if strings.HasSuffix(bin, ".py") {
		cmd = exec.CommandContext(ctx, "python3", append([]string{bin}, args...)...)
	} else {
		cmd = exec.CommandContext(ctx, bin, args...)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		out := strings.TrimSpace(stdout.String() + "\n" + stderr.String())
		return fmt.Errorf("%w: %s", err, truncate(out, 500))
	}
	if msg := strings.TrimSpace(stdout.String()); msg != "" {
		logf("genre ok id=%d: %s", e.ID, truncate(msg, 300))
	}
	return nil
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
func (w *downloadWorker) alreadyHave(ctx context.Context, title, artist string) bool {
	return w.alreadyHaveOnAlbum(ctx, recordingQuery{Title: title, Artist: artist})
}

func (w *downloadWorker) alreadyHaveOnAlbum(ctx context.Context, q recordingQuery) bool {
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

func (w *downloadWorker) rememberOperatorCreds(creds subsonicCreds) {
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

func (w *downloadWorker) scanCreds() (subsonicCreds, bool) {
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
func (w *downloadWorker) ensurePlaylistMirror(ctx context.Context, owner, spotifyID, name string) {
	if w == nil || w.navidrome == nil || spotifyID == "" || !isRealSpotifyCatalogID(spotifyID) {
		return
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = "Spotify playlist"
	}
	if plID, _, err := w.store.playlistMirror(owner, spotifyID); err == nil && plID != "" {
		removeManagedLibraryPlaylist(w.cfg.MusicDir, name)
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
	removeManagedLibraryPlaylist(w.cfg.MusicDir, name)
}

// writePlaylistFileNow rebuilds Playlists/<name>.m3u8 from Spotify order when
// possible, otherwise from on-disk album folders matching the playlist name.
// Skipped when a Subsonic API mirror already exists — writing both created
// duplicate playlists (shared API + private file) with different song counts.
func (w *downloadWorker) writePlaylistFileNow(ctx context.Context, owner, spotifyID, name string) (string, error) {
	if w == nil || w.cfg.MusicDir == "" {
		return "", nil
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = "Spotify playlist"
	}
	if spotifyID != "" {
		if plID, mirroredName, err := w.store.playlistMirror(owner, spotifyID); err == nil && plID != "" {
			if strings.TrimSpace(mirroredName) != "" {
				name = mirroredName
			}
			removeManagedLibraryPlaylist(w.cfg.MusicDir, name)
			return "", nil
		}
	}
	var tracks []playlistFileTrack
	if w.spotify != nil && spotifyID != "" {
		spotName, spotTracks, err := w.spotify.playlistTracks(ctx, spotifyID)
		if err == nil {
			if strings.TrimSpace(spotName) != "" {
				name = spotName
			}
			tracks = buildPlaylistFileTracks(w.cfg.MusicDir, spotTracks)
		} else {
			logf("playlist file %q: spotify list: %v", name, err)
		}
	}
	if len(tracks) == 0 {
		tracks = playlistFileTracksNamedAlbum(w.cfg.MusicDir, name)
	}
	if len(tracks) == 0 {
		return "", nil
	}
	path, err := writeLibraryPlaylist(w.cfg.MusicDir, name, tracks)
	if err != nil {
		return "", err
	}
	if path != "" {
		logf("playlist file ready %q → %s (%d tracks) owner=%s", name, path, len(tracks), owner)
	}
	return path, nil
}

// syncSourcePlaylist refreshes the managed .m3u8 and Navidrome API playlist
// after a track download (or "already have" skip) so new files show up
// immediately — not only the tracks that were owned at import time.
//
// source carries source_playlist_* / owner; library carries the title/artist
// to look up in Navidrome (often the same row, or a Spotify Singles alternate).
func (w *downloadWorker) syncSourcePlaylist(ctx context.Context, source, library *entry, waitForScan bool) {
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
	path, werr := w.writePlaylistFileNow(ctx, source.Owner, source.SourcePlaylistID, name)
	if werr != nil {
		logf("write playlist file %q: %v", name, werr)
	} else if path != "" {
		remaining, _ := w.store.countActiveBySourcePlaylist(source.Owner, source.SourcePlaylistID)
		if remaining > 1 {
			logf("playlist file updated %q → %s (%d still queued)", name, path, remaining-1)
		} else {
			logf("playlist file updated %q → %s", name, path)
		}
	}
	w.addEntryToNavidromePlaylist(ctx, source, library, waitForScan)
	w.syncNavidromePlaylistFromSpotify(ctx, source.Owner, source.SourcePlaylistID, name, waitForScan)
}

// syncSourcePlaylistArtifacts is kept as a thin alias for older call sites.
func (w *downloadWorker) syncSourcePlaylistArtifacts(ctx context.Context, e *entry) {
	w.syncSourcePlaylist(ctx, e, e, false)
}

func (w *downloadWorker) addEntryToNavidromePlaylist(ctx context.Context, source, library *entry, waitForScan bool) {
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
		removeManagedLibraryPlaylist(w.cfg.MusicDir, name)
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
func (w *downloadWorker) syncNavidromePlaylistFromSpotify(ctx context.Context, owner, spotifyID, name string, waitForScan bool) {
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
		removeManagedLibraryPlaylist(w.cfg.MusicDir, name)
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

func (w *downloadWorker) refreshAllMirroredPlaylists(ctx context.Context) {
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
		path, werr := w.writePlaylistFileNow(ctx, m.Owner, m.SpotifyID, name)
		if werr != nil {
			logf("refresh playlist file %q: %v", name, werr)
			continue
		}
		if path != "" {
			logf("refreshed playlist file %q → %s", name, path)
		}
		w.syncNavidromePlaylistFromSpotify(ctx, m.Owner, m.SpotifyID, name, false)
	}
}

func (w *downloadWorker) syncWholePlaylist(ctx context.Context, e *entry) {
	if w.navidrome == nil || w.spotify == nil || e == nil {
		return
	}
	creds, ok := w.scanCreds()
	if !ok {
		return
	}
	name := e.SourcePlaylistName
	if name == "" {
		name = e.Title
	}
	spotifyID := e.SourcePlaylistID
	if spotifyID == "" {
		spotifyID = e.SpotifyID
	}
	_, tracks, err := w.spotify.playlistTracks(ctx, spotifyID)
	if err != nil || len(tracks) == 0 {
		logf("sync playlist %s: %v (%d tracks)", spotifyID, err, len(tracks))
		return
	}
	plID, _, merr := w.store.playlistMirror(e.Owner, spotifyID)
	if merr != nil {
		logf("playlist mirror lookup: %v", merr)
		return
	}
	if plID == "" {
		id, _, perr := w.navidrome.ensureNamedPlaylist(ctx, creds, name, e.Owner, shareImportedPlaylist(e.Owner))
		if perr != nil {
			logf("ensure navidrome playlist %q: %v", name, perr)
			return
		}
		plID = id
		_ = w.store.upsertPlaylistMirror(e.Owner, spotifyID, plID, name)
		removeManagedLibraryPlaylist(w.cfg.MusicDir, name)
	}
	have, _ := w.navidrome.playlistSongIDs(ctx, creds, plID)
	var toAdd []string
	for i := 0; i < 6; i++ {
		toAdd = toAdd[:0]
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
		if len(toAdd) > 0 || i == 5 {
			break
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(2 * time.Second):
		}
	}
	if err := w.navidrome.addSongsToPlaylist(ctx, creds, plID, toAdd); err != nil {
		logf("sync playlist %q add: %v", name, err)
		return
	}
	logf("synced %d tracks into navidrome playlist %q", len(have), name)
}

// triggerScan asks Navidrome to rescan via the OpenSubsonic startScan endpoint
// using optional admin credentials. If unset, we rely on ND_SCANSCHEDULE.
func (w *downloadWorker) triggerScan(ctx context.Context) error {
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

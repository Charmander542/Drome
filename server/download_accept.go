package main

import (
	"fmt"
	"path/filepath"
	"strings"
)

// audioFileLooksLibraryQuality is the accept-gate alias for library audio.
// Today it matches audioFileLooksValid (OggS-required Opus); kept separate so
// we can tighten accept rules without changing "already have" matching.
func audioFileLooksLibraryQuality(path string) bool {
	return audioFileLooksValid(path)
}

// isProviderVerificationError reports transient Turnstile / signed-session
// pauses that should not burn wishlist attempt budget.
func isProviderVerificationError(msg string) bool {
	m := strings.ToLower(stripANSI(msg))
	switch {
	case strings.Contains(m, "verification paused"):
		return true
	case strings.Contains(m, "turnstile"):
		return true
	case strings.Contains(m, "no new verification"):
		return true
	case strings.Contains(m, "waiting for spotiflac verification"):
		return true
	case strings.Contains(m, "signed_session") && strings.Contains(m, "verif"):
		return true
	default:
		return false
	}
}

type downloadErrorClass string

const (
	errClassVerification downloadErrorClass = "verification" // Turnstile / signed-session pause
	errClassTransient    downloadErrorClass = "transient"    // timeouts, Mornye critical errors, network/5xx/429
	errClassPermanent    downloadErrorClass = "permanent"    // track genuinely not on any provider
	errClassConfig       downloadErrorClass = "config"       // local code/setup bugs (retag CLI, missing files)
	errClassOther        downloadErrorClass = "other"
)

// classifyDownloadError buckets a failure message so retry policy can treat
// infrastructure blips differently from a bad track. The incident that
// prompted this: Mornye "Critical error during execution: The read operation
// timed out" — transient, yet it burned a real attempt and showed as FAILED.
func classifyDownloadError(msg string) downloadErrorClass {
	if isProviderVerificationError(msg) {
		return errClassVerification
	}
	m := strings.ToLower(stripANSI(msg))
	transient := []string{
		"critical error", "read operation timed out", "operation timed out",
		"timed out", "timeout", "deadline exceeded", "context canceled",
		"connection reset", "connection refused", "connection aborted",
		"broken pipe", "unexpected eof", "temporary failure", "try again",
		"rate limit", "too many requests", "429",
		"http 500", "http 502", "http 503", "http 504",
		"bad gateway", "service unavailable", "network is unreachable",
		"no such host", "i/o timeout",
	}
	for _, p := range transient {
		if strings.Contains(m, p) {
			return errClassTransient
		}
	}
	permanent := []string{
		"track not available", "no verified", "not_found", "not found on",
		"no deezer track match", "no tidal track match", "no qobuz",
		"0 successful downloads (providers failed)", "all providers failed",
	}
	for _, p := range permanent {
		if strings.Contains(m, p) {
			return errClassPermanent
		}
	}
	config := []string{
		"retag:", "unrecognized arguments", "no such file or directory",
		"permission denied", "binary not found", "no recent audio files to retag",
		"accept:", "place recording copy:",
	}
	for _, p := range config {
		if strings.Contains(m, p) {
			return errClassConfig
		}
	}
	return errClassOther
}

// isTransientDownloadError reports errors that should auto-retry without
// burning the wishlist attempt budget (verification pauses + infra blips).
func isTransientDownloadError(msg string) bool {
	c := classifyDownloadError(msg)
	return c == errClassVerification || c == errClassTransient
}

// isRealSpotifyCatalogID is true for Spotify base62 track/album/playlist ids.
// Synthetic Drome ids like "drome:auto-picks" / "drome:discover" must never be
// sent to Mornye or the Spotify API.
func isRealSpotifyCatalogID(id string) bool {
	id = strings.TrimSpace(id)
	if id == "" || strings.Contains(id, ":") {
		return false
	}
	return spotifyIDPattern.MatchString(id)
}

// verifyTrackInLibrary confirms the wishlist track landed as usable audio with
// basic identity tags. Call this before deleting the wishlist row.
func verifyTrackInLibrary(musicDir string, e *entry) error {
	if e == nil || e.Kind == "playlist" {
		return nil
	}
	q := entryRecordingQuery(e)
	hit := findLibraryRecording(musicDir, q)
	if hit == nil {
		return fmt.Errorf("no usable library file for %q / %q", e.Artist, e.Title)
	}
	if !audioFileLooksLibraryQuality(hit.Path) {
		return fmt.Errorf("library file is not acceptable audio: %s", hit.Path)
	}
	meta := readAudioIdentity(hit.Path)
	title := meta.Title
	if title == "" {
		title = fileTitleKey(filepath.Base(hit.Path))
	}
	if e.Title != "" && title != "" && !titlesMatch(title, e.Title) {
		return fmt.Errorf("library file title %q does not match wishlist %q (%s)", title, e.Title, hit.Path)
	}
	album := meta.Album
	if album == "" {
		album = hit.Album
	}
	if strings.TrimSpace(e.Album) != "" && strings.TrimSpace(album) == "" {
		return fmt.Errorf("retag left empty album tag on %s", hit.Path)
	}
	aa := meta.AlbumArtist
	if aa == "" {
		aa = hit.AlbumArtist
	}
	if strings.TrimSpace(e.Album) != "" && strings.TrimSpace(aa) == "" && strings.TrimSpace(e.Artist) != "" {
		return fmt.Errorf("retag left empty albumartist on %s", hit.Path)
	}
	return nil
}

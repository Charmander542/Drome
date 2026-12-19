package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
)

// This file implements recording identity + multi-album placement.
// Identity preference: ISRC → fuzzy title+artist. Live vs studio usually
// differ by ISRC so they stay separate recordings.

var yearSuffixAlbum = regexp.MustCompile(`\s*[\(\[]?(?:19|20)\d{2}[\)\]]?\s*$`)

// Edition suffixes so "Starboy" and "Starboy (Deluxe)" share one album identity.
// A number may lead ("10th Anniversary Edition", "2011 Remaster"), and an
// anniversary may come with another edition ("25th Anniversary Super Deluxe").
var editionSuffixAlbum = regexp.MustCompile(`(?i)\s*[\(\[]?\s*(?:(?:\d{1,3}(?:st|nd|rd|th)|(?:19|20)\d{2})\s+)?(?:anniversary\s+)?(?:deluxe(?:\s+edition)?|expanded(?:\s+edition)?|(?:super\s+)?deluxe(?:\s+edition)?|bonus\s+track\s+version|digital\s+(?:deluxe|version)|remaster(?:ed)?(?:\s+edition)?|anniversary(?:\s+edition)?|explicit\s+version|clean\s+version|extended\s+edition)\s*[\)\]]?\s*$`)

type recordingQuery struct {
	Title          string
	Artist         string
	Album          string
	AlbumArtist    string
	UPC            string
	ISRC           string
	SpotifyAlbumID string
}

// libraryRecording is one on-disk audio file that matches a recording query.
type libraryRecording struct {
	Path        string
	Rel         string
	Title       string
	Artist      string
	Album       string
	AlbumArtist string
	UPC         string
	ISRC        string
	SameAlbum   bool
}

func normalizeAlbumName(album string) string {
	a := yearSuffixAlbum.ReplaceAllString(strings.TrimSpace(album), "")
	a = editionSuffixAlbum.ReplaceAllString(a, "")
	return normalizeMatchKey(a)
}

func albumKeysMatch(aArtist, aAlbum, bArtist, bAlbum string) bool {
	aa, ba := normalizeMatchKey(aArtist), normalizeMatchKey(bArtist)
	al, bl := normalizeAlbumName(aAlbum), normalizeAlbumName(bAlbum)
	if al == "" || bl == "" {
		return false
	}
	if al != bl {
		return false
	}
	if aa == "" || ba == "" {
		return true
	}
	return artistsMatch(aa, ba)
}

func sameAlbumRelease(hit *libraryRecording, q recordingQuery) bool {
	if hit == nil {
		return false
	}
	if q.UPC != "" && hit.UPC != "" && strings.EqualFold(strings.TrimSpace(q.UPC), strings.TrimSpace(hit.UPC)) {
		// Same barcode → same release, even if Spotify edition naming drifts.
		return true
	}
	wantAA := q.AlbumArtist
	if wantAA == "" {
		wantAA = q.Artist
	}
	hitAA := hit.AlbumArtist
	if hitAA == "" {
		hitAA = hit.Artist
	}
	return albumKeysMatch(hitAA, hit.Album, wantAA, q.Album)
}

// findLibraryRecording walks MusicDir once and returns the best match for q.
// Prefers ISRC hits; falls back to fuzzy title+artist. Album is used only to
// decide SameAlbum, not to reject a cross-album recording match.
//
// Tag reads are limited to filename/artist candidates (plus a second pass for
// ISRC when the fuzzy pass misses) so large libraries stay responsive.
func findLibraryRecording(musicDir string, q recordingQuery) *libraryRecording {
	if musicDir == "" || (normalizeMatchKey(q.Title) == "" && strings.TrimSpace(q.ISRC) == "") {
		return nil
	}
	wantISRC := strings.ToUpper(strings.TrimSpace(q.ISRC))

	type candidate struct {
		path, rel, stem, dirArtist, dirAlbum string
	}
	var fuzzyCandidates []candidate
	var allAudio []candidate // only filled when hunting ISRC after a miss

	_ = filepath.WalkDir(musicDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			name := d.Name()
			if strings.HasPrefix(name, ".") || strings.EqualFold(name, "Playlists") {
				if path != musicDir {
					return filepath.SkipDir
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
		rel, err := filepath.Rel(musicDir, path)
		if err != nil {
			return nil
		}
		parts := strings.Split(rel, string(filepath.Separator))
		dirArtist, dirAlbum := "", ""
		if len(parts) >= 2 {
			dirArtist = parts[0]
		}
		if len(parts) >= 3 {
			dirAlbum = parts[1]
		}
		if !audioFileLooksValid(path) {
			return nil
		}
		stem := fileTitleKey(d.Name())
		c := candidate{path: path, rel: filepath.ToSlash(rel), stem: stem, dirArtist: dirArtist, dirAlbum: dirAlbum}

		titleOK := q.Title != "" && titlesMatch(stem, q.Title)
		artistOK := q.Artist == "" || dirArtist == "" || isCompilationArtist(dirArtist) || artistsMatch(dirArtist, q.Artist)
		if titleOK && artistOK {
			fuzzyCandidates = append(fuzzyCandidates, c)
		}
		// Collect for ISRC-only hunt when filename match misses (rare).
		if wantISRC != "" && !titleOK {
			allAudio = append(allAudio, c)
		}
		return nil
	})

	build := func(c candidate, meta audioIdentity) *libraryRecording {
		if meta.Title == "" {
			meta.Title = c.stem
		}
		if meta.AlbumArtist == "" {
			meta.AlbumArtist = c.dirArtist
		}
		if meta.Album == "" {
			meta.Album = c.dirAlbum
		}
		if meta.Artist == "" {
			meta.Artist = c.dirArtist
		}
		rec := &libraryRecording{
			Path:        c.path,
			Rel:         c.rel,
			Title:       meta.Title,
			Artist:      meta.Artist,
			Album:       meta.Album,
			AlbumArtist: meta.AlbumArtist,
			UPC:         meta.UPC,
			ISRC:        meta.ISRC,
		}
		rec.SameAlbum = sameAlbumRelease(rec, q)
		return rec
	}

	var fuzzyHit *libraryRecording
	for _, c := range fuzzyCandidates {
		meta := readAudioIdentity(c.path)
		if wantISRC != "" && strings.EqualFold(meta.ISRC, wantISRC) {
			return build(c, meta)
		}
		if q.Artist != "" && meta.Artist != "" && !artistsMatch(meta.Artist, q.Artist) &&
			!artistsMatch(meta.AlbumArtist, q.Artist) &&
			!(c.dirArtist != "" && (isCompilationArtist(c.dirArtist) || artistsMatch(c.dirArtist, q.Artist))) {
			continue
		}
		rec := build(c, meta)
		if fuzzyHit == nil {
			fuzzyHit = rec
			continue
		}
		if rec.SameAlbum && !fuzzyHit.SameAlbum {
			fuzzyHit = rec
		} else if normalizeMatchKey(meta.Title) == normalizeMatchKey(q.Title) &&
			normalizeMatchKey(fuzzyHit.Title) != normalizeMatchKey(q.Title) {
			fuzzyHit = rec
		}
	}
	// Title/artist missed entirely — last resort ISRC tag scan (files without
	// matching filenames, e.g. odd remaster stems that still share an ISRC).
	// Stay inside the same artist folder when possible; a full-library mutagen
	// pass can stall wishlist downloads for minutes on large collections.
	if wantISRC != "" && fuzzyHit == nil {
		for _, c := range allAudio {
			if q.Artist != "" && c.dirArtist != "" &&
				!isCompilationArtist(c.dirArtist) &&
				!artistsMatch(c.dirArtist, q.Artist) &&
				!(q.AlbumArtist != "" && artistsMatch(c.dirArtist, q.AlbumArtist)) {
				continue
			}
			meta := readAudioIdentity(c.path)
			if strings.EqualFold(meta.ISRC, wantISRC) {
				return build(c, meta)
			}
		}
	}
	return fuzzyHit
}

type audioIdentity struct {
	Title, Artist, AlbumArtist, Album, UPC, ISRC string
}

// readAudioIdentity pulls identity tags via ffprobe-free mutagen through a
// tiny Python one-liner so Go does not need a tagging library. Failures are
// empty fields — callers still have path/filename heuristics.
func readAudioIdentity(path string) audioIdentity {
	// Prefer a fast filename-only fallback when mutagen is unavailable.
	script := `
import json,sys
from mutagen import File
p=sys.argv[1]
a=File(p, easy=True)
def g(k):
    if a is None: return ""
    try:
        v=a.get(k)
        return str(v[0]).strip() if v else ""
    except Exception:
        return ""
upc=g("upc") or g("barcode")
print(json.dumps({"title":g("title"),"artist":g("artist"),"albumartist":g("albumartist"),"album":g("album"),"upc":upc,"isrc":g("isrc")}))
`
	cmd := exec.Command("python3", "-c", script, path)
	out, err := cmd.Output()
	if err != nil {
		return audioIdentity{}
	}
	var raw struct {
		Title       string `json:"title"`
		Artist      string `json:"artist"`
		AlbumArtist string `json:"albumartist"`
		Album       string `json:"album"`
		UPC         string `json:"upc"`
		ISRC        string `json:"isrc"`
	}
	if json.Unmarshal(out, &raw) != nil {
		return audioIdentity{}
	}
	return audioIdentity{
		Title:       raw.Title,
		Artist:      raw.Artist,
		AlbumArtist: raw.AlbumArtist,
		Album:       raw.Album,
		UPC:         raw.UPC,
		ISRC:        raw.ISRC,
	}
}

type placeCopyResult struct {
	Action string `json:"action"`
	Source string `json:"source"`
	Dest   string `json:"dest"`
	Remote string `json:"remote"`
}

func (w *downloadWorker) placeRecordingCopy(ctx context.Context, e *entry, src string) (*placeCopyResult, error) {
	if w == nil || e == nil || src == "" {
		return nil, fmt.Errorf("place recording: missing worker/entry/source")
	}
	bin := envOr("DROME_PLACE_RECORDING_BIN", "drome-place-recording")
	if _, err := exec.LookPath(bin); err != nil {
		candidates := []string{
			"/usr/local/bin/drome-place-recording",
			filepath.Join(filepath.Dir(w.cfg.RetagBin), "place_recording_copy.py"),
			"place_recording_copy.py",
			filepath.Join(filepath.Dir(w.cfg.SpotiflacBin), "place_recording_copy.py"),
		}
		found := ""
		for _, c := range candidates {
			if st, err := os.Stat(c); err == nil && !st.IsDir() {
				found = c
				break
			}
		}
		if found == "" {
			return nil, fmt.Errorf("place-recording binary not found (%s)", bin)
		}
		bin = found
	}

	albumArtist := e.AlbumArtist
	if albumArtist == "" {
		albumArtist = e.Artist
	}
	args := []string{
		"--source", src,
		"--music-dir", w.cfg.MusicDir,
		"--title", e.Title,
		"--artist", e.Artist,
		"--album-artist", albumArtist,
		"--album", e.Album,
		"--upc", e.UPC,
		"--isrc", e.ISRC,
		"--cover-url", e.CoverURL,
	}
	if w.cfg.RemoteMusicDir != "" {
		args = append(args, "--remote-music-dir", w.cfg.RemoteMusicDir)
	}

	var cmd *exec.Cmd
	if strings.HasSuffix(bin, ".py") {
		cmd = exec.CommandContext(ctx, "python3", append([]string{bin}, args...)...)
	} else {
		cmd = exec.CommandContext(ctx, bin, args...)
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("place recording: %w: %s", err, truncate(strings.TrimSpace(string(out)), 500))
	}
	var res placeCopyResult
	if jsonErr := json.Unmarshal(out, &res); jsonErr != nil {
		// Script may have printed warnings before JSON — find the last object.
		s := strings.TrimSpace(string(out))
		if i := strings.LastIndex(s, "{"); i >= 0 {
			_ = json.Unmarshal([]byte(s[i:]), &res)
		}
		if res.Action == "" {
			return nil, fmt.Errorf("place recording: bad json: %v (%s)", jsonErr, truncate(s, 300))
		}
	}
	return &res, nil
}

// recordingOwnedOnAlbum reports whether the library already has this recording
// under the destination album (skip download + skip place-copy).
func recordingOwnedOnAlbum(musicDir string, q recordingQuery) bool {
	hit := findLibraryRecording(musicDir, q)
	return hit != nil && hit.SameAlbum
}

// recordingExistsElsewhere reports whether audio exists but under another album
// (caller should place a tagged copy instead of SpotiFLAC).
func recordingExistsElsewhere(musicDir string, q recordingQuery) *libraryRecording {
	hit := findLibraryRecording(musicDir, q)
	if hit == nil || hit.SameAlbum {
		return nil
	}
	return hit
}

package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Karaoke / backing-track releases ("L-O-V-E (Karaoke Version) [Originally
// Performed By Nat 'King' Cole]" by Zoom Karaoke) never have lyrics on LRCLIB
// under the karaoke producer. The words are the original song's words, so we
// look up the original recording by the credited artist and borrow its lyrics.

// Karaoke arrangements track the original closely but rarely to the second.
// Within this window synced lines still land usefully; beyond it the intro or
// structure differs and we fall back to plain (unsynced) text.
const karaokeMaxSyncedDeltaSec = 8.0

var (
	karaokeWordRe = regexp.MustCompile(`(?i)\b(karaoke|kareoke|karaoké|karaokê|sing[- ]?along|backing track|minus one|no vocals|without vocals)\b`)
	// "(Originally Performed By X)", "[In the Style of X]", "- Made Famous by X", …
	karaokeCreditRe = regexp.MustCompile(`(?i)(?:originally\s+performed\s+by|originally\s+by|as\s+made\s+famous\s+by|made\s+famous\s+by|as\s+performed\s+by|in\s+the\s+style\s+of|as\s+popularized\s+by|popularized\s+by)\s+([^()\[\]]+)`)
	// Bracketed segments that describe the release rather than the song.
	karaokeSegmentRe = regexp.MustCompile(`(?i)\s*[\(\[][^()\[\]]*(karaoke|kareoke|instrumental|originally|in the style|made famous|performed by|popularized|backing|minus one|vocals|version|lower key|higher key|key of|with lyrics|demo|sing[- ]?along)[^()\[\]]*[\)\]]`)
	// "Title - Piano Karaoke Version", "Title - Karaoke Instrumental".
	karaokeDashTailRe    = regexp.MustCompile(`(?i)\s+[-–—]\s+[^-–—]*(karaoke|kareoke|instrumental|originally|in the style|made famous|backing|version)[^-–—]*$`)
	karaokeArtistSplitRe = regexp.MustCompile(`(?i)\s*(?:,|&|\+|/|\bfeat\.?|\bft\.?|\bfeaturing\b|\band\b|\bx\b|\bwith\b)\s*`)
)

type karaokeInfo struct {
	CleanTitle      string
	OriginalArtists []string // best first; empty when the release doesn't credit one
}

// detectKaraoke reports whether a track is a karaoke/tribute release and, if
// so, the original song title and credited artist(s).
func detectKaraoke(title, artist, album string) (karaokeInfo, bool) {
	credited := ""
	for _, field := range []string{title, album} {
		if m := karaokeCreditRe.FindStringSubmatch(field); len(m) > 1 {
			credited = strings.TrimSpace(strings.Trim(strings.TrimSpace(m[1]), "-–—,. "))
			break
		}
	}
	isKaraoke := credited != "" ||
		karaokeWordRe.MatchString(title) ||
		karaokeWordRe.MatchString(artist) ||
		karaokeWordRe.MatchString(album)
	if !isKaraoke {
		return karaokeInfo{}, false
	}
	clean := cleanKaraokeTitle(title)
	if lrclibNormalize(clean) == "" {
		return karaokeInfo{}, false
	}
	info := karaokeInfo{CleanTitle: clean}
	if credited != "" && !karaokeWordRe.MatchString(credited) {
		info.OriginalArtists = append(info.OriginalArtists, credited)
		if parts := splitKaraokeArtists(credited); len(parts) > 1 {
			info.OriginalArtists = append(info.OriginalArtists, parts[0])
		}
	}
	return info, true
}

func cleanKaraokeTitle(title string) string {
	t := title
	for {
		next := karaokeSegmentRe.ReplaceAllString(t, "")
		if next == t {
			break
		}
		t = next
	}
	t = karaokeDashTailRe.ReplaceAllString(t, "")
	// Unbracketed credit left over: "Song in the Style of X".
	if loc := karaokeCreditRe.FindStringIndex(t); loc != nil {
		t = t[:loc[0]]
	}
	return strings.TrimSpace(strings.Trim(strings.TrimSpace(t), "-–—,:"))
}

func splitKaraokeArtists(s string) []string {
	var out []string
	for _, p := range karaokeArtistSplitRe.Split(s, -1) {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// karaokeArtistMatches accepts the LRCLIB artist if it is (or contains) any
// credited artist — duets are often filed under just the lead.
func karaokeArtistMatches(credited []string, lrclibArtist string) bool {
	if karaokeWordRe.MatchString(lrclibArtist) {
		return false
	}
	nb := lrclibNormalize(lrclibArtist)
	for _, a := range credited {
		na := lrclibNormalize(a)
		if na == "" {
			continue
		}
		if lrclibTitlesMatch(a, lrclibArtist) || (len(na) >= 4 && strings.Contains(nb, na)) || (len(nb) >= 4 && strings.Contains(na, nb)) {
			return true
		}
	}
	return false
}

func lrclibHasAnyLyrics(r lrclibResult) bool {
	return strings.TrimSpace(effectiveSyncedLyrics(r)) != "" || strings.TrimSpace(r.PlainLyrics) != ""
}

// fetchKaraokeOriginal finds the original recording's lyrics on LRCLIB.
func (s *lyricsSyncer) fetchKaraokeOriginal(ctx context.Context, info karaokeInfo, karaokeDurSec float64) (*lrclibResult, error) {
	var candidates []lrclibResult
	keep := func(r lrclibResult) bool {
		if !lrclibTitlesMatch(info.CleanTitle, r.TrackName) || !lrclibHasAnyLyrics(r) {
			return false
		}
		if karaokeWordRe.MatchString(r.TrackName) || karaokeWordRe.MatchString(r.AlbumName) {
			return false
		}
		if r.Instrumental != nil && *r.Instrumental {
			return false
		}
		return true
	}
	if len(info.OriginalArtists) > 0 {
		for _, artist := range info.OriginalArtists {
			if exact, err := s.getExact(ctx, info.CleanTitle, artist, "", 0); err == nil && exact != nil {
				if keep(*exact) && karaokeArtistMatches(info.OriginalArtists, exact.ArtistName) {
					candidates = append(candidates, *exact)
				}
			}
			if hits, err := s.search(ctx, info.CleanTitle, artist); err == nil {
				for _, h := range hits {
					if keep(h) && karaokeArtistMatches(info.OriginalArtists, h.ArtistName) {
						candidates = append(candidates, h)
					}
				}
			}
			if len(candidates) > 0 {
				break
			}
		}
	} else {
		// No credit on the release: search the title alone and only trust it
		// when one real artist clearly owns that song on LRCLIB.
		hits, err := s.searchTitleOnly(ctx, info.CleanTitle)
		if err != nil {
			return nil, err
		}
		var pool []lrclibResult
		for _, h := range hits {
			if keep(h) && !karaokeWordRe.MatchString(h.ArtistName) {
				pool = append(pool, h)
			}
		}
		candidates = dominantArtistResults(pool)
	}
	return pickKaraokeOriginal(candidates, karaokeDurSec), nil
}

func (s *lyricsSyncer) searchTitleOnly(ctx context.Context, title string) ([]lrclibResult, error) {
	q := url.Values{}
	q.Set("track_name", title)
	var results []lrclibResult
	ok, err := s.getJSON(ctx, lrclibBase+"/search?"+q.Encode(), &results)
	if err != nil || !ok {
		return nil, err
	}
	return results, nil
}

// dominantArtistResults keeps the results of the artist that holds a clear
// majority (≥60%, and at least 2 entries unless they are the only artist).
func dominantArtistResults(pool []lrclibResult) []lrclibResult {
	if len(pool) == 0 {
		return nil
	}
	counts := map[string]int{}
	for _, r := range pool {
		counts[lrclibNormalize(r.ArtistName)]++
	}
	bestKey, bestN := "", 0
	for k, n := range counts {
		if n > bestN {
			bestKey, bestN = k, n
		}
	}
	if bestKey == "" {
		return nil
	}
	if len(counts) > 1 && (bestN < 2 || float64(bestN)/float64(len(pool)) < 0.6) {
		return nil
	}
	var out []lrclibResult
	for _, r := range pool {
		if lrclibNormalize(r.ArtistName) == bestKey {
			out = append(out, r)
		}
	}
	return out
}

// pickKaraokeOriginal prefers synced lyrics from the cut closest in length to
// the karaoke track, word-synced when that cut is close enough to use.
func pickKaraokeOriginal(cands []lrclibResult, karaokeDurSec float64) *lrclibResult {
	var best *lrclibResult
	bestScore := -1e18
	for i := range cands {
		r := &cands[i]
		content := effectiveSyncedLyrics(*r)
		var sc float64
		switch {
		case hasWordSync(content):
			sc = 140
		case strings.TrimSpace(content) != "":
			sc = 100
		default:
			sc = 10
		}
		if karaokeDurSec > 0 && r.Duration != nil && *r.Duration > 0 {
			delta := absFloat(*r.Duration - karaokeDurSec)
			sc -= delta * 3
			if delta > karaokeMaxSyncedDeltaSec && sc > 60 {
				sc -= 80 // synced stamps won't line up; plain-quality at best
			}
		}
		if sc > bestScore {
			best, bestScore = r, sc
		}
	}
	return best
}

// karaokeLyricsContent turns the chosen original into sidecar text: synced
// when the original's length is close to the karaoke track, plain otherwise.
// The duration stamp is the karaoke file's own length so clients that check
// "is this sidecar for this cut" accept it.
func karaokeLyricsContent(hit *lrclibResult, info karaokeInfo, karaokeDurSec float64) string {
	if hit == nil {
		return ""
	}
	synced := effectiveSyncedLyrics(*hit)
	useSynced := strings.TrimSpace(synced) != ""
	if useSynced && karaokeDurSec > 0 && hit.Duration != nil && *hit.Duration > 0 &&
		absFloat(*hit.Duration-karaokeDurSec) > karaokeMaxSyncedDeltaSec {
		useSynced = false
	}
	if useSynced && karaokeDurSec <= 0 {
		// Can't vouch for the timing without the file's length.
		useSynced = false
	}
	var body string
	if useSynced {
		body = ensureMillisecondStamps(synced)
	} else {
		body = strings.TrimSpace(hit.PlainLyrics)
		if body == "" && strings.TrimSpace(synced) != "" {
			body = strings.TrimSpace(stripLRCTimestamps(synced))
		}
	}
	if body == "" {
		return ""
	}
	var b strings.Builder
	origDur := derefFloat(hit.Duration)
	b.WriteString(fmt.Sprintf("[drome-karaoke-original:%s — %s; lrclib %d; %.0fs]\n",
		sanitizeLRCTag(hit.ArtistName), sanitizeLRCTag(hit.TrackName), hit.ID, origDur))
	if useSynced {
		if hit.ID > 0 {
			b.WriteString(fmt.Sprintf("[drome-lrclib-id:%d]\n", hit.ID))
		}
		b.WriteString(fmt.Sprintf("[drome-lrclib-duration:%.3f]\n", karaokeDurSec))
	}
	b.WriteString(body)
	return b.String()
}

func sanitizeLRCTag(s string) string {
	s = strings.NewReplacer("[", "(", "]", ")", "\n", " ", "\r", " ", "\ufeff", "").Replace(s)
	return strings.TrimSpace(s)
}

// syncKaraokeFile writes the original song's lyrics next to a karaoke track.
// Never enqueues CTC alignment: there are no vocals in the audio to align to.
func (s *lyricsSyncer) syncKaraokeFile(ctx context.Context, audioPath string, info karaokeInfo) (bool, error) {
	lrcPath := lrcPathForAudio(audioPath)
	existing := ""
	if raw, err := os.ReadFile(lrcPath); err == nil {
		existing = string(raw)
	}
	if lyricsQuality(existing) >= 2 {
		return false, nil
	}
	dur := probeAudioDurationSec(ctx, audioPath)
	hit, err := s.fetchKaraokeOriginal(ctx, info, dur)
	if err != nil {
		return false, err
	}
	content := karaokeLyricsContent(hit, info, dur)
	if content == "" {
		logf("lyrics karaoke: no original lyrics for %q (artists %v)", info.CleanTitle, info.OriginalArtists)
		return false, nil
	}
	if lyricsQuality(content) <= lyricsQuality(existing) {
		return false, nil
	}
	if err := os.WriteFile(lrcPath, []byte(ensureTrailingNewline(content)), 0o644); err != nil {
		return false, err
	}
	kind := "plain"
	if hasWordSync(content) {
		kind = "word"
	} else if hasLineSync(content) {
		kind = "line"
	}
	logf("lyrics karaoke wrote %s (%s) from original %q — %q (id=%d, %.0fs vs karaoke %.0fs)",
		filepath.Base(lrcPath), kind, hit.ArtistName, hit.TrackName, hit.ID, derefFloat(hit.Duration), dur)
	return true, nil
}

func probeAudioDurationSec(ctx context.Context, path string) float64 {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ffprobe", "-v", "error",
		"-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", path).Output()
	if err != nil {
		return 0
	}
	v, err := strconv.ParseFloat(strings.TrimSpace(string(out)), 64)
	if err != nil || v <= 0 {
		return 0
	}
	return v
}

// runKaraokeBackfill gives karaoke tracks already in the library (which the
// main backfill skipped for lack of an LRCLIB match) one pass at borrowing the
// original's lyrics. Only karaoke-looking files trigger network requests.
func (s *lyricsSyncer) runKaraokeBackfill(ctx context.Context) {
	if s == nil || !s.cfg.Enabled || !s.cfg.Backfill {
		return
	}
	state := filepath.Join(filepath.Dir(s.cfg.StateFile), "lyrics-karaoke-v1.done")
	if _, err := os.Stat(state); err == nil {
		return
	}
	var writes int
	err := filepath.WalkDir(s.musicDir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if d.IsDir() {
			name := d.Name()
			if path != s.musicDir && (strings.HasPrefix(name, ".") || strings.EqualFold(name, "Playlists")) {
				return filepath.SkipDir
			}
			return nil
		}
		if !audioExtsForLyrics[strings.ToLower(filepath.Ext(d.Name()))] {
			return nil
		}
		artist, album, title := inferMetaFromPath(s.musicDir, path)
		info, ok := detectKaraoke(title, artist, album)
		if !ok {
			return nil
		}
		wrote, err := s.syncKaraokeFile(ctx, path, info)
		if err != nil {
			logf("lyrics karaoke backfill %s: %v", filepath.Base(path), err)
		} else if wrote {
			writes++
		}
		return sleepCtx(ctx, s.cfg.Delay)
	})
	if err != nil && !errors.Is(err, fs.SkipAll) {
		logf("lyrics karaoke backfill: stopped after %d writes: %v", writes, err)
		return
	}
	_ = os.WriteFile(state, []byte(fmt.Sprintf("completed=%s writes=%d\n", time.Now().UTC().Format(time.RFC3339), writes)), 0o644)
	logf("lyrics karaoke backfill: finished (%d sidecars written)", writes)
	if writes > 0 && s.index != nil {
		_ = s.index.rebuild()
	}
}

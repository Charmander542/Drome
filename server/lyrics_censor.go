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
	"time"
)

// Some LRCLIB uploads are the clean edit's text: swears cut down to a dash
// ("selfish as -, that's", "Big - house" for "Big-ass house") or starred
// ("f**k", "sh*t"). Other uploads of the same song have the real words, so
// the picker steers away from masked ones.

var (
	lrcStampRe = regexp.MustCompile(`\[[0-9:.]+\]|<[0-9:.]+>|^\[[a-z#-]+:.*\]$`)
	// Starred words: f**k, sh*t, n****, mother****in, ***.
	starMaskRe = regexp.MustCompile(`(?:^|\s)(?:[A-Za-z]*\*+[A-Za-z]+|[A-Za-z]+\*{2,}|\*{3,})`)
)

// lyricsMaskCount counts masked words in LRC / plain lyrics.
func lyricsMaskCount(lrc string) int {
	n := 0
	for _, line := range strings.Split(lrc, "\n") {
		text := strings.TrimSpace(lrcStampRe.ReplaceAllString(line, " "))
		if text == "" {
			continue
		}
		// Overlapping-safe: count each masked token once.
		for _, tok := range strings.Fields(text) {
			t := strings.TrimRight(tok, ",.!?;:)")
			if t != "" && strings.Trim(t, "-") == "" {
				n++
				continue
			}
			if starMaskRe.MatchString(" " + tok) {
				n++
			}
		}
	}
	return n
}

// lyricsLookCensored: masks beyond the odd real dash ("Units - units").
func lyricsLookCensored(lrc string) bool { return lyricsMaskCount(lrc) >= 2 }

// runCensorRecheck re-fetches, once, every sidecar that looks censored (a
// state file beside the backfill's marks it done). It's swapped for an
// upload with the real words, or its masked words are filled from the
// embedded lyrics / other uploads; otherwise it stays.
func (s *lyricsSyncer) runCensorRecheck(ctx context.Context) {
	if s == nil || !s.cfg.Enabled || !s.cfg.Backfill || s.cfg.StateFile == "" {
		return
	}
	state := filepath.Join(filepath.Dir(s.cfg.StateFile), "lyrics-censor-recheck-v3.done")
	if _, err := os.Stat(state); err == nil {
		return
	}
	var checked, fixed int
	err := filepath.WalkDir(s.musicDir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if d.IsDir() {
			if name := d.Name(); path != s.musicDir && (strings.HasPrefix(name, ".") || strings.EqualFold(name, "Playlists")) {
				return filepath.SkipDir
			}
			return nil
		}
		if !audioExtsForLyrics[strings.ToLower(filepath.Ext(d.Name()))] {
			return nil
		}
		raw, err := os.ReadFile(lrcPathForAudio(path))
		if err != nil || !lyricsLookCensored(string(raw)) {
			return nil
		}
		artist, album, title := inferMetaFromPath(s.musicDir, path)
		if title == "" {
			return nil
		}
		checked++
		dur := int(probeAudioDurationSec(ctx, path) + 0.5)
		ok, err := s.syncAudioFile(ctx, path, title, artist, album, dur)
		if err != nil {
			logf("lyrics recheck %s: %v", filepath.Base(path), err)
		} else if ok {
			fixed++
			logf("lyrics recheck: better lyrics for %q — %q", artist, title)
		}
		return sleepCtx(ctx, s.cfg.Delay)
	})
	if err != nil {
		logf("lyrics recheck: stopped after %d/%d: %v", fixed, checked, err)
		return
	}
	_ = os.WriteFile(state, []byte(fmt.Sprintf("completed=%s checked=%d fixed=%d\n",
		time.Now().UTC().Format(time.RFC3339), checked, fixed)), 0o644)
	logf("lyrics recheck: %d censored sidecar(s), %d improved", checked, fixed)
	if fixed > 0 && s.index != nil {
		_ = s.index.rebuild()
	}
}

// isMaskToken: a lone dash or a starred word standing in for a swear.
func isMaskToken(tok string) bool {
	bare := strings.TrimRight(tok, ",.!?;:)")
	if bare != "" && strings.Trim(bare, "-") == "" {
		return true
	}
	return starMaskRe.MatchString(" " + tok)
}

var lrcTokenRe = regexp.MustCompile(`\[[0-9:.]+\]|<[0-9:.]+>|[^\s<\[]+|\s+`)

// repairMaskedLyrics fills masked words from an uncensored copy of the same
// line in sources (embedded lyrics, other uploads). A line is filled only
// when a source line has the same number of words and every unmasked word
// matches, so timing and wording stay put. Returns the text and the number
// of words filled.
func repairMaskedLyrics(lrc string, sources ...string) (string, int) {
	type srcLine struct{ words []string }
	var pool []srcLine
	for _, src := range sources {
		for _, line := range strings.Split(src, "\n") {
			text := strings.TrimSpace(lrcStampRe.ReplaceAllString(line, " "))
			words := strings.Fields(text)
			if len(words) == 0 {
				continue
			}
			clean := true
			for _, w := range words {
				if isMaskToken(w) {
					clean = false
					break
				}
			}
			if clean {
				pool = append(pool, srcLine{words})
			}
		}
	}
	if len(pool) == 0 {
		return lrc, 0
	}
	filled := 0
	lines := strings.Split(lrc, "\n")
	for li, line := range lines {
		if strings.HasPrefix(strings.TrimSpace(line), "[") && lrcHeaderRe.MatchString(strings.TrimSpace(line)) {
			continue
		}
		toks := lrcTokenRe.FindAllString(line, -1)
		var wordIdx []int
		masked := false
		for i, t := range toks {
			if strings.TrimSpace(t) == "" || strings.HasPrefix(t, "[") || strings.HasPrefix(t, "<") {
				continue
			}
			wordIdx = append(wordIdx, i)
			if isMaskToken(t) {
				masked = true
			}
		}
		if !masked {
			continue
		}
		for _, src := range pool {
			if len(src.words) != len(wordIdx) {
				continue
			}
			ok := true
			for k, i := range wordIdx {
				if !isMaskToken(toks[i]) && lrclibNormalize(toks[i]) != lrclibNormalize(src.words[k]) {
					ok = false
					break
				}
			}
			if !ok {
				continue
			}
			for k, i := range wordIdx {
				if isMaskToken(toks[i]) {
					toks[i] = src.words[k]
					filled++
				}
			}
			lines[li] = strings.Join(toks, "")
			break
		}
	}
	return strings.Join(lines, "\n"), filled
}

var lrcHeaderRe = regexp.MustCompile(`^\[[a-z#-]+:.*\]$`)

// embeddedLyrics reads lyrics tags (LYRICS, UNSYNCEDLYRICS, lyrics-eng…)
// from an audio file with ffprobe.
func embeddedLyrics(ctx context.Context, path string) string {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ffprobe", "-v", "error",
		"-show_entries", "format_tags", "-of", "json", path).Output()
	if err != nil {
		return ""
	}
	var probe struct {
		Format struct {
			Tags map[string]string `json:"tags"`
		} `json:"format"`
	}
	if json.Unmarshal(out, &probe) != nil {
		return ""
	}
	var parts []string
	for k, v := range probe.Format.Tags {
		if strings.Contains(strings.ToLower(k), "lyric") {
			parts = append(parts, v)
		}
	}
	return strings.Join(parts, "\n")
}

// repairSidecarFrom fills masked words in an audio file's sidecar from its
// embedded lyrics and the given extra sources. Reports whether it wrote.
func repairSidecarFrom(ctx context.Context, audioPath string, extra ...string) (bool, error) {
	lrcPath := lrcPathForAudio(audioPath)
	raw, err := os.ReadFile(lrcPath)
	if err != nil || lyricsMaskCount(string(raw)) == 0 {
		return false, nil
	}
	sources := append([]string{embeddedLyrics(ctx, audioPath)}, extra...)
	fixed, n := repairMaskedLyrics(string(raw), sources...)
	if n == 0 {
		return false, nil
	}
	return true, os.WriteFile(lrcPath, []byte(fixed), 0o644)
}

package main

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Meditation library upkeep. The files live in a Navidrome library named
// "Meditation" (like Audiobooks): <Category>/<Pack>/<files>. Exports often
// arrive with no tags at all, which Navidrome would lump into one
// "[Unknown Album]", so drome-meditation-tag names packs and sessions from
// the folders and file names (see meditation_tag.py). This runs at startup
// and whenever the folder changes, then asks Navidrome to rescan.

const meditationTagBin = "/usr/local/bin/drome-meditation-tag"

type meditationService struct {
	dir      string
	interval time.Duration
	scan     func(context.Context) error
	tagBin   string
	last     string // fingerprint after the last successful run
}

func newMeditationServiceFromEnv(scan func(context.Context) error) *meditationService {
	dir := strings.TrimSpace(os.Getenv("DROME_MEDITATION_DIR"))
	if dir == "" || !envBool("DROME_MEDITATION_AUTOTAG", true) {
		return nil
	}
	if st, err := os.Stat(dir); err != nil || !st.IsDir() {
		logf("meditation: %s is not a folder — autotag off", dir)
		return nil
	}
	return &meditationService{dir: dir, interval: 10 * time.Minute, scan: scan, tagBin: meditationTagBin}
}

func (m *meditationService) run(ctx context.Context) {
	if m == nil {
		return
	}
	logf("meditation: library %s (autotag every %s when files change)", m.dir, m.interval)
	m.tick(ctx)
	t := time.NewTicker(m.interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			m.tick(ctx)
		}
	}
}

type meditationTagResult struct {
	Files   int      `json:"files"`
	Tagged  int      `json:"tagged"`
	Skipped int      `json:"skipped"`
	Errors  []string `json:"errors"`
}

func (m *meditationService) tick(ctx context.Context) {
	fp, err := meditationFingerprint(m.dir)
	if err != nil {
		logf("meditation: scan %s: %v", m.dir, err)
		return
	}
	if fp == m.last {
		return
	}
	res, err := m.tag(ctx)
	if err != nil {
		logf("meditation: autotag failed: %v", err)
		return
	}
	for i, e := range res.Errors {
		if i == 5 {
			logf("meditation: … %d more errors", len(res.Errors)-5)
			break
		}
		logf("meditation: %s", e)
	}
	if res.Tagged > 0 {
		logf("meditation: tagged %d of %d files (%d tagged by you, left alone)", res.Tagged, res.Files, res.Skipped)
		if m.scan != nil {
			if err := m.scan(ctx); err != nil {
				logf("meditation: Navidrome rescan: %v", err)
			}
		}
	}
	// Writing tags changes mtimes; fingerprint the result so the next tick
	// only runs again when someone adds, removes or edits a file.
	if fp, err = meditationFingerprint(m.dir); err == nil {
		m.last = fp
	}
}

func (m *meditationService) tag(ctx context.Context) (meditationTagResult, error) {
	var res meditationTagResult
	ctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	out, err := exec.CommandContext(ctx, "python3", m.tagBin, m.dir).Output()
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			return res, fmt.Errorf("%v: %s", err, truncate(strings.TrimSpace(string(ee.Stderr)), 300))
		}
		return res, err
	}
	if err := json.Unmarshal(out, &res); err != nil {
		return res, fmt.Errorf("bad tagger output: %v", err)
	}
	return res, nil
}

// meditationFingerprint hashes every audio file's path, size and mtime.
func meditationFingerprint(root string) (string, error) {
	var lines []string
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if strings.HasPrefix(d.Name(), ".") && path != root {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() || !meditationAudioExt[strings.ToLower(filepath.Ext(path))] {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		lines = append(lines, fmt.Sprintf("%s\x00%d\x00%d", path, info.Size(), info.ModTime().UnixNano()))
		return nil
	})
	if err != nil {
		return "", err
	}
	sort.Strings(lines)
	sum := sha1.Sum([]byte(strings.Join(lines, "\n")))
	return hex.EncodeToString(sum[:]), nil
}

var meditationAudioExt = map[string]bool{
	".mp3": true, ".m4a": true, ".m4b": true, ".aac": true, ".flac": true,
	".ogg": true, ".opus": true, ".wav": true,
}

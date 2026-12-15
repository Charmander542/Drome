package main

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// tagAudioRecent writes tempo (BPM), loudness (ReplayGain) and mood tags onto
// the files this download touched (drome-audio-tag --since-epoch), so Boop's
// Vibe Tuner can read them through Navidrome. It runs before the
// post-download scan so new songs arrive with their tags. Best-effort: a slow
// or failed analysis never fails the download, and the library pass
// (drome-audio-tag --all) picks up anything it missed.
func (w *downloadWorker) tagAudioRecent(parent context.Context, started time.Time) error {
	return w.runAudioTagger(parent, []string{
		"--music-dir", w.cfg.MusicDir,
		"--since-epoch", fmt.Sprintf("%d", started.Unix()),
	})
}

// tagAudioPaths tags specific files — used when a download is satisfied by
// copying a recording the library already has (place-copy keeps the source's
// modified time, so --since-epoch would not see it).
func (w *downloadWorker) tagAudioPaths(parent context.Context, paths ...string) error {
	args := []string{"--music-dir", w.cfg.MusicDir}
	for _, p := range paths {
		if p == "" {
			continue
		}
		if !filepath.IsAbs(p) {
			p = filepath.Join(w.cfg.MusicDir, p)
		}
		args = append(args, "--path", p)
	}
	if len(args) == 2 {
		return nil
	}
	return w.runAudioTagger(parent, args)
}

func (w *downloadWorker) runAudioTagger(parent context.Context, args []string) error {
	if w.cfg.AudioTagBin == "" {
		return nil
	}
	bin, err := resolveAudioTagBin(w.cfg.AudioTagBin, w.cfg.SpotiflacBin)
	if err != nil {
		return err
	}
	timeout := w.cfg.AudioTagTimeout
	if timeout <= 0 {
		timeout = 20 * time.Minute
	}
	// Its own budget, not the download's: an album's analysis shouldn't eat
	// into the time Mornye had.
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()

	var cmd *exec.Cmd
	if strings.HasSuffix(bin, ".py") {
		cmd = exec.CommandContext(ctx, "python3", append([]string{bin}, args...)...)
	} else {
		cmd = exec.CommandContext(ctx, bin, args...)
	}
	// SIGTERM lets the tagger finish the file it is writing; a SIGKILL mid-save
	// could leave a half-rewritten tag block.
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = 30 * time.Second
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		out := strings.TrimSpace(stdout.String() + "\n" + stderr.String())
		return fmt.Errorf("%w: %s", err, tailText(out, 600))
	}
	if msg := lastLine(stdout.String()); msg != "" {
		logf("audio tags: %s", truncate(msg, 300))
	}
	return nil
}

func resolveAudioTagBin(bin, spotiflacBin string) (string, error) {
	if _, err := exec.LookPath(bin); err == nil {
		return bin, nil
	}
	for _, c := range []string{
		"/usr/local/bin/drome-audio-tag",
		filepath.Join(filepath.Dir(spotiflacBin), "audio_tag.py"),
		"audio_tag.py",
	} {
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c, nil
		}
	}
	return "", fmt.Errorf("audio tag binary not found (%s)", bin)
}

// tailText keeps the end of s: the tagger's failures and summary come last.
func tailText(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) <= n {
		return s
	}
	return "…" + s[len(s)-n:]
}

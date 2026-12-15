package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func writeFakeAudioTag(t *testing.T, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fake-audio-tag")
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestTagAudioRecentPassesMusicDirAndDownloadStart(t *testing.T) {
	argsFile := filepath.Join(t.TempDir(), "args")
	bin := writeFakeAudioTag(t, "printf '%s\\n' \"$@\" > "+argsFile+"\necho 'OK   A/B/01.flac: bpm 75'\necho 'Done: 1 of 1 song in 3s · written 1'\n")
	w := &downloadWorker{cfg: downloadConfig{AudioTagBin: bin, MusicDir: "/music", AudioTagTimeout: time.Minute}}
	if err := w.tagAudioRecent(context.Background(), time.Unix(1700000000, 0)); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(argsFile)
	if err != nil {
		t.Fatal(err)
	}
	if want := "--music-dir\n/music\n--since-epoch\n1700000000\n"; string(got) != want {
		t.Fatalf("args = %q, want %q", got, want)
	}
}

func TestTagAudioRecentReportsTheTaggersTail(t *testing.T) {
	bin := writeFakeAudioTag(t, "echo 'FAIL A/x.flac: ffmpeg couldn'\"'\"'t decode'\necho 'Done: 1 of 1 song · failed 1'\nexit 1\n")
	w := &downloadWorker{cfg: downloadConfig{AudioTagBin: bin, MusicDir: t.TempDir()}}
	err := w.tagAudioRecent(context.Background(), time.Now())
	if err == nil || !strings.Contains(err.Error(), "failed 1") {
		t.Fatalf("err = %v, want the tagger's summary", err)
	}
}

func TestTagAudioRecentStopsGracefullyAtTimeout(t *testing.T) {
	marker := filepath.Join(t.TempDir(), "stopped")
	bin := writeFakeAudioTag(t, "trap 'touch "+marker+"; kill $pid; exit 0' TERM\nsleep 30 &\npid=$!\nwait $pid\n")
	w := &downloadWorker{cfg: downloadConfig{AudioTagBin: bin, MusicDir: t.TempDir(), AudioTagTimeout: 300 * time.Millisecond}}
	start := time.Now()
	if err := w.tagAudioRecent(context.Background(), time.Now()); err == nil {
		t.Fatal("want a timeout error")
	}
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Fatalf("took %v to stop", elapsed)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatal("tagger got SIGKILL instead of SIGTERM")
	}
}

func TestAudioTagCanBeTurnedOff(t *testing.T) {
	t.Setenv("DROME_AUDIO_TAG", "false")
	if cfg := downloadConfigFromEnv(); cfg.AudioTagBin != "" {
		t.Fatalf("AudioTagBin = %q, want empty", cfg.AudioTagBin)
	}
	t.Setenv("DROME_AUDIO_TAG", "")
	if cfg := downloadConfigFromEnv(); cfg.AudioTagBin != "drome-audio-tag" {
		t.Fatalf("AudioTagBin = %q, want default", cfg.AudioTagBin)
	}
	w := &downloadWorker{cfg: downloadConfig{}}
	if err := w.tagAudioRecent(context.Background(), time.Now()); err != nil {
		t.Fatalf("disabled tagger should be a no-op, got %v", err)
	}
}

func TestTagAudioPathsTagsPlacedCopies(t *testing.T) {
	argsFile := filepath.Join(t.TempDir(), "args")
	bin := writeFakeAudioTag(t, "printf '%s\\n' \"$@\" > "+argsFile+"\necho 'Done: 2 of 2 songs · written 2'\n")
	w := &downloadWorker{cfg: downloadConfig{AudioTagBin: bin, MusicDir: "/music", AudioTagTimeout: time.Minute}}
	if err := w.tagAudioPaths(context.Background(), "/music/A/New Album/01 - Song.flac", "B/C/02.flac", ""); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(argsFile)
	if err != nil {
		t.Fatal(err)
	}
	want := "--music-dir\n/music\n--path\n/music/A/New Album/01 - Song.flac\n--path\n/music/B/C/02.flac\n"
	if string(got) != want {
		t.Fatalf("args = %q, want %q", got, want)
	}
	// Nothing to tag → the tagger isn't run at all.
	_ = os.Remove(argsFile)
	if err := w.tagAudioPaths(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(argsFile); err == nil {
		t.Fatal("tagger ran with no paths")
	}
}

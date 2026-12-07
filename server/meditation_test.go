package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestMeditationTickRunsOnlyWhenFilesChange(t *testing.T) {
	root := t.TempDir()
	pack := filepath.Join(root, "SLEEP", "Temple Rain")
	if err := os.MkdirAll(pack, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pack, "a.mp3"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	counter := filepath.Join(t.TempDir(), "runs")
	fake := filepath.Join(t.TempDir(), "tagger.py")
	script := "import sys\nopen(" + quotePy(counter) + ", 'a').write('x')\n" +
		"print('{\"files\": 1, \"tagged\": 1, \"skipped\": 0, \"errors\": []}')\n"
	if err := os.WriteFile(fake, []byte(script), 0o644); err != nil {
		t.Fatal(err)
	}
	scans := 0
	m := &meditationService{dir: root, scan: func(context.Context) error { scans++; return nil }, tagBin: fake}
	runs := func() int { b, _ := os.ReadFile(counter); return len(b) }

	m.tick(context.Background())
	m.tick(context.Background())
	if runs() != 1 || scans != 1 {
		t.Fatalf("after two ticks with no change: runs=%d scans=%d, want 1/1", runs(), scans)
	}
	if err := os.WriteFile(filepath.Join(pack, "b.mp3"), []byte("y"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Non-audio and hidden files don't count as changes.
	_ = os.WriteFile(filepath.Join(pack, "cover.jpg"), []byte("z"), 0o644)
	m.tick(context.Background())
	if runs() != 2 || scans != 2 {
		t.Fatalf("after adding a file: runs=%d scans=%d, want 2/2", runs(), scans)
	}
	_ = os.WriteFile(filepath.Join(pack, "notes.txt"), []byte("z"), 0o644)
	m.tick(context.Background())
	if runs() != 2 {
		t.Fatalf("non-audio change re-ran the tagger")
	}
}

func quotePy(s string) string { return "r'" + s + "'" }

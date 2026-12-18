package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestClassifyDownloadError(t *testing.T) {
	cases := []struct {
		msg  string
		want downloadErrorClass
	}{
		{"spotiflac: exit status 1\n[ERROR] mornye: Critical error during execution: The read operation timed out", errClassTransient},
		{"verification paused after a failed attempt — next try in 5 min", errClassVerification},
		{"Turnstile token not obtained after 3 attempts", errClassVerification},
		{"spotiflac: 0 successful downloads (providers failed)\n✗ ext:tidal-web · Track not available: No verified TIDAL track match found", errClassPermanent},
		{"retag: exit status 2: unrecognized arguments: --isrc USQX92301820", errClassConfig},
		{"connection reset by peer", errClassTransient},
		{"http 503 service unavailable", errClassTransient},
		{"something entirely unexpected", errClassOther},
	}
	for _, c := range cases {
		if got := classifyDownloadError(c.msg); got != c.want {
			t.Fatalf("%q: got %s want %s", c.msg, got, c.want)
		}
		if isTransientDownloadError(c.msg) != (c.want == errClassTransient || c.want == errClassVerification) {
			t.Fatalf("%q: isTransientDownloadError mismatch", c.msg)
		}
	}
}

func TestFailTransientDoesNotBurnAttemptsAndEscalates(t *testing.T) {
	dir := t.TempDir()
	store, err := openStore(filepath.Join(dir, "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	incidentDir := filepath.Join(dir, "incidents")
	w := &downloadWorker{
		cfg: downloadConfig{
			MaxAttempts: 5, MaxTransientRetries: 10,
			RetryBase: time.Minute, IncidentDir: incidentDir,
		},
		store: store,
	}
	e := &entry{
		Owner: "t", Kind: "track", SpotifyID: "4uLU6hMCjMI75M1A2tKUQC",
		SpotifyURL: "https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC",
		Title:      "Dancing In the Dark", Artist: "Bruce Springsteen", Status: statusQueued,
	}
	if err := store.insert(e); err != nil {
		t.Fatal(err)
	}

	critical := fmt.Errorf("spotiflac: exit status 1\n[ERROR] mornye: Critical error during execution: The read operation timed out")
	// Two transient failures: attempts stay 0, transient count grows, no incident yet.
	for i := 1; i <= 2; i++ {
		cur, err := store.get(e.ID)
		if err != nil {
			t.Fatal(err)
		}
		w.fail(cur, cur.Attempts+1, critical)
		got, err := store.get(e.ID)
		if err != nil {
			t.Fatal(err)
		}
		if got.Attempts != 0 {
			t.Fatalf("transient failure burned attempts: %d", got.Attempts)
		}
		if got.TransientAttempts != i {
			t.Fatalf("transientAttempts=%d want %d", got.TransientAttempts, i)
		}
		if got.NextRetry.IsZero() {
			t.Fatal("expected auto-retry scheduled")
		}
	}
	if _, err := os.Stat(filepath.Join(incidentDir, fmt.Sprintf("incident-%d.json", e.ID))); !os.IsNotExist(err) {
		t.Fatalf("incident should not exist before threshold, stat err=%v", err)
	}

	// Third consecutive transient failure crosses the escalation threshold.
	cur, _ := store.get(e.ID)
	w.fail(cur, cur.Attempts+1, critical)
	raw, err := os.ReadFile(filepath.Join(incidentDir, fmt.Sprintf("incident-%d.json", e.ID)))
	if err != nil {
		t.Fatalf("expected incident file: %v", err)
	}
	var inc downloadIncident
	if err := json.Unmarshal(raw, &inc); err != nil {
		t.Fatal(err)
	}
	if inc.EntryID != e.ID || inc.ErrorClass != string(errClassTransient) || inc.TransientAttempts != 3 {
		t.Fatalf("bad incident: %+v", inc)
	}
	if inc.Prompt == "" || inc.ErrorHash == "" {
		t.Fatalf("incident missing prompt/hash: %+v", inc)
	}

	// Fourth identical failure is deduped (same hash within window).
	before, _ := os.Stat(filepath.Join(incidentDir, fmt.Sprintf("incident-%d.json", e.ID)))
	cur, _ = store.get(e.ID)
	w.fail(cur, cur.Attempts+1, critical)
	after, _ := os.Stat(filepath.Join(incidentDir, fmt.Sprintf("incident-%d.json", e.ID)))
	if !after.ModTime().Equal(before.ModTime()) {
		t.Fatal("deduped incident should not be rewritten")
	}
}

func TestFailTerminalEscalates(t *testing.T) {
	dir := t.TempDir()
	store, err := openStore(filepath.Join(dir, "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	incidentDir := filepath.Join(dir, "incidents")
	w := &downloadWorker{
		cfg:   downloadConfig{MaxAttempts: 5, RetryBase: time.Minute, IncidentDir: incidentDir},
		store: store,
	}
	e := &entry{
		Owner: "t", Kind: "track", SpotifyID: "4uLU6hMCjMI75M1A2tKUQC",
		SpotifyURL: "https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC",
		Title:      "Nowhere", Artist: "Nobody", Status: statusQueued, Attempts: 4,
	}
	if err := store.insert(e); err != nil {
		t.Fatal(err)
	}
	// insert() doesn't persist attempts; set up terminal attempt directly.
	if _, err := store.db.Exec(`UPDATE entries SET attempts = 4 WHERE id = ?`, e.ID); err != nil {
		t.Fatal(err)
	}
	cur, _ := store.get(e.ID)
	w.fail(cur, 5, fmt.Errorf("spotiflac: 0 successful downloads (providers failed)"))
	raw, err := os.ReadFile(filepath.Join(incidentDir, fmt.Sprintf("incident-%d.json", e.ID)))
	if err != nil {
		t.Fatalf("terminal failure should escalate: %v", err)
	}
	var inc downloadIncident
	if err := json.Unmarshal(raw, &inc); err != nil {
		t.Fatal(err)
	}
	if !inc.Terminal || inc.ErrorClass != string(errClassPermanent) {
		t.Fatalf("bad terminal incident: %+v", inc)
	}
}

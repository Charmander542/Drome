package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeBoop struct {
	mu      sync.Mutex
	entries []entry
	checks  []string
}

func (f *fakeBoop) handler(t *testing.T) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/integrations/wishes":
			_ = json.NewEncoder(w).Encode(map[string]any{"entries": f.entries})
		case r.Method == http.MethodPost && strings.HasPrefix(r.URL.Path, "/integrations/wishes/"):
			f.checks = append(f.checks, r.URL.Path)
			_ = json.NewEncoder(w).Encode(map[string]any{"inLibrary": true})
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

func TestWishlistSourceQueuesOnceAndDropsRemoved(t *testing.T) {
	store, err := openStore(filepath.Join(t.TempDir(), "f.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	boop := &fakeBoop{entries: []entry{
		{ID: 41, Owner: "ann", Kind: "track", SpotifyID: "s41", SpotifyURL: "u", Title: "One", Artist: "A", Status: "wanted", CreatedAt: time.Now()},
		{ID: 42, Owner: "ann", Kind: "track", SpotifyID: "s42", SpotifyURL: "u", Title: "Two", Artist: "A", Status: "wanted", CreatedAt: time.Now()},
	}}
	srv := httptest.NewServer(boop.handler(t))
	defer srv.Close()

	worker := &downloadWorker{cfg: downloadConfig{Enabled: true}, store: store, wake: make(chan struct{}, 1)}
	src := &wishlistSource{baseURL: srv.URL, token: "tok", client: srv.Client(), store: store, worker: worker}
	ctx := context.Background()

	if err := src.syncSongs(ctx); err != nil {
		t.Fatal(err)
	}
	if err := src.syncSongs(ctx); err != nil {
		t.Fatal(err)
	}
	jobs, _ := store.listFor("ann")
	if len(jobs) != 2 {
		t.Fatalf("want 2 jobs after two syncs, got %d", len(jobs))
	}
	for _, j := range jobs {
		if j.Status != statusQueued {
			t.Fatalf("job %q status %q", j.Title, j.Status)
		}
		if rid, _ := store.remoteID(j.ID); rid != 41 && rid != 42 {
			t.Fatalf("job %q remote id %d", j.Title, rid)
		}
	}

	// The listener removes "Two" on Boop: its queued job goes.
	boop.mu.Lock()
	boop.entries = boop.entries[:1]
	boop.mu.Unlock()
	if err := src.syncSongs(ctx); err != nil {
		t.Fatal(err)
	}
	jobs, _ = store.listFor("ann")
	if len(jobs) != 1 || jobs[0].Title != "One" {
		t.Fatalf("after removal: %+v", jobs)
	}

	// Finishing "One" asks Boop to check its library, and the job isn't re-queued.
	worker.remote = src
	worker.finished(ctx, &jobs[0])
	if len(boop.checks) != 1 || boop.checks[0] != "/integrations/wishes/41/check" {
		t.Fatalf("checks: %v", boop.checks)
	}
	if err := src.syncSongs(ctx); err != nil {
		t.Fatal(err)
	}
	if jobs, _ = store.listFor("ann"); len(jobs) != 0 {
		t.Fatalf("finished wish came back: %+v", jobs)
	}
}

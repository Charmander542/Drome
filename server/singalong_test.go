package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Stand-in for separate_vocals.py: writes PREFIX.v<N>.m4a for each level in
// $DROME_SINGALONG_LEVELS (the input bytes plus a "vN" tag), plus v100 and
// vocals.json unless $OLD_SEPARATOR is set, or fails when the input contains
// FAIL. --extras INPUT PREFIX writes only v100 + vocals.json and needs the
// mixes at $DROME_SINGALONG_MIX_PREFIX. --check exits with $CHECK_EXIT.
const stubSeparator = `#!/bin/sh
if [ "$1" = "--check" ]; then exit ${CHECK_EXIT:-0}; fi
echo "PROGRESS 0.5"
if [ "$1" = "--extras" ]; then
  [ -f "$DROME_SINGALONG_MIX_PREFIX.v0.m4a" ] || { echo "missing mixes" >&2; exit 1; }
  { cat "$2"; printf "v100"; } > "$3.v100.m4a"
  printf '{"version":1,"segments":[[1000,2000]]}' > "$3.vocals.json"
  echo "PROGRESS 1.0"
  exit 0
fi
if grep -q FAIL "$1"; then echo "boom: bad audio" >&2; exit 1; fi
for level in $(echo "$DROME_SINGALONG_LEVELS" | tr ',' ' '); do
  { cat "$1"; printf "v%s" "$level"; } > "$2.v$level.m4a"
done
if [ -z "$OLD_SEPARATOR" ]; then
  { cat "$1"; printf "v100"; } > "$2.v100.m4a"
  printf '{"version":1,"segments":[[1000,2000]]}' > "$2.vocals.json"
fi
echo "PROGRESS 1.0"
`

type fakeNavidrome struct {
	*httptest.Server
	downloads atomic.Int32
	streams   atomic.Int32
}

// newFakeNavidrome serves 8 KB of audio per song; `noDownload` makes
// download.view answer with a Subsonic error the way Navidrome does when the
// user can't download.
func newFakeNavidrome(t *testing.T, noDownload bool, body func(id string) []byte) *fakeNavidrome {
	t.Helper()
	f := &fakeNavidrome{}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := r.URL.Query().Get("id")
		switch r.URL.Path {
		case "/rest/download.view":
			f.downloads.Add(1)
			if noDownload {
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write([]byte(`{"subsonic-response":{"status":"failed","error":{"code":50}}}`))
				return
			}
		case "/rest/stream.view":
			f.streams.Add(1)
			if r.URL.Query().Get("format") != "raw" {
				http.Error(w, "want raw", http.StatusBadRequest)
				return
			}
		default:
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "audio/flac")
		_, _ = w.Write(body(id))
	}))
	t.Cleanup(f.Close)
	return f
}

func audioFor(id string) []byte { return bytes.Repeat([]byte(id+"-"), 8192/(len(id)+1)+1) }

func newTestSingalong(t *testing.T, navidromeURL string) *singalongQueue {
	t.Helper()
	dir := t.TempDir()
	stub := filepath.Join(dir, "sep.sh")
	if err := os.WriteFile(stub, []byte(stubSeparator), 0o755); err != nil {
		t.Fatal(err)
	}
	q := newSingalongQueue(singalongConfig{
		Mode:          "auto",
		Dir:           filepath.Join(dir, "cache"),
		Separator:     []string{"/bin/sh", stub},
		Levels:        []int{0, 20, 45},
		Timeout:       time.Minute,
		MaxCacheBytes: 1 << 30,
		FailureTTL:    time.Hour,
		MaxQueue:      3,
	}, navidromeURL)
	return q
}

func runSingalong(t *testing.T, q *singalongQueue) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { q.run(ctx); close(done) }()
	t.Cleanup(func() { cancel(); <-done })
}

func waitState(t *testing.T, q *singalongQueue, id, want string) singalongStatus {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if st := q.status(id); st.State == want {
			return st
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("%s never reached %q (now %+v)", id, want, q.status(id))
	return singalongStatus{}
}

var testCreds = subsonicCreds{user: "sam", token: "tok", salt: "salt"}

func TestSingalongMakesServesAndSeeksInstrumental(t *testing.T) {
	nd := newFakeNavidrome(t, false, audioFor)
	q := newTestSingalong(t, nd.URL)
	if st := q.status("song1"); st.State != "none" {
		t.Fatalf("fresh status %+v", st)
	}
	runSingalong(t, q)
	q.enqueue("song1", testCreds, true)
	waitState(t, q, "song1", "ready")

	srv := &server{singalong: q}
	req := httptest.NewRequest(http.MethodGet, "/singalong/song1/audio.m4a", nil)
	req.SetPathValue("id", "song1")
	req.Header.Set("Range", "bytes=10-19")
	rr := httptest.NewRecorder()
	srv.handleSingalongAudio(rr, req)
	if rr.Code != http.StatusPartialContent {
		t.Fatalf("range status %d", rr.Code)
	}
	if ct := rr.Header().Get("Content-Type"); ct != "audio/mp4" {
		t.Fatalf("content type %q", ct)
	}
	if want := audioFor("song1")[10:20]; !bytes.Equal(rr.Body.Bytes(), want) {
		t.Fatalf("range body %q want %q", rr.Body.Bytes(), want)
	}
	// Each level is its own file; the ready status lists them.
	if st := q.status("song1"); len(st.Levels) != 3 || st.Levels[1] != 20 {
		t.Fatalf("levels %+v", st)
	}
	for vocals, wantStatus := range map[string]int{"20": http.StatusOK, "45": http.StatusOK, "33": http.StatusBadRequest, "x": http.StatusBadRequest} {
		req := httptest.NewRequest(http.MethodGet, "/singalong/song1/audio.m4a?vocals="+vocals, nil)
		req.SetPathValue("id", "song1")
		rr := httptest.NewRecorder()
		srv.handleSingalongAudio(rr, req)
		if rr.Code != wantStatus {
			t.Fatalf("vocals=%s: status %d", vocals, rr.Code)
		}
		if wantStatus == http.StatusOK && !bytes.HasSuffix(rr.Body.Bytes(), []byte("v"+vocals)) {
			t.Fatalf("vocals=%s served the wrong level", vocals)
		}
	}
	// Scratch files are gone; only the finished files are left.
	tmp, _ := os.ReadDir(filepath.Join(q.cfg.Dir, "tmp"))
	if len(tmp) != 0 {
		t.Fatalf("scratch left behind: %v", tmp)
	}
	// Asking again for a ready song doesn't redo it.
	if st := q.enqueue("song1", testCreds, true); st.State != "ready" || nd.downloads.Load() != 1 {
		t.Fatalf("re-request %+v downloads=%d", st, nd.downloads.Load())
	}
}

func TestSingalongFallsBackToRawStreamWhenDownloadIsRefused(t *testing.T) {
	nd := newFakeNavidrome(t, true, audioFor)
	q := newTestSingalong(t, nd.URL)
	runSingalong(t, q)
	q.enqueue("song2", testCreds, true)
	waitState(t, q, "song2", "ready")
	if nd.downloads.Load() != 1 || nd.streams.Load() != 1 {
		t.Fatalf("downloads=%d streams=%d", nd.downloads.Load(), nd.streams.Load())
	}
}

func TestSingalongRemembersFailuresInsteadOfRetrying(t *testing.T) {
	nd := newFakeNavidrome(t, false, func(id string) []byte { return []byte("FAIL " + id) })
	q := newTestSingalong(t, nd.URL)
	runSingalong(t, q)
	q.enqueue("bad", testCreds, true)
	st := waitState(t, q, "bad", "failed")
	if !strings.Contains(st.Error, "boom: bad audio") {
		t.Fatalf("error %q", st.Error)
	}
	if again := q.enqueue("bad", testCreds, true); again.State != "failed" || nd.downloads.Load() != 1 {
		t.Fatalf("retried a recent failure: %+v downloads=%d", again, nd.downloads.Load())
	}
	if _, err := os.Stat(q.levelPath("bad", 0)); !os.IsNotExist(err) {
		t.Fatalf("failed song left a file: %v", err)
	}
}

func TestSingalongUnavailableWhenSeparatorCheckFails(t *testing.T) {
	t.Setenv("CHECK_EXIT", "1")
	q := newTestSingalong(t, "http://127.0.0.1:1")
	if q.available() {
		t.Fatal("available with a failing check")
	}
	if st := q.enqueue("x", testCreds, true); st.State != "unavailable" {
		t.Fatalf("enqueue on unavailable: %+v", st)
	}
}

func TestSingalongQueueOrder(t *testing.T) {
	q := newTestSingalong(t, "http://127.0.0.1:1") // no worker: inspect the queue
	q.enqueue("next1", testCreds, false)
	q.enqueue("next2", testCreds, false)
	q.enqueue("playing", testCreds, true)
	if st := q.status("playing"); st.State != "queued" || st.Ahead != 0 {
		t.Fatalf("playing song not first: %+v", st)
	}
	if st := q.status("next2"); st.Ahead != 2 {
		t.Fatalf("next2 ahead=%d", st.Ahead)
	}
	// Full: a prefetch is dropped, the playing song still gets in.
	if st := q.enqueue("next3", testCreds, false); st.State != "none" {
		t.Fatalf("prefetch into a full queue: %+v", st)
	}
	q.enqueue("next2", testCreds, true)
	if st := q.status("next2"); st.Ahead != 0 {
		t.Fatalf("now didn't move next2 to the front: %+v", st)
	}
	// The user moved on to next2, so their "playing" request is stale.
	if st := q.status("playing"); st.State != "none" || len(q.pending) != 2 {
		t.Fatalf("playing=%+v queue=%d", st, len(q.pending))
	}
}

func TestSingalongSkippingDropsStaleNowRequests(t *testing.T) {
	q := newTestSingalong(t, "http://127.0.0.1:1")
	q.cfg.MaxQueue = 10
	other := subsonicCreds{user: "alex", token: "t", salt: "s"}
	q.enqueue("ahead", testCreds, false)
	q.enqueue("alexs", other, true)
	q.enqueue("song1", testCreds, true)
	q.enqueue("song2", testCreds, true) // skipped past song1
	if st := q.status("song1"); st.State != "none" {
		t.Fatalf("stale now request kept: %+v", st)
	}
	for _, id := range []string{"song2", "alexs", "ahead"} {
		if st := q.status(id); st.State != "queued" {
			t.Fatalf("%s dropped: %+v", id, st)
		}
	}
	if st := q.status("song2"); st.Ahead != 0 {
		t.Fatalf("song2 not first: %+v", st)
	}
}

func TestSingalongRejectsBadIDs(t *testing.T) {
	srv := &server{singalong: newTestSingalong(t, "http://127.0.0.1:1")}
	for _, id := range []string{"../etc", "a b", "x/y", strings.Repeat("a", 129)} {
		req := httptest.NewRequest(http.MethodPost, "/singalong/x", nil)
		req.SetPathValue("id", id)
		rr := httptest.NewRecorder()
		srv.handleSingalongRequest(rr, req)
		if rr.Code != http.StatusBadRequest {
			t.Fatalf("%q: status %d", id, rr.Code)
		}
	}
}

func TestSingalongStatusWhenTurnedOff(t *testing.T) {
	srv := &server{}
	req := httptest.NewRequest(http.MethodGet, "/singalong/abc", nil)
	req.SetPathValue("id", "abc")
	rr := httptest.NewRecorder()
	srv.handleSingalongStatus(rr, req)
	var st singalongStatus
	_ = json.Unmarshal(rr.Body.Bytes(), &st)
	if st.State != "unavailable" {
		t.Fatalf("got %+v", st)
	}
}

func TestSingalongEvictsLeastRecentlyPlayedSongsWhole(t *testing.T) {
	q := newTestSingalong(t, "http://127.0.0.1:1")
	q.cfg.MaxCacheBytes = 7000 // room for two songs of 3 levels × 1100 bytes
	_ = os.MkdirAll(q.cfg.Dir, 0o755)
	now := time.Now()
	for i, id := range []string{"old", "mid", "new"} {
		for _, level := range q.cfg.Levels {
			p := q.levelPath(id, level)
			_ = os.WriteFile(p, bytes.Repeat([]byte("x"), 1100), 0o644)
			at := now.Add(time.Duration(i-3) * time.Hour)
			_ = os.Chtimes(p, at, at)
		}
	}
	// Playing one level of "mid" makes the whole song recent.
	_ = os.Chtimes(q.levelPath("mid", 20), now, now)
	q.evict("old") // just made: kept even though it's oldest
	for id, want := range map[string]bool{"old": true, "mid": true, "new": false} {
		if q.isReady(id) != want {
			t.Fatalf("%s ready=%v want %v", id, q.isReady(id), want)
		}
	}
	if _, err := os.Stat(q.levelPath("new", 45)); !os.IsNotExist(err) {
		t.Fatal("evicted song left a level behind")
	}
}

func TestParseSingalongLevels(t *testing.T) {
	for raw, want := range map[string]string{
		"0,20,45":   "0,20,45",
		"45, 20":    "0,20,45",
		"":          "0",
		"100,150,x": "0",
		"30,30,-5":  "0,30",
	} {
		if got := levelsCSV(parseSingalongLevels(raw)); got != want {
			t.Fatalf("%q → %s want %s", raw, got, want)
		}
	}
}

func TestRedactCreds(t *testing.T) {
	got := redactCreds(`Get "http://nd/rest/download.view?c=x&s=abc&t=secret&u=sam": dial tcp`)
	if strings.Contains(got, "secret") || strings.Contains(got, "abc") || !strings.Contains(got, "u=sam") {
		t.Fatalf("got %s", got)
	}
}

func TestSingalongServesOriginalAndSingingTimeline(t *testing.T) {
	nd := newFakeNavidrome(t, false, audioFor)
	q := newTestSingalong(t, nd.URL)
	runSingalong(t, q)
	q.enqueue("song1", testCreds, true)
	st := waitState(t, q, "song1", "ready")
	if !st.Original || !st.Activity {
		t.Fatalf("ready without extras: %+v", st)
	}
	srv := &server{singalong: q}

	req := httptest.NewRequest(http.MethodGet, "/singalong/song1/audio.m4a?vocals=100", nil)
	req.SetPathValue("id", "song1")
	rr := httptest.NewRecorder()
	srv.handleSingalongAudio(rr, req)
	if rr.Code != http.StatusOK || !bytes.HasSuffix(rr.Body.Bytes(), []byte("v100")) {
		t.Fatalf("original: %d", rr.Code)
	}

	req = httptest.NewRequest(http.MethodGet, "/singalong/song1/activity.json", nil)
	req.SetPathValue("id", "song1")
	rr = httptest.NewRecorder()
	srv.handleSingalongActivity(rr, req)
	if rr.Code != http.StatusOK || !strings.Contains(rr.Body.String(), "[1000,2000]") {
		t.Fatalf("activity: %d %q", rr.Code, rr.Body.String())
	}
}

// Songs separated before v100 / vocals.json existed get them made on the
// next status check, without running the separation again.
func TestSingalongBackfillsOriginalForOlderSongs(t *testing.T) {
	nd := newFakeNavidrome(t, false, audioFor)
	q := newTestSingalong(t, nd.URL)
	runSingalong(t, q)
	t.Setenv("OLD_SEPARATOR", "1")
	q.enqueue("song1", testCreds, true)
	st := waitState(t, q, "song1", "ready")
	if st.Original || st.Activity {
		t.Fatalf("old separator made extras: %+v", st)
	}
	// Until the original exists, vocals=100 is refused.
	srv := &server{singalong: q}
	req := httptest.NewRequest(http.MethodGet, "/singalong/song1/audio.m4a?vocals=100", nil)
	req.SetPathValue("id", "song1")
	rr := httptest.NewRecorder()
	srv.handleSingalongAudio(rr, req)
	if rr.Code != http.StatusBadRequest {
		t.Fatalf("original before backfill: %d", rr.Code)
	}

	t.Setenv("OLD_SEPARATOR", "")
	req = httptest.NewRequest(http.MethodGet, "/singalong/song1?u=sam&t=tok&s=salt", nil)
	req.SetPathValue("id", "song1")
	srv.handleSingalongStatus(httptest.NewRecorder(), req)

	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if st := q.status("song1"); st.Original && st.Activity {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if st := q.status("song1"); !st.Original || !st.Activity || st.State != "ready" {
		t.Fatalf("after backfill: %+v", st)
	}
	if got := nd.downloads.Load(); got != 2 {
		t.Fatalf("downloads %d, want 2 (separation + backfill)", got)
	}
	// Asking again doesn't queue another backfill.
	srv.handleSingalongStatus(httptest.NewRecorder(), req)
	q.mu.Lock()
	pending := len(q.extrasPending) + len(q.pending)
	q.mu.Unlock()
	if pending != 0 {
		t.Fatalf("backfill re-queued: %d pending", pending)
	}
}

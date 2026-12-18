package main

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// newFakeLRCLIB answers /api/get with hit and /api/search with [hit].
func newFakeLRCLIB(t *testing.T, hit string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/api/search" {
			_, _ = w.Write([]byte("[" + hit + "]"))
			return
		}
		_, _ = w.Write([]byte(hit))
	}))
	t.Cleanup(srv.Close)
	return srv
}

type redirectTransport struct{ to *url.URL }

func (rt redirectTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.URL.Scheme, r.URL.Host = rt.to.Scheme, rt.to.Host
	return http.DefaultTransport.RoundTrip(r)
}

// newTestLyricsSyncer sends the syncer's LRCLIB requests to srv.
func newTestLyricsSyncer(t *testing.T, musicDir string, srv *httptest.Server) *lyricsSyncer {
	t.Helper()
	u, _ := url.Parse(srv.URL)
	s := newLyricsSyncer(lyricsSyncConfig{Enabled: true, HTTPTimeout: 5 * time.Second, UserAgent: "test"}, musicDir, nil)
	s.client = &http.Client{Timeout: 5 * time.Second, Transport: redirectTransport{to: u}}
	return s
}

func TestLyricsMaskCount(t *testing.T) {
	cases := []struct {
		in   string
		want int
	}{
		// LRCLIB clean-edit uploads (Take Your Mask Off).
		{"[03:33.11] <03:33.11>Boy, <03:33.34>you <03:33.49>selfish <03:33.80>as -, <03:34.26>that's", 1},
		{"[01:34.15] Big - house that's on the hill\n[01:36.00] Big - wheels in the garage", 2},
		{"you a f**k and sh*t, mother****in n****", 4},
		// Real words and ordinary punctuation.
		{"[00:10.00] Boy, you selfish as fuck, that's why", 0},
		{"[02:08.16] Units - units be advised", 1},
		{"brand-new big-ass house — see--and you*", 0},
	}
	for _, c := range cases {
		if got := lyricsMaskCount(c.in); got != c.want {
			t.Errorf("lyricsMaskCount(%q) = %d, want %d", c.in, got, c.want)
		}
	}
	if lyricsLookCensored("[02:08.16] Units - units be advised") {
		t.Error("one real dash isn't censoring")
	}
}

func TestPickBestAvoidsCensoredUpload(t *testing.T) {
	censored := lrclibResult{
		ID: 30750464, TrackName: "Take Your Mask Off", ArtistName: "Tyler, The Creator",
		AlbumName: "CHROMAKOPIA", Duration: floatPtr(254),
		SyncedLyrics: "[01:21.73] <01:21.73>But <01:22.02>you <01:22.19>back <01:22.39>on <01:22.51>that <01:22.68>religious - <01:23.31>as <01:23.51>soon <01:23.72>as <01:23.80>you -, <01:24.26>let's\n" +
			"[03:33.30] <03:33.30>Boy, <03:33.34>you <03:33.49>selfish <03:33.80>as -, <03:34.26>that's",
	}
	clean := lrclibResult{
		ID: 20751486, TrackName: "Take Your Mask Off", ArtistName: "Tyler, The Creator",
		Duration: floatPtr(254),
		SyncedLyrics: "[01:21.62] <01:21.62>But <01:22.02>you <01:22.19>back <01:22.39>on <01:22.51>that <01:22.68>religious <01:23.10>shit <01:23.31>as <01:23.51>soon <01:23.72>as <01:23.80>you <01:24.00>cum, <01:24.26>let's\n" +
			"[03:33.08] <03:33.08>Boy, <03:33.34>you <03:33.49>selfish <03:33.80>as <03:34.00>fuck, <03:34.26>that's",
	}
	// The censored one has the album match; real words still win.
	if best := pickBestLRCLIB([]lrclibResult{censored, clean}, "CHROMAKOPIA", 254); best == nil || best.ID != clean.ID {
		t.Fatalf("picked %+v, want the uncensored upload", best)
	}
	// Real words beat word timing: an uncensored line-synced upload wins too.
	lineClean := lrclibResult{
		ID: 3, TrackName: "Take Your Mask Off", ArtistName: "Tyler, The Creator", Duration: floatPtr(254),
		SyncedLyrics: "[01:21.62] But you back on that religious shit as soon as you cum, let's\n[03:33.08] Boy, you selfish as fuck, that's",
	}
	if best := pickBestLRCLIB([]lrclibResult{censored, lineClean}, "CHROMAKOPIA", 254); best == nil || best.ID != 3 {
		t.Fatalf("picked %+v, want the uncensored line-synced upload", best)
	}
	// Only a censored upload: still better than nothing.
	if best := pickBestLRCLIB([]lrclibResult{censored}, "", 254); best == nil || best.ID != censored.ID {
		t.Fatalf("picked %+v, want the only upload", best)
	}
}

func TestSyncReplacesCensoredSidecar(t *testing.T) {
	clean := `{"id":20751486,"trackName":"Song","artistName":"Artist","duration":200,` +
		`"syncedLyrics":"[00:01.00] <00:01.00>what <00:01.30>the <00:01.60>fuck\n[00:03.00] <00:03.00>holy <00:03.30>shit"}`
	srv := newFakeLRCLIB(t, clean)
	dir := t.TempDir()
	audio := filepath.Join(dir, "song.flac")
	if err := os.WriteFile(audio, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	censored := "[drome-lrclib-id:1]\n[drome-lrclib-duration:200.000]\n[00:01.00] <00:01.00>what <00:01.30>the -\n[00:03.00] <00:03.00>holy -\n"
	if err := os.WriteFile(lrcPathForAudio(audio), []byte(censored), 0o644); err != nil {
		t.Fatal(err)
	}
	s := newTestLyricsSyncer(t, dir, srv)
	wrote, err := s.syncAudioFile(t.Context(), audio, "Song", "Artist", "", 200)
	if err != nil || !wrote {
		t.Fatalf("wrote=%v err=%v", wrote, err)
	}
	got, _ := os.ReadFile(lrcPathForAudio(audio))
	if lyricsMaskCount(string(got)) != 0 {
		t.Fatalf("sidecar still censored:\n%s", got)
	}
	// Nothing better: the censored sidecar stays put (no rewrite loop).
	if err := os.WriteFile(lrcPathForAudio(audio), []byte(censored), 0o644); err != nil {
		t.Fatal(err)
	}
	srv2 := newFakeLRCLIB(t, `{"id":1,"trackName":"Song","artistName":"Artist","duration":200,"syncedLyrics":"[00:01.00] <00:01.00>what <00:01.30>the -\n[00:03.00] <00:03.00>holy -"}`)
	s2 := newTestLyricsSyncer(t, dir, srv2)
	if wrote, err := s2.syncAudioFile(t.Context(), audio, "Song", "Artist", "", 200); err != nil || wrote {
		t.Fatalf("rewrote with an equally censored upload: wrote=%v err=%v", wrote, err)
	}
}

func TestCensorRecheckFixesOnlyCensoredSidecars(t *testing.T) {
	clean := `{"id":7,"trackName":"Song","artistName":"Artist","duration":1,` +
		`"syncedLyrics":"[00:00.10] <00:00.10>what <00:00.30>the <00:00.60>fuck\n[00:00.80] <00:00.80>holy <00:00.90>shit"}`
	srv := newFakeLRCLIB(t, clean)
	music := t.TempDir()
	album := filepath.Join(music, "Artist", "Album")
	if err := os.MkdirAll(album, 0o755); err != nil {
		t.Fatal(err)
	}
	write := func(name, body string) {
		if err := os.WriteFile(filepath.Join(album, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("01 - Song.flac", "x")
	write("01 - Song.lrc", "[drome-lrclib-duration:1.000]\n[00:00.10] <00:00.10>what <00:00.30>the -\n[00:00.80] <00:00.80>holy -\n")
	write("02 - Other.flac", "x")
	okLRC := "[drome-lrclib-duration:1.000]\n[00:00.10] <00:00.10>fine <00:00.30>words\n"
	write("02 - Other.lrc", okLRC)

	s := newTestLyricsSyncer(t, music, srv)
	s.cfg.Backfill = true
	s.cfg.StateFile = filepath.Join(t.TempDir(), "lyrics-backfill-v3.done")
	s.runCensorRecheck(t.Context())

	if got, _ := os.ReadFile(filepath.Join(album, "01 - Song.lrc")); lyricsMaskCount(string(got)) != 0 {
		t.Fatalf("censored sidecar not replaced:\n%s", got)
	}
	if got, _ := os.ReadFile(filepath.Join(album, "02 - Other.lrc")); string(got) != okLRC {
		t.Fatalf("clean sidecar touched:\n%s", got)
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(s.cfg.StateFile), "lyrics-censor-recheck-v3.done")); err != nil {
		t.Fatal("recheck not marked done")
	}
}

func TestLrclibIdentityAcceptsFeatAndCreditLists(t *testing.T) {
	title := "Take Your Mask Off (feat. Daniel Caesar & LaToiya Williams)"
	for _, r := range []lrclibResult{
		{TrackName: "Take Your Mask Off", ArtistName: "Tyler, The Creator"},
		{TrackName: "Take Your Mask Off (feat. Daniel Caesar & LaToiya Williams)", ArtistName: "Tyler, The Creator, Daniel Caesar & LaToiya Williams"},
		{TrackName: "Take Your Mask Off [with Daniel Caesar]", ArtistName: "Tyler, The Creator feat. Daniel Caesar"},
	} {
		if !lrclibIdentityMatches(title, "Tyler, The Creator", r) {
			t.Errorf("should match: %+v", r)
		}
	}
	for _, r := range []lrclibResult{
		{TrackName: "Take Your Mask Off", ArtistName: "Daniel Caesar"},
		{TrackName: "Take Your Mask Off", ArtistName: "Tyler Childers"},
		{TrackName: "Mask Off", ArtistName: "Tyler, The Creator"},
	} {
		if lrclibIdentityMatches(title, "Tyler, The Creator", r) {
			t.Errorf("should not match: %+v", r)
		}
	}
}

func TestSyncKeepsRealWordsOverCensoredWordTiming(t *testing.T) {
	srv := newFakeLRCLIB(t, `{"id":1,"trackName":"Song","artistName":"Artist","duration":200,"syncedLyrics":"[00:01.00] <00:01.00>what <00:01.30>the -\n[00:03.00] <00:03.00>holy -"}`)
	dir := t.TempDir()
	audio := filepath.Join(dir, "song.flac")
	_ = os.WriteFile(audio, []byte("x"), 0o644)
	line := "[drome-lrclib-duration:200.000]\n[00:01.00] what the fuck\n[00:03.00] holy shit\n"
	_ = os.WriteFile(lrcPathForAudio(audio), []byte(line), 0o644)
	s := newTestLyricsSyncer(t, dir, srv)
	if wrote, err := s.syncAudioFile(t.Context(), audio, "Song", "Artist", "", 200); err != nil || wrote {
		t.Fatalf("swapped real words for a censored copy: wrote=%v err=%v", wrote, err)
	}
}

func TestRepairMaskedLyrics(t *testing.T) {
	lrc := "[drome-lrclib-duration:254.000]\n" +
		"[03:33.30] <03:33.30>Boy, <03:33.34>you <03:33.49>selfish <03:33.80>as -, <03:34.26>that's\n" +
		"[01:34.15] <01:34.15>Big - <01:34.67>house\n" +
		"[01:40.00] <01:40.00>a <01:40.20>different - <01:40.50>line\n" +
		"[01:50.00] <01:50.00>f**k <01:50.30>that"
	embedded := "[03:33.11]Boy, you selfish as fuck, that's\nBig-ass house\nfuck that\na totally different line here"
	got, n := repairMaskedLyrics(lrc, embedded)
	want := "[drome-lrclib-duration:254.000]\n" +
		"[03:33.30] <03:33.30>Boy, <03:33.34>you <03:33.49>selfish <03:33.80>as fuck, <03:34.26>that's\n" +
		// "Big-ass" is one word in the source, two here: left alone.
		"[01:34.15] <01:34.15>Big - <01:34.67>house\n" +
		"[01:40.00] <01:40.00>a <01:40.20>different - <01:40.50>line\n" +
		"[01:50.00] <01:50.00>fuck <01:50.30>that"
	if got != want || n != 2 {
		t.Fatalf("filled %d:\n%s\nwant:\n%s", n, got, want)
	}
}

func TestSyncFillsMaskedWordsFromOtherUploads(t *testing.T) {
	// Only a censored word-timed upload plus a plain-text one with the words.
	hits := `{"id":1,"trackName":"Song","artistName":"Artist","duration":200,"syncedLyrics":"[00:01.00] <00:01.00>what <00:01.30>the -\n[00:03.00] <00:03.00>holy -","plainLyrics":"what the fuck\nholy shit"}`
	srv := newFakeLRCLIB(t, hits)
	dir := t.TempDir()
	audio := filepath.Join(dir, "song.flac")
	_ = os.WriteFile(audio, []byte("x"), 0o644)
	s := newTestLyricsSyncer(t, dir, srv)
	if wrote, err := s.syncAudioFile(t.Context(), audio, "Song", "Artist", "", 200); err != nil || !wrote {
		t.Fatalf("wrote=%v err=%v", wrote, err)
	}
	got, _ := os.ReadFile(lrcPathForAudio(audio))
	if lyricsMaskCount(string(got)) != 0 || !hasWordSync(string(got)) {
		t.Fatalf("want word-timed real words:\n%s", got)
	}
}

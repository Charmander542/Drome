package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPickNewArtistsRoundRobinSkipsOwnedAndSeeds(t *testing.T) {
	seeds := []string{"Radiohead", "Phoebe Bridgers"}
	related := map[string][]relatedArtist{
		"Radiohead":       {{Name: "Thom Yorke"}, {Name: "Portishead"}, {Name: "Muse"}},
		"Phoebe Bridgers": {{Name: "Radiohead"}, {Name: "Julien Baker"}, {Name: "Lucy Dacus"}, {Name: "Portishead"}},
	}
	owned := map[string]bool{normalizeMatchKey("Muse"): true}
	got := pickNewArtists(seeds, related, func(n string) bool { return owned[normalizeMatchKey(n)] }, 4)
	want := []newArtistSeed{
		{Name: "Thom Yorke", Like: "Radiohead"},
		// "Radiohead" is a seed — skipped.
		{Name: "Portishead", Like: "Radiohead"},
		{Name: "Julien Baker", Like: "Phoebe Bridgers"},
		// Muse is owned — skipped.
		{Name: "Lucy Dacus", Like: "Phoebe Bridgers"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v\nwant %+v", got, want)
	}
	if got := pickNewArtists(seeds, related, nil, 0); got != nil {
		t.Fatalf("max 0 should return nil, got %v", got)
	}
}

func TestRecentFirstKeepsOrderWithinGroups(t *testing.T) {
	now := time.Date(2026, 12, 16, 0, 0, 0, 0, time.UTC)
	hits := []searchHit{
		{Title: "old hit", ReleaseDate: "2009-05-01"},
		{Title: "new single", ReleaseDate: "2026-10-03"},
		{Title: "no date"},
		{Title: "last year", ReleaseDate: "2025"},
	}
	var got []string
	for _, h := range recentFirst(hits, now) {
		got = append(got, h.Title)
	}
	want := []string{"new single", "last year", "old hit", "no date"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestInterleaveAndNewArtistReason(t *testing.T) {
	known := [][]outsideCandidate{
		{{Title: "K1", Artist: "Radiohead", SpotifyURL: "u1", SpotifyID: "1", Because: "Radiohead"}},
		{{Title: "K2", Artist: "Muse", SpotifyURL: "u2", SpotifyID: "2", Because: "Muse"}},
	}
	fresh := [][]outsideCandidate{
		{{Title: "N1", Artist: "Portishead", SpotifyURL: "u3", SpotifyID: "3", Because: "Portishead", Like: "Radiohead"}},
	}
	cands := interleaveCandidates(known, fresh)
	var order []string
	for _, c := range cands {
		order = append(order, c.Title)
	}
	if !reflect.DeepEqual(order, []string{"K1", "N1", "K2"}) {
		t.Fatalf("order = %v", order)
	}
	picks := chooseOutsidePicks(cands, nil, nil, 3, 10)
	if len(picks) != 3 {
		t.Fatalf("picks = %+v", picks)
	}
	if picks[0].Reason != "Not in your library · Radiohead" {
		t.Errorf("known reason = %q", picks[0].Reason)
	}
	if picks[1].Reason != "New artist · like Radiohead" {
		t.Errorf("new artist reason = %q", picks[1].Reason)
	}
}

func TestDeezerRelatedMatchesArtistAndCaches(t *testing.T) {
	var calls int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		switch {
		case r.URL.Path == "/search/artist":
			_, _ = w.Write([]byte(`{"data":[{"id":1,"name":"Radiohead Tribute Band"},{"id":399,"name":"Radiohead"}]}`))
		case r.URL.Path == "/artist/399/related":
			_, _ = w.Write([]byte(`{"data":[{"name":"Thom Yorke","nb_fan":10},{"name":"Portishead","nb_fan":5}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer ts.Close()
	d := newDeezerRelated()
	d.base = ts.URL
	got, err := d.related(context.Background(), "radiohead", 1)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Name != "Thom Yorke" {
		t.Fatalf("got %+v", got)
	}
	before := atomic.LoadInt32(&calls)
	if again, _ := d.related(context.Background(), "Radiohead", 5); len(again) != 2 {
		t.Fatalf("cached list = %+v", again)
	}
	if atomic.LoadInt32(&calls) != before {
		t.Fatal("second lookup should come from the cache")
	}
	if none, err := d.related(context.Background(), "Nobody", 5); err != nil || len(none) != 0 {
		t.Fatalf("unknown artist: %v %v", none, err)
	}
}

func TestLibraryArtistKeys(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/getArtists.view") {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(`{"subsonic-response":{"status":"ok","artists":{"index":[{"name":"M","artist":[{"id":"a","name":"Muse"}]},{"name":"R","artist":[{"id":"b","name":"Radiohead"}]}]}}}`))
	}))
	defer ts.Close()
	v := newNavidromeVerifier(ts.URL, time.Minute)
	keys := v.libraryArtistKeys(context.Background(), subsonicCreds{user: "u", token: "t", salt: "s"})
	if _, ok := keys[normalizeMatchKey("muse")]; !ok || len(keys) != 2 {
		t.Fatalf("keys = %v", keys)
	}
}

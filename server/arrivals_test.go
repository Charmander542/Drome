package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"
)

func newArrivalStore(t *testing.T) *wishlistStore {
	t.Helper()
	store, err := openStore(filepath.Join(t.TempDir(), "a.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	return store
}

func trackEntry(owner, title, album string) *entry {
	return &entry{Owner: owner, Kind: "track", Title: title, Artist: "Artist", Album: album, SpotifyURL: "https://open.spotify.com/track/" + title}
}

func TestArrivalsNewestFirstPerOwner(t *testing.T) {
	store := newArrivalStore(t)
	now := time.Now()
	for i, title := range []string{"One", "Two", "Three"} {
		if err := store.recordArrival(trackEntry("ann", title, "Album"), now.Add(time.Duration(i)*time.Second)); err != nil {
			t.Fatal(err)
		}
	}
	if err := store.recordArrival(trackEntry("bob", "Other", "B"), now); err != nil {
		t.Fatal(err)
	}
	got, err := store.recentArrivals("ann", 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 3 || got[0].Title != "Three" || got[2].Title != "One" {
		t.Fatalf("ann arrivals = %+v", got)
	}
	if got[0].Album != "Album" || got[0].ArrivedAt.IsZero() {
		t.Fatalf("fields not round-tripped: %+v", got[0])
	}
	bob, _ := store.recentArrivals("bob", 10)
	if len(bob) != 1 || bob[0].Title != "Other" {
		t.Fatalf("bob arrivals = %+v", bob)
	}
	limited, _ := store.recentArrivals("ann", 2)
	if len(limited) != 2 {
		t.Fatalf("limit ignored: %d", len(limited))
	}
}

func TestArrivalsSkipNonTracksAndTrim(t *testing.T) {
	store := newArrivalStore(t)
	album := trackEntry("ann", "Whole", "Album")
	album.Kind = "album"
	if err := store.recordArrival(album, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := store.recordArrival(nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	if got, _ := store.recentArrivals("ann", 10); len(got) != 0 {
		t.Fatalf("album/nil rows recorded: %+v", got)
	}

	// Old rows age out.
	if err := store.recordArrival(trackEntry("ann", "Ancient", "A"), time.Now().Add(-90*24*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := store.recordArrival(trackEntry("ann", "Fresh", "A"), time.Now()); err != nil {
		t.Fatal(err)
	}
	got, _ := store.recentArrivals("ann", 10)
	if len(got) != 1 || got[0].Title != "Fresh" {
		t.Fatalf("old arrival not trimmed: %+v", got)
	}

	// Per-owner cap.
	for i := 0; i < arrivalsKeepPerOwner+5; i++ {
		if err := store.recordArrival(trackEntry("cap", fmt.Sprintf("T%d", i), "A"), time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	all, _ := store.recentArrivals("cap", arrivalsKeepPerOwner)
	if len(all) != arrivalsKeepPerOwner || all[0].Title != fmt.Sprintf("T%d", arrivalsKeepPerOwner+4) {
		t.Fatalf("cap: got %d, newest %q", len(all), all[0].Title)
	}
}

func TestArrivalsHandler(t *testing.T) {
	store := newArrivalStore(t)
	srv := &server{store: store}
	_ = store.recordArrival(trackEntry("ann", "Song", "Album"), time.Now())
	req := withRequestUser(httptest.NewRequest(http.MethodGet, "/wishlist/arrivals?limit=5", nil), "ann")
	rr := httptest.NewRecorder()
	srv.handleArrivals(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	var body struct {
		Arrivals []arrival `json:"arrivals"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if len(body.Arrivals) != 1 || body.Arrivals[0].Title != "Song" {
		t.Fatalf("arrivals = %+v", body.Arrivals)
	}
	// Someone else sees nothing.
	req = withRequestUser(httptest.NewRequest(http.MethodGet, "/wishlist/arrivals", nil), "bob")
	rr = httptest.NewRecorder()
	srv.handleArrivals(rr, req)
	if rr.Body.String() == "" || !json.Valid(rr.Body.Bytes()) {
		t.Fatal("invalid body")
	}
	_ = json.Unmarshal(rr.Body.Bytes(), &body)
	if len(body.Arrivals) != 0 {
		t.Fatalf("bob sees ann's arrivals: %+v", body.Arrivals)
	}
}

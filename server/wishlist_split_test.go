package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newSplitTestServer(t *testing.T) (*server, string) {
	t.Helper()
	dir := t.TempDir()
	store, err := openStore(filepath.Join(dir, "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	music := filepath.Join(dir, "music")
	if err := os.MkdirAll(music, 0o755); err != nil {
		t.Fatal(err)
	}
	lib := newLibraryWorker(libraryConfig{MusicDir: music}, store, nil, nil, "")
	return &server{store: store, library: lib, integrationToken: "secret"}, music
}

func writeFakeSong(t *testing.T, music, artist, album, title string) {
	t.Helper()
	d := filepath.Join(music, artist, album)
	if err := os.MkdirAll(d, 0o755); err != nil {
		t.Fatal(err)
	}
	data := make([]byte, minAudioBytes+10)
	if err := os.WriteFile(filepath.Join(d, "01 - "+title+".flac"), data, 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestInsertAlwaysStoresWanted(t *testing.T) {
	s, _ := newSplitTestServer(t)
	e := &entry{Owner: "ann", Kind: "track", SpotifyID: "abc", SpotifyURL: "u", Title: "Song", Artist: "Band", Status: "queued", CreatedAt: time.Now()}
	if err := s.store.insert(e); err != nil {
		t.Fatal(err)
	}
	list, err := s.store.listFor("ann")
	if err != nil || len(list) != 1 {
		t.Fatalf("list = %v, %v", list, err)
	}
	if list[0].Status != statusWanted {
		t.Fatalf("status = %q, want wanted", list[0].Status)
	}
	raw, _ := json.Marshal(list[0])
	for _, word := range []string{"statusMessage", "attempts", "nextRetryAt", "transientAttempts"} {
		if strings.Contains(string(raw), word) {
			t.Fatalf("entry JSON leaks %q: %s", word, raw)
		}
	}
}

func TestWishlistCheckMovesArrivedSongs(t *testing.T) {
	s, music := newSplitTestServer(t)
	have := &entry{Owner: "ann", Kind: "track", SpotifyID: "a1", SpotifyURL: "u", Title: "Here Now", Artist: "Band", CreatedAt: time.Now()}
	missing := &entry{Owner: "ann", Kind: "track", SpotifyID: "a2", SpotifyURL: "u", Title: "Not Yet", Artist: "Band", CreatedAt: time.Now()}
	for _, e := range []*entry{have, missing} {
		if err := s.store.insert(e); err != nil {
			t.Fatal(err)
		}
	}
	writeFakeSong(t, music, "Band", "Album", "Here Now")

	s.library.checkWishlist(context.Background())

	list, _ := s.store.listFor("ann")
	if len(list) != 1 || list[0].Title != "Not Yet" {
		t.Fatalf("left on wishlist: %+v", list)
	}
	arr, _ := s.store.recentArrivals("ann", 10)
	if len(arr) != 1 || arr[0].Title != "Here Now" {
		t.Fatalf("arrivals: %+v", arr)
	}
}

func TestIntegrationRoutesNeedToken(t *testing.T) {
	s, _ := newSplitTestServer(t)
	mux := http.NewServeMux()
	s.registerIntegrationRoutes(mux)

	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/integrations/wishes", nil))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("no token: %d", rec.Code)
	}

	req := httptest.NewRequest(http.MethodGet, "/integrations/wishes", nil)
	req.Header.Set("Authorization", "Bearer secret")
	rec = httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"entries"`) {
		t.Fatalf("with token: %d %s", rec.Code, rec.Body.String())
	}

	s.integrationToken = ""
	rec = httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("integrations off: %d", rec.Code)
	}
}

func TestBookWishesTurnInLibrary(t *testing.T) {
	s, _ := newSplitTestServer(t)
	books := t.TempDir()
	s.books = newBooksService(booksConfig{Dir: books}, s.store)
	b := bookMeta{ID: "x", Title: "The Long Way", Authors: []string{"Becky Chambers"}}

	w, existed, err := s.store.addBookWish("Ann", "audiobook", b, time.Now())
	if err != nil || existed {
		t.Fatalf("add: %v existed=%v", err, existed)
	}
	if _, again, _ := s.store.addBookWish("ann", "audiobook", b, time.Now()); !again {
		t.Fatal("same book twice should return the existing wish")
	}
	wishes, _ := s.books.refreshBookWishes("ann")
	if len(wishes) != 1 || wishes[0].Status != bookWishWanted {
		t.Fatalf("before: %+v", wishes)
	}

	folder := filepath.Join(books, bookFolder(b))
	if err := os.MkdirAll(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "part1.m4b"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	wishes, _ = s.books.refreshBookWishes("ann")
	if len(wishes) != 1 || wishes[0].Status != bookWishInLibrary || wishes[0].ID != w.ID {
		t.Fatalf("after: %+v", wishes)
	}
	if err := s.store.pruneBookWishes(time.Now().Add(8 * 24 * time.Hour)); err != nil {
		t.Fatal(err)
	}
	if left, _ := s.store.bookWishes("ann"); len(left) != 0 {
		t.Fatalf("a week in the library should drop the wish: %+v", left)
	}
}

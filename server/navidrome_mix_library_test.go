package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestLibraryLooksLikeAudiobooks(t *testing.T) {
	for _, n := range []string{"Audiobooks", "audio books", "Books", "Kids Books", "Spoken Word"} {
		if !libraryLooksLikeAudiobooks(n) {
			t.Errorf("%q should look like audiobooks", n)
		}
	}
	for _, n := range []string{"Music Library", "Music", "Bookends"} {
		if libraryLooksLikeAudiobooks(n) {
			t.Errorf("%q should not look like audiobooks", n)
		}
	}
}

func TestMixSnapshotScopesToMusicLibraries(t *testing.T) {
	folders := `{"subsonic-response":{"status":"ok","musicFolders":{"musicFolder":[{"id":1,"name":"Music Library"},{"id":2,"name":"Audiobooks"}]}}}`
	empty := `{"subsonic-response":{"status":"ok"}}`
	var seen []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/getMusicFolders.view") {
			_, _ = w.Write([]byte(folders))
			return
		}
		seen = append(seen, r.URL.Path+"?"+strings.Join(r.URL.Query()["musicFolderId"], ","))
		_, _ = w.Write([]byte(empty))
	}))
	defer ts.Close()

	v := newNavidromeVerifier(ts.URL, time.Minute)
	creds := subsonicCreds{user: "u", token: "t", salt: "s"}
	if got := v.musicOnlyFolderIDs(context.Background(), creds); !reflect.DeepEqual(got, []string{"1"}) {
		t.Fatalf("music folders = %v, want [1]", got)
	}
	v.mixSnapshot(context.Background(), creds)
	if len(seen) == 0 {
		t.Fatal("no pool requests made")
	}
	for _, s := range seen {
		if !strings.HasSuffix(s, "?1") {
			t.Errorf("pool request not scoped to music library: %s", s)
		}
	}

	folders = `{"subsonic-response":{"status":"ok","musicFolders":{"musicFolder":[{"id":1,"name":"Music Library"}]}}}`
	if got := v.musicOnlyFolderIDs(context.Background(), creds); got != nil {
		t.Fatalf("single library should not scope, got %v", got)
	}
}

func TestLibraryLooksLikeMeditation(t *testing.T) {
	for _, n := range []string{"Meditation", "Mindfulness", "Sleep Sounds", "Relaxation", "Breathwork"} {
		if !libraryLooksLikeMeditation(n) {
			t.Errorf("%q should look like a meditation library", n)
		}
	}
	for _, n := range []string{"Music Library", "Audiobooks", "Jazz"} {
		if libraryLooksLikeMeditation(n) {
			t.Errorf("%q should not look like a meditation library", n)
		}
	}
}

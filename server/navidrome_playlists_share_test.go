package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestShareImportedPlaylist(t *testing.T) {
	cases := []struct {
		owner string
		want  bool
	}{
		{"cvanhook", false},
		{"CVanHook", false},
		{" CVANHOOK ", false},
		{"alice", true},
		{"bubba", true},
		{"", true},
	}
	for _, tc := range cases {
		if got := shareImportedPlaylist(tc.owner); got != tc.want {
			t.Fatalf("shareImportedPlaylist(%q)=%v want %v", tc.owner, got, tc.want)
		}
	}
}

func TestRemoveManagedLibraryPlaylist(t *testing.T) {
	dir := t.TempDir()
	path, err := writeLibraryPlaylist(dir, "Dup Test", []playlistFileTrack{
		{Title: "Song", Artist: "Artist", Rel: "Artist/Album/01 - Song.flac"},
	})
	if err != nil || path == "" {
		t.Fatalf("write: %v %q", err, path)
	}
	removeManagedLibraryPlaylist(dir, "Dup Test")
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("managed file should be gone, err=%v", err)
	}

	// Hand-curated .m3u without the tag must stay.
	hand := libraryPlaylistPath(dir, "Hand Mix")
	if err := os.MkdirAll(filepath.Dir(hand), 0o755); err != nil {
		t.Fatal(err)
	}
	// Force .m3u path by writing first then renaming if needed.
	hand = filepath.Join(dir, "Playlists", "Hand Mix.m3u")
	if err := os.WriteFile(hand, []byte("#EXTM3U\n../Artist/Album/01 - Song.flac\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	removeManagedLibraryPlaylist(dir, "Hand Mix")
	if _, err := os.Stat(hand); err != nil {
		t.Fatalf("hand-curated .m3u should remain: %v", err)
	}
}

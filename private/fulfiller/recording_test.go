package main

import "testing"

func TestNormalizeAlbumNameStripsEditions(t *testing.T) {
	cases := []struct {
		in, want string
	}{
		{"Starboy", "starboy"},
		{"Starboy (Deluxe)", "starboy"},
		{"Starboy (Deluxe Edition)", "starboy"},
		{"Random Access Memories (10th Anniversary Edition)", "random access memories"},
		{"Nevermind (30th Anniversary Super Deluxe)", "nevermind"},
		{"Abbey Road (2019 Remaster)", "abbey road"},
		{"After Hours (2020)", "after hours"},
		{"21st Century Breakdown", "21st century breakdown"},
	}
	for _, tc := range cases {
		if got := normalizeAlbumName(tc.in); got != tc.want {
			t.Fatalf("normalizeAlbumName(%q)=%q want %q", tc.in, got, tc.want)
		}
	}
}

func TestSameAlbumReleaseCollapsesDeluxe(t *testing.T) {
	hit := &libraryRecording{
		Title: "Starboy", Artist: "The Weeknd, Daft Punk",
		Album: "Starboy", AlbumArtist: "The Weeknd",
	}
	q := recordingQuery{
		Title: "Starboy", Artist: "The Weeknd, Daft Punk",
		Album: "Starboy (Deluxe)", AlbumArtist: "The Weeknd",
	}
	if !sameAlbumRelease(hit, q) {
		t.Fatal("expected Starboy and Starboy (Deluxe) to match as same album")
	}
}

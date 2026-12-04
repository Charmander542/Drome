package main

import (
	"reflect"
	"strings"
	"testing"
)

func TestDetectKaraoke(t *testing.T) {
	cases := []struct {
		title, artist, album string
		ok                   bool
		clean                string
		artists              []string
	}{
		{"L-O-V-E (Karaoke Version) [Originally Performed By Nat 'King' Cole]", "Zoom Karaoke", "Zoom Karaoke Party, Vol. 125",
			true, "L-O-V-E", []string{"Nat 'King' Cole"}},
		{"I See The Light (Originally Performed by Mandy Moore & Zachary Levi) - Piano Karaoke Version", "Sing2Piano", "I See The Light (Piano Karaoke Instrumentals)",
			true, "I See The Light", []string{"Mandy Moore & Zachary Levi", "Mandy Moore"}},
		{"Shallow (In the Style of Lady Gaga & Bradley Cooper) [Karaoke Version]", "Sing King", "",
			true, "Shallow", []string{"Lady Gaga & Bradley Cooper", "Lady Gaga"}},
		{"Hello (Karaoke Version)", "KaraFun", "", true, "Hello", nil},
		{"Hello", "Adele", "25", false, "", nil},
		{"Runaway (Instrumental)", "Kanye West", "My Beautiful Dark Twisted Fantasy", false, "", nil},
	}
	for _, c := range cases {
		info, ok := detectKaraoke(c.title, c.artist, c.album)
		if ok != c.ok {
			t.Errorf("%q: ok=%v want %v", c.title, ok, c.ok)
			continue
		}
		if !ok {
			continue
		}
		if info.CleanTitle != c.clean {
			t.Errorf("%q: clean=%q want %q", c.title, info.CleanTitle, c.clean)
		}
		if !reflect.DeepEqual(info.OriginalArtists, c.artists) {
			t.Errorf("%q: artists=%v want %v", c.title, info.OriginalArtists, c.artists)
		}
	}
}

func TestKaraokeArtistMatches(t *testing.T) {
	cred := []string{"Mandy Moore & Zachary Levi", "Mandy Moore"}
	for _, a := range []string{"Mandy Moore", "Mandy Moore, Zachary Levi", "Mandy Moore & Zachary Levi"} {
		if !karaokeArtistMatches(cred, a) {
			t.Errorf("expected match for %q", a)
		}
	}
	for _, a := range []string{"Zoom Karaoke", "Taylor Swift"} {
		if karaokeArtistMatches(cred, a) {
			t.Errorf("unexpected match for %q", a)
		}
	}
}

func TestKaraokeLyricsContent(t *testing.T) {
	d := 180.0
	hit := &lrclibResult{ID: 42, TrackName: "L-O-V-E", ArtistName: "Nat King Cole", Duration: &d,
		SyncedLyrics: "[00:10.00] L is for the way you look at me\n", PlainLyrics: "L is for the way you look at me"}
	info := karaokeInfo{CleanTitle: "L-O-V-E"}

	got := karaokeLyricsContent(hit, info, 184)
	if !hasLineSync(got) || !strings.Contains(got, "[drome-lrclib-duration:184.000]") {
		t.Fatalf("close duration should stay synced with karaoke duration stamp:\n%s", got)
	}
	got = karaokeLyricsContent(hit, info, 240)
	if hasLineSync(got) || !strings.Contains(got, "L is for the way") {
		t.Fatalf("far duration should fall back to plain:\n%s", got)
	}
	if strings.Contains(got, "drome-lrclib-duration") {
		t.Fatalf("plain sidecar must not carry a duration stamp:\n%s", got)
	}
}

func TestDominantArtistResults(t *testing.T) {
	pool := []lrclibResult{{ArtistName: "Adele"}, {ArtistName: "Adele"}, {ArtistName: "Lionel Richie"}}
	if got := dominantArtistResults(pool); len(got) != 2 {
		t.Fatalf("want Adele x2, got %v", got)
	}
	pool = []lrclibResult{{ArtistName: "Adele"}, {ArtistName: "Lionel Richie"}}
	if got := dominantArtistResults(pool); got != nil {
		t.Fatalf("ambiguous pool should yield nil, got %v", got)
	}
}

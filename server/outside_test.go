package main

import (
	"strconv"
	"strings"
	"testing"
)

func TestChooseOutsidePicksSkipsOwnedAndWishlist(t *testing.T) {
	cands := []outsideCandidate{
		{Title: "Karma Police", Artist: "Radiohead", SpotifyURL: "https://open.spotify.com/track/owned", SpotifyID: "owned", Because: "Radiohead"},
		{Title: "Weird Fishes", Artist: "Radiohead", SpotifyURL: "https://open.spotify.com/track/wished", SpotifyID: "wished", Because: "Radiohead"},
		{Title: "Decks Dark", Artist: "Radiohead", SpotifyURL: "https://open.spotify.com/track/new1", SpotifyID: "new1", Because: "Radiohead"},
		{Title: "Daydreaming", Artist: "Radiohead", SpotifyURL: "https://open.spotify.com/track/new2", SpotifyID: "new2", Because: "Radiohead"},
		{Title: "Burn the Witch", Artist: "Radiohead", SpotifyURL: "https://open.spotify.com/track/new3", SpotifyID: "new3", Because: "Radiohead"},
		{Title: "Ful Stop", Artist: "Radiohead", SpotifyURL: "https://open.spotify.com/track/capped", SpotifyID: "capped", Because: "Radiohead"},
		{Title: "Nikes", Artist: "Frank Ocean", SpotifyURL: "https://open.spotify.com/track/ocean", SpotifyID: "ocean", Because: "Frank Ocean"},
	}
	owned := func(title, artist string) bool {
		return title == "Karma Police"
	}
	wished := map[string]struct{}{"wished": {}}
	picks := chooseOutsidePicks(cands, owned, wished, 3, 12)
	if len(picks) != 4 {
		t.Fatalf("got %d picks, want 4 (3 Radiohead + Frank Ocean)", len(picks))
	}
	for _, p := range picks {
		if p.SpotifyID == "owned" || p.SpotifyID == "wished" || p.SpotifyID == "capped" {
			t.Fatalf("kept %s", p.SpotifyID)
		}
		if p.SpotifyURL == "" || p.Reason == "" {
			t.Fatalf("missing link or reason: %+v", p)
		}
	}
	if picks[0].Reason != "Not in your library · Radiohead" {
		t.Fatalf("reason %q", picks[0].Reason)
	}
}

func TestChooseOutsidePicksFillsLimitAfterOwnedSkips(t *testing.T) {
	// First five are owned; next ones should still fill a limit of 3.
	cands := []outsideCandidate{
		{Title: "Have 1", Artist: "A", SpotifyURL: "https://open.spotify.com/track/h1", SpotifyID: "h1", Because: "A"},
		{Title: "Have 2", Artist: "A", SpotifyURL: "https://open.spotify.com/track/h2", SpotifyID: "h2", Because: "A"},
		{Title: "Have 3", Artist: "B", SpotifyURL: "https://open.spotify.com/track/h3", SpotifyID: "h3", Because: "B"},
		{Title: "Have 4", Artist: "B", SpotifyURL: "https://open.spotify.com/track/h4", SpotifyID: "h4", Because: "B"},
		{Title: "Have 5", Artist: "C", SpotifyURL: "https://open.spotify.com/track/h5", SpotifyID: "h5", Because: "C"},
		{Title: "New 1", Artist: "A", SpotifyURL: "https://open.spotify.com/track/n1", SpotifyID: "n1", Because: "A"},
		{Title: "New 2", Artist: "B", SpotifyURL: "https://open.spotify.com/track/n2", SpotifyID: "n2", Because: "B"},
		{Title: "New 3", Artist: "C", SpotifyURL: "https://open.spotify.com/track/n3", SpotifyID: "n3", Because: "C"},
		{Title: "New 4", Artist: "D", SpotifyURL: "https://open.spotify.com/track/n4", SpotifyID: "n4", Because: "D"},
	}
	owned := func(title, artist string) bool {
		return strings.HasPrefix(title, "Have")
	}
	picks := chooseOutsidePicks(cands, owned, nil, 2, 3)
	if len(picks) != 3 {
		t.Fatalf("got %d picks, want 3 after skipping owned", len(picks))
	}
	for _, p := range picks {
		if strings.HasPrefix(p.Title, "Have") {
			t.Fatalf("kept owned %q", p.Title)
		}
	}
}

func TestTasteArtistNamesPrefersStarred(t *testing.T) {
	var tracks []mixTrack
	for i := 0; i < 3; i++ {
		tracks = append(tracks, mixTrack{
			ID: "a" + strconv.Itoa(i), Title: "t", Artist: "Radiohead", ArtistID: "rh",
			UserRating: 5, Starred: "true",
		})
	}
	tracks = append(tracks, mixTrack{
		ID: "b", Title: "t", Artist: "Someone Else", ArtistID: "x", UserRating: 3,
	})
	names := listeningArtistNames(tracks, 1)
	if len(names) != 1 || names[0] != "Radiohead" {
		t.Fatalf("got %v", names)
	}
}

func TestListeningArtistNamesDoNotRequireStars(t *testing.T) {
	tracks := []mixTrack{
		{ID: "1", Title: "a", Artist: "Played A Lot", ArtistID: "a", PlayCount: 40},
		{ID: "2", Title: "b", Artist: "Played A Lot", ArtistID: "a", PlayCount: 25},
		{ID: "3", Title: "c", Artist: "Starred Once", ArtistID: "b", Starred: "true", PlayCount: 1, UserRating: 5},
	}
	names := listeningArtistNames(tracks, 2)
	if len(names) < 2 || names[0] != "Played A Lot" {
		t.Fatalf("got %v", names)
	}
}

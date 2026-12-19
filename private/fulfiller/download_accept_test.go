package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAudioFileLooksLibraryQualityRejectsNonOggOpus(t *testing.T) {
	dir := t.TempDir()

	ebml := filepath.Join(dir, "yt.opus")
	payload := append(append([]byte{}, ebmlMagic...), make([]byte, 2_500_000)...)
	if err := os.WriteFile(ebml, payload, 0o644); err != nil {
		t.Fatal(err)
	}
	if audioFileLooksLibraryQuality(ebml) {
		t.Fatal("EBML opus must be rejected")
	}

	// Random bytes that are not OggS / EBML — still reject .opus.
	weird := filepath.Join(dir, "weird.opus")
	if err := os.WriteFile(weird, append([]byte("RIFF"), make([]byte, 500_000)...), 0o644); err != nil {
		t.Fatal(err)
	}
	if audioFileLooksLibraryQuality(weird) {
		t.Fatal("non-Ogg opus must be rejected")
	}

	ok := filepath.Join(dir, "ok.opus")
	if err := os.WriteFile(ok, append([]byte("OggS"), make([]byte, 500_000)...), 0o644); err != nil {
		t.Fatal(err)
	}
	if !audioFileLooksLibraryQuality(ok) {
		t.Fatal("OggS opus should be accepted")
	}

	flac := filepath.Join(dir, "ok.flac")
	if err := os.WriteFile(flac, make([]byte, 500_000), 0o644); err != nil {
		t.Fatal(err)
	}
	if !audioFileLooksLibraryQuality(flac) {
		t.Fatal("flac should be accepted")
	}
}

func TestIsProviderVerificationError(t *testing.T) {
	cases := []struct {
		msg  string
		want bool
	}{
		{"verification paused after a failed attempt — next try in 5 min", true},
		{"Turnstile token not obtained after 3 attempts", true},
		{"waiting for SpotiFLAC verification slot (4m0s)", true},
		{"All providers failed: Track not available", false},
		{"retag: unrecognized arguments: --isrc", false},
	}
	for _, c := range cases {
		if got := isProviderVerificationError(c.msg); got != c.want {
			t.Fatalf("%q: got %v want %v", c.msg, got, c.want)
		}
	}
}

func TestIsRealSpotifyCatalogID(t *testing.T) {
	if !isRealSpotifyCatalogID("0b6xZk9f96N77BfmYWnQNC") {
		t.Fatal("real track id")
	}
	if isRealSpotifyCatalogID("drome:auto-picks") {
		t.Fatal("synthetic discover id must be rejected")
	}
	if isRealSpotifyCatalogID("drome:discover") {
		t.Fatal("synthetic discover id must be rejected")
	}
	if isRealSpotifyCatalogID("") {
		t.Fatal("empty")
	}
}

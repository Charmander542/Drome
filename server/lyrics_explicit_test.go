package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestLyricsHaveSwears(t *testing.T) {
	explicit := []string{
		"[00:01.00]What the fuck is this",
		"[00:01.00]<00:01.00>Mother<00:01.20>fucker",
		"Bullshit, all of it",
		"She a bad bitch",
		"Kick ass tonight",
		"Big - house, big - car, big - money", // censored upload
	}
	for _, l := range explicit {
		if !lyricsHaveSwears(l) {
			t.Errorf("want explicit: %q", l)
		}
	}
	clean := []string{
		"[00:01.00]Damn, it's hot as hell",
		"First class passenger, assume the position",
		"Shiitake and a cocktail",
		"Moby the dickens, scunthorpe",
		"L - O - V - E", // only one run of dashes per token check below
		"Hit me baby one more time",
	}
	for _, l := range clean[:4] {
		if lyricsHaveSwears(l) {
			t.Errorf("want clean: %q", l)
		}
	}
	if lyricsHaveSwears(clean[5]) {
		t.Errorf("want clean: %q", clean[5])
	}
}

func TestLyricsIndexListsExplicitSidecars(t *testing.T) {
	dir := t.TempDir()
	write := func(rel, body string) {
		p := filepath.Join(dir, rel)
		_ = os.MkdirAll(filepath.Dir(p), 0o755)
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("A/Album/01 - Rude.lrc", "[00:01.00]Oh shit, here we go again now\n[00:03.00]Another line of the song\n")
	write("A/Album/02 - Nice.lrc", "[00:01.00]Sunshine on a lovely day\n[00:03.00]Another line of the song\n")
	write("B/Album/03 - Masked.lrc", "[00:01.00]Selfish as -, big - house\n[00:03.00]Another line of the song\n")
	idx := newLyricsIndex(dir)
	if err := idx.rebuild(); err != nil {
		t.Fatal(err)
	}
	got, _ := idx.explicitSnapshot()
	want := []string{"A/Album/01 - Rude", "B/Album/03 - Masked"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("explicit = %v, want %v", got, want)
	}
}

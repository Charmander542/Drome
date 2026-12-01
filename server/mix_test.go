package main

import (
	"testing"
	"time"
)

func TestNormalizeGenre(t *testing.T) {
	cases := map[string]string{
		"Hip-Hop/Rap":      "Hip-Hop",
		"lofi":             "Indie",
		"R&B":              "R&B",
		"synth-pop":        "Pop",
		"Stage & Screen":   "", // too broad alone — need Musical/Broadway style
		"broadway":         "Musical",
		"Musical":          "Musical",
		"opera":            "Classical",
		"Films/Games":      "Soundtrack",
		"Alternative Rock": "Alternative",
		"":                 "",
		"xyzzy":            "",
	}
	for in, want := range cases {
		if got := normalizeGenre(in); got != want {
			t.Errorf("normalizeGenre(%q)=%q want %q", in, got, want)
		}
	}
}

func TestRadioDayRollsAt4am(t *testing.T) {
	loc, err := time.LoadLocation("America/Los_Angeles")
	if err != nil {
		t.Fatal(err)
	}
	// 3:30am Pacific on Aug 22 should still be the 21st radio day.
	now := time.Date(2026, 8, 22, 3, 30, 0, 0, loc)
	if got := radioDay(now, "America/Los_Angeles"); got != "2026-08-21" {
		t.Fatalf("got %s", got)
	}
	now = time.Date(2026, 8, 22, 4, 0, 0, 0, loc)
	if got := radioDay(now, "America/Los_Angeles"); got != "2026-08-22" {
		t.Fatalf("got %s", got)
	}
}

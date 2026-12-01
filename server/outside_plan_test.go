package main

import (
	"os"
	"testing"
	"time"
)

func TestOutsidePlanConfigFromEnvDefaults(t *testing.T) {
	keys := []string{
		"DROME_OUTSIDE_PLAN_ENABLED",
		"DROME_OUTSIDE_PLAN_USERS",
		"DROME_OUTSIDE_PLAN_INTERVAL",
		"DROME_OUTSIDE_PLAN_ON_START",
		"DROME_OUTSIDE_PLAN_AT",
		"DROME_OUTSIDE_PLAN_TZ",
		"DROME_OUTSIDE_PLAN_PER_RUN",
		"DROME_OUTSIDE_PLAN_PER_ARTIST",
		"DROME_OUTSIDE_PLAN_SEED_ARTISTS",
		"DROME_OUTSIDE_PLAN_MAX_ACTIVE",
	}
	for _, k := range keys {
		t.Setenv(k, "")
		_ = os.Unsetenv(k)
	}
	cfg := outsidePlanConfigFromEnv()
	if cfg.Enabled {
		t.Fatal("expected disabled by default")
	}
	if len(cfg.Users) != 1 || cfg.Users[0] != "cvanhook" {
		t.Fatalf("users: %#v", cfg.Users)
	}
	if cfg.Interval != 24*time.Hour {
		t.Fatalf("interval %s", cfg.Interval)
	}
	if cfg.DailyAt != "5:00" || cfg.Timezone != "America/Los_Angeles" {
		t.Fatalf("daily schedule: at=%q tz=%q", cfg.DailyAt, cfg.Timezone)
	}
	if cfg.PerRun != 50 || cfg.PerArtist != 3 || cfg.SeedArtists != 25 || cfg.MaxActive != 100 {
		t.Fatalf("limits: %+v", cfg)
	}
}

func TestParseDailyAtAndNext(t *testing.T) {
	h, m, err := parseDailyAt("5:00")
	if err != nil || h != 5 || m != 0 {
		t.Fatalf("parse %v %d:%d", err, h, m)
	}
	loc, err := time.LoadLocation("America/Los_Angeles")
	if err != nil {
		t.Fatal(err)
	}
	// 4:59 → same day 5:00; 5:00 → next day.
	before := time.Date(2026, 12, 1, 4, 59, 0, 0, loc)
	next := nextDailyAt(before, 5, 0, loc)
	if next.Day() != 1 || next.Hour() != 5 {
		t.Fatalf("before: %s", next)
	}
	on := time.Date(2026, 12, 1, 5, 0, 0, 0, loc)
	next = nextDailyAt(on, 5, 0, loc)
	if next.Day() != 2 || next.Hour() != 5 {
		t.Fatalf("on-the-hour: %s", next)
	}
}

func TestOutsidePlanConfigFromEnvCustom(t *testing.T) {
	t.Setenv("DROME_OUTSIDE_PLAN_ENABLED", "true")
	t.Setenv("DROME_OUTSIDE_PLAN_USERS", "cvanhook, bubba, cvanhook")
	t.Setenv("DROME_OUTSIDE_PLAN_INTERVAL", "12h")
	t.Setenv("DROME_OUTSIDE_PLAN_PER_RUN", "5")
	t.Setenv("DROME_OUTSIDE_PLAN_MAX_ACTIVE", "10")
	cfg := outsidePlanConfigFromEnv()
	if !cfg.Enabled {
		t.Fatal("expected enabled")
	}
	if len(cfg.Users) != 2 || cfg.Users[0] != "cvanhook" || cfg.Users[1] != "bubba" {
		t.Fatalf("users: %#v", cfg.Users)
	}
	if cfg.Interval != 12*time.Hour || cfg.PerRun != 5 || cfg.MaxActive != 10 {
		t.Fatalf("cfg: %+v", cfg)
	}
}

package main

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// outsidePlanConfig controls the background Discover planner.
// It reuses the same Spotify search + library-owns filter as GET
// /recommendations/outside, then upserts picks into discover_inbox for
// manual review (preview + Add) — never auto-queues downloads.
type outsidePlanConfig struct {
	Enabled    bool
	Users      []string
	Interval   time.Duration // used only when DailyAt is empty
	RunOnStart bool
	// DailyAt is local wall-clock "H:MM" or "HH:MM" (e.g. "5:00"). When set,
	// the planner runs once per day at that time instead of on Interval.
	DailyAt string
	// Timezone for DailyAt (IANA name). Empty → process local / TZ env.
	Timezone string
	// PerRun is how many new tracks to queue for each user per tick.
	PerRun int
	// PerArtist caps picks from one seed artist in a single run.
	PerArtist int
	// SeedArtists is how many listening artists to search Spotify for.
	SeedArtists int
	// MaxActive skips planning when the user already has this many
	// queued+downloading+failed wishlist rows (avoids piling onto big imports).
	MaxActive int
}

func outsidePlanConfigFromEnv() outsidePlanConfig {
	enabled := strings.ToLower(envOr("DROME_OUTSIDE_PLAN_ENABLED", "false"))
	onStart := strings.ToLower(envOr("DROME_OUTSIDE_PLAN_ON_START", "false"))
	usersRaw := envOr("DROME_OUTSIDE_PLAN_USERS", "cvanhook")
	var users []string
	seen := map[string]struct{}{}
	for _, part := range strings.Split(usersRaw, ",") {
		u := strings.TrimSpace(part)
		if u == "" {
			continue
		}
		key := strings.ToLower(u)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		users = append(users, u)
	}
	cfg := outsidePlanConfig{
		Enabled:     enabled == "1" || enabled == "true" || enabled == "yes",
		Users:       users,
		Interval:    envDuration("DROME_OUTSIDE_PLAN_INTERVAL", 24*time.Hour),
		RunOnStart:  onStart == "1" || onStart == "true" || onStart == "yes",
		DailyAt:     strings.TrimSpace(envOr("DROME_OUTSIDE_PLAN_AT", "5:00")),
		Timezone:    strings.TrimSpace(envOr("DROME_OUTSIDE_PLAN_TZ", "America/Los_Angeles")),
		PerRun:      envInt("DROME_OUTSIDE_PLAN_PER_RUN", 50),
		PerArtist:   envInt("DROME_OUTSIDE_PLAN_PER_ARTIST", 3),
		SeedArtists: envInt("DROME_OUTSIDE_PLAN_SEED_ARTISTS", 25),
		MaxActive:   envInt("DROME_OUTSIDE_PLAN_MAX_ACTIVE", 100),
	}
	if cfg.PerRun < 1 {
		cfg.PerRun = 1
	}
	if cfg.PerArtist < 1 {
		cfg.PerArtist = 1
	}
	if cfg.SeedArtists < 1 {
		cfg.SeedArtists = 1
	}
	if cfg.MaxActive < 1 {
		cfg.MaxActive = 1
	}
	return cfg
}

const (
	autoPicksSourceID   = "drome:discover"
	autoPicksSourceName = "Discover"
)

type outsidePlanner struct {
	cfg    outsidePlanConfig
	server *server
}

func newOutsidePlanner(cfg outsidePlanConfig, srv *server) *outsidePlanner {
	return &outsidePlanner{cfg: cfg, server: srv}
}

func (p *outsidePlanner) location() *time.Location {
	if p.cfg.Timezone == "" {
		return time.Local
	}
	loc, err := time.LoadLocation(p.cfg.Timezone)
	if err != nil {
		logf("outside planner: bad timezone %q (%v) — using local", p.cfg.Timezone, err)
		return time.Local
	}
	return loc
}

// parseDailyAt parses "H:MM" / "HH:MM" (24h). Returns hour, minute.
func parseDailyAt(raw string) (hour, min int, err error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, 0, fmt.Errorf("empty")
	}
	parts := strings.Split(raw, ":")
	if len(parts) != 2 {
		return 0, 0, fmt.Errorf("want H:MM, got %q", raw)
	}
	hour, err = strconv.Atoi(parts[0])
	if err != nil || hour < 0 || hour > 23 {
		return 0, 0, fmt.Errorf("bad hour in %q", raw)
	}
	min, err = strconv.Atoi(parts[1])
	if err != nil || min < 0 || min > 59 {
		return 0, 0, fmt.Errorf("bad minute in %q", raw)
	}
	return hour, min, nil
}

func nextDailyAt(now time.Time, hour, min int, loc *time.Location) time.Time {
	now = now.In(loc)
	next := time.Date(now.Year(), now.Month(), now.Day(), hour, min, 0, 0, loc)
	if !now.Before(next) {
		next = next.AddDate(0, 0, 1)
	}
	return next
}

func (p *outsidePlanner) Run(ctx context.Context) {
	if p == nil || p.server == nil {
		return
	}
	if !p.cfg.Enabled {
		logf("outside planner disabled (DROME_OUTSIDE_PLAN_ENABLED=false)")
		return
	}
	if len(p.cfg.Users) == 0 {
		logf("outside planner enabled but DROME_OUTSIDE_PLAN_USERS is empty")
		return
	}

	loc := p.location()
	hour, minute, atErr := parseDailyAt(p.cfg.DailyAt)
	useDaily := atErr == nil

	if useDaily {
		logf("outside planner daily at %02d:%02d %s for %s (perRun=%d perArtist=%d)",
			hour, minute, loc.String(), strings.Join(p.cfg.Users, ","), p.cfg.PerRun, p.cfg.PerArtist)
	} else {
		if p.cfg.Interval < time.Minute {
			p.cfg.Interval = time.Minute
		}
		logf("outside planner every %s for %s (perRun=%d perArtist=%d) — set DROME_OUTSIDE_PLAN_AT for day-start",
			p.cfg.Interval, strings.Join(p.cfg.Users, ","), p.cfg.PerRun, p.cfg.PerArtist)
	}

	// Catch-up shortly after boot: if today's list is missing and we're past
	// the daily time (or ON_START), fill once so opening the app isn't empty.
	if p.cfg.RunOnStart || useDaily {
		select {
		case <-ctx.Done():
			return
		case <-time.After(90 * time.Second):
		}
		if p.needsTodayPlan(loc) {
			logf("outside planner: catch-up — building today's Discover")
			p.runOnce(ctx, true)
		}
	}

	if useDaily {
		for {
			next := nextDailyAt(time.Now(), hour, minute, loc)
			logf("outside planner: next run %s", next.Format(time.RFC3339))
			timer := time.NewTimer(time.Until(next))
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
				p.runOnce(ctx, true)
			}
		}
	}

	t := time.NewTicker(p.cfg.Interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			p.runOnce(ctx, true)
		}
	}
}

func (p *outsidePlanner) needsTodayPlan(loc *time.Location) bool {
	if p.server == nil || p.server.store == nil {
		return true
	}
	for _, owner := range p.cfg.Users {
		if !p.server.store.discoverInboxFreshToday(owner, loc) {
			return true
		}
	}
	return false
}

func (p *outsidePlanner) runOnce(ctx context.Context, replaceDay bool) {
	if p.server.spotify == nil || !p.server.spotify.hasAPICreds() {
		logf("outside planner: skip (Spotify API not configured)")
		return
	}
	// Discover inbox only — never auto-queues wishlist downloads.
	creds, ok := p.server.downloads.scanCreds()
	if !ok || p.server.navidrome == nil {
		logf("outside planner: skip (no Navidrome credentials yet — open the app once or set DROME_NAVIDROME_SCAN_*)")
		return
	}

	for _, owner := range p.cfg.Users {
		if err := ctx.Err(); err != nil {
			return
		}
		// Listening seeds + library-owns checks use the Subsonic session.
		// Prefer planning only when that session belongs to the target user.
		sessionUser := creds.user
		if scanUser := strings.TrimSpace(os.Getenv("DROME_NAVIDROME_SCAN_USER")); scanUser != "" {
			sessionUser = scanUser
		}
		if !strings.EqualFold(sessionUser, owner) {
			logf("outside planner: skip %s (Navidrome session is %q)", owner, sessionUser)
			continue
		}
		n, err := p.planForUser(ctx, owner, creds, replaceDay)
		if err != nil {
			logf("outside planner: %s: %v", owner, err)
			continue
		}
		if n > 0 {
			logf("outside planner: added %d discover pick(s) for %s", n, owner)
		} else {
			logf("outside planner: no new picks for %s", owner)
		}
	}
}

func (p *outsidePlanner) planForUser(ctx context.Context, owner string, creds subsonicCreds, replaceDay bool) (int, error) {
	owner = strings.TrimSpace(owner)
	if owner == "" {
		return 0, nil
	}

	planCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()

	// Over-fetch candidates so owned skips can be replaced until PerRun.
	want := p.cfg.PerRun
	fetch := want * 4
	if fetch < 20 {
		fetch = 20
	}
	picks, note := p.server.planOutsidePicks(planCtx, owner, creds, nil, p.cfg.SeedArtists, p.cfg.PerArtist, fetch)
	if len(picks) == 0 {
		if note != "" {
			logf("outside planner: %s: %s", owner, note)
		}
		return 0, nil
	}

	if replaceDay {
		if err := p.server.store.clearDiscoverInbox(owner); err != nil {
			logf("outside planner: clear discover %s: %v", owner, err)
		}
	}

	added := 0
	for _, pick := range picks {
		if added >= want {
			break
		}
		if err := ctx.Err(); err != nil {
			return added, err
		}
		if err := p.server.store.upsertDiscoverPick(owner, pick); err != nil {
			logf("outside planner: discover %q — %s: %v", pick.Title, pick.Artist, err)
			continue
		}
		added++
	}
	return added, nil
}

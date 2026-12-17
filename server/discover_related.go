package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync"
	"time"
)

// New Picks used to search Spotify only for artists already in the library,
// so it never introduced anyone new. Spotify's related-artists and
// recommendations endpoints are closed to new apps, so related artists come
// from Deezer's public API (no key): seed artist → Deezer id → /related.
// Artists the library already has are dropped; the rest are searched on
// Spotify like the listening seeds, so picks still carry a Spotify link for
// /wishlist.

const deezerAPIBase = "https://api.deezer.com"

type relatedArtist struct {
	Name string
	Fans int
}

type deezerRelated struct {
	base   string
	client *http.Client
	ttl    time.Duration

	mu    sync.Mutex
	cache map[string]relatedCacheEntry
}

type relatedCacheEntry struct {
	at      time.Time
	artists []relatedArtist
}

func newDeezerRelated() *deezerRelated {
	return &deezerRelated{
		base:   deezerAPIBase,
		client: ipv4HTTPClient(12 * time.Second),
		ttl:    24 * time.Hour,
		cache:  map[string]relatedCacheEntry{},
	}
}

// related returns Deezer's related artists for name (best match), cached a day.
func (d *deezerRelated) related(ctx context.Context, name string, limit int) ([]relatedArtist, error) {
	key := normalizeMatchKey(name)
	if key == "" {
		return nil, nil
	}
	d.mu.Lock()
	if e, ok := d.cache[key]; ok && time.Since(e.at) < d.ttl {
		d.mu.Unlock()
		return capRelated(e.artists, limit), nil
	}
	d.mu.Unlock()

	id, err := d.artistID(ctx, name)
	if err != nil || id == 0 {
		if err == nil {
			d.store(key, nil)
		}
		return nil, err
	}
	var body struct {
		Data []struct {
			Name   string `json:"name"`
			NbFans int    `json:"nb_fan"`
		} `json:"data"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := d.get(ctx, fmt.Sprintf("/artist/%d/related?limit=20", id), &body); err != nil {
		return nil, err
	}
	if body.Error != nil {
		return nil, fmt.Errorf("deezer: %s", body.Error.Message)
	}
	out := make([]relatedArtist, 0, len(body.Data))
	for _, a := range body.Data {
		if n := strings.TrimSpace(a.Name); n != "" {
			out = append(out, relatedArtist{Name: n, Fans: a.NbFans})
		}
	}
	d.store(key, out)
	return capRelated(out, limit), nil
}

func (d *deezerRelated) store(key string, artists []relatedArtist) {
	d.mu.Lock()
	d.cache[key] = relatedCacheEntry{at: time.Now(), artists: artists}
	d.mu.Unlock()
}

// artistID finds the Deezer artist whose name matches; 0 when none does.
func (d *deezerRelated) artistID(ctx context.Context, name string) (int64, error) {
	var body struct {
		Data []struct {
			ID   int64  `json:"id"`
			Name string `json:"name"`
		} `json:"data"`
	}
	if err := d.get(ctx, "/search/artist?limit=5&q="+url.QueryEscape(name), &body); err != nil {
		return 0, err
	}
	want := normalizeMatchKey(name)
	for _, a := range body.Data {
		if normalizeMatchKey(a.Name) == want {
			return a.ID, nil
		}
	}
	return 0, nil
}

func (d *deezerRelated) get(ctx context.Context, path string, into any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, d.base+path, nil)
	if err != nil {
		return err
	}
	resp, err := d.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("deezer %s: HTTP %d", path, resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(into)
}

func capRelated(in []relatedArtist, limit int) []relatedArtist {
	if limit > 0 && len(in) > limit {
		return in[:limit]
	}
	return in
}

// newArtistSeed is an artist the library doesn't have, found through a seed.
type newArtistSeed struct {
	Name string
	Like string // the library artist it's related to
}

// pickNewArtists walks each seed's related list round-robin (so one seed
// can't take every slot) and keeps artists the library doesn't have yet.
// relatedBySeed is in seed order; known reports library / seed artists.
func pickNewArtists(seeds []string, relatedBySeed map[string][]relatedArtist, known func(name string) bool, max int) []newArtistSeed {
	if max < 1 {
		return nil
	}
	taken := map[string]struct{}{}
	for _, s := range seeds {
		taken[normalizeMatchKey(s)] = struct{}{}
	}
	var out []newArtistSeed
	for depth := 0; len(out) < max; depth++ {
		progressed := false
		for _, seed := range seeds {
			list := relatedBySeed[seed]
			if depth >= len(list) {
				continue
			}
			progressed = true
			name := list[depth].Name
			key := normalizeMatchKey(name)
			if key == "" {
				continue
			}
			if _, ok := taken[key]; ok {
				continue
			}
			taken[key] = struct{}{}
			if known != nil && known(name) {
				continue
			}
			out = append(out, newArtistSeed{Name: name, Like: seed})
			if len(out) >= max {
				break
			}
		}
		if !progressed {
			break
		}
	}
	return out
}

// libraryArtistKeys lists every artist Navidrome knows (getArtists), as
// normalized names. Nil when the lookup fails.
func (v *navidromeVerifier) libraryArtistKeys(ctx context.Context, creds subsonicCreds) map[string]struct{} {
	raw, err := v.subsonicGET(ctx, "getArtists", creds, nil)
	if err != nil {
		return nil
	}
	var body struct {
		Artists struct {
			Index []struct {
				Artist []struct {
					Name string `json:"name"`
				} `json:"artist"`
			} `json:"index"`
		} `json:"artists"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return nil
	}
	keys := map[string]struct{}{}
	for _, idx := range body.Artists.Index {
		for _, a := range idx.Artist {
			if k := normalizeMatchKey(a.Name); k != "" {
				keys[k] = struct{}{}
			}
		}
	}
	return keys
}

// recentFirst moves hits released within the last two years ahead of the
// rest, keeping Spotify's order inside each group, so picks lean new.
func recentFirst(hits []searchHit, now time.Time) []searchHit {
	cutoff := now.Year() - 1
	out := append([]searchHit(nil), hits...)
	sort.SliceStable(out, func(i, j int) bool {
		return releaseYear(out[i].ReleaseDate) >= cutoff && releaseYear(out[j].ReleaseDate) < cutoff
	})
	return out
}

func releaseYear(date string) int {
	if len(date) < 4 {
		return 0
	}
	y := 0
	for _, c := range date[:4] {
		if c < '0' || c > '9' {
			return 0
		}
		y = y*10 + int(c-'0')
	}
	return y
}

// interleaveCandidates alternates whole artist groups — library artist, new
// artist, library artist… — so both kinds survive the pick limit.
func interleaveCandidates(known, fresh [][]outsideCandidate) []outsideCandidate {
	var out []outsideCandidate
	for i := 0; i < len(known) || i < len(fresh); i++ {
		if i < len(known) {
			out = append(out, known[i]...)
		}
		if i < len(fresh) {
			out = append(out, fresh[i]...)
		}
	}
	return out
}

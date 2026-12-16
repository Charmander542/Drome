package main

// Concerts: upcoming shows for the listener's favourite artists (Listen ▸
// Concerts in the app), from Ticketmaster's Discovery API with this server's
// key. One free key (DROME_TICKETMASTER_API_KEY) then serves everyone on the
// server, and the app never holds it. Without a key the route answers
// {"enabled": false} and the app falls back to the listener's own key or to
// MusicBrainz.
//
// Matching mirrors the app (ios/Drome/Core/Services/ConcertMatching.swift):
// an event counts only when its line-up names the artist exactly, after
// normalising, and tribute nights and ticket add-ons are dropped even when
// they carry the artist's name.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
)

const (
	ticketmasterEventsEndpoint = "https://app.ticketmaster.com/discovery/v2/events.json"
	concertsCacheTTL           = 12 * time.Hour
	concertsMaxArtists         = 40
	concertsDefaultRadius      = 150
	concertsPageSize           = 30
	// Lookups in flight at once; the pacer still spaces their starts.
	concertsWorkers = 4
)

var errTicketmasterKey = errors.New("ticketmaster rejected the api key")

type concertsConfig struct {
	APIKey   string
	Endpoint string
	TTL      time.Duration
	// Gap between request starts: Ticketmaster allows 5 a second per key.
	Interval time.Duration
	// Wait before the one retry after HTTP 429.
	RetryAfter time.Duration
}

func concertsConfigFromEnv() concertsConfig {
	return concertsConfig{
		APIKey:     strings.TrimSpace(os.Getenv("DROME_TICKETMASTER_API_KEY")),
		Endpoint:   ticketmasterEventsEndpoint,
		TTL:        concertsCacheTTL,
		Interval:   210 * time.Millisecond,
		RetryAfter: time.Second,
	}
}

type concertService struct {
	cfg    concertsConfig
	client *http.Client
	pace   *requestPacer
	now    func() time.Time

	mu    sync.Mutex
	cache map[string]concertCacheEntry
}

type concertCacheEntry struct {
	at       time.Time
	concerts []concertJSON
}

func newConcertService(cfg concertsConfig) *concertService {
	if cfg.Endpoint == "" {
		cfg.Endpoint = ticketmasterEventsEndpoint
	}
	if cfg.TTL <= 0 {
		cfg.TTL = concertsCacheTTL
	}
	return &concertService{
		cfg:    cfg,
		client: &http.Client{Timeout: 15 * time.Second},
		pace:   &requestPacer{interval: cfg.Interval},
		now:    time.Now,
		cache:  map[string]concertCacheEntry{},
	}
}

func (s *server) registerConcertRoutes(mux *http.ServeMux) {
	concerts := newConcertService(concertsConfigFromEnv())
	if concerts.cfg.APIKey != "" {
		logf("concerts: Ticketmaster (server key)")
	}
	mux.HandleFunc("GET /concerts", s.requireAuth(concerts.handleConcerts))
}

// concertJSON is one show by one artist: the app's `Concert`. A festival
// with two of the listener's artists is two rows sharing an id; the app
// folds them into one card.
type concertJSON struct {
	ID          string   `json:"id"`
	Artist      string   `json:"artist"`
	Title       string   `json:"title"`
	Day         string   `json:"day"`
	EndDay      string   `json:"endDay,omitempty"`
	Time        string   `json:"time,omitempty"`
	TimeZone    string   `json:"timeZone,omitempty"`
	Venue       string   `json:"venue,omitempty"`
	City        string   `json:"city,omitempty"`
	Region      string   `json:"region,omitempty"`
	CountryCode string   `json:"countryCode,omitempty"`
	Latitude    *float64 `json:"latitude,omitempty"`
	Longitude   *float64 `json:"longitude,omitempty"`
	TicketsURL  string   `json:"ticketsURL,omitempty"`
	ImageURL    string   `json:"imageURL,omitempty"`
	Source      string   `json:"source"`
	IsFestival  bool     `json:"isFestival"`
}

// concertPlace narrows a search to a radius around the listener.
type concertPlace struct {
	lat, lon float64
	radius   int
}

// GET /concerts?artist=Muse&artist=Phoebe%20Bridgers[&artists=a,b][&lat=37.8&lon=-122.3&radius=150]
//
//	→ {"enabled": true, "source": "ticketmaster", "concerts": [...],
//	   "checked": ["Muse", ...], "failed": [...]}
//
// `checked` lists artists Ticketmaster answered for (no shows is an answer
// too); `failed` lists those it couldn't be asked about this time.
func (c *concertService) handleConcerts(w http.ResponseWriter, r *http.Request) {
	if c.cfg.APIKey == "" {
		writeJSON(w, http.StatusOK, map[string]any{
			"enabled":  false,
			"concerts": []concertJSON{},
			"checked":  []string{},
			"failed":   []string{},
			"note":     "Set DROME_TICKETMASTER_API_KEY on the companion server to find concerts.",
		})
		return
	}
	query := r.URL.Query()
	artists := concertArtists(query)
	if len(artists) == 0 {
		writeError(w, http.StatusBadRequest, "at least one artist is required")
		return
	}
	near, err := concertPlaceFromQuery(query)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	concerts, checked, failed, err := c.find(r.Context(), artists, near)
	switch {
	case errors.Is(err, errTicketmasterKey):
		writeError(w, http.StatusBadGateway, "Ticketmaster didn't accept the server's key (DROME_TICKETMASTER_API_KEY).")
		return
	case err != nil:
		writeError(w, http.StatusBadGateway, "Couldn't reach Ticketmaster: "+err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"enabled":  true,
		"source":   "ticketmaster",
		"concerts": concerts,
		"checked":  checked,
		"failed":   failed,
	})
}

// concertArtists reads repeated ?artist= values (one name each, so "Tyler,
// The Creator" survives) and comma-separated ?artists= lists, without repeats.
func concertArtists(q url.Values) []string {
	raw := append([]string{}, q["artist"]...)
	for _, list := range q["artists"] {
		raw = append(raw, strings.Split(list, ",")...)
	}
	seen := map[string]bool{}
	out := []string{}
	for _, name := range raw {
		name = strings.TrimSpace(name)
		if name == "" || len([]rune(name)) > 100 {
			continue
		}
		key := concertArtistKey(name)
		if key == "" {
			key = strings.ToLower(name)
		}
		if seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, name)
		if len(out) >= concertsMaxArtists {
			break
		}
	}
	return out
}

// concertPlaceFromQuery reads lat/lon/radius; neither lat nor lon means anywhere.
func concertPlaceFromQuery(q url.Values) (*concertPlace, error) {
	rawLat, rawLon := strings.TrimSpace(q.Get("lat")), strings.TrimSpace(q.Get("lon"))
	if rawLat == "" && rawLon == "" {
		return nil, nil
	}
	lat, errLat := strconv.ParseFloat(rawLat, 64)
	lon, errLon := strconv.ParseFloat(rawLon, 64)
	if errLat != nil || errLon != nil || math.IsNaN(lat) || math.IsNaN(lon) ||
		lat < -90 || lat > 90 || lon < -180 || lon > 180 {
		return nil, errors.New("lat and lon must be coordinates")
	}
	radius := concertsDefaultRadius
	if raw := strings.TrimSpace(q.Get("radius")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil {
			radius = min(max(n, 10), 500)
		}
	}
	// A tenth of a degree (about seven miles) is all a 150-mile search
	// needs, and lets a neighbourhood share cache entries.
	return &concertPlace{lat: roundTenth(lat), lon: roundTenth(lon), radius: radius}, nil
}

func roundTenth(v float64) float64 {
	r := math.Round(v*10) / 10
	if r == 0 {
		return 0 // no -0
	}
	return r
}

// find asks Ticketmaster about each artist (cached for TTL), a few at a
// time, and returns their shows soonest first.
func (c *concertService) find(ctx context.Context, artists []string, near *concertPlace) ([]concertJSON, []string, []string, error) {
	type answer struct {
		concerts []concertJSON
		err      error
	}
	answers := make([]answer, len(artists))
	slots := make(chan struct{}, concertsWorkers)
	var keyRejected atomic.Bool
	var wg sync.WaitGroup
	for i, artist := range artists {
		wg.Add(1)
		go func() {
			defer wg.Done()
			slots <- struct{}{}
			defer func() { <-slots }()
			if keyRejected.Load() {
				answers[i] = answer{err: errTicketmasterKey}
				return
			}
			found, err := c.artistConcerts(ctx, artist, near)
			if errors.Is(err, errTicketmasterKey) {
				keyRejected.Store(true)
			}
			answers[i] = answer{concerts: found, err: err}
		}()
	}
	wg.Wait()
	if keyRejected.Load() {
		return nil, nil, nil, errTicketmasterKey
	}

	concerts := []concertJSON{}
	checked := []string{}
	failed := []string{}
	order := map[string]int{}
	var lastErr error
	for i, artist := range artists {
		order[artist] = i
		if answers[i].err != nil {
			failed = append(failed, artist)
			lastErr = answers[i].err
			continue
		}
		checked = append(checked, artist)
		concerts = append(concerts, answers[i].concerts...)
	}
	if len(checked) == 0 && lastErr != nil {
		return nil, nil, nil, lastErr
	}
	sort.SliceStable(concerts, func(a, b int) bool {
		x, y := concerts[a], concerts[b]
		if x.Day != y.Day {
			return x.Day < y.Day
		}
		tx, ty := x.Time, y.Time
		if tx == "" {
			tx = "99"
		}
		if ty == "" {
			ty = "99"
		}
		if tx != ty {
			return tx < ty
		}
		return order[x.Artist] < order[y.Artist]
	})
	return concerts, checked, failed, nil
}

func concertCacheKey(artist string, near *concertPlace) string {
	key := concertArtistKey(artist)
	if key == "" {
		key = strings.ToLower(strings.TrimSpace(artist))
	}
	if near == nil {
		return key + "|anywhere"
	}
	return fmt.Sprintf("%s|%.1f,%.1f,%d", key, near.lat, near.lon, near.radius)
}

func (c *concertService) artistConcerts(ctx context.Context, artist string, near *concertPlace) ([]concertJSON, error) {
	key := concertCacheKey(artist, near)
	c.mu.Lock()
	entry, ok := c.cache[key]
	c.mu.Unlock()
	if ok && c.now().Sub(entry.at) < c.cfg.TTL {
		// Spelled the way this listener's library spells it.
		out := make([]concertJSON, len(entry.concerts))
		for i, concert := range entry.concerts {
			concert.Artist = artist
			out[i] = concert
		}
		return out, nil
	}
	body, err := c.fetchEvents(ctx, artist, near)
	if err != nil {
		return nil, err
	}
	found, err := parseTicketmasterEvents(body, artist)
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	if len(c.cache) > 4000 {
		for k, e := range c.cache {
			if c.now().Sub(e.at) >= c.cfg.TTL {
				delete(c.cache, k)
			}
		}
		if len(c.cache) > 4000 {
			c.cache = map[string]concertCacheEntry{}
		}
	}
	c.cache[key] = concertCacheEntry{at: c.now(), concerts: found}
	c.mu.Unlock()
	return found, nil
}

func ticketmasterEventsURL(endpoint, apiKey, artist string, near *concertPlace) string {
	q := url.Values{}
	q.Set("apikey", apiKey)
	q.Set("keyword", artist)
	q.Set("classificationName", "music")
	q.Set("sort", "date,asc")
	q.Set("size", strconv.Itoa(concertsPageSize))
	// Every market, not only English-language listings.
	q.Set("locale", "*")
	if near != nil {
		// Ticketmaster's latlong filter is deprecated in favour of a geohash.
		q.Set("geoPoint", geohash(near.lat, near.lon, 7))
		q.Set("radius", strconv.Itoa(near.radius))
		q.Set("unit", "miles")
	}
	return endpoint + "?" + q.Encode()
}

func (c *concertService) fetchEvents(ctx context.Context, artist string, near *concertPlace) ([]byte, error) {
	target := ticketmasterEventsURL(c.cfg.Endpoint, c.cfg.APIKey, artist, near)
	for attempt := 0; attempt < 2; attempt++ {
		if err := c.pace.wait(ctx); err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			return nil, errors.New("bad ticketmaster request")
		}
		req.Header.Set("Accept", "application/json")
		resp, err := c.client.Do(req)
		if err != nil {
			// A *url.Error quotes the URL, and the URL holds the key.
			var urlErr *url.Error
			if errors.As(err, &urlErr) {
				err = urlErr.Err
			}
			return nil, fmt.Errorf("ticketmaster unreachable: %v", err)
		}
		body, readErr := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
		resp.Body.Close()
		switch {
		case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
			return nil, errTicketmasterKey
		case resp.StatusCode == http.StatusTooManyRequests && attempt == 0:
			timer := time.NewTimer(c.cfg.RetryAfter)
			select {
			case <-ctx.Done():
				timer.Stop()
				return nil, ctx.Err()
			case <-timer.C:
			}
			continue
		case resp.StatusCode != http.StatusOK:
			return nil, fmt.Errorf("ticketmaster HTTP %d", resp.StatusCode)
		}
		if readErr != nil {
			return nil, errors.New("ticketmaster answer cut off")
		}
		return body, nil
	}
	return nil, errors.New("ticketmaster rate limit")
}

// requestPacer spaces request starts at least `interval` apart across every
// goroutine using the key.
type requestPacer struct {
	mu       sync.Mutex
	interval time.Duration
	next     time.Time
}

func (p *requestPacer) wait(ctx context.Context) error {
	p.mu.Lock()
	now := time.Now()
	at := p.next
	if at.Before(now) {
		at = now
	}
	p.next = at.Add(p.interval)
	p.mu.Unlock()
	delay := time.Until(at)
	if delay <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

// MARK: Ticketmaster JSON

// lenientNumber reads 37.78 or "37.78" (Ticketmaster's docs say numbers,
// its answers send strings).
type lenientNumber struct {
	value float64
	ok    bool
}

func (n *lenientNumber) UnmarshalJSON(b []byte) error {
	text := strings.Trim(strings.TrimSpace(string(b)), `"`)
	if text == "" || text == "null" {
		return nil
	}
	if v, err := strconv.ParseFloat(text, 64); err == nil && !math.IsNaN(v) && !math.IsInf(v, 0) {
		n.value, n.ok = v, true
	}
	return nil
}

func (n lenientNumber) ptr() *float64 {
	if !n.ok {
		return nil
	}
	v := n.value
	return &v
}

type tmEvent struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	URL    string `json:"url"`
	Images []struct {
		URL      string        `json:"url"`
		Ratio    string        `json:"ratio"`
		Width    lenientNumber `json:"width"`
		Fallback bool          `json:"fallback"`
	} `json:"images"`
	Dates struct {
		Start struct {
			LocalDate      string          `json:"localDate"`
			LocalTime      json.RawMessage `json:"localTime"`
			DateTBD        bool            `json:"dateTBD"`
			DateTBA        bool            `json:"dateTBA"`
			TimeTBA        bool            `json:"timeTBA"`
			NoSpecificTime bool            `json:"noSpecificTime"`
		} `json:"start"`
		Timezone string `json:"timezone"`
		Status   struct {
			Code string `json:"code"`
		} `json:"status"`
	} `json:"dates"`
	Embedded struct {
		Venues []struct {
			Name string `json:"name"`
			City struct {
				Name string `json:"name"`
			} `json:"city"`
			State struct {
				Name      string `json:"name"`
				StateCode string `json:"stateCode"`
			} `json:"state"`
			Country struct {
				CountryCode string `json:"countryCode"`
			} `json:"country"`
			Location struct {
				Latitude  lenientNumber `json:"latitude"`
				Longitude lenientNumber `json:"longitude"`
			} `json:"location"`
			Timezone string `json:"timezone"`
		} `json:"venues"`
		Attractions []struct {
			Name string `json:"name"`
		} `json:"attractions"`
	} `json:"_embedded"`
}

// parseTicketmasterEvents keeps the events in one keyword search that are
// really `artist`'s. An event that doesn't decode is skipped, not fatal.
func parseTicketmasterEvents(body []byte, artist string) ([]concertJSON, error) {
	var page struct {
		Embedded *struct {
			Events []json.RawMessage `json:"events"`
		} `json:"_embedded"`
	}
	if err := json.Unmarshal(body, &page); err != nil {
		return nil, fmt.Errorf("unreadable ticketmaster answer: %w", err)
	}
	out := []concertJSON{}
	if page.Embedded == nil {
		return out, nil // no results: Ticketmaster leaves _embedded out
	}
	seen := map[string]bool{}
	for _, raw := range page.Embedded.Events {
		var event tmEvent
		if err := json.Unmarshal(raw, &event); err != nil || event.ID == "" {
			continue
		}
		concert, ok := concertFromTicketmaster(event, artist)
		if !ok || seen[concert.ID] {
			continue
		}
		seen[concert.ID] = true
		out = append(out, concert)
	}
	return out, nil
}

func concertFromTicketmaster(event tmEvent, artist string) (concertJSON, bool) {
	inLineup := false
	for _, attraction := range event.Embedded.Attractions {
		if sameConcertArtist(attraction.Name, artist) {
			inLineup = true
			break
		}
	}
	if !inLineup {
		return concertJSON{}, false
	}
	name := strings.TrimSpace(event.Name)
	if isTributeOrAddOn(name, artist) {
		return concertJSON{}, false
	}
	switch strings.ToLower(event.Dates.Status.Code) {
	case "canceled", "cancelled", "postponed":
		return concertJSON{}, false
	}
	start := event.Dates.Start
	if start.DateTBA || start.DateTBD || !isConcertDay(start.LocalDate) {
		return concertJSON{}, false
	}
	concert := concertJSON{
		ID:         "tm:" + event.ID,
		Artist:     artist,
		Title:      name,
		Day:        start.LocalDate,
		TimeZone:   event.Dates.Timezone,
		TicketsURL: event.URL,
		Source:     "ticketmaster",
	}
	if concert.Title == "" {
		concert.Title = artist
	}
	if !start.TimeTBA && !start.NoSpecificTime {
		var clock string
		if json.Unmarshal(start.LocalTime, &clock) == nil && isConcertClock(clock) {
			concert.Time = clock
		}
	}
	if len(event.Embedded.Venues) > 0 {
		venue := event.Embedded.Venues[0]
		concert.Venue = venue.Name
		concert.City = venue.City.Name
		concert.Region = venue.State.StateCode
		if concert.Region == "" {
			concert.Region = venue.State.Name
		}
		concert.CountryCode = venue.Country.CountryCode
		concert.Latitude = venue.Location.Latitude.ptr()
		concert.Longitude = venue.Location.Longitude.ptr()
		if concert.TimeZone == "" {
			concert.TimeZone = venue.Timezone
		}
	}
	lowered := strings.ToLower(name)
	concert.IsFestival = strings.Contains(lowered, "festival") || containsWord(concertWords(name), "fest") ||
		len(event.Embedded.Attractions) >= 6
	// A wide picture that isn't Ticketmaster's generic stand-in.
	best := -1.0
	for _, image := range event.Images {
		if image.Fallback || image.URL == "" {
			continue
		}
		if concert.ImageURL == "" {
			concert.ImageURL = image.URL
		}
		if image.Ratio == "16_9" {
			score := math.Abs(image.Width.value - 1024)
			if best < 0 || score < best {
				best = score
				concert.ImageURL = image.URL
			}
		}
	}
	return concert, true
}

func isConcertDay(s string) bool {
	if len(s) != 10 || s[4] != '-' || s[7] != '-' {
		return false
	}
	t, err := time.Parse("2006-01-02", s)
	return err == nil && t.Format("2006-01-02") == s
}

func isConcertClock(s string) bool {
	parts := strings.Split(s, ":")
	if len(parts) < 2 {
		return false
	}
	h, errH := strconv.Atoi(parts[0])
	m, errM := strconv.Atoi(parts[1])
	return errH == nil && errM == nil && h >= 0 && h < 24 && m >= 0 && m < 60
}

// MARK: Matching (mirrors ConcertMatching.swift)

var concertAndReplacer = strings.NewReplacer("&", " and ", "+", " and ")

// concertWords lowercases, folds accents and full-width letters, reads "&"
// and "+" as "and", and splits into words of letters and digits.
func concertWords(s string) []string {
	folded := concertAndReplacer.Replace(foldText(s))
	return strings.FieldsFunc(folded, func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsNumber(r)
	})
}

// concertArtistKey: "The Beatles", "Beatles" and "Beatles, The" → "beatles";
// "AC/DC" → "acdc"; "Sigur Rós" → "sigurros". "The The" stays itself.
func concertArtistKey(name string) string {
	parts := concertWords(name)
	if len(parts) > 1 && parts[0] == "the" && !(len(parts) == 2 && parts[1] == "the") {
		parts = parts[1:]
	}
	if len(parts) > 1 && parts[len(parts)-1] == "the" && !(len(parts) == 2 && parts[0] == "the") {
		parts = parts[:len(parts)-1]
	}
	return strings.Join(parts, "")
}

// sameConcertArtist matches whole names only: part of a name would let
// tribute acts and festivals named after the artist through.
func sameConcertArtist(a, b string) bool {
	left, right := concertArtistKey(a), concertArtistKey(b)
	if left == "" || right == "" {
		rawLeft := strings.ToLower(strings.TrimSpace(a))
		rawRight := strings.ToLower(strings.TrimSpace(b))
		return rawLeft != "" && rawLeft == rawRight
	}
	return left == right
}

func concertPhrases(list ...string) [][]string {
	out := make([][]string, 0, len(list))
	for _, phrase := range list {
		out = append(out, concertWords(phrase))
	}
	return out
}

var (
	// Ticket add-ons sold as events of their own.
	concertAddOnPhrases = concertPhrases(
		"parking", "vip package", "vip packages", "vip upgrade", "ticket upgrade", "seat upgrade",
		"upgrade package", "shuttle", "hotel package", "hotel packages", "travel package",
		"travel packages", "lot pass", "camping pass", "camping passes", "car camping",
		"rv camping", "tent camping", "add on", "merch bundle", "gift card", "gift certificate",
		"souvenir", "early entry", "fast lane", "locker rental", "lockers")
	// "<phrase> <artist>": somebody else's night built on the artist's songs.
	concertAboutPhrases = concertPhrases(
		"tribute to", "music of", "songs of", "sounds of", "hits of", "best of", "legacy of",
		"spirit of", "story of", "magic of", "life of", "celebrating", "celebration of",
		"salute to", "in the style of", "inspired by", "homage to", "honoring", "remembering",
		"night of", "evening of", "candlelight", "vs", "versus")
	// "<artist> <phrase>": a tribute act, a themed party, a karaoke night.
	concertAfterPhrases = concertPhrases(
		"tribute", "experience", "karaoke", "brunch", "reimagined", "re imagined", "by candlelight",
		"vs", "versus", "impersonator", "impersonators", "cover band", "covers band", "dance party",
		"party", "singalong", "sing along", "drag show", "musical")
	// Tribute markers anywhere, unless the artist is named before them.
	concertTributeWords = concertPhrases(
		"tribute", "tributes", "tributo", "homage", "hommage", "homenaje", "karaoke", "candlelight",
		"impersonator", "impersonators", "in the style of", "cover band", "covers band")
	concertNumberWords = map[string]bool{
		"one": true, "two": true, "three": true, "four": true, "five": true, "six": true, "seven": true,
		"eight": true, "nine": true, "ten": true, "first": true, "second": true, "third": true,
		"fourth": true, "fifth": true, "1st": true, "2nd": true, "3rd": true, "4th": true, "5th": true,
	}
)

type wordSpan struct{ start, end int }

func (s wordSpan) overlaps(o wordSpan) bool { return s.start < o.end && o.start < s.end }

func wordOccurrences(needle, haystack []string) []wordSpan {
	var out []wordSpan
	if len(needle) == 0 || len(needle) > len(haystack) {
		return out
	}
	for start := 0; start+len(needle) <= len(haystack); start++ {
		match := true
		for i, word := range needle {
			if haystack[start+i] != word {
				match = false
				break
			}
		}
		if match {
			out = append(out, wordSpan{start, start + len(needle)})
		}
	}
	return out
}

func containsWord(words []string, word string) bool {
	for _, w := range words {
		if w == word {
			return true
		}
	}
	return false
}

func joinWords(a, b []string) []string {
	out := make([]string, 0, len(a)+len(b))
	return append(append(out, a...), b...)
}

// isTributeOrAddOn: events that carry the artist's name without being the
// artist (tribute acts, "The Music of …" nights, candlelight concerts,
// karaoke) and ticket add-ons (parking, VIP packages, shuttles).
func isTributeOrAddOn(eventName, artist string) bool {
	title := concertWords(eventName)
	if len(title) == 0 {
		return false
	}
	name := concertWords(artist)
	var nameSpans []wordSpan
	if len(name) > 0 {
		nameSpans = wordOccurrences(name, title)
	}
	// The artist's own name can hold a marker word ("The Jimi Hendrix
	// Experience", a band called Karaoke Kalk): read markers around it.
	firstMarker := func(phrases [][]string) int {
		first := -1
		for _, phrase := range phrases {
			for _, span := range wordOccurrences(phrase, title) {
				inName := false
				for _, n := range nameSpans {
					if n.overlaps(span) {
						inName = true
						break
					}
				}
				if inName {
					continue
				}
				if first < 0 || span.start < first {
					first = span.start
				}
				break
			}
		}
		return first
	}
	if firstMarker(concertAddOnPhrases) >= 0 {
		return true
	}
	if len(name) > 0 {
		for _, phrase := range concertAboutPhrases {
			if len(wordOccurrences(joinWords(phrase, name), title)) > 0 {
				return true
			}
		}
		for _, phrase := range concertAfterPhrases {
			if len(wordOccurrences(joinWords(name, phrase), title)) > 0 {
				return true
			}
		}
		// "Taylor Swift Night" is a party; "Billy Strings Night 2" is the
		// second show of a run.
		for _, span := range nameSpans {
			if span.end >= len(title) {
				continue
			}
			if next := title[span.end]; next != "night" && next != "nite" {
				continue
			}
			after := ""
			if span.end+1 < len(title) {
				after = title[span.end+1]
			}
			if _, err := strconv.Atoi(after); err != nil && !concertNumberWords[after] {
				return true
			}
		}
	}
	if marker := firstMarker(concertTributeWords); marker >= 0 {
		if len(nameSpans) == 0 || nameSpans[0].start >= marker {
			return true
		}
	}
	return false
}

// MARK: Geohash

const geohashAlphabet = "0123456789bcdefghjkmnpqrstuvwxyz"

// geohash for Ticketmaster's geoPoint. Seven characters is a box about 150 m
// wide: far finer than a 150-mile radius needs.
func geohash(lat, lon float64, precision int) string {
	latLo, latHi := -90.0, 90.0
	lonLo, lonHi := -180.0, 180.0
	var b strings.Builder
	bit, value, evenBit := 0, 0, true
	for b.Len() < max(1, precision) {
		if evenBit {
			mid := (lonLo + lonHi) / 2
			if lon >= mid {
				value |= 1 << (4 - bit)
				lonLo = mid
			} else {
				lonHi = mid
			}
		} else {
			mid := (latLo + latHi) / 2
			if lat >= mid {
				value |= 1 << (4 - bit)
				latLo = mid
			} else {
				latHi = mid
			}
		}
		evenBit = !evenBit
		if bit < 4 {
			bit++
		} else {
			b.WriteByte(geohashAlphabet[value])
			bit, value = 0, 0
		}
	}
	return b.String()
}

package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// tmFixtureEvent is one event shaped like Ticketmaster's Discovery API
// (venue coordinates as strings, as its answers send them).
func tmFixtureEvent(id, name string, lineup []string, day string, edit func(map[string]any)) map[string]any {
	attractions := []any{}
	for i, n := range lineup {
		attractions = append(attractions, map[string]any{
			"name": n, "type": "attraction", "id": "K8vZ91" + string(rune('a'+i)), "locale": "en-us",
		})
	}
	event := map[string]any{
		"name": name, "type": "event", "id": id, "test": false, "locale": "en-us",
		"url": "https://www.ticketmaster.com/event/" + id,
		"images": []any{
			map[string]any{"ratio": "3_2", "url": "https://s1.ticketm.net/dam/a/" + id + "_3_2.jpg", "width": 305, "height": 203, "fallback": false},
			map[string]any{"ratio": "16_9", "url": "https://s1.ticketm.net/dam/a/" + id + "_16_9_1024.jpg", "width": 1024, "height": 576, "fallback": false},
			map[string]any{"ratio": "16_9", "url": "https://s1.ticketm.net/dam/c/fallback.jpg", "width": 1024, "height": 576, "fallback": true},
		},
		"dates": map[string]any{
			"start": map[string]any{
				"localDate": day, "localTime": "19:30:00", "dateTime": day + "T02:30:00Z",
				"dateTBD": false, "dateTBA": false, "timeTBA": false, "noSpecificTime": false,
			},
			"timezone": "America/Los_Angeles",
			"status":   map[string]any{"code": "onsale"},
		},
		"classifications": []any{map[string]any{"primary": true, "segment": map[string]any{"name": "Music"}}},
		"_embedded": map[string]any{
			"venues": []any{map[string]any{
				"name": "Fox Theater - Oakland", "timezone": "America/Los_Angeles",
				"city":     map[string]any{"name": "Oakland"},
				"state":    map[string]any{"name": "California", "stateCode": "CA"},
				"country":  map[string]any{"name": "United States Of America", "countryCode": "US"},
				"location": map[string]any{"longitude": "-122.27006", "latitude": "37.808376"},
			}},
			"attractions": attractions,
		},
	}
	if edit != nil {
		edit(event)
	}
	return event
}

func tmFixturePage(events ...map[string]any) []byte {
	page := map[string]any{
		"_links": map[string]any{"self": map[string]any{"href": "/discovery/v2/events.json"}},
		"page":   map[string]any{"size": 30, "totalElements": len(events), "totalPages": 1, "number": 0},
	}
	if len(events) > 0 {
		list := make([]any, 0, len(events))
		for _, e := range events {
			list = append(list, e)
		}
		page["_embedded"] = map[string]any{"events": list}
	}
	raw, _ := json.Marshal(page)
	return raw
}

func phoebeFixture() []byte {
	festival := []string{"Muse", "Phoebe Bridgers", "Bleachers", "beabadoobee", "Giant Rooks", "alt-J"}
	return tmFixturePage(
		tmFixtureEvent("G5vReal1", "Phoebe Bridgers: The Reunion Tour", []string{"Phoebe Bridgers"}, "2027-03-14", nil),
		tmFixtureEvent("G5vReal1", "Phoebe Bridgers: The Reunion Tour", []string{"Phoebe Bridgers"}, "2027-03-14", nil),
		tmFixtureEvent("G5vTrib1", "The Music of Phoebe Bridgers by Candlelight", []string{"Phoebe Bridgers", "Listen Up Strings"}, "2027-03-15", nil),
		tmFixtureEvent("G5vTrib2", "Motion Sickness: A Phoebe Bridgers Tribute", []string{"Motion Sickness - Phoebe Bridgers Tribute"}, "2027-03-16", nil),
		tmFixtureEvent("G5vFest1", "Outside Lands Music & Arts Festival - 3 Day Pass", festival, "2027-08-06", nil),
		tmFixtureEvent("G5vFest2", "Phoebe Fan Fest", []string{"DJ Garden State", "The Cozy Kids"}, "2027-03-17", nil),
		tmFixtureEvent("G5vPark1", "PARKING PASSES ONLY Phoebe Bridgers", []string{"Phoebe Bridgers"}, "2027-03-14", nil),
		tmFixtureEvent("G5vCanc1", "Phoebe Bridgers", []string{"Phoebe Bridgers"}, "2027-03-18", func(e map[string]any) {
			e["dates"].(map[string]any)["status"] = map[string]any{"code": "canceled"}
		}),
		tmFixtureEvent("G5vTBA01", "Phoebe Bridgers", []string{"Phoebe Bridgers"}, "2027-03-19", func(e map[string]any) {
			e["dates"].(map[string]any)["start"].(map[string]any)["dateTBA"] = true
		}),
		tmFixtureEvent("G5vNoTim", "Phoebe Bridgers with Julien Baker", []string{"Phoebe Bridgers", "Julien Baker"}, "2027-03-20", func(e map[string]any) {
			e["dates"].(map[string]any)["start"].(map[string]any)["timeTBA"] = true
		}),
		tmFixtureEvent("G5vObjTm", "Phoebe Bridgers", []string{"Phoebe Bridgers"}, "2027-04-02", func(e map[string]any) {
			e["dates"].(map[string]any)["start"].(map[string]any)["localTime"] = map[string]any{"hour": 20}
			venue := e["_embedded"].(map[string]any)["venues"].([]any)[0].(map[string]any)
			venue["name"] = "Red Rocks Amphitheatre"
			venue["location"] = map[string]any{"longitude": -105.2057, "latitude": 39.6654}
		}),
		map[string]any{"name": "Phoebe Bridgers", "id": "G5vNoLine", "dates": map[string]any{"start": map[string]any{"localDate": "2027-05-01"}}},
		map[string]any{"name": "broken", "id": 12345},
	)
}

func museFixture() []byte {
	festival := []string{"Muse", "Phoebe Bridgers", "Bleachers", "beabadoobee", "Giant Rooks", "alt-J"}
	return tmFixturePage(
		tmFixtureEvent("G5vMuse1", "Muse - Will Of The People World Tour", []string{"Muse"}, "2027-03-14", func(e map[string]any) {
			e["dates"].(map[string]any)["start"].(map[string]any)["localTime"] = "18:00:00"
		}),
		tmFixtureEvent("G5vFest1", "Outside Lands Music & Arts Festival - 3 Day Pass", festival, "2027-08-06", nil),
		tmFixtureEvent("G5vMuseum", "Museum Night", []string{"Museum Night"}, "2027-02-01", nil),
	)
}

type tmStub struct {
	srv      *httptest.Server
	requests atomic.Int32
	mu       sync.Mutex
	queries  []url.Values
}

func newTMStub(t *testing.T, handle func(q url.Values) (int, []byte)) *tmStub {
	t.Helper()
	stub := &tmStub{}
	stub.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		stub.requests.Add(1)
		q := r.URL.Query()
		stub.mu.Lock()
		stub.queries = append(stub.queries, q)
		stub.mu.Unlock()
		status, body := handle(q)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(body)
	}))
	t.Cleanup(stub.srv.Close)
	return stub
}

func newTestConcertService(endpoint, key string) *concertService {
	return newConcertService(concertsConfig{
		APIKey:     key,
		Endpoint:   endpoint,
		TTL:        time.Hour,
		Interval:   time.Millisecond,
		RetryAfter: 10 * time.Millisecond,
	})
}

type concertsResponse struct {
	Enabled  bool          `json:"enabled"`
	Source   string        `json:"source"`
	Concerts []concertJSON `json:"concerts"`
	Checked  []string      `json:"checked"`
	Failed   []string      `json:"failed"`
	Note     string        `json:"note"`
	Error    string        `json:"error"`
}

func getConcerts(t *testing.T, svc *concertService, query string) (int, concertsResponse, string) {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, "/concerts?"+query, nil)
	rr := httptest.NewRecorder()
	svc.handleConcerts(rr, req)
	var out concertsResponse
	_ = json.Unmarshal(rr.Body.Bytes(), &out)
	return rr.Code, out, rr.Body.String()
}

func TestConcertsDisabledWithoutKey(t *testing.T) {
	svc := newTestConcertService("http://127.0.0.1:1", "")
	code, out, _ := getConcerts(t, svc, "artist=Muse")
	if code != http.StatusOK || out.Enabled || len(out.Concerts) != 0 || out.Note == "" {
		t.Fatalf("code=%d out=%+v", code, out)
	}
}

func TestConcertsNeedsArtistsAndRealCoordinates(t *testing.T) {
	svc := newTestConcertService("http://127.0.0.1:1", "k3y")
	if code, _, _ := getConcerts(t, svc, ""); code != http.StatusBadRequest {
		t.Fatalf("no artists: code=%d", code)
	}
	for _, q := range []string{"artist=Muse&lat=abc&lon=1", "artist=Muse&lat=NaN&lon=1", "artist=Muse&lat=95&lon=1", "artist=Muse&lat=1"} {
		if code, _, _ := getConcerts(t, svc, q); code != http.StatusBadRequest {
			t.Fatalf("%s: code=%d", q, code)
		}
	}
}

func TestConcertsMatchLineupAndDropTributes(t *testing.T) {
	stub := newTMStub(t, func(q url.Values) (int, []byte) {
		switch q.Get("keyword") {
		case "Phoebe Bridgers":
			return http.StatusOK, phoebeFixture()
		case "Muse":
			return http.StatusOK, museFixture()
		default:
			return http.StatusOK, tmFixturePage()
		}
	})
	svc := newTestConcertService(stub.srv.URL, "k3y")
	code, out, body := getConcerts(t, svc,
		"artist=Phoebe%20Bridgers&artist=Tyler,%20The%20Creator&artists=Muse,phoebe%20bridgers&lat=37.8044&lon=-122.2712&radius=150")
	if code != http.StatusOK {
		t.Fatalf("code=%d body=%s", code, body)
	}
	if !out.Enabled || out.Source != "ticketmaster" {
		t.Fatalf("out=%+v", out)
	}
	if strings.Join(out.Checked, "|") != "Phoebe Bridgers|Tyler, The Creator|Muse" || len(out.Failed) != 0 {
		t.Fatalf("checked=%v failed=%v (a name with a comma survives, repeats asked once)", out.Checked, out.Failed)
	}
	var got []string
	for _, c := range out.Concerts {
		got = append(got, c.ID+"/"+c.Artist)
	}
	want := "tm:G5vMuse1/Muse|tm:G5vReal1/Phoebe Bridgers|tm:G5vNoTim/Phoebe Bridgers|tm:G5vObjTm/Phoebe Bridgers|tm:G5vFest1/Phoebe Bridgers|tm:G5vFest1/Muse"
	if strings.Join(got, "|") != want {
		t.Fatalf("concerts:\n got %s\nwant %s", strings.Join(got, "|"), want)
	}
	first := out.Concerts[1]
	if first.Title != "Phoebe Bridgers: The Reunion Tour" || first.Day != "2027-03-14" || first.Time != "19:30:00" ||
		first.TimeZone != "America/Los_Angeles" || first.Venue != "Fox Theater - Oakland" || first.City != "Oakland" ||
		first.Region != "CA" || first.CountryCode != "US" || first.TicketsURL != "https://www.ticketmaster.com/event/G5vReal1" ||
		first.Source != "ticketmaster" || first.IsFestival {
		t.Fatalf("show fields: %+v", first)
	}
	if first.Latitude == nil || *first.Latitude < 37.80 || *first.Latitude > 37.81 || first.Longitude == nil {
		t.Fatalf("coordinates sent as strings: %+v", first)
	}
	if !strings.HasSuffix(first.ImageURL, "_16_9_1024.jpg") {
		t.Fatalf("picture: %s", first.ImageURL)
	}
	if noTime := out.Concerts[2]; noTime.Time != "" {
		t.Fatalf("time to be announced: %+v", noTime)
	}
	if objTime := out.Concerts[3]; objTime.Time != "" || objTime.Latitude == nil || *objTime.Latitude < 39.6 {
		t.Fatalf("localTime object / numeric coordinates: %+v", objTime)
	}
	if fest := out.Concerts[4]; !fest.IsFestival {
		t.Fatalf("festival: %+v", fest)
	}

	stub.mu.Lock()
	defer stub.mu.Unlock()
	if len(stub.queries) != 3 {
		t.Fatalf("one search per artist, got %d", len(stub.queries))
	}
	for _, q := range stub.queries {
		if q.Get("apikey") != "k3y" || q.Get("classificationName") != "music" || q.Get("sort") != "date,asc" ||
			q.Get("locale") != "*" || q.Get("size") != "30" || q.Get("radius") != "150" || q.Get("unit") != "miles" ||
			!strings.HasPrefix(q.Get("geoPoint"), "9q9p") || q.Get("latlong") != "" {
			t.Fatalf("query: %v", q)
		}
	}
}

func TestConcertsCachePerArtistAndPlace(t *testing.T) {
	stub := newTMStub(t, func(q url.Values) (int, []byte) { return http.StatusOK, museFixture() })
	svc := newTestConcertService(stub.srv.URL, "k3y")
	if code, _, body := getConcerts(t, svc, "artist=Muse"); code != http.StatusOK {
		t.Fatalf("code=%d body=%s", code, body)
	}
	_, again, _ := getConcerts(t, svc, "artist=MUSE")
	if stub.requests.Load() != 1 {
		t.Fatalf("second ask should come from the cache, %d requests", stub.requests.Load())
	}
	if len(again.Concerts) == 0 || again.Concerts[0].Artist != "MUSE" {
		t.Fatalf("cached shows carry this listener's spelling: %+v", again.Concerts)
	}
	getConcerts(t, svc, "artist=Muse&lat=40.7&lon=-74.0")
	if stub.requests.Load() != 2 {
		t.Fatalf("another place is another search, %d requests", stub.requests.Load())
	}
	svc.now = func() time.Time { return time.Now().Add(2 * time.Hour) }
	getConcerts(t, svc, "artist=Muse")
	if stub.requests.Load() != 3 {
		t.Fatalf("expired entries are asked again, %d requests", stub.requests.Load())
	}
}

func TestConcertsRejectedKeyIsNotLeaked(t *testing.T) {
	stub := newTMStub(t, func(q url.Values) (int, []byte) {
		return http.StatusUnauthorized, []byte(`{"fault":{"faultstring":"Invalid ApiKey","detail":{"errorcode":"oauth.v2.InvalidApiKey"}}}`)
	})
	svc := newTestConcertService(stub.srv.URL, "s3cret-key")
	code, out, body := getConcerts(t, svc, "artist=Muse&artist=Bleachers&artist=Phoebe%20Bridgers")
	if code != http.StatusBadGateway || !strings.Contains(out.Error, "DROME_TICKETMASTER_API_KEY") {
		t.Fatalf("code=%d body=%s", code, body)
	}
	if strings.Contains(body, "s3cret-key") {
		t.Fatalf("the key leaked: %s", body)
	}
}

func TestConcertsUnreachableErrorHidesKey(t *testing.T) {
	svc := newTestConcertService("http://127.0.0.1:1/discovery/v2/events.json", "s3cret-key")
	code, _, body := getConcerts(t, svc, "artist=Muse")
	if code != http.StatusBadGateway {
		t.Fatalf("code=%d body=%s", code, body)
	}
	if strings.Contains(body, "s3cret-key") || strings.Contains(body, "apikey") {
		t.Fatalf("the request URL (and key) leaked: %s", body)
	}
}

func TestConcertsRetryOnceAfterRateLimit(t *testing.T) {
	var calls atomic.Int32
	stub := newTMStub(t, func(q url.Values) (int, []byte) {
		if calls.Add(1) == 1 {
			return http.StatusTooManyRequests, []byte(`{"fault":{"faultstring":"Spike arrest violation"}}`)
		}
		return http.StatusOK, museFixture()
	})
	svc := newTestConcertService(stub.srv.URL, "k3y")
	code, out, body := getConcerts(t, svc, "artist=Muse")
	if code != http.StatusOK || len(out.Concerts) != 2 || stub.requests.Load() != 2 {
		t.Fatalf("code=%d requests=%d body=%s", code, stub.requests.Load(), body)
	}
}

func TestConcertsPartialFailure(t *testing.T) {
	stub := newTMStub(t, func(q url.Values) (int, []byte) {
		if q.Get("keyword") == "Bleachers" {
			return http.StatusInternalServerError, []byte(`{}`)
		}
		return http.StatusOK, museFixture()
	})
	svc := newTestConcertService(stub.srv.URL, "k3y")
	code, out, body := getConcerts(t, svc, "artist=Muse&artist=Bleachers")
	if code != http.StatusOK || strings.Join(out.Checked, "|") != "Muse" || strings.Join(out.Failed, "|") != "Bleachers" {
		t.Fatalf("code=%d body=%s", code, body)
	}

	down := newTMStub(t, func(q url.Values) (int, []byte) { return http.StatusServiceUnavailable, []byte(`{}`) })
	svc = newTestConcertService(down.srv.URL, "k3y")
	if code, _, body := getConcerts(t, svc, "artist=Muse"); code != http.StatusBadGateway {
		t.Fatalf("all failed: code=%d body=%s", code, body)
	}
}

func TestConcertsNoResults(t *testing.T) {
	got, err := parseTicketmasterEvents(tmFixturePage(), "Nobody")
	if err != nil || len(got) != 0 {
		t.Fatalf("got=%v err=%v", got, err)
	}
	if _, err := parseTicketmasterEvents([]byte("not json"), "X"); err == nil {
		t.Fatal("garbage should be an error")
	}
}

func TestConcertArtistQuery(t *testing.T) {
	q := url.Values{
		"artist":  {"Tyler, The Creator", " Muse ", "", "muse"},
		"artists": {"Bleachers,The Beatles", "Beatles"},
	}
	got := strings.Join(concertArtists(q), "|")
	if got != "Tyler, The Creator|Muse|Bleachers|The Beatles" {
		t.Fatalf("artists: %s", got)
	}
	many := url.Values{}
	for i := 0; i < 60; i++ {
		many.Add("artist", "Artist "+string(rune('A'+i%26))+string(rune('a'+i/26)))
	}
	if n := len(concertArtists(many)); n != concertsMaxArtists {
		t.Fatalf("capped at %d, got %d", concertsMaxArtists, n)
	}
}

// Mirrors ios/scripts/test-concerts.swift so both sides agree.
func TestConcertArtistMatching(t *testing.T) {
	same := [][2]string{
		{"The Beatles", "Beatles"}, {"Beatles, The", "The Beatles"}, {"AC/DC", "ACDC"},
		{"Sigur Rós", "Sigur Ros"}, {"Florence + the Machine", "Florence and The Machine"},
		{"Simon & Garfunkel", "Simon and Garfunkel"}, {"alt‐J", "alt-J"}, {"Beyoncé", "BEYONCE"},
		{"Guns N' Roses", "Guns N Roses"}, {"Tyler, The Creator", "Tyler, the Creator"},
		{"ＭＵＳＥ", "Muse"}, {"!!!", "!!!"}, {"The The", "The The"},
	}
	for _, pair := range same {
		if !sameConcertArtist(pair[0], pair[1]) {
			t.Errorf("%q should be %q", pair[0], pair[1])
		}
	}
	different := [][2]string{
		{"Taylor Swift", "Taylor Swift Tribute"}, {"Muse", "Museum Night"}, {"Muse", "Amuse"},
		{"Phoebe Bridgers", "Phoebe"}, {"Prince", "The Revolution"}, {"!!!", "Chk Chk Chk"},
		{"The The", "The"}, {"", ""},
	}
	for _, pair := range different {
		if sameConcertArtist(pair[0], pair[1]) {
			t.Errorf("%q should not be %q", pair[0], pair[1])
		}
	}
}

func TestConcertTributes(t *testing.T) {
	dropped := [][2]string{
		{"The Music of Taylor Swift", "Taylor Swift"}, {"Candlelight: The Best of Coldplay", "Coldplay"},
		{"Candlelight: Coldplay", "Coldplay"}, {"A Tribute to Prince", "Prince"},
		{"Taylor Swift Tribute Night", "Taylor Swift"}, {"Taylor Swift Night", "Taylor Swift"},
		{"Taylor Swift Dance Party", "Taylor Swift"}, {"Olivia Rodrigo vs Taylor Swift", "Taylor Swift"},
		{"Olivia Rodrigo vs Taylor Swift", "Olivia Rodrigo"}, {"Parking: Muse", "Muse"},
		{"Muse - VIP Packages", "Muse"}, {"PARKING PASSES ONLY Phoebe Bridgers", "Phoebe Bridgers"},
		{"Outside Lands 2027 - Car Camping", "Muse"}, {"Purple Rain: A Tribute", "Prince"},
		{"An Evening of Elton John", "Elton John"}, {"The Jimi Hendrix Experience", "Jimi Hendrix"},
	}
	for _, c := range dropped {
		if !isTributeOrAddOn(c[0], c[1]) {
			t.Errorf("should drop %q for %s", c[0], c[1])
		}
	}
	kept := [][2]string{
		{"Coldplay: Music of the Spheres World Tour", "Coldplay"}, {"Muse - Will Of The People World Tour", "Muse"},
		{"Phoebe Bridgers: The Reunion Tour", "Phoebe Bridgers"}, {"The Revolution: A Tribute to Prince", "The Revolution"},
		{"Billy Strings - Night 2", "Billy Strings"}, {"Billy Strings Night One", "Billy Strings"},
		{"An Evening with Elton John", "Elton John"}, {"Outside Lands Music & Arts Festival 2027", "Muse"},
		{"Karaoke Kalk", "Karaoke Kalk"}, {"Phish", "Phish"}, {"", "Phish"},
	}
	for _, c := range kept {
		if isTributeOrAddOn(c[0], c[1]) {
			t.Errorf("should keep %q for %s", c[0], c[1])
		}
	}
}

func TestGeohash(t *testing.T) {
	if got := geohash(57.64911, 10.40744, 11); got != "u4pruydqqvj" {
		t.Fatalf("reference geohash: %s", got)
	}
	if got := geohash(37.8, -122.27, 7); got != "9q9p19m" {
		t.Fatalf("Oakland: %s (the app's test expects the same)", got)
	}
}

func TestConcertsRouteNeedsAuth(t *testing.T) {
	srv := &server{navidrome: newNavidromeVerifier("http://127.0.0.1:1", time.Minute)}
	rr := httptest.NewRecorder()
	srv.routes().ServeHTTP(rr, httptest.NewRequest(http.MethodGet, "/concerts?artist=Muse", nil))
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("code=%d body=%s", rr.Code, rr.Body.String())
	}
}

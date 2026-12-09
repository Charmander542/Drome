package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// fakeSpotify answers the token + Web API calls albumTracks makes, so the
// handler runs end to end without touching the network.
type fakeSpotify struct {
	t     *testing.T
	paths []string
}

func (f *fakeSpotify) RoundTrip(r *http.Request) (*http.Response, error) {
	f.paths = append(f.paths, r.URL.Path)
	body := ""
	switch {
	case r.URL.Host == "accounts.spotify.com":
		body = `{"access_token":"tok","expires_in":3600}`
	case r.URL.Path == "/v1/albums/4LH4d3cOWNNsVw41Gqt2kv":
		body = `{"name":"The Dark Side of the Moon","artists":[{"name":"Pink Floyd"}],
			"images":[{"url":"https://i.scdn.co/cover","width":640,"height":640}],
			"tracks":{"total":3},"external_ids":{"upc":"0123"}}`
	case r.URL.Path == "/v1/albums/4LH4d3cOWNNsVw41Gqt2kv/tracks":
		body = `{"total":3,"items":[
			{"id":"aaaaaaaaaaaaaaaaaaaaaa","name":"Speak to Me","artists":[{"name":"Pink Floyd"}],"track_number":1,"disc_number":1,"duration_ms":67000},
			{"id":"bbbbbbbbbbbbbbbbbbbbbb","name":"Breathe (In the Air)","artists":[{"name":"Pink Floyd"}],"track_number":2,"disc_number":1,"duration_ms":169000},
			{"id":"cccccccccccccccccccccc","name":"Money","artists":[{"name":"Pink Floyd"}],"track_number":1,"disc_number":2,"duration_ms":382000}
		]}`
	case r.URL.Path == "/v1/tracks":
		body = `{"tracks":[
			{"id":"aaaaaaaaaaaaaaaaaaaaaa","name":"Speak to Me","artists":[{"name":"Pink Floyd"}],
			 "album":{"id":"4LH4d3cOWNNsVw41Gqt2kv","name":"The Dark Side of the Moon"},"external_ids":{"isrc":"GBN9Y1100001"}}
		]}`
	default:
		f.t.Errorf("unexpected Spotify call %s %s", r.Method, r.URL.String())
		return &http.Response{StatusCode: 404, Body: io.NopCloser(strings.NewReader(`{}`)), Header: http.Header{}}, nil
	}
	return &http.Response{
		StatusCode: 200,
		Body:       io.NopCloser(strings.NewReader(body)),
		Header:     http.Header{"Content-Type": {"application/json"}},
		Request:    r,
	}, nil
}

func TestHandleAlbumTracksListsSpotifyAlbum(t *testing.T) {
	fake := &fakeSpotify{t: t}
	sp := newSpotifyClient("id", "secret", "US")
	sp.http = &http.Client{Transport: fake}
	srv := &server{spotify: sp}

	req := httptest.NewRequest(http.MethodGet, "/spotify/album/4LH4d3cOWNNsVw41Gqt2kv/tracks", nil)
	req.SetPathValue("id", "4LH4d3cOWNNsVw41Gqt2kv")
	rr := httptest.NewRecorder()
	srv.handleAlbumTracks(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	var out struct {
		AlbumID     string           `json:"albumId"`
		Name        string           `json:"name"`
		AlbumArtist string           `json:"albumArtist"`
		CoverURL    string           `json:"coverUrl"`
		Tracks      []albumTrackJSON `json:"tracks"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	if out.AlbumID != "4LH4d3cOWNNsVw41Gqt2kv" || out.Name != "The Dark Side of the Moon" || out.AlbumArtist != "Pink Floyd" {
		t.Fatalf("album meta = %+v", out)
	}
	if len(out.Tracks) != 3 {
		t.Fatalf("tracks = %+v", out.Tracks)
	}
	money := out.Tracks[2]
	if money.Title != "Money" || money.TrackNumber != 1 || money.DiscNumber != 2 || money.DurationMs != 382000 {
		t.Fatalf("disc 2 track = %+v", money)
	}
	if money.SpotifyURL != "https://open.spotify.com/track/cccccccccccccccccccccc" {
		t.Fatalf("spotifyUrl = %q", money.SpotifyURL)
	}
	if out.Tracks[0].ISRC != "GBN9Y1100001" {
		t.Fatalf("hydrated isrc = %q", out.Tracks[0].ISRC)
	}
	// Read only: nothing but Spotify lookups (no wishlist store on this server).
	for _, p := range fake.paths {
		if !strings.HasPrefix(p, "/v1/") && p != "/api/token" {
			t.Fatalf("unexpected call %q", p)
		}
	}
}

func TestHandleAlbumTracksRejectsBadID(t *testing.T) {
	srv := &server{spotify: newSpotifyClient("", "", "US")}
	for _, id := range []string{"", "abc", "spotify:album:4LH4d3cOWNNsVw41Gqt2kv", "../wishlist"} {
		req := httptest.NewRequest(http.MethodGet, "/spotify/album/x/tracks", nil)
		req.SetPathValue("id", id)
		rr := httptest.NewRecorder()
		srv.handleAlbumTracks(rr, req)
		if rr.Code != http.StatusBadRequest {
			t.Fatalf("id %q: status=%d", id, rr.Code)
		}
	}
}

func TestAlbumTracksJSONEmptyListIsArray(t *testing.T) {
	raw, _ := json.Marshal(albumTracksJSON("x", "", "", "", nil))
	if !strings.Contains(string(raw), `"tracks":[]`) {
		t.Fatalf("want empty array, got %s", raw)
	}
}

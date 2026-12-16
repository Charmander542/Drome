package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
)

func newLinkShareServer(t *testing.T) (*server, *wishlistStore) {
	t.Helper()
	store, err := openStore(filepath.Join(t.TempDir(), "share.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	return &server{store: store}, store
}

func createLinkShare(t *testing.T, srv *server, user string, body map[string]string) (*httptest.ResponseRecorder, map[string]string) {
	t.Helper()
	raw, _ := json.Marshal(body)
	req := withRequestUser(httptest.NewRequest(http.MethodPost, "/share/link", bytes.NewReader(raw)), user)
	req.Host = "boop.example"
	rr := httptest.NewRecorder()
	srv.handleCreateLinkShare(rr, req)
	var out map[string]string
	_ = json.Unmarshal(rr.Body.Bytes(), &out)
	return rr, out
}

func TestLinkShareCreateAndPage(t *testing.T) {
	srv, _ := newLinkShareServer(t)
	cover := base64.StdEncoding.EncodeToString([]byte("\xff\xd8\xff fake jpeg"))
	rr, out := createLinkShare(t, srv, "ann", map[string]string{
		"kind":            "album",
		"ref":             "al-42",
		"title":           "Blue & Gold <Deluxe>",
		"subtitle":        "Some Band",
		"detail":          "2019 · 12 songs",
		"accent":          "#F2E6C9",
		"deep":            "drome://album/al-42",
		"coverJpegBase64": cover,
	})
	if rr.Code != http.StatusCreated {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	token := out["token"]
	if token == "" || out["url"] != "http://boop.example/s/"+token+"?albumId=al-42" {
		t.Fatalf("response = %+v", out)
	}

	// The same person sharing the same album again keeps the link.
	_, again := createLinkShare(t, srv, "ann", map[string]string{
		"kind": "album", "ref": "al-42", "title": "Blue & Gold", "deep": "drome://album/al-42",
	})
	if again["token"] != token {
		t.Fatalf("re-share made a new token: %s vs %s", again["token"], token)
	}
	// Someone else gets their own.
	_, bob := createLinkShare(t, srv, "bob", map[string]string{
		"kind": "album", "ref": "al-42", "title": "Blue & Gold", "deep": "drome://album/al-42",
	})
	if bob["token"] == token {
		t.Fatal("two people share one token")
	}

	req := httptest.NewRequest(http.MethodGet, "/s/"+token, nil)
	req.SetPathValue("token", token)
	req.Host = "boop.example"
	page := httptest.NewRecorder()
	srv.handleTrackSharePage(page, req)
	if page.Code != http.StatusOK {
		t.Fatalf("page status=%d", page.Code)
	}
	html := page.Body.String()
	for _, want := range []string{
		`<h1>Blue &amp; Gold</h1>`, // the re-share's title wins
		`<p class="kind">Album</p>`,
		`og:type" content="music.album"`,
		`href="drome://album/al-42"`,
		// Versioned by the cover's size, so a new cover gets a new URL.
		`og:image" content="http://boop.example/s/` + token + `/cover?v=13"`,
		`--accent: #F2E6C9`,
		`--on-accent: #111118`,
		`Open in Boop`,
	} {
		if !strings.Contains(html, want) {
			t.Fatalf("page missing %q\n%s", want, html)
		}
	}
	if !strings.Contains(html, `location.replace("drome:\/\/album\/al-42")`) &&
		!strings.Contains(html, `location.replace("drome://album/al-42")`) {
		t.Fatalf("page doesn't send the app link:\n%s", html)
	}

	// The cover kept from the first share.
	coverReq := httptest.NewRequest(http.MethodGet, "/s/"+token+"/cover", nil)
	coverReq.SetPathValue("token", token)
	coverRR := httptest.NewRecorder()
	srv.handleTrackShareCover(coverRR, coverReq)
	if coverRR.Code != http.StatusOK || !strings.HasPrefix(coverRR.Body.String(), "\xff\xd8\xff") {
		t.Fatalf("cover status=%d", coverRR.Code)
	}

	// The app asks for JSON to route a universal link.
	jsonReq := httptest.NewRequest(http.MethodGet, "/s/"+token, nil)
	jsonReq.SetPathValue("token", token)
	jsonReq.Header.Set("Accept", "application/json")
	jsonRR := httptest.NewRecorder()
	srv.handleTrackSharePage(jsonRR, jsonReq)
	if jsonRR.Header().Get("Vary") != "Accept" || jsonRR.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("json headers = %v", jsonRR.Header())
	}
	var info map[string]string
	if err := json.Unmarshal(jsonRR.Body.Bytes(), &info); err != nil {
		t.Fatal(err)
	}
	if info["kind"] != "album" || info["deep"] != "drome://album/al-42" || info["ref"] != "al-42" {
		t.Fatalf("json = %+v", info)
	}
}

func TestLinkShareChallengeKeepsItsLinkIntact(t *testing.T) {
	srv, _ := newLinkShareServer(t)
	deep := "drome://game?c=eyJraW5kIjoic25pcHBldCJ9-_x"
	rr, out := createLinkShare(t, srv, "ann", map[string]string{
		"kind":     "game",
		"ref":      "0123456789abcdef",
		"title":    "ann challenged you",
		"subtitle": "Snippet · Daily #16",
		"detail":   "Score to beat: 4,200",
		"deep":     deep,
	})
	if rr.Code != http.StatusCreated {
		t.Fatalf("status=%d body=%s", rr.Code, rr.Body.String())
	}
	// No ref in the URL: the app asks the page for the link.
	if strings.Contains(out["url"], "?") {
		t.Fatalf("challenge URL carries a query: %s", out["url"])
	}
	req := httptest.NewRequest(http.MethodGet, "/s/"+out["token"], nil)
	req.SetPathValue("token", out["token"])
	page := httptest.NewRecorder()
	srv.handleTrackSharePage(page, req)
	html := page.Body.String()
	for _, want := range []string{`href="` + deep + `"`, `Take the challenge`, `Boop Arcade`, `Score to beat: 4,200`} {
		if !strings.Contains(html, want) {
			t.Fatalf("challenge page missing %q\n%s", want, html)
		}
	}
	if strings.Contains(html, "og:image") {
		t.Fatal("no cover was sent, but the page claims one")
	}
}

func TestLinkShareRejectsBadInput(t *testing.T) {
	srv, _ := newLinkShareServer(t)
	cases := []map[string]string{
		{"kind": "website", "ref": "x", "title": "x", "deep": "drome://x"},           // unknown kind
		{"kind": "album", "ref": "", "title": "x", "deep": "drome://album/x"},        // no ref
		{"kind": "album", "ref": "x", "title": "x", "deep": "https://evil.example/"}, // not the app
		{"kind": "album", "ref": "x", "title": "x", "deep": "javascript:alert(1)"},   // not the app
		{"kind": "album", "ref": "x", "title": "", "deep": "drome://album/x"},        // no title
		{"kind": "game", "ref": "x", "title": "x", "deep": "drome://game?c=" + strings.Repeat("a", 5000)},
		// The page says one thing, the link opens another.
		{"kind": "album", "ref": "x", "title": "x", "deep": "drome://radio?url=http://evil.example/stream"},
		{"kind": "album", "ref": "x", "title": "x", "deep": "drome://album/y"},
		{"kind": "playlist", "ref": "p1", "title": "x", "deep": "drome://album/p1"},
		// Not a JPEG.
		{"kind": "album", "ref": "x", "title": "x", "deep": "drome://album/x",
			"coverJpegBase64": base64.StdEncoding.EncodeToString([]byte("<svg onload=alert(1)>"))},
	}
	for i, body := range cases {
		rr, _ := createLinkShare(t, srv, "ann", body)
		if rr.Code != http.StatusBadRequest {
			t.Fatalf("case %d: status=%d body=%s", i, rr.Code, rr.Body.String())
		}
	}
}

func TestLinkSharePageEscapesText(t *testing.T) {
	html, err := linkSharePageHTML(linkSharePage{
		Kind:     shareKinds["playlist"],
		Title:    `</title><script>alert(1)</script>`,
		Subtitle: `"quoted" & more`,
		PageURL:  "https://boop.example/s/abc?playlist=1",
		Deep:     "drome://playlist/1",
		Accent:   "red; background:url(x)",
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(html, "<script>alert(1)</script>") {
		t.Fatal("title not escaped")
	}
	if strings.Contains(html, "background:url(x)") {
		t.Fatal("a bad accent reached the CSS")
	}
	if !strings.Contains(html, "--accent: #3D7EFF") {
		t.Fatal("bad accent should fall back to the default")
	}
}

func TestLinkShareURLEncodesSpacesForIOS(t *testing.T) {
	got := linkShareURL("https://boop.example", &linkShare{Token: "t", Kind: "artist", Ref: "a b+c"})
	if got != "https://boop.example/s/t?artistId=a%20b%2Bc" {
		t.Fatalf("url = %s", got)
	}
}

func TestSongSharePageDropsBadAccent(t *testing.T) {
	srv, store := newLinkShareServer(t)
	if err := store.upsertTrackShare(&trackShare{SongID: "s1", Title: "Song", Accent: "red;}body{background:url(//evil/x)}"}); err != nil {
		t.Fatal(err)
	}
	sh, err := store.trackShare(func() string {
		var token string
		_ = store.db.QueryRow(`SELECT token FROM track_shares WHERE song_id = 's1'`).Scan(&token)
		return token
	}())
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, "/s/"+sh.Token, nil)
	req.SetPathValue("token", sh.Token)
	rr := httptest.NewRecorder()
	srv.handleTrackSharePage(rr, req)
	if strings.Contains(rr.Body.String(), "evil") {
		t.Fatal("a bad accent reached the song page")
	}
}

func TestUnknownShareTokenIs404(t *testing.T) {
	srv, _ := newLinkShareServer(t)
	req := httptest.NewRequest(http.MethodGet, "/s/nope", nil)
	req.SetPathValue("token", "nope")
	rr := httptest.NewRecorder()
	srv.handleTrackSharePage(rr, req)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("status=%d", rr.Code)
	}
}

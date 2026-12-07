package main

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMagnetInfoHash(t *testing.T) {
	hexHash := "c12fe1c06bba254a9dc9f519b335aa7c1367a88a"
	if got := magnetInfoHash("magnet:?xt=urn:btih:" + hexHash + "&dn=x"); got != hexHash {
		t.Fatalf("hex: %q", got)
	}
	// base32 of the same 20 bytes
	if got := magnetInfoHash("magnet:?xt=urn:btih:YEX6DQDLXISUVHOJ6UM3GNNKPQJWPKEK"); got != hexHash {
		t.Fatalf("base32: %q", got)
	}
	if got := magnetInfoHash("https://example.com/x.torrent"); got != "" {
		t.Fatalf("non-magnet: %q", got)
	}
}

func TestTorrentInfoHash(t *testing.T) {
	info := "d6:lengthi12e4:name5:a.txt12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaae"
	data := []byte("d8:announce14:http://tracker4:info" + info + "e")
	want := sha1.Sum([]byte(info))
	got, err := torrentInfoHash(data)
	if err != nil || got != hex.EncodeToString(want[:]) {
		t.Fatalf("got %q err %v", got, err)
	}
	if _, err := torrentInfoHash([]byte("<html>")); err == nil {
		t.Fatal("html should not parse as a torrent")
	}
}

func TestResolveTorrentLinkRedirectToMagnet(t *testing.T) {
	magnet := "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a"
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, magnet, http.StatusFound)
	}))
	defer ts.Close()
	res, err := resolveTorrentLink(context.Background(), ts.URL+"/dl")
	if err != nil || res.Magnet != magnet || res.InfoHash != "c12fe1c06bba254a9dc9f519b335aa7c1367a88a" {
		t.Fatalf("res=%+v err=%v", res, err)
	}
}

func TestTitleMatchAndAuthor(t *testing.T) {
	if r := titleMatchRatio("Project Hail Mary", "Andy Weir - Project Hail Mary (Unabridged) [M4B]"); r < 0.85 {
		t.Fatalf("ratio %v", r)
	}
	if r := titleMatchRatio("The Way of Kings", "Words of Radiance"); r >= 0.85 {
		t.Fatalf("different book matched: %v", r)
	}
	if r := titleMatchRatio("Book Two", "Book II"); r < 0.85 {
		t.Fatalf("roman numeral canonicalisation: %v", r)
	}
	if !releaseMentionsAuthor("Weir, Andy", "Project Hail Mary - Andy Weir", "") {
		t.Fatal("surname from 'Last, First'")
	}
	if !looksLikeBundle("Stormlight Archive Books 1-4") || looksLikeBundle("Dune (Complete and Unabridged)") {
		t.Fatal("bundle detection")
	}
	if !looksDerivative("Atomic Habits", "Summary of Atomic Habits") || looksDerivative("Atomic Habits", "Atomic Habits (Unabridged)") {
		t.Fatal("derivative detection")
	}
}

func TestComputeSearchTitle(t *testing.T) {
	cases := map[[3]string]string{
		{"Mistborn: The Final Empire", "", "Mistborn"}:  "The Final Empire",
		{"Mistborn: Book One", "", "Mistborn"}:          "Mistborn: Book One",
		{"Circe: A Novel", "", ""}:                      "Circe",
		{"The Hobbit, or There and Back Again", "", ""}: "The Hobbit",
		{"Sapiens (Illustrated Edition)", "", ""}:       "Sapiens",
	}
	for in, want := range cases {
		if got := computeSearchTitle(in[0], in[1], in[2]); got != want {
			t.Errorf("%v → %q, want %q", in, got, want)
		}
	}
	if got := simplifyAuthorForSearch("Tolkien, J. R. R."); got != "Tolkien" {
		t.Errorf("simplify: %q", got)
	}
}

func TestDetectFormatAndKind(t *testing.T) {
	cases := map[string]string{
		"Andy Weir - Project Hail Mary [M4B]": "m4b",
		"Project.Hail.Mary.2021.Retail.EPUB":  "epub",
		"Project Hail Mary (2021) mp3 64kbps": "mp3",
		"Project Hail Mary by Andy Weir.azw3": "azw3",
	}
	for title, want := range cases {
		if got := detectFormat(title); got != want {
			t.Errorf("%q → %q want %q", title, got, want)
		}
	}
	if k := releaseKind(bookRelease{Title: "X Unabridged"}); k != "audiobook" {
		t.Errorf("kind %q", k)
	}
	if k := releaseKind(bookRelease{Title: "X", categories: []int{7020}}); k != "ebook" {
		t.Errorf("kind %q", k)
	}
}

func TestRankBookReleases(t *testing.T) {
	book := bookMeta{Title: "Project Hail Mary", Authors: []string{"Andy Weir"}}
	rels := []bookRelease{
		{Source: "a", Title: "Project Hail Mary - Andy Weir [MP3]", Size: 900 << 20, Seeders: 40, link: "magnet:1"},
		{Source: "a", Title: "Project Hail Mary - Andy Weir [M4B]", Size: 950 << 20, Seeders: 12, link: "magnet:2"},
		{Source: "a", Title: "Summary of Project Hail Mary", Size: 30 << 20, Seeders: 90, link: "magnet:3"},
		{Source: "a", Title: "The Martian - Andy Weir [M4B]", Size: 800 << 20, Seeders: 99, link: "magnet:4"},
		{Source: "a", Title: "Project Hail Mary [EPUB]", Size: 3 << 20, Seeders: 50, link: "magnet:5"},
		{Source: "a", Title: "Project Hail Mary (German Edition) Hörbuch M4B", Size: 900 << 20, Seeders: 80, link: "magnet:6"},
	}
	got := rankBookReleases(rels, book, "Project Hail Mary", "audiobook", "en")
	if len(got) != 3 {
		for _, r := range got {
			t.Logf("%s %v", r.Title, r.Score)
		}
		t.Fatalf("want 3 audiobook releases, got %d", len(got))
	}
	if got[0].Format != "m4b" || !got[0].AuthorMatch {
		t.Fatalf("m4b with author should rank first: %+v", got[0])
	}
	if got[len(got)-1].Language != "de" {
		t.Fatalf("German edition should rank last: %+v", got[len(got)-1])
	}
	if got[0].ID == "" || got[0].ID == got[1].ID {
		t.Fatal("release ids must be set and unique")
	}
}

func TestTorznabParse(t *testing.T) {
	feed := `<?xml version="1.0"?><rss xmlns:torznab="http://torznab.com/schemas/2015/feed"><channel>
<item><title>Project Hail Mary by Andy Weir</title><link>http://x/dl/1</link><size>1000</size>
<category>3030</category><jackettindexer id="t">TestIdx</jackettindexer>
<torznab:attr name="seeders" value="7"/><torznab:attr name="peers" value="10"/>
<torznab:attr name="magneturl" value="magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a"/></item>
</channel></rss>`
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("t") != "search" || r.URL.Query().Get("q") != "Project Hail Mary" {
			t.Errorf("bad query %s", r.URL.RawQuery)
		}
		_, _ = w.Write([]byte(feed))
	}))
	defer ts.Close()
	s := newBookReleaseSearch(booksConfig{}, nil)
	out, err := s.torznab(context.Background(), "Feed", ts.URL+"/api", "k", "Project Hail Mary", "audiobook")
	if err != nil || len(out) != 1 {
		t.Fatalf("out=%v err=%v", out, err)
	}
	r := out[0]
	if r.Title != "Project Hail Mary" || r.Seeders != 7 || r.Leechers != 3 || r.Indexer != "TestIdx" || r.link[:7] != "magnet:" || r.categories[0] != 3030 {
		t.Fatalf("parsed %+v", r)
	}
}

func TestPickAudiobookFilesAndImport(t *testing.T) {
	dir := t.TempDir()
	staging := filepath.Join(dir, ".incoming", "7", "Book")
	_ = os.MkdirAll(staging, 0o755)
	big := make([]byte, 300<<10)
	for _, n := range []string{"Part 10.mp3", "Part 2.mp3", "Part 1.mp3", "cover.jpg"} {
		_ = os.WriteFile(filepath.Join(staging, n), big, 0o644)
	}
	files, _ := listStaged(filepath.Join(dir, ".incoming", "7"))
	parts := pickAudiobookFiles(files)
	if len(parts) != 3 || filepath.Base(parts[0].Rel) != "Part 1.mp3" || filepath.Base(parts[2].Rel) != "Part 10.mp3" {
		t.Fatalf("parts %+v", parts)
	}
	// Ebook import: hardlink + sidecar into Author/Title.
	_ = os.WriteFile(filepath.Join(staging, "Project Hail Mary.epub"), big, 0o644)
	cfg := booksConfig{Dir: dir, Incoming: ".incoming"}
	j := bookJob{ID: 7, Kind: "ebook", Book: bookMeta{Title: "Project Hail Mary", Authors: []string{"Andy Weir"}}}
	rel, err := importBookJob(context.Background(), cfg, j)
	if err != nil || rel != filepath.Join("Andy Weir", "Project Hail Mary") {
		t.Fatalf("rel=%q err=%v", rel, err)
	}
	if _, err := os.Stat(filepath.Join(dir, rel, "Project Hail Mary.epub")); err != nil {
		t.Fatal("epub not placed")
	}
	shelf := scanShelf(cfg)
	if len(shelf) != 1 || shelf[0].Title != "Project Hail Mary" || shelf[0].Format != "epub" {
		t.Fatalf("shelf %+v", shelf)
	}
	if _, ok := matchShelfBook(shelf, "Project Hail Mary (Unabridged)", "Andy Weir"); !ok {
		t.Fatal("audiobook title should match its EPUB sidecar")
	}
}

func TestMergeBookMetas(t *testing.T) {
	hc := []bookMeta{{ID: "hardcover:1", Title: "Project Hail Mary", Authors: []string{"Andy Weir"}, Series: ""}}
	ol := []bookMeta{
		{ID: "openlibrary:OL1W", Title: "Project Hail Mary", Authors: []string{"Andy Weir"}, ISBN: "9780593135204", CoverURL: "c"},
		{ID: "openlibrary:OL2W", Title: "The Martian", Authors: []string{"Andy Weir"}},
	}
	got := mergeBookMetas([][]bookMeta{hc, ol})
	if len(got) != 2 || got[0].ID != "hardcover:1" || got[0].ISBN != "9780593135204" || got[0].CoverURL != "c" {
		t.Fatalf("merged %+v", got)
	}
}

func TestQbitAddRefused(t *testing.T) {
	cases := map[string]bool{
		"Ok.":    false,
		"Fails.": true,
		`{"failure_count":0,"pending_count":1,"success_count":0}`: false,
		`{"failure_count":0,"pending_count":0,"success_count":1}`: false,
		`{"failure_count":1,"pending_count":0,"success_count":0}`: true,
		"": false,
	}
	for body, want := range cases {
		if got := qbitAddRefused([]byte(body)); got != want {
			t.Errorf("qbitAddRefused(%q) = %v, want %v", body, got, want)
		}
	}
}

func TestMagnetInPage(t *testing.T) {
	page := []byte(`<a href="magnet:?xt=urn:btih:0F54898DC1B8E49D96E32827377F651EA6C935AF&amp;dn=Project+Hail+Mary&amp;tr=udp%3A%2F%2Ft">Magnet</a>`)
	m := magnetInPage(page)
	if magnetInfoHash(m) != "0f54898dc1b8e49d96e32827377f651ea6c935af" || strings.Contains(m, "&amp;") {
		t.Fatalf("magnetInPage = %q", m)
	}
	if magnetInPage([]byte("<html>nothing</html>")) != "" {
		t.Fatal("expected no magnet")
	}
}

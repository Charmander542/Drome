package main

// Release search for a chosen book across Prowlarr, Jackett, plain Torznab
// feeds and qBittorrent's own search plugins — Shelfmark's "universal" flow:
// search by title only (indexers AND their terms), then match and rank the
// releases against the book locally.

import (
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type bookRelease struct {
	ID          string  `json:"id"`
	Source      string  `json:"source"`  // Prowlarr | Jackett | <feed name> | qBittorrent
	Indexer     string  `json:"indexer"` // site/indexer that has it
	Title       string  `json:"title"`
	Size        int64   `json:"size"`
	Seeders     int     `json:"seeders"` // -1 unknown
	Leechers    int     `json:"leechers"`
	Format      string  `json:"format,omitempty"` // m4b, mp3, epub, …
	Kind        string  `json:"kind"`             // audiobook | ebook | unknown
	Language    string  `json:"language,omitempty"`
	Published   string  `json:"published,omitempty"`
	InfoURL     string  `json:"infoUrl,omitempty"`
	AuthorMatch bool    `json:"authorMatch"`
	Pack        bool    `json:"pack"`
	Score       float64 `json:"score"`
	InfoHash    string  `json:"-"`

	link       string
	categories []int
	author     string // indexer-provided author attr
}

type bookReleaseSearch struct {
	cfg    booksConfig
	qbit   *qbitClient
	client *http.Client

	mu    sync.Mutex
	cache map[string]cachedRelease
}

type cachedRelease struct {
	at   time.Time
	rel  bookRelease
	link string
}

func newBookReleaseSearch(cfg booksConfig, qbit *qbitClient) *bookReleaseSearch {
	return &bookReleaseSearch{cfg: cfg, qbit: qbit, client: &http.Client{Timeout: 35 * time.Second}, cache: map[string]cachedRelease{}}
}

// lookup returns a release (and its private download link) from a recent search.
func (s *bookReleaseSearch) lookup(id string) (bookRelease, string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	c, ok := s.cache[id]
	if !ok || time.Since(c.at) > 3*time.Hour {
		return bookRelease{}, "", false
	}
	return c.rel, c.link, true
}

func (s *bookReleaseSearch) remember(rels []bookRelease) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	for id, c := range s.cache {
		if now.Sub(c.at) > 3*time.Hour {
			delete(s.cache, id)
		}
	}
	for _, r := range rels {
		s.cache[r.ID] = cachedRelease{at: now, rel: r, link: r.link}
	}
}

type sourceInfo struct {
	Name   string `json:"name"`
	Kind   string `json:"kind"`
	OK     bool   `json:"ok"`
	Detail string `json:"detail,omitempty"`
}

func (s *bookReleaseSearch) describe(ctx context.Context) []sourceInfo {
	var out []sourceInfo
	if s.cfg.ProwlarrURL != "" {
		out = append(out, sourceInfo{Name: "Prowlarr", Kind: "prowlarr", OK: s.cfg.ProwlarrKey != ""})
	}
	if s.cfg.JackettURL != "" {
		out = append(out, sourceInfo{Name: "Jackett", Kind: "jackett", OK: s.cfg.JackettKey != ""})
	}
	for _, f := range s.cfg.TorznabFeeds {
		out = append(out, sourceInfo{Name: f.Name, Kind: "torznab", OK: true})
	}
	if s.cfg.QbitSearch {
		info := sourceInfo{Name: "qBittorrent search", Kind: "qbittorrent"}
		if plugins, err := s.qbit.searchPlugins(ctx); err != nil {
			info.Detail = err.Error()
		} else {
			n := 0
			for _, p := range plugins {
				if p.Enabled {
					n++
				}
			}
			info.OK = n > 0
			info.Detail = fmt.Sprintf("%d search plugin(s) enabled", n)
		}
		out = append(out, info)
	}
	return out
}

// find searches every source for releases of book and returns them ranked.
func (s *bookReleaseSearch) find(ctx context.Context, book bookMeta, kind string) ([]bookRelease, []bookSearchError) {
	title := book.SearchTitle
	if title == "" {
		title = computeSearchTitle(book.Title, book.Subtitle, book.Series)
	}
	title = stripBookTitleNoise(title)
	author := book.SearchAuthor
	if author == "" && len(book.Authors) > 0 {
		author = simplifyAuthorForSearch(book.Authors[0])
	}
	// Indexers AND their terms, so send the title alone; very short titles
	// ("It", "Dune") get the author's surname so public sites aren't swamped.
	query := title
	if len(significantTokens(title)) <= 1 && author != "" {
		query = title + " " + authorSurname(author)
	}

	type job struct {
		name string
		run  func() ([]bookRelease, error)
	}
	var jobs []job
	if s.cfg.ProwlarrURL != "" && s.cfg.ProwlarrKey != "" {
		jobs = append(jobs, job{"Prowlarr", func() ([]bookRelease, error) { return s.prowlarr(ctx, query, kind) }})
	}
	if s.cfg.JackettURL != "" && s.cfg.JackettKey != "" {
		u := s.cfg.JackettURL + "/api/v2.0/indexers/all/results/torznab/api"
		jobs = append(jobs, job{"Jackett", func() ([]bookRelease, error) { return s.torznab(ctx, "Jackett", u, s.cfg.JackettKey, query, kind) }})
	}
	for _, f := range s.cfg.TorznabFeeds {
		f := f
		jobs = append(jobs, job{f.Name, func() ([]bookRelease, error) { return s.torznab(ctx, f.Name, f.URL, f.Key, query, kind) }})
	}
	if s.cfg.QbitSearch {
		jobs = append(jobs, job{"qBittorrent", func() ([]bookRelease, error) { return s.qbitSearch(ctx, query) }})
	}
	if len(jobs) == 0 {
		return nil, []bookSearchError{{Source: "setup", Error: "no release sources configured — enable qBittorrent search plugins or add Prowlarr/Jackett/Torznab"}}
	}

	results := make([][]bookRelease, len(jobs))
	errsOut := make([]error, len(jobs))
	var wg sync.WaitGroup
	for i, j := range jobs {
		wg.Add(1)
		go func(i int, j job) {
			defer wg.Done()
			results[i], errsOut[i] = j.run()
		}(i, j)
	}
	wg.Wait()

	var all []bookRelease
	var errs []bookSearchError
	for i, j := range jobs {
		if errsOut[i] != nil {
			errs = append(errs, bookSearchError{Source: j.name, Error: errsOut[i].Error()})
		}
		all = append(all, results[i]...)
	}
	ranked := rankBookReleases(all, book, title, kind, s.cfg.Language)
	s.remember(ranked)
	return ranked, errs
}

// --- format / kind detection ------------------------------------------------

var (
	audioFormats    = []string{"m4b", "mp3", "m4a", "flac", "ogg", "opus", "aac", "wma"}
	ebookFormats    = []string{"epub", "azw3", "kepub", "mobi", "azw", "pdf", "fb2", "djvu", "cbz", "cbr"}
	formatPatterns  = map[string][]*regexp.Regexp{}
	audioSignalRe   = regexp.MustCompile(`(?i)\b(audio ?books?|unabridged|narrated|read by|m4b|aax)\b`)
	ebookSignalRe   = regexp.MustCompile(`(?i)\b(e-?books?|retail epub|ebook)\b`)
	audioFormatRank = map[string]float64{"m4b": 4, "m4a": 3, "mp3": 2}
	ebookFormatRank = map[string]float64{"epub": 4, "kepub": 3, "azw3": 3, "mobi": 2, "azw": 2, "fb2": 1, "pdf": 1}
)

func init() {
	for _, f := range append(append([]string{}, audioFormats...), ebookFormats...) {
		q := regexp.QuoteMeta(f)
		formatPatterns[f] = []*regexp.Regexp{
			regexp.MustCompile(`(?i)\.` + q + `(["'\s\])]|$)`),
			regexp.MustCompile(`(?i)[\[\(\{]` + q + `[\]\)\}]`),
			regexp.MustCompile(`(?i)\b` + q + `\b`),
		}
	}
}

// detectFormat follows Shelfmark's _extract_format order: ".fmt", then
// "[fmt]", then the bare word; audio formats are checked first.
func detectFormat(title string) string {
	for pass := 0; pass < 3; pass++ {
		for _, f := range append(append([]string{}, audioFormats...), ebookFormats...) {
			if formatPatterns[f][pass].MatchString(title) {
				return f
			}
		}
	}
	return ""
}

func isAudioFormat(f string) bool {
	for _, a := range audioFormats {
		if a == f {
			return true
		}
	}
	return false
}

func isEbookFormat(f string) bool {
	for _, e := range ebookFormats {
		if e == f {
			return true
		}
	}
	return false
}

func releaseKind(r bookRelease) string {
	for _, c := range r.categories {
		switch {
		case c == 3030 || c == 3000:
			return "audiobook"
		case c >= 7000 && c < 8000:
			return "ebook"
		}
	}
	switch {
	case isAudioFormat(r.Format):
		return "audiobook"
	case isEbookFormat(r.Format):
		return "ebook"
	case audioSignalRe.MatchString(r.Title):
		return "audiobook"
	case ebookSignalRe.MatchString(r.Title):
		return "ebook"
	}
	return "unknown"
}

// videoSignalRe matches release titles that are movies/TV shows, not books.
var videoSignalRe = regexp.MustCompile(`(?i)\b(2160p|1080p|720p|480p|WEB[-.]?DL|Blu[-.]?Ray|BDRip|WEBRip|HDTV|x26[45]|HEVC|H\.?26[45]|AVC|DV\b|HDR10|HDR10\+|UHD|IMAX|REMUX|PROPER|REPACK|Atmos|TrueHD|DDP5\.?1|DTS[-.]?HD|AC3|AAC|S\d{2}E\d{2}|Season\s*\d+)\b`)

// isVideoRelease returns true when the title looks like a video release
// (movie or TV show) rather than a book.
func isVideoRelease(title string) bool {
	return videoSignalRe.MatchString(title)
}

// rankBookReleases drops releases that aren't this book, then scores the
// rest: author match, format rank, seeders, packs/language/size demotions.
func rankBookReleases(all []bookRelease, book bookMeta, searchTitle, kind, lang string) []bookRelease {
	author := ""
	if len(book.Authors) > 0 {
		author = book.Authors[0]
	}
	seen := map[string]bool{}
	var kept []bookRelease
	for _, r := range all {
		if r.link == "" {
			continue
		}
		key := r.InfoHash
		if key == "" {
			key = strings.ToLower(r.Title) + "|" + strconv.FormatInt(r.Size/(1<<20), 10)
		}
		if seen[key] {
			continue
		}
		ratio := math.Max(titleMatchRatio(searchTitle, r.Title), titleMatchRatio(book.Title, r.Title))
		if ratio < 0.85 || looksDerivative(book.Title, r.Title) {
			continue
		}
		r.Format = detectFormat(r.Title)
		r.Kind = releaseKind(r)
		if (kind == "audiobook" && r.Kind == "ebook") || (kind == "ebook" && r.Kind == "audiobook") {
			continue
		}
		// Reject video releases (WEB-DL, BluRay, x264, etc.) when looking for books.
		if isVideoRelease(r.Title) {
			continue
		}
		seen[key] = true
		r.AuthorMatch = author != "" && releaseMentionsAuthor(author, r.Title+" "+r.Indexer, r.author)
		r.Pack = looksLikeBundle(r.Title)
		r.Language = releaseLanguage(r.Title)
		kept = append(kept, r)
	}

	// Audiobooks far smaller than their peers are usually abridged or a
	// single part — Shelfmark's 67%-of-reference rule.
	var refSize int64
	if kind == "audiobook" {
		var sizes []int64
		for _, r := range kept {
			if r.Size > 0 && !r.Pack {
				sizes = append(sizes, r.Size)
			}
		}
		if len(sizes) >= 3 {
			sort.Slice(sizes, func(i, j int) bool { return sizes[i] < sizes[j] })
			median := sizes[len(sizes)/2]
			for _, sz := range sizes {
				if float64(sz) <= 2.5*float64(median) && sz > refSize {
					refSize = sz
				}
			}
		}
	}

	for i := range kept {
		r := &kept[i]
		score := 0.0
		if r.AuthorMatch {
			score += 40
		}
		if kind == "audiobook" {
			score += 8 * audioFormatRank[r.Format]
			if r.Format != "" && audioFormatRank[r.Format] == 0 && isAudioFormat(r.Format) {
				score += 8
			}
		} else {
			score += 8 * ebookFormatRank[r.Format]
		}
		if r.Kind == kind {
			score += 10
		}
		if r.Seeders >= 0 {
			score += math.Min(40, 6*math.Log2(1+float64(r.Seeders)))
			if r.Seeders == 0 {
				score -= 60
			}
		}
		if r.Pack {
			score -= 25
		}
		if lang != "" && lang != "all" && r.Language != "" && r.Language != lang {
			score -= 50
		}
		if refSize > 0 && r.Size > 0 && float64(r.Size) < 0.67*float64(refSize) {
			score -= 20
		}
		r.Score = math.Round(score*10) / 10
		sum := sha1.Sum([]byte(r.Source + "|" + r.link))
		r.ID = hex.EncodeToString(sum[:10])
	}
	sort.SliceStable(kept, func(i, j int) bool {
		if kept[i].Score != kept[j].Score {
			return kept[i].Score > kept[j].Score
		}
		if kept[i].Seeders != kept[j].Seeders {
			return kept[i].Seeders > kept[j].Seeders
		}
		return kept[i].Size > kept[j].Size
	})
	if len(kept) > 60 {
		kept = kept[:60]
	}
	return kept
}

// --- Prowlarr (native JSON search across all indexers) ----------------------

func bookCategories(kind string) []string {
	if kind == "ebook" {
		return []string{"7000"}
	}
	return []string{"3030"}
}

func (s *bookReleaseSearch) prowlarr(ctx context.Context, query, kind string) ([]bookRelease, error) {
	run := func(withCats bool) ([]bookRelease, error) {
		v := url.Values{"query": {query}, "type": {"search"}, "limit": {"100"}}
		if withCats {
			for _, c := range bookCategories(kind) {
				v.Add("categories", c)
			}
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.cfg.ProwlarrURL+"/api/v1/search?"+v.Encode(), nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("X-Api-Key", s.cfg.ProwlarrKey)
		resp, err := s.client.Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 300))
			return nil, fmt.Errorf("HTTP %d %s", resp.StatusCode, truncate(strings.TrimSpace(string(body)), 160))
		}
		var items []struct {
			Title       string `json:"title"`
			Size        int64  `json:"size"`
			Indexer     string `json:"indexer"`
			Seeders     *int   `json:"seeders"`
			Leechers    *int   `json:"leechers"`
			Protocol    string `json:"protocol"`
			DownloadURL string `json:"downloadUrl"`
			MagnetURL   string `json:"magnetUrl"`
			InfoURL     string `json:"infoUrl"`
			InfoHash    string `json:"infoHash"`
			PublishDate string `json:"publishDate"`
			Author      string `json:"author"`
			Categories  []struct {
				ID int `json:"id"`
			} `json:"categories"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&items); err != nil {
			return nil, err
		}
		var out []bookRelease
		for _, it := range items {
			if !strings.EqualFold(it.Protocol, "torrent") {
				continue // usenet needs a usenet client
			}
			link := it.MagnetURL
			if link == "" {
				link = it.DownloadURL
			}
			r := bookRelease{
				Source: "Prowlarr", Indexer: it.Indexer, Title: it.Title, Size: it.Size, Seeders: -1,
				InfoURL: it.InfoURL, InfoHash: strings.ToLower(it.InfoHash), Published: it.PublishDate,
				link: link, author: it.Author,
			}
			if it.Seeders != nil {
				r.Seeders = *it.Seeders
			}
			if it.Leechers != nil {
				r.Leechers = *it.Leechers
			}
			for _, c := range it.Categories {
				r.categories = append(r.categories, c.ID)
			}
			out = append(out, r)
		}
		return out, nil
	}
	out, err := run(true)
	if err == nil && len(out) == 0 {
		// Shelfmark's auto-expand: retry without categories when nothing matched.
		return run(false)
	}
	return out, err
}

// --- Torznab (Jackett and plain feeds) --------------------------------------

type torznabRSS struct {
	XMLName xml.Name `xml:""`
	Code    string   `xml:"code,attr"`
	Desc    string   `xml:"description,attr"`
	Items   []struct {
		Title     string `xml:"title"`
		GUID      string `xml:"guid"`
		Link      string `xml:"link"`
		Comments  string `xml:"comments"`
		PubDate   string `xml:"pubDate"`
		Size      int64  `xml:"size"`
		Enclosure struct {
			URL  string `xml:"url,attr"`
			Type string `xml:"type,attr"`
		} `xml:"enclosure"`
		Categories []string `xml:"category"`
		JackettIdx string   `xml:"jackettindexer"`
		ProwlarIdx string   `xml:"prowlarrindexer"`
		Attrs      []struct {
			Name  string `xml:"name,attr"`
			Value string `xml:"value,attr"`
		} `xml:"attr"`
	} `xml:"channel>item"`
}

var byAuthorTailRe = regexp.MustCompile(`(?i)\s+by\s+[^\[\](){}]+$`)

func (s *bookReleaseSearch) torznab(ctx context.Context, source, endpoint, key, query, kind string) ([]bookRelease, error) {
	run := func(withCats bool) ([]bookRelease, error) {
		u, err := url.Parse(endpoint)
		if err != nil {
			return nil, err
		}
		if !strings.HasSuffix(u.Path, "/api") && !strings.HasSuffix(u.Path, "/api/") {
			u.Path = strings.TrimRight(u.Path, "/") + "/api"
		}
		v := u.Query()
		v.Set("t", "search")
		v.Set("q", query)
		v.Set("limit", "100")
		if key != "" {
			v.Set("apikey", key)
		}
		if withCats {
			v.Set("cat", strings.Join(bookCategories(kind), ","))
		}
		u.RawQuery = v.Encode()
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("Accept", "application/rss+xml, application/xml;q=0.9, */*;q=0.8")
		resp, err := s.client.Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		raw, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
		if err != nil {
			return nil, err
		}
		if resp.StatusCode != http.StatusOK {
			return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
		}
		var feed torznabRSS
		if err := xml.Unmarshal(raw, &feed); err != nil {
			return nil, fmt.Errorf("bad Torznab response: %w", err)
		}
		if feed.XMLName.Local == "error" {
			return nil, fmt.Errorf("indexer error %s: %s", feed.Code, feed.Desc)
		}
		var out []bookRelease
		for _, it := range feed.Items {
			if strings.Contains(it.Enclosure.Type, "nzb") {
				continue
			}
			attrs := map[string]string{}
			for _, a := range it.Attrs {
				attrs[strings.ToLower(a.Name)] = a.Value
			}
			r := bookRelease{
				Source: source, Title: strings.TrimSpace(byAuthorTailRe.ReplaceAllString(it.Title, "")),
				Size: it.Size, Seeders: -1, InfoURL: it.Comments, Published: it.PubDate,
				InfoHash: strings.ToLower(attrs["infohash"]), author: attrs["author"],
			}
			r.Indexer = it.JackettIdx
			if r.Indexer == "" {
				r.Indexer = it.ProwlarIdx
			}
			if r.Indexer == "" {
				r.Indexer = source
			}
			if r.Size == 0 {
				r.Size, _ = strconv.ParseInt(attrs["size"], 10, 64)
			}
			if sd, err := strconv.Atoi(attrs["seeders"]); err == nil {
				r.Seeders = sd
				if peers, err := strconv.Atoi(attrs["peers"]); err == nil && peers >= sd {
					r.Leechers = peers - sd
				}
			}
			r.link = attrs["magneturl"]
			if r.link == "" {
				r.link = it.Link
			}
			if r.link == "" {
				r.link = it.Enclosure.URL
			}
			for _, c := range it.Categories {
				if n, err := strconv.Atoi(strings.TrimSpace(c)); err == nil {
					r.categories = append(r.categories, n)
				}
			}
			if c, err := strconv.Atoi(attrs["category"]); err == nil {
				r.categories = append(r.categories, c)
			}
			out = append(out, r)
		}
		return out, nil
	}
	out, err := run(true)
	if err == nil && len(out) == 0 {
		return run(false)
	}
	return out, err
}

// --- qBittorrent search plugins ---------------------------------------------

func (s *bookReleaseSearch) qbitSearch(ctx context.Context, query string) ([]bookRelease, error) {
	plugins, err := s.qbit.searchPlugins(ctx)
	if err != nil {
		return nil, err
	}
	enabled := 0
	for _, p := range plugins {
		if p.Enabled {
			enabled++
		}
	}
	if enabled == 0 {
		return nil, fmt.Errorf("no search plugins enabled in qBittorrent (View → Search Engine → Search plugins)")
	}
	hits, err := s.qbit.search(ctx, query, "all", 15*time.Second)
	if err != nil {
		return nil, err
	}
	var out []bookRelease
	for _, h := range hits {
		r := bookRelease{
			Source: "qBittorrent", Indexer: h.EngineName, Title: h.FileName, Size: h.FileSize,
			Seeders: h.NbSeeders, Leechers: h.NbLeechers, InfoURL: h.DescrLink, link: h.FileURL,
		}
		if r.Indexer == "" {
			r.Indexer = strings.TrimPrefix(strings.TrimPrefix(h.SiteURL, "https://"), "http://")
		}
		if h.NbSeeders < 0 {
			r.Seeders = -1
		}
		if h.PubDate > 0 {
			r.Published = time.Unix(h.PubDate, 0).UTC().Format(time.RFC3339)
		}
		if strings.HasPrefix(strings.ToLower(h.FileURL), "magnet:") {
			r.InfoHash = magnetInfoHash(h.FileURL)
		}
		out = append(out, r)
	}
	return out, nil
}

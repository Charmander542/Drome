package main

// Book metadata search: Hardcover (optional token), Open Library and Google
// Books, ported from Shelfmark's metadata_providers. Unlike Shelfmark, all
// configured providers run in parallel and duplicates are merged.

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

type bookMeta struct {
	ID             string   `json:"id"` // provider:providerId
	Provider       string   `json:"provider"`
	ProviderID     string   `json:"providerId"`
	Title          string   `json:"title"`
	Subtitle       string   `json:"subtitle,omitempty"`
	Authors        []string `json:"authors"`
	Narrators      []string `json:"narrators,omitempty"`
	Year           int      `json:"year,omitempty"`
	CoverURL       string   `json:"coverUrl,omitempty"`
	ISBN           string   `json:"isbn,omitempty"` // ISBN-13 preferred
	ISBN10         string   `json:"isbn10,omitempty"`
	Series         string   `json:"series,omitempty"`
	SeriesPosition string   `json:"seriesPosition,omitempty"`
	Description    string   `json:"description,omitempty"`
	Language       string   `json:"language,omitempty"`
	Publisher      string   `json:"publisher,omitempty"`
	URL            string   `json:"url,omitempty"`
	SearchTitle    string   `json:"searchTitle,omitempty"`
	SearchAuthor   string   `json:"searchAuthor,omitempty"`
	Owned          []string `json:"owned,omitempty"` // formats already in the library
}

type bookSearchError struct {
	Source string `json:"source"`
	Error  string `json:"error"`
}

type bookMetaSearch struct {
	cfg    booksConfig
	client *http.Client

	mu    sync.Mutex
	cache map[string]metaCacheEntry
}

type metaCacheEntry struct {
	at      time.Time
	results []bookMeta
}

func newBookMetaSearch(cfg booksConfig) *bookMetaSearch {
	return &bookMetaSearch{cfg: cfg, client: ipv4HTTPClient(15 * time.Second), cache: map[string]metaCacheEntry{}}
}

func (m *bookMetaSearch) providers() []string {
	var out []string
	if m.cfg.HardcoverToken != "" {
		out = append(out, "Hardcover")
	}
	out = append(out, "Open Library", "Google Books")
	return out
}

func (m *bookMetaSearch) search(ctx context.Context, q, kind string) ([]bookMeta, []bookSearchError) {
	key := strings.ToLower(strings.TrimSpace(q))
	m.mu.Lock()
	if e, ok := m.cache[key]; ok && time.Since(e.at) < 5*time.Minute {
		m.mu.Unlock()
		return cloneMetas(e.results), nil
	}
	m.mu.Unlock()

	type res struct {
		name  string
		items []bookMeta
		err   error
	}
	var fns []func() res
	if m.cfg.HardcoverToken != "" {
		fns = append(fns, func() res { r, err := m.hardcover(ctx, q); return res{"Hardcover", r, err} })
	}
	fns = append(fns,
		func() res { r, err := m.openLibrary(ctx, q); return res{"Open Library", r, err} },
		func() res { r, err := m.googleBooks(ctx, q); return res{"Google Books", r, err} },
	)
	out := make([]res, len(fns))
	var wg sync.WaitGroup
	for i, fn := range fns {
		wg.Add(1)
		go func(i int, fn func() res) {
			defer wg.Done()
			out[i] = fn()
		}(i, fn)
	}
	wg.Wait()

	var lists [][]bookMeta
	var errs []bookSearchError
	for _, r := range out {
		if r.err != nil {
			errs = append(errs, bookSearchError{Source: r.name, Error: r.err.Error()})
			continue
		}
		lists = append(lists, r.items)
	}
	merged := mergeBookMetas(lists)
	// Summaries, study guides and workbooks crowd out the real book; keep
	// them only when the search itself asks for one.
	filtered := merged[:0]
	for _, b := range merged {
		if looksDerivative(q, b.Title+" "+b.Subtitle) {
			continue
		}
		filtered = append(filtered, b)
	}
	merged = filtered
	for i := range merged {
		b := &merged[i]
		if b.Authors == nil {
			b.Authors = []string{}
		}
		if b.SearchTitle == "" {
			if st := computeSearchTitle(b.Title, b.Subtitle, b.Series); st != b.Title {
				b.SearchTitle = st
			}
		}
		if b.SearchAuthor == "" && len(b.Authors) > 0 {
			if sa := simplifyAuthorForSearch(b.Authors[0]); sa != b.Authors[0] {
				b.SearchAuthor = sa
			}
		}
	}
	if len(errs) < len(fns) {
		m.mu.Lock()
		m.cache[key] = metaCacheEntry{at: time.Now(), results: cloneMetas(merged)}
		m.mu.Unlock()
	}
	return merged, errs
}

func cloneMetas(in []bookMeta) []bookMeta {
	out := make([]bookMeta, len(in))
	copy(out, in)
	return out
}

// mergeBookMetas interleaves provider results (keeping each provider's
// relevance order) and folds duplicates — same normalized title + first
// author surname — into the first copy, filling its missing fields.
func mergeBookMetas(lists [][]bookMeta) []bookMeta {
	var out []bookMeta
	index := map[string]int{}
	key := func(b bookMeta) string {
		a := ""
		if len(b.Authors) > 0 {
			a = authorSurname(b.Authors[0])
		}
		return strings.Join(significantTokens(stripBookTitleNoise(computeSearchTitle(b.Title, b.Subtitle, b.Series))), " ") + "|" + a
	}
	for i := 0; ; i++ {
		any := false
		for _, l := range lists {
			if i >= len(l) {
				continue
			}
			any = true
			b := l[i]
			k := key(b)
			if j, ok := index[k]; ok {
				fillBookMeta(&out[j], b)
				continue
			}
			index[k] = len(out)
			out = append(out, b)
		}
		if !any {
			break
		}
	}
	if len(out) > 40 {
		out = out[:40]
	}
	return out
}

func fillBookMeta(dst *bookMeta, src bookMeta) {
	if dst.Subtitle == "" {
		dst.Subtitle = src.Subtitle
	}
	if dst.Year == 0 || (src.Year > 0 && src.Year < dst.Year) {
		dst.Year = src.Year
	}
	if dst.CoverURL == "" {
		dst.CoverURL = src.CoverURL
	}
	if dst.ISBN == "" {
		dst.ISBN = src.ISBN
	}
	if dst.ISBN10 == "" {
		dst.ISBN10 = src.ISBN10
	}
	if dst.Series == "" {
		dst.Series, dst.SeriesPosition = src.Series, src.SeriesPosition
	}
	if len(dst.Description) < len(src.Description) {
		dst.Description = src.Description
	}
	if dst.Language == "" {
		dst.Language = src.Language
	}
	if dst.Publisher == "" {
		dst.Publisher = src.Publisher
	}
}

// --- HTTP helpers ------------------------------------------------------------

func (m *bookMetaSearch) getJSON(ctx context.Context, u string, dest any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "DromeServer/1.0 (book search)")
	resp, err := m.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 300))
		return fmt.Errorf("HTTP %d %s", resp.StatusCode, truncate(strings.TrimSpace(string(body)), 160))
	}
	return json.NewDecoder(resp.Body).Decode(dest)
}

var isbnCleanRe = regexp.MustCompile(`[^0-9Xx]`)

func looksLikeISBN(q string) string {
	c := isbnCleanRe.ReplaceAllString(q, "")
	if (len(c) == 10 || len(c) == 13) && len(c) >= len(strings.TrimSpace(q))-4 {
		return strings.ToUpper(c)
	}
	return ""
}

// --- Open Library ------------------------------------------------------------

func (m *bookMetaSearch) openLibrary(ctx context.Context, q string) ([]bookMeta, error) {
	v := url.Values{}
	if isbn := looksLikeISBN(q); isbn != "" {
		v.Set("isbn", isbn)
	} else {
		v.Set("q", q)
	}
	v.Set("limit", "20")
	v.Set("fields", "key,title,subtitle,author_name,first_publish_year,cover_i,isbn,publisher,language")
	if m.cfg.Language != "" && m.cfg.Language != "all" {
		v.Set("lang", m.cfg.Language)
	}
	var body struct {
		Docs []struct {
			Key       string   `json:"key"`
			Title     string   `json:"title"`
			Subtitle  string   `json:"subtitle"`
			Authors   []string `json:"author_name"`
			Year      int      `json:"first_publish_year"`
			CoverI    int      `json:"cover_i"`
			ISBN      []string `json:"isbn"`
			Publisher []string `json:"publisher"`
			Language  []string `json:"language"`
		} `json:"docs"`
	}
	if err := m.getJSON(ctx, "https://openlibrary.org/search.json?"+v.Encode(), &body); err != nil {
		return nil, err
	}
	var out []bookMeta
	for _, d := range body.Docs {
		if d.Title == "" {
			continue
		}
		id := d.Key[strings.LastIndex(d.Key, "/")+1:]
		b := bookMeta{
			ID: "openlibrary:" + id, Provider: "Open Library", ProviderID: id,
			Title: d.Title, Subtitle: d.Subtitle, Authors: d.Authors, Year: d.Year,
			URL: "https://openlibrary.org" + d.Key,
		}
		if d.CoverI > 0 {
			b.CoverURL = fmt.Sprintf("https://covers.openlibrary.org/b/id/%d-L.jpg", d.CoverI)
		}
		for _, isbn := range d.ISBN {
			if len(isbn) == 13 && b.ISBN == "" {
				b.ISBN = isbn
			}
			if len(isbn) == 10 && b.ISBN10 == "" {
				b.ISBN10 = isbn
			}
		}
		if len(d.Publisher) > 0 {
			b.Publisher = d.Publisher[0]
		}
		if len(d.Language) > 0 {
			b.Language = olLanguage(d.Language[0])
		}
		out = append(out, b)
	}
	return out, nil
}

func olLanguage(code3 string) string {
	m := map[string]string{"eng": "en", "ger": "de", "fre": "fr", "spa": "es", "ita": "it", "dut": "nl", "por": "pt", "rus": "ru", "pol": "pl", "jpn": "ja", "chi": "zh"}
	if c, ok := m[code3]; ok {
		return c
	}
	return code3
}

// --- Google Books ------------------------------------------------------------

var htmlTagRe = regexp.MustCompile(`<[^>]+>`)

func (m *bookMetaSearch) googleBooks(ctx context.Context, q string) ([]bookMeta, error) {
	v := url.Values{}
	if isbn := looksLikeISBN(q); isbn != "" {
		v.Set("q", "isbn:"+isbn)
	} else {
		v.Set("q", q)
	}
	v.Set("maxResults", "20")
	v.Set("printType", "books")
	if m.cfg.Language != "" && m.cfg.Language != "all" {
		v.Set("langRestrict", m.cfg.Language)
	}
	if m.cfg.GoogleBooksKey != "" {
		v.Set("key", m.cfg.GoogleBooksKey)
	}
	var body struct {
		Items []struct {
			ID         string `json:"id"`
			VolumeInfo struct {
				Title       string   `json:"title"`
				Subtitle    string   `json:"subtitle"`
				Authors     []string `json:"authors"`
				Publisher   string   `json:"publisher"`
				Published   string   `json:"publishedDate"`
				Description string   `json:"description"`
				Language    string   `json:"language"`
				InfoLink    string   `json:"infoLink"`
				Identifiers []struct {
					Type       string `json:"type"`
					Identifier string `json:"identifier"`
				} `json:"industryIdentifiers"`
				ImageLinks map[string]string `json:"imageLinks"`
			} `json:"volumeInfo"`
		} `json:"items"`
	}
	if err := m.getJSON(ctx, "https://www.googleapis.com/books/v1/volumes?"+v.Encode(), &body); err != nil {
		if strings.Contains(err.Error(), "HTTP 429") && m.cfg.GoogleBooksKey == "" {
			return nil, fmt.Errorf("rate-limited without an API key (set DROME_GOOGLE_BOOKS_API_KEY)")
		}
		return nil, err
	}
	var out []bookMeta
	for _, it := range body.Items {
		vi := it.VolumeInfo
		if vi.Title == "" {
			continue
		}
		b := bookMeta{
			ID: "google:" + it.ID, Provider: "Google Books", ProviderID: it.ID,
			Title: vi.Title, Subtitle: vi.Subtitle, Authors: vi.Authors, Publisher: vi.Publisher,
			Language: vi.Language, URL: vi.InfoLink,
			Description: strings.TrimSpace(html.UnescapeString(htmlTagRe.ReplaceAllString(vi.Description, ""))),
		}
		if len(vi.Published) >= 4 {
			b.Year, _ = strconv.Atoi(vi.Published[:4])
		}
		for _, id := range vi.Identifiers {
			switch id.Type {
			case "ISBN_13":
				b.ISBN = id.Identifier
			case "ISBN_10":
				b.ISBN10 = id.Identifier
			}
		}
		for _, k := range []string{"large", "medium", "small", "thumbnail", "smallThumbnail"} {
			if u := vi.ImageLinks[k]; u != "" {
				u = strings.ReplaceAll(u, "&edge=curl", "")
				b.CoverURL = strings.Replace(u, "http://", "https://", 1)
				break
			}
		}
		out = append(out, b)
	}
	return out, nil
}

// --- Hardcover ---------------------------------------------------------------

const hardcoverSearchQuery = `query SearchBooks($query: String!, $limit: Int!, $page: Int!) {
  search(query: $query, query_type: "Book", per_page: $limit, page: $page) {
    error
    results
  }
}`

func (m *bookMetaSearch) hardcover(ctx context.Context, q string) ([]bookMeta, error) {
	payload, _ := json.Marshal(map[string]any{
		"query":     hardcoverSearchQuery,
		"variables": map[string]any{"query": q, "limit": 20, "page": 1},
	})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://api.hardcover.app/v1/graphql", bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+m.cfg.HardcoverToken)
	req.Header.Set("User-Agent", "DromeServer/1.0 (book search)")
	resp, err := m.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 300))
		return nil, fmt.Errorf("HTTP %d %s", resp.StatusCode, truncate(strings.TrimSpace(string(body)), 160))
	}
	var body struct {
		Data struct {
			Search struct {
				Error   string `json:"error"`
				Results *struct {
					Hits []struct {
						Document struct {
							ID                json.Number `json:"id"`
							Title             string      `json:"title"`
							Subtitle          string      `json:"subtitle"`
							Slug              string      `json:"slug"`
							AuthorNames       []string    `json:"author_names"`
							ContributionTypes []string    `json:"contribution_types"`
							ReleaseYear       int         `json:"release_year"`
							ReleaseDate       string      `json:"release_date"`
							Headline          string      `json:"headline"`
							Description       string      `json:"description"`
							Image             any         `json:"image"`
							ISBNs             []string    `json:"isbns"`
							FeaturedSeries    *struct {
								Position any `json:"position"`
								Series   struct {
									Name string `json:"name"`
								} `json:"series"`
							} `json:"featured_series"`
						} `json:"document"`
					} `json:"hits"`
				} `json:"results"`
			} `json:"search"`
		} `json:"data"`
		Errors []struct {
			Message string `json:"message"`
		} `json:"errors"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return nil, err
	}
	if len(body.Errors) > 0 {
		return nil, fmt.Errorf("%s", body.Errors[0].Message)
	}
	if body.Data.Search.Results == nil {
		if body.Data.Search.Error != "" {
			return nil, fmt.Errorf("%s", body.Data.Search.Error)
		}
		return nil, nil
	}
	var out []bookMeta
	for _, h := range body.Data.Search.Results.Hits {
		d := h.Document
		if d.Title == "" {
			continue
		}
		b := bookMeta{
			ID: "hardcover:" + d.ID.String(), Provider: "Hardcover", ProviderID: d.ID.String(),
			Title: d.Title, Subtitle: d.Subtitle, Year: d.ReleaseYear,
		}
		if b.Year == 0 && len(d.ReleaseDate) >= 4 {
			b.Year, _ = strconv.Atoi(d.ReleaseDate[:4])
		}
		// author_names and contribution_types are parallel arrays.
		if len(d.AuthorNames) == len(d.ContributionTypes) {
			for i, n := range d.AuthorNames {
				ct := strings.ToLower(d.ContributionTypes[i])
				switch {
				case ct == "author" || ct == "":
					b.Authors = append(b.Authors, strings.Join(strings.Fields(n), " "))
				case strings.Contains(ct, "narrat"):
					b.Narrators = append(b.Narrators, strings.Join(strings.Fields(n), " "))
				}
			}
		}
		if len(b.Authors) == 0 {
			b.Authors = d.AuthorNames
		}
		switch img := d.Image.(type) {
		case string:
			b.CoverURL = img
		case map[string]any:
			if u, ok := img["url"].(string); ok {
				b.CoverURL = u
			}
		}
		b.Description = strings.TrimSpace(strings.TrimSpace(d.Headline + "\n\n" + d.Description))
		if d.FeaturedSeries != nil && d.FeaturedSeries.Series.Name != "" {
			b.Series = d.FeaturedSeries.Series.Name
			switch p := d.FeaturedSeries.Position.(type) {
			case float64:
				b.SeriesPosition = strconv.FormatFloat(p, 'f', -1, 64)
			case string:
				b.SeriesPosition = p
			}
		}
		for _, isbn := range d.ISBNs {
			if len(isbn) == 13 && b.ISBN == "" {
				b.ISBN = isbn
			}
		}
		if d.Slug != "" {
			b.URL = "https://hardcover.app/books/" + d.Slug
		}
		out = append(out, b)
	}
	return out, nil
}

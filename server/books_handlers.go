package main

import (
	"context"
	"encoding/json"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func (s *server) registerBookRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /books/status", s.requireAuth(s.handleBooksStatus))
	mux.HandleFunc("GET /books/search", s.requireAuth(s.handleBooksSearch))
	mux.HandleFunc("POST /books/releases", s.requireAuth(s.handleBooksReleases))
	mux.HandleFunc("GET /books/downloads", s.requireAuth(s.handleBooksDownloads))
	mux.HandleFunc("POST /books/downloads", s.requireAuth(s.handleBooksEnqueue))
	mux.HandleFunc("DELETE /books/downloads/{id}", s.requireAuth(s.handleBooksCancel))
	mux.HandleFunc("POST /books/downloads/{id}/retry", s.requireAuth(s.handleBooksRetry))
	mux.HandleFunc("GET /books/shelf", s.requireAuth(s.handleBooksShelf))
	mux.HandleFunc("GET /books/shelf/match", s.requireAuth(s.handleBooksShelfMatch))
	mux.HandleFunc("GET /books/shelf/{id}/file", s.requireAuth(s.handleBooksShelfFile))
	mux.HandleFunc("GET /books/shelf/{id}/cover", s.requireAuth(s.handleBooksShelfCover))
}

func (s *server) booksReady(w http.ResponseWriter) bool {
	if s.books == nil || !s.books.cfg.enabled() {
		writeError(w, http.StatusServiceUnavailable, "book downloads are not set up on the companion (DROME_BOOKS_DIR)")
		return false
	}
	return true
}

func normalizeBookKind(k string) string {
	if strings.EqualFold(strings.TrimSpace(k), "ebook") || strings.EqualFold(strings.TrimSpace(k), "epub") {
		return "ebook"
	}
	return "audiobook"
}

// GET /books/status — what's configured, so the app can explain setup gaps.
func (s *server) handleBooksStatus(w http.ResponseWriter, r *http.Request) {
	if s.books == nil || !s.books.cfg.enabled() {
		writeJSON(w, http.StatusOK, map[string]any{"enabled": false})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 6*time.Second)
	defer cancel()
	qb := map[string]any{"url": s.books.cfg.QbitURL}
	if v, err := s.books.qbit.version(ctx); err != nil {
		qb["ok"] = false
		qb["error"] = err.Error()
	} else {
		qb["ok"] = true
		qb["version"] = v
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"enabled":     true,
		"qbittorrent": qb,
		"sources":     s.books.search.describe(ctx),
		"metadata":    s.books.meta.providers(),
	})
}

// GET /books/search?q=…&kind=audiobook|ebook
func (s *server) handleBooksSearch(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	if q == "" {
		writeError(w, http.StatusBadRequest, "query parameter \"q\" is required")
		return
	}
	kind := normalizeBookKind(r.URL.Query().Get("kind"))
	ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
	defer cancel()
	results, errs := s.books.meta.search(ctx, q, kind)
	shelf := scanShelf(s.books.cfg)
	for i := range results {
		results[i].Owned = ownedFormats(s.books.cfg, shelf, results[i])
	}
	if results == nil {
		results = []bookMeta{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"results": results, "errors": errs})
}

// POST /books/releases {"book": {...}, "kind": "audiobook"}
func (s *server) handleBooksReleases(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	var body struct {
		Book bookMeta `json:"book"`
		Kind string   `json:"kind"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Book.Title) == "" {
		writeError(w, http.StatusBadRequest, "body must be JSON with a \"book\" that has a title")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 40*time.Second)
	defer cancel()
	releases, errs := s.books.search.find(ctx, body.Book, normalizeBookKind(body.Kind))
	if releases == nil {
		releases = []bookRelease{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"releases": releases, "errors": errs})
}

func (s *server) handleBooksDownloads(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	jobs, err := s.books.store.bookJobs("owner = ? COLLATE NOCASE", requestUser(r))
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	jobs = s.books.withLive(jobs)
	if jobs == nil {
		jobs = []bookJob{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"downloads": jobs})
}

// POST /books/downloads {"book": {...}, "kind": "ebook", "releaseId": "…"}
func (s *server) handleBooksEnqueue(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	var body struct {
		Book      bookMeta `json:"book"`
		Kind      string   `json:"kind"`
		ReleaseID string   `json:"releaseId"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.ReleaseID == "" || strings.TrimSpace(body.Book.Title) == "" {
		writeError(w, http.StatusBadRequest, "body must be JSON with \"book\" and \"releaseId\"")
		return
	}
	rel, link, ok := s.books.search.lookup(body.ReleaseID)
	if !ok {
		writeError(w, http.StatusGone, "that search result expired — search for releases again")
		return
	}
	job := bookJob{
		Owner:    requestUser(r),
		Kind:     normalizeBookKind(body.Kind),
		Book:     body.Book,
		Release:  rel,
		Link:     link,
		InfoHash: rel.InfoHash,
	}
	if err := s.books.store.insertBookJob(&job); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	logf("books: %s queued %s %q from %s", job.Owner, job.Kind, job.Book.Title, rel.Source)
	s.books.poke()
	job.ETA = -1
	writeJSON(w, http.StatusCreated, job)
}

func (s *server) ownBookJob(w http.ResponseWriter, r *http.Request) (bookJob, bool) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "bad id")
		return bookJob{}, false
	}
	j, err := s.books.store.bookJob(id)
	if err != nil || !strings.EqualFold(j.Owner, requestUser(r)) {
		writeError(w, http.StatusNotFound, errBookJobNotFound.Error())
		return bookJob{}, false
	}
	return j, true
}

func (s *server) handleBooksCancel(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	j, ok := s.ownBookJob(w, r)
	if !ok {
		return
	}
	if err := s.books.cancel(r.Context(), j); err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) handleBooksRetry(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	j, ok := s.ownBookJob(w, r)
	if !ok {
		return
	}
	if j.Status != bookJobFailed {
		writeError(w, http.StatusConflict, "only failed downloads can be retried")
		return
	}
	// A torrent already in qBittorrent just gets polled (and re-imported);
	// otherwise it is sent again.
	next := bookJobQueued
	if j.InfoHash != "" {
		if ts, err := s.books.qbit.torrents(r.Context(), []string{j.InfoHash}, ""); err == nil && len(ts) > 0 {
			next = bookJobDownloading
		}
	}
	_ = s.books.store.updateBookJob(j.ID, map[string]any{"status": next, "error": ""})
	s.books.poke()
	j, _ = s.books.store.bookJob(j.ID)
	writeJSON(w, http.StatusOK, j)
}

func (s *server) handleBooksShelf(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	books := scanShelf(s.books.cfg)
	if books == nil {
		books = []shelfBook{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"books": books})
}

// GET /books/shelf/match?title=…&author=… — does this audiobook have an EPUB?
// When it doesn't yet, "pending" is the caller's ebook download for it that
// is still on its way (or failed), so read along can show its progress and
// pick the EPUB up the moment it lands.
func (s *server) handleBooksShelfMatch(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	title, author := r.URL.Query().Get("title"), r.URL.Query().Get("author")
	if b, ok := matchShelfBook(scanShelf(s.books.cfg), title, author); ok {
		writeJSON(w, http.StatusOK, map[string]any{"found": true, "book": b})
		return
	}
	resp := map[string]any{"found": false}
	jobs, err := s.books.store.bookJobs("owner = ? COLLATE NOCASE AND kind = ?", requestUser(r), "ebook")
	if err == nil {
		if j, ok := matchPendingEbook(s.books.withLive(jobs), title, author); ok {
			resp["pending"] = j
		}
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *server) handleBooksShelfFile(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	b, ok := findShelfBook(s.books.cfg, r.PathValue("id"))
	if !ok {
		writeError(w, http.StatusNotFound, "book not found")
		return
	}
	f, err := os.Open(b.path)
	if err != nil {
		writeError(w, http.StatusNotFound, "book file missing")
		return
	}
	defer f.Close()
	st, _ := f.Stat()
	ctype := map[string]string{
		"epub": "application/epub+zip", "pdf": "application/pdf",
		"mobi": "application/x-mobipocket-ebook", "azw3": "application/vnd.amazon.ebook",
	}[b.Format]
	if ctype == "" {
		ctype = "application/octet-stream"
	}
	w.Header().Set("Content-Type", ctype)
	name := sanitizeBookPart(b.Title) + "." + b.Format
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
	http.ServeContent(w, r, name, st.ModTime(), f)
}

func (s *server) handleBooksShelfCover(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	b, ok := findShelfBook(s.books.cfg, r.PathValue("id"))
	if !ok {
		writeError(w, http.StatusNotFound, "book not found")
		return
	}
	p := shelfCoverPath(s.books.cfg, b)
	if p == "" {
		writeError(w, http.StatusNotFound, "no cover")
		return
	}
	w.Header().Set("Cache-Control", "private, max-age=86400")
	http.ServeFile(w, r, p)
}

// ownedFormats reports which formats of a search hit are already in the
// library (Shelfmark's "library check"): an audiobook folder and/or an EPUB.
func ownedFormats(cfg booksConfig, shelf []shelfBook, b bookMeta) []string {
	var owned []string
	author := ""
	if len(b.Authors) > 0 {
		author = b.Authors[0]
	}
	dir := filepath.Join(cfg.Dir, bookFolder(b))
	if entries, err := os.ReadDir(dir); err == nil {
		for _, e := range entries {
			if _, ok := bookAudioExts[strings.ToLower(filepath.Ext(e.Name()))]; ok {
				owned = append(owned, "audiobook")
				break
			}
		}
	}
	if _, ok := matchShelfBook(shelf, b.Title, author); ok {
		owned = append(owned, "ebook")
	}
	return owned
}

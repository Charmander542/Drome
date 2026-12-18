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

func normalizeBookKind(k string) string {
	if strings.EqualFold(strings.TrimSpace(k), "ebook") || strings.EqualFold(strings.TrimSpace(k), "epub") {
		return "ebook"
	}
	return "audiobook"
}

// GET /books/search?q=…&kind=audiobook|ebook
// booksService is book search plus the book wishlist, over the audiobook folder.
type booksService struct {
	cfg   booksConfig
	meta  *bookMetaSearch
	store *wishlistStore
}

func newBooksService(cfg booksConfig, store *wishlistStore) *booksService {
	return &booksService{cfg: cfg, meta: newBookMetaSearch(cfg), store: store}
}

func (s *server) registerBookRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /books/search", s.requireAuth(s.handleBooksSearch))
	mux.HandleFunc("GET /books/wishes", s.requireAuth(s.handleBookWishes))
	mux.HandleFunc("POST /books/wishes", s.requireAuth(s.handleAddBookWish))
	mux.HandleFunc("DELETE /books/wishes/{id}", s.requireAuth(s.handleDeleteBookWish))
	mux.HandleFunc("GET /books/shelf", s.requireAuth(s.handleBooksShelf))
	mux.HandleFunc("GET /books/shelf/match", s.requireAuth(s.handleBooksShelfMatch))
	mux.HandleFunc("GET /books/shelf/{id}/file", s.requireAuth(s.handleBooksShelfFile))
	mux.HandleFunc("GET /books/shelf/{id}/cover", s.requireAuth(s.handleBooksShelfCover))
}

func (s *server) booksReady(w http.ResponseWriter) bool {
	if s.books == nil || !s.books.cfg.enabled() {
		writeError(w, http.StatusServiceUnavailable, "books are not set up on the companion (DROME_BOOKS_DIR)")
		return false
	}
	return true
}

// refreshBookWishes marks wishes whose book is now in the folder and drops
// ones that have been there a week. owner "" checks everyone's.
func (b *booksService) refreshBookWishes(owner string) ([]bookWish, error) {
	now := time.Now()
	_ = b.store.pruneBookWishes(now)
	wishes, err := b.store.bookWishes(owner)
	if err != nil {
		return nil, err
	}
	var shelf []shelfBook
	scanned := false
	for i := range wishes {
		if wishes[i].Status == bookWishInLibrary {
			continue
		}
		if !scanned {
			shelf, scanned = scanShelf(b.cfg), true
		}
		if bookWishInFolder(b.cfg, shelf, wishes[i]) {
			if err := b.store.markBookWishInLibrary(wishes[i].ID, now); err == nil {
				wishes[i].Status = bookWishInLibrary
				wishes[i].InLibraryAt = now
			}
		}
	}
	return wishes, nil
}

func bookWishInFolder(cfg booksConfig, shelf []shelfBook, w bookWish) bool {
	for _, f := range ownedFormats(cfg, shelf, w.Book) {
		if f == w.Kind {
			return true
		}
	}
	return false
}

// GET /books/wishes
func (s *server) handleBookWishes(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	wishes, err := s.books.refreshBookWishes(requestUser(r))
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if wishes == nil {
		wishes = []bookWish{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"wishes": wishes})
}

// POST /books/wishes {"book": {...}, "kind": "audiobook"|"ebook"}
func (s *server) handleAddBookWish(w http.ResponseWriter, r *http.Request) {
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
	body.Book.Owned = nil
	wish, existed, err := s.store.addBookWish(requestUser(r), normalizeBookKind(body.Kind), body.Book, time.Now())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if bookWishInFolder(s.books.cfg, scanShelf(s.books.cfg), *wish) {
		_ = s.store.markBookWishInLibrary(wish.ID, time.Now())
		wish.Status = bookWishInLibrary
	}
	status := http.StatusCreated
	if existed {
		status = http.StatusOK
	}
	writeJSON(w, status, wish)
}

// DELETE /books/wishes/{id}
func (s *server) handleDeleteBookWish(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid id")
		return
	}
	wish, err := s.store.bookWish(id)
	if err != nil || !strings.EqualFold(wish.Owner, requestUser(r)) {
		writeError(w, http.StatusNotFound, "book wish not found")
		return
	}
	if err := s.store.deleteBookWish(id); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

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
func (s *server) handleBooksShelfMatch(w http.ResponseWriter, r *http.Request) {
	if !s.booksReady(w) {
		return
	}
	title, author := r.URL.Query().Get("title"), r.URL.Query().Get("author")
	if b, ok := matchShelfBook(scanShelf(s.books.cfg), title, author); ok {
		writeJSON(w, http.StatusOK, map[string]any{"found": true, "book": b})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"found": false})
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

package main

import (
	"crypto/subtle"
	"net/http"
	"strconv"
	"strings"
)

// The integration API lets other software read the wishlist and say when an
// item may have reached the library (docs/wishlist-protocol.md). It is off
// unless DROME_INTEGRATION_TOKEN is set, and every call must send
// "Authorization: Bearer <token>".

func (s *server) registerIntegrationRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /integrations/wishes", s.requireIntegration(s.handleIntegrationWishes))
	mux.HandleFunc("POST /integrations/wishes/{id}/check", s.requireIntegration(s.handleIntegrationCheckWish))
	mux.HandleFunc("POST /integrations/wishes/{id}/done", s.requireIntegration(s.handleIntegrationWishDone))
	mux.HandleFunc("GET /integrations/books", s.requireIntegration(s.handleIntegrationBooks))
	mux.HandleFunc("POST /integrations/books/{id}/check", s.requireIntegration(s.handleIntegrationCheckBook))
	mux.HandleFunc("POST /integrations/scan", s.requireIntegration(s.handleIntegrationScan))
}

func (s *server) requireIntegration(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.integrationToken == "" {
			writeError(w, http.StatusNotFound, "integrations are off (DROME_INTEGRATION_TOKEN)")
			return
		}
		got, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || subtle.ConstantTimeCompare([]byte(strings.TrimSpace(got)), []byte(s.integrationToken)) != 1 {
			writeError(w, http.StatusUnauthorized, "bad integration token")
			return
		}
		next(w, r)
	}
}

// GET /integrations/wishes — every wanted song, album or playlist.
func (s *server) handleIntegrationWishes(w http.ResponseWriter, r *http.Request) {
	wanted, err := s.store.allWanted()
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"entries": wanted})
}

func (s *server) integrationEntry(w http.ResponseWriter, r *http.Request) *entry {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid id")
		return nil
	}
	e, err := s.store.get(id)
	if err != nil {
		writeError(w, http.StatusNotFound, "not on the wishlist")
		return nil
	}
	return e
}

// POST /integrations/wishes/{id}/check — look for it in the library now.
func (s *server) handleIntegrationCheckWish(w http.ResponseWriter, r *http.Request) {
	e := s.integrationEntry(w, r)
	if e == nil {
		return
	}
	found := s.library != nil && s.library.checkEntry(r.Context(), e)
	writeJSON(w, http.StatusOK, map[string]any{"inLibrary": found})
}

// POST /integrations/wishes/{id}/done — the item is in the library (used for
// wished playlists, which the check can't match song by song).
func (s *server) handleIntegrationWishDone(w http.ResponseWriter, r *http.Request) {
	e := s.integrationEntry(w, r)
	if e == nil {
		return
	}
	if s.library != nil {
		s.library.arrived(r.Context(), e)
	} else if err := s.store.delete(e.ID); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// GET /integrations/books — every wanted book.
func (s *server) handleIntegrationBooks(w http.ResponseWriter, r *http.Request) {
	if s.books == nil {
		writeJSON(w, http.StatusOK, map[string]any{"wishes": []bookWish{}})
		return
	}
	all, err := s.books.refreshBookWishes("")
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	wanted := []bookWish{}
	for _, b := range all {
		if b.Status == bookWishWanted {
			wanted = append(wanted, b)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"wishes": wanted})
}

// POST /integrations/books/{id}/check — look for the book in the folder now.
func (s *server) handleIntegrationCheckBook(w http.ResponseWriter, r *http.Request) {
	if s.books == nil {
		writeError(w, http.StatusNotFound, "books are not set up")
		return
	}
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid id")
		return
	}
	wish, err := s.store.bookWish(id)
	if err != nil {
		writeError(w, http.StatusNotFound, "book wish not found")
		return
	}
	if _, err := s.books.refreshBookWishes(wish.Owner); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	wish, err = s.store.bookWish(id)
	found := err == nil && wish.Status == bookWishInLibrary
	writeJSON(w, http.StatusOK, map[string]any{"inLibrary": found})
}

// POST /integrations/scan — ask Navidrome to rescan the library.
func (s *server) handleIntegrationScan(w http.ResponseWriter, r *http.Request) {
	if s.library == nil {
		writeError(w, http.StatusServiceUnavailable, "no library")
		return
	}
	if err := s.library.triggerScan(r.Context()); err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.WriteHeader(http.StatusAccepted)
}

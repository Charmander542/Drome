package main

import (
	"context"
	"crypto/subtle"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"
)

type server struct {
	store     *wishlistStore
	navidrome *navidromeVerifier
	spotify   *spotifyClient
	downloads *downloadWorker
	books     *booksService // nil when DROME_BOOKS_DIR is unset
	wishlist  *wishlistSource
	// password guards the status pages (HTTP Basic auth, any username).
	password string
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})
	mux.HandleFunc("GET /{$}", s.requireOperator(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/downloads?format=html", http.StatusFound)
	}))
	mux.HandleFunc("GET /downloads", s.requireOperator(s.handleDownloadProgress))
	mux.HandleFunc("POST /downloads/{id}/retry", s.requireOperator(s.handleRetry))
	s.registerBookRoutes(mux)
	return logRequests(mux)
}

// requireOperator guards the fulfiller's own pages with DROME_FULFILLER_PASSWORD.
func (s *server) requireOperator(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.password == "" {
			writeError(w, http.StatusServiceUnavailable, "set DROME_FULFILLER_PASSWORD to use the status pages")
			return
		}
		_, pass, ok := r.BasicAuth()
		if !ok || subtle.ConstantTimeCompare([]byte(pass), []byte(s.password)) != 1 {
			w.Header().Set("WWW-Authenticate", `Basic realm="fulfiller"`)
			writeError(w, http.StatusUnauthorized, "password required")
			return
		}
		next(w, r.WithContext(context.WithValue(r.Context(), userContextKey, "")))
	}
}

func logRequests(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		next.ServeHTTP(w, r)
		// Never log query strings: they carry auth tokens.
		logf("%s %s (%s)", r.Method, r.URL.Path, time.Since(start).Round(time.Millisecond))
	})
}

type playlistImportResult struct {
	Name             string
	Added            []entry
	SkippedOwned     int
	NavidromeID      string
	NavidromeCreated bool
	NavidromeSongs   int
	PlaylistFile     string
}

// GET /wishlist/downloads — live download queue / SpotiFLAC progress.
// JSON by default; pass ?format=html (or Accept: text/html) for a browser page.
func (s *server) handleDownloadProgress(w http.ResponseWriter, r *http.Request) {
	user := requestUser(r)
	var (
		rep downloadStatusReport
		err error
	)
	if s.downloads != nil {
		rep, err = s.downloads.buildStatusReport(user)
	} else {
		rep = downloadStatusReport{
			UpdatedAt: time.Now().UTC(),
			Playlists: []playlistDownloadProgress{},
			Items:     []entry{},
			RecentLog: []string{},
		}
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	wantHTML := strings.EqualFold(r.URL.Query().Get("format"), "html") ||
		strings.Contains(strings.ToLower(r.Header.Get("Accept")), "text/html")
	if wantHTML {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(downloadProgressHTML(rep)))
		return
	}
	writeJSON(w, http.StatusOK, rep)
}

// ownedEntry loads the entry from the path {id} and enforces ownership.
func (s *server) ownedEntry(w http.ResponseWriter, r *http.Request) *entry {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid entry id")
		return nil
	}
	e, err := s.store.get(id)
	if errors.Is(err, sql.ErrNoRows) {
		writeError(w, http.StatusNotFound, "entry not found")
		return nil
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return nil
	}
	if u := requestUser(r); u != "" && e.Owner != u {
		writeError(w, http.StatusForbidden, "only the owner can modify this entry")
		return nil
	}
	return e
}

// POST /wishlist/{id}/retry — re-queue a failed (or skipped) download.
func (s *server) handleRetry(w http.ResponseWriter, r *http.Request) {
	e := s.ownedEntry(w, r)
	if e == nil {
		return
	}
	if s.downloads == nil || !s.downloads.cfg.Enabled {
		writeError(w, http.StatusServiceUnavailable, "auto-download is disabled on the server")
		return
	}
	if e.Acquired {
		writeError(w, http.StatusConflict, "entry was already downloaded and removed from the wishlist")
		return
	}
	// Manual retry gets a fresh attempt budget.
	if err := s.store.resetForRetry(e.ID); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	e.Status = statusQueued
	e.StatusMsg = ""
	e.Attempts = 0
	e.NextRetry = time.Time{}
	s.downloads.kick()
	writeJSON(w, http.StatusOK, e)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// wishlistSource reads the Boop server's wishlist through its integration API
// (DROME_WISHLIST_URL + DROME_INTEGRATION_TOKEN) and turns new wishes into
// download jobs here. When a job finishes it asks Boop to check its library,
// which takes the song off the listener's wishlist.
type wishlistSource struct {
	baseURL  string
	token    string
	interval time.Duration
	client   *http.Client
	store    *wishlistStore
	worker   *downloadWorker
	books    *booksService
}

func newWishlistSource(store *wishlistStore, worker *downloadWorker) *wishlistSource {
	base := strings.TrimRight(envOr("DROME_WISHLIST_URL", "http://drome-server:4534"), "/")
	token := strings.TrimSpace(envOr("DROME_INTEGRATION_TOKEN", ""))
	if token == "" {
		return nil
	}
	return &wishlistSource{
		baseURL:  base,
		token:    token,
		interval: envDuration("DROME_WISHLIST_POLL", 30*time.Second),
		client:   &http.Client{Timeout: 30 * time.Second},
		store:    store,
		worker:   worker,
	}
}

func (s *wishlistSource) do(ctx context.Context, method, path string, out any) error {
	req, err := http.NewRequestWithContext(ctx, method, s.baseURL+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+s.token)
	resp, err := s.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if resp.StatusCode >= 300 {
		return fmt.Errorf("%s %s: HTTP %d %s", method, path, resp.StatusCode, strings.TrimSpace(string(body)))
	}
	if out != nil && len(bytes.TrimSpace(body)) > 0 {
		return json.Unmarshal(body, out)
	}
	return nil
}

func (s *wishlistSource) run(ctx context.Context) {
	if s == nil {
		logf("wishlist source off: set DROME_INTEGRATION_TOKEN (and DROME_WISHLIST_URL)")
		return
	}
	logf("reading the wishlist from %s every %s", s.baseURL, s.interval)
	t := time.NewTicker(s.interval)
	defer t.Stop()
	for {
		if err := s.syncSongs(ctx); err != nil {
			logf("wishlist sync: %v", err)
		}
		if s.books != nil {
			if err := s.syncBooks(ctx); err != nil {
				logf("book wishlist sync: %v", err)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// syncSongs queues wishes it hasn't seen before and drops queued jobs whose
// wish is gone (the listener removed it, or it reached the library).
func (s *wishlistSource) syncSongs(ctx context.Context) error {
	var resp struct {
		Entries []entry `json:"entries"`
	}
	if err := s.do(ctx, http.MethodGet, "/integrations/wishes", &resp); err != nil {
		return err
	}
	live := map[int64]bool{}
	added := 0
	for _, r := range resp.Entries {
		live[r.ID] = true
		seen, err := s.store.remoteSeen(r.ID)
		if err != nil || seen {
			continue
		}
		job := r
		job.ID = 0
		job.Status = statusQueued
		if s.worker == nil || !s.worker.cfg.Enabled {
			job.Status = statusSkipped
		}
		job.StatusMsg = ""
		if job.CreatedAt.IsZero() {
			job.CreatedAt = time.Now()
		}
		if err := s.store.insert(&job); err != nil {
			logf("queue wish %d %q: %v", r.ID, r.Title, err)
			continue
		}
		_ = s.store.setRemoteID(job.ID, r.ID)
		_ = s.store.markRemoteSeen(r.ID)
		added++
	}
	removed, err := s.store.dropJobsWithoutWish(live)
	if err != nil {
		return err
	}
	if added > 0 || removed > 0 {
		logf("wishlist sync: %d new job(s), %d dropped", added, removed)
		if added > 0 && s.worker != nil {
			s.worker.kick()
		}
	}
	return nil
}

// reportDone asks Boop to look for a finished song in its library. Wished
// playlists (downloaded whole) are marked done instead.
func (s *wishlistSource) reportDone(ctx context.Context, remoteID int64, kind string) error {
	if kind == "track" {
		// The scan was just started; give Navidrome a moment, then let Boop's
		// periodic check catch anything slower.
		for i := 0; i < 3; i++ {
			var out struct {
				InLibrary bool `json:"inLibrary"`
			}
			if err := s.do(ctx, http.MethodPost, fmt.Sprintf("/integrations/wishes/%d/check", remoteID), &out); err != nil {
				return err
			}
			if out.InLibrary {
				return nil
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(20 * time.Second):
			}
		}
		return nil
	}
	return s.do(ctx, http.MethodPost, fmt.Sprintf("/integrations/wishes/%d/done", remoteID), nil)
}

// Store helpers for the remote link.

func (st *wishlistStore) migrateRemote() error {
	_, err := st.db.Exec(`CREATE TABLE IF NOT EXISTS remote_seen (
	remote_id INTEGER PRIMARY KEY,
	kind      TEXT NOT NULL DEFAULT 'song',
	seen_at   TEXT NOT NULL DEFAULT ''
);`)
	return err
}

func (st *wishlistStore) remoteSeen(remoteID int64) (bool, error) {
	var n int
	err := st.db.QueryRow(`SELECT COUNT(*) FROM remote_seen WHERE remote_id = ? AND kind = 'song'`, remoteID).Scan(&n)
	return n > 0, err
}

func (st *wishlistStore) markRemoteSeen(remoteID int64) error {
	_, err := st.db.Exec(`INSERT OR IGNORE INTO remote_seen (remote_id, kind, seen_at) VALUES (?, 'song', ?)`,
		remoteID, time.Now().UTC().Format(time.RFC3339))
	return err
}

func (st *wishlistStore) setRemoteID(localID, remoteID int64) error {
	_, err := st.db.Exec(`UPDATE entries SET remote_id = ? WHERE id = ?`, remoteID, localID)
	return err
}

func (st *wishlistStore) remoteID(localID int64) (int64, error) {
	var id int64
	err := st.db.QueryRow(`SELECT remote_id FROM entries WHERE id = ?`, localID).Scan(&id)
	return id, err
}

// dropJobsWithoutWish removes jobs whose wish is no longer on Boop's list,
// unless they're downloading right now. Jobs this worker split off an album
// or playlist (remote_id 0) are left alone.
func (st *wishlistStore) dropJobsWithoutWish(live map[int64]bool) (int, error) {
	rows, err := st.db.Query(`SELECT id, remote_id FROM entries WHERE remote_id != 0 AND status != ?`, statusDownloading)
	if err != nil {
		return 0, err
	}
	var drop []int64
	for rows.Next() {
		var id, rid int64
		if err := rows.Scan(&id, &rid); err != nil {
			rows.Close()
			return 0, err
		}
		if !live[rid] {
			drop = append(drop, id)
		}
	}
	rows.Close()
	for _, id := range drop {
		_ = st.delete(id)
	}
	return len(drop), nil
}

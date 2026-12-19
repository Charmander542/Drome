package main

import (
	"context"
	"time"
)

// The wishlist check looks for wanted songs in the library. A song that shows
// up (bought and added, ripped, copied in by other software…) leaves the
// wishlist, is recorded as an arrival for Home's "New in your library", joins
// the Navidrome playlist it was wished from, and gets synced lyrics.

func (s *wishlistStore) allWanted() ([]entry, error) {
	rows, err := s.db.Query(`SELECT id FROM entries WHERE acquired = 0 AND status NOT IN ('done') ORDER BY id`)
	if err != nil {
		return nil, err
	}
	var ids []int64
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return nil, err
		}
		ids = append(ids, id)
	}
	rows.Close()
	out := make([]entry, 0, len(ids))
	for _, id := range ids {
		e, err := s.get(id)
		if err != nil {
			continue
		}
		e.Status = statusWanted
		out = append(out, *e)
	}
	return out, nil
}

func (w *libraryWorker) runWishlistCheck(ctx context.Context) {
	interval := w.cfg.CheckInterval
	if interval <= 0 {
		interval = 5 * time.Minute
	}
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		w.checkWishlist(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// checkWishlist runs one pass over every wanted track.
func (w *libraryWorker) checkWishlist(ctx context.Context) {
	if w == nil || w.store == nil {
		return
	}
	wanted, err := w.store.allWanted()
	if err != nil {
		logf("wishlist check: %v", err)
		return
	}
	found := 0
	for i := range wanted {
		if ctx.Err() != nil {
			return
		}
		if w.checkEntry(ctx, &wanted[i]) {
			found++
		}
	}
	if found > 0 {
		logf("wishlist check: %d wished song(s) now in the library", found)
	}
}

// checkEntry reports whether a wanted track is in the library, and if so
// takes it off the wishlist.
func (w *libraryWorker) checkEntry(ctx context.Context, e *entry) bool {
	if e == nil || e.Kind != "track" {
		return false
	}
	w.checkMu.Lock()
	defer w.checkMu.Unlock()
	if !w.alreadyHaveOnAlbum(ctx, entryRecordingQuery(e)) {
		return false
	}
	w.arrived(ctx, e)
	return true
}

// arrived takes an entry off the wishlist now that it's in the library.
func (w *libraryWorker) arrived(ctx context.Context, e *entry) {
	now := time.Now()
	if err := w.store.recordArrival(e, now); err != nil {
		logf("record arrival %q: %v", e.Title, err)
	}
	if err := w.store.delete(e.ID); err != nil {
		logf("remove arrived wish %q: %v", e.Title, err)
	}
	logf("wishlist: %q — %q is in the library", e.Artist, e.Title)
	if e.SourcePlaylistID != "" {
		go w.syncSourcePlaylist(context.Background(), e, e, true)
	}
	if w.lyrics != nil {
		go w.lyrics.syncNewArrival(context.Background(), e.Title, e.Artist, e.Album, e.CreatedAt)
	}
}

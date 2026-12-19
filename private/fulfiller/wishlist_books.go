package main

import (
	"context"
	"fmt"
	"net/http"
	"time"
)

// Book wishes: for each one Boop hasn't seen fulfilled, search the release
// sources, take the best-scored release that has seeders and matches the
// author, and queue it. Anything without a good release is left for the
// operator (GET /books/status, POST /books/releases, POST /books/downloads).

type remoteBookWish struct {
	ID    int64    `json:"id"`
	Owner string   `json:"owner"`
	Kind  string   `json:"kind"`
	Book  bookMeta `json:"book"`
}

func (s *wishlistSource) syncBooks(ctx context.Context) error {
	var resp struct {
		Wishes []remoteBookWish `json:"wishes"`
	}
	if err := s.do(ctx, http.MethodGet, "/integrations/books", &resp); err != nil {
		return err
	}
	for _, w := range resp.Wishes {
		seen, err := s.store.remoteBookSeen(w.ID)
		if err != nil || seen {
			continue
		}
		// Mark first, so a search that keeps failing isn't retried every poll.
		_ = s.store.markRemoteBookSeen(w.ID)
		if err := s.queueBookWish(ctx, w); err != nil {
			logf("books: wish %d %q: %v", w.ID, w.Book.Title, err)
		}
	}
	return nil
}

func (s *wishlistSource) queueBookWish(ctx context.Context, w remoteBookWish) error {
	sctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	kind := normalizeBookKind(w.Kind)
	releases, _ := s.books.search.find(sctx, w.Book, kind)
	var pick *bookRelease
	for i := range releases {
		r := releases[i]
		if r.Seeders > 0 && r.AuthorMatch && r.Score > 0 {
			pick = &releases[i]
			break
		}
	}
	if pick == nil {
		return fmt.Errorf("no release with seeders that matches the author (%d found)", len(releases))
	}
	rel, link, ok := s.books.search.lookup(pick.ID)
	if !ok {
		return fmt.Errorf("release %s vanished from the search cache", pick.ID)
	}
	job := bookJob{
		Owner:    w.Owner,
		Kind:     kind,
		Book:     w.Book,
		Release:  rel,
		Link:     link,
		InfoHash: rel.InfoHash,
	}
	if err := s.store.insertBookJob(&job); err != nil {
		return err
	}
	_ = s.store.setBookJobRemoteWish(job.ID, w.ID)
	logf("books: wish %d → job %d (%s %q from %s, score %.1f)", w.ID, job.ID, kind, w.Book.Title, rel.Source, rel.Score)
	s.books.poke()
	return nil
}

func (s *wishlistSource) reportBookDone(ctx context.Context, wishID int64) {
	if err := s.do(ctx, http.MethodPost, fmt.Sprintf("/integrations/books/%d/check", wishID), nil); err != nil {
		logf("books: tell boop about wish %d: %v", wishID, err)
	}
}

func (st *wishlistStore) remoteBookSeen(id int64) (bool, error) {
	var n int
	err := st.db.QueryRow(`SELECT COUNT(*) FROM remote_seen WHERE remote_id = ? AND kind = 'book'`, -id).Scan(&n)
	return n > 0, err
}

// Book wish ids share the remote_seen table with songs, stored negated so the
// two id spaces never collide.
func (st *wishlistStore) markRemoteBookSeen(id int64) error {
	_, err := st.db.Exec(`INSERT OR IGNORE INTO remote_seen (remote_id, kind, seen_at) VALUES (?, 'book', ?)`,
		-id, time.Now().UTC().Format(time.RFC3339))
	return err
}

func (st *wishlistStore) setBookJobRemoteWish(jobID, wishID int64) error {
	_, err := st.db.Exec(`UPDATE book_jobs SET remote_wish_id = ? WHERE id = ?`, wishID, jobID)
	return err
}

func (st *wishlistStore) bookJobRemoteWish(jobID int64) (int64, error) {
	var id int64
	err := st.db.QueryRow(`SELECT remote_wish_id FROM book_jobs WHERE id = ?`, jobID).Scan(&id)
	return id, err
}

package main

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// booksService owns book search, the download queue and the library shelf.
type booksService struct {
	cfg    booksConfig
	store  *wishlistStore
	qbit   *qbitClient
	scan   func(context.Context) error // Navidrome rescan (may be nil)
	meta   *bookMetaSearch
	search *bookReleaseSearch

	mu sync.Mutex
	// live qBittorrent stats by job id (not persisted)
	live map[int64]qbitTorrent
	// first time a downloading job's torrent went missing from qBittorrent
	missingSince map[int64]time.Time
	wake         chan struct{}
	// remote is the Boop server whose book wishlist feeds this queue.
	remote *wishlistSource
}

func newBooksService(cfg booksConfig, store *wishlistStore, scan func(context.Context) error) *booksService {
	qbit := newQbitClient(cfg.QbitURL, cfg.QbitUser, cfg.QbitPass)
	return &booksService{
		cfg:          cfg,
		store:        store,
		qbit:         qbit,
		scan:         scan,
		meta:         newBookMetaSearch(cfg),
		search:       newBookReleaseSearch(cfg, qbit),
		live:         map[int64]qbitTorrent{},
		missingSince: map[int64]time.Time{},
		wake:         make(chan struct{}, 1),
	}
}

func (b *booksService) poke() {
	select {
	case b.wake <- struct{}{}:
	default:
	}
}

func (b *booksService) run(ctx context.Context) {
	if b == nil || !b.cfg.enabled() {
		return
	}
	if err := ensureIncoming(b.cfg); err != nil {
		logf("books: staging folder: %v", err)
	}
	// Anything mid-import when we stopped gets another go.
	if jobs, err := b.store.bookJobs("status = ?", bookJobImporting); err == nil {
		for _, j := range jobs {
			_ = b.store.updateBookJob(j.ID, map[string]any{"status": bookJobDownloading})
		}
	}
	logf("books: library %s (qBittorrent %s, staging %s)", b.cfg.Dir, b.cfg.QbitURL, b.cfg.incomingHostDir())
	t := time.NewTicker(4 * time.Second)
	defer t.Stop()
	for {
		b.tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-b.wake:
		}
	}
}

func (b *booksService) tick(ctx context.Context) {
	queued, _ := b.store.bookJobs("status = ?", bookJobQueued)
	for _, j := range queued {
		b.start(ctx, j)
	}
	active, _ := b.store.bookJobs("status = ?", bookJobDownloading)
	if len(active) == 0 {
		return
	}
	var hashes []string
	for _, j := range active {
		if j.InfoHash != "" {
			hashes = append(hashes, j.InfoHash)
		}
	}
	torrents, err := b.qbit.torrents(ctx, hashes, "")
	if err != nil {
		logf("books: qBittorrent poll: %v", err)
		return
	}
	byHash := map[string]qbitTorrent{}
	for _, t := range torrents {
		byHash[strings.ToLower(t.Hash)] = t
	}
	for _, j := range active {
		t, ok := byHash[j.InfoHash]
		if !ok {
			b.mu.Lock()
			since, seen := b.missingSince[j.ID]
			if !seen {
				b.missingSince[j.ID] = time.Now()
			}
			b.mu.Unlock()
			if seen && time.Since(since) > 3*time.Minute {
				b.fail(j, "the torrent was removed from qBittorrent")
			}
			continue
		}
		b.mu.Lock()
		delete(b.missingSince, j.ID)
		b.live[j.ID] = t
		b.mu.Unlock()
		if t.failed() {
			b.fail(j, "qBittorrent reports the torrent as "+t.State)
			continue
		}
		if !t.complete() {
			if absFloat(t.Progress-j.Progress) > 0.005 {
				_ = b.store.updateBookJob(j.ID, map[string]any{"progress": t.Progress})
			}
			continue
		}
		b.finish(ctx, j)
	}
}

func (b *booksService) start(ctx context.Context, j bookJob) {
	res, err := resolveTorrentLink(ctx, j.Link)
	if err != nil {
		b.fail(j, err.Error())
		return
	}
	savePath := filepath.Join(b.cfg.incomingHostDir(), strconv.FormatInt(j.ID, 10))
	tag := fmt.Sprintf("drome-book-%d", j.ID)
	b.qbit.ensureCategory(ctx, b.cfg.QbitCategory)
	if res.Magnet != "" {
		err = b.qbit.addMagnet(ctx, res.Magnet, savePath, b.cfg.QbitCategory, tag)
	} else {
		err = b.qbit.addTorrentFile(ctx, res.File, savePath, b.cfg.QbitCategory, tag)
	}
	if err != nil {
		// A duplicate (e.g. a retry) is "refused" but already there — keep it.
		if ts, lerr := b.qbit.torrents(ctx, []string{res.InfoHash}, ""); lerr != nil || len(ts) == 0 {
			b.fail(j, err.Error())
			return
		}
	}
	_ = b.store.updateBookJob(j.ID, map[string]any{
		"status": bookJobDownloading, "info_hash": res.InfoHash, "error": "",
	})
	logf("books: job %d sent to qBittorrent (%s) — %q", j.ID, res.InfoHash, j.Book.Title)
}

func (b *booksService) finish(ctx context.Context, j bookJob) {
	_ = b.store.updateBookJob(j.ID, map[string]any{"status": bookJobImporting, "progress": 1.0})
	rel, err := importBookJob(ctx, b.cfg, j)
	if err != nil {
		b.fail(j, "import: "+err.Error())
		return
	}
	_ = b.store.updateBookJob(j.ID, map[string]any{"status": bookJobDone, "dest": rel, "error": ""})
	b.mu.Lock()
	delete(b.live, j.ID)
	b.mu.Unlock()
	logf("books: job %d imported → %s", j.ID, rel)
	if b.remote != nil {
		if wishID, _ := b.store.bookJobRemoteWish(j.ID); wishID != 0 {
			go b.remote.reportBookDone(context.Background(), wishID)
		}
	}
	if b.scan != nil && j.Kind == "audiobook" {
		if err := b.scan(ctx); err != nil {
			logf("books: navidrome scan: %v (picked up on the next scheduled scan)", err)
		}
	}
}

func (b *booksService) fail(j bookJob, msg string) {
	logf("books: job %d failed: %s", j.ID, msg)
	_ = b.store.updateBookJob(j.ID, map[string]any{"status": bookJobFailed, "error": truncate(msg, 400)})
	b.mu.Lock()
	delete(b.live, j.ID)
	delete(b.missingSince, j.ID)
	b.mu.Unlock()
}

// withLive fills in transfer speed/ETA from the last qBittorrent poll.
func (b *booksService) withLive(jobs []bookJob) []bookJob {
	b.mu.Lock()
	defer b.mu.Unlock()
	for i := range jobs {
		if t, ok := b.live[jobs[i].ID]; ok && jobs[i].Status == bookJobDownloading {
			jobs[i].Progress = t.Progress
			jobs[i].Speed = t.DlSpeed
			if t.ETA > 0 && t.ETA < 8640000 {
				jobs[i].ETA = t.ETA
			}
		}
	}
	return jobs
}

// cancel removes a job; a running torrent is deleted with its staged files.
func (b *booksService) cancel(ctx context.Context, j bookJob) error {
	if j.InfoHash != "" && j.Status != bookJobDone {
		if err := b.qbit.deleteTorrent(ctx, j.InfoHash, true); err != nil {
			return err
		}
	}
	b.mu.Lock()
	delete(b.live, j.ID)
	delete(b.missingSince, j.ID)
	b.mu.Unlock()
	return b.store.deleteBookJob(j.ID)
}

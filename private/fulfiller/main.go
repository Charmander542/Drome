// drome-fulfiller works through a Boop server's wishlist (private; not part
// of the public Boop repo). It reads wanted songs and books from Boop's
// integration API, downloads them into the shared library, asks Navidrome to
// rescan, and tells Boop, which then takes the item off the listener's
// wishlist. Its own pages (download progress, book jobs, retries) are behind
// DROME_FULFILLER_PASSWORD.
package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

type config struct {
	ListenAddr          string
	NavidromeURL        string
	SpotifyClientID     string
	SpotifyClientSecret string
	SpotifyMarket       string
	DBPath              string
	Download            downloadConfig
	Cleanup             cleanupConfig
	Password            string
}

func configFromEnv() config {
	dl := downloadConfigFromEnv()
	return config{
		ListenAddr:          envOr("DROME_LISTEN_ADDR", ":4535"),
		NavidromeURL:        envOr("DROME_NAVIDROME_URL", "http://navidrome:4533"),
		SpotifyClientID:     os.Getenv("DROME_SPOTIFY_CLIENT_ID"),
		SpotifyClientSecret: os.Getenv("DROME_SPOTIFY_CLIENT_SECRET"),
		SpotifyMarket:       envOr("DROME_SPOTIFY_MARKET", "US"),
		DBPath:              envOr("DROME_DB_PATH", "/data/fulfiller.db"),
		Download:            dl,
		Cleanup:             cleanupConfigFromEnv(dl.MusicDir),
		Password:            os.Getenv("DROME_FULFILLER_PASSWORD"),
	}
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func main() {
	cfg := configFromEnv()

	store, err := openStore(cfg.DBPath)
	if err != nil {
		log.Fatalf("open store: %v", err)
	}
	defer store.Close()

	if n, err := store.purgeCompleted(); err != nil {
		log.Printf("purge finished jobs: %v", err)
	} else if n > 0 {
		log.Printf("purged %d finished jobs", n)
	}

	spotify := newSpotifyClient(cfg.SpotifyClientID, cfg.SpotifyClientSecret, cfg.SpotifyMarket)
	worker := newDownloadWorker(cfg.Download, store, newNavidromeVerifier(cfg.NavidromeURL, 5*time.Minute), spotify, cfg.NavidromeURL)
	cleaner := newLibraryCleaner(cfg.Cleanup, worker.triggerScan)
	source := newWishlistSource(store, worker)
	worker.remote = source
	srv := &server{
		store:     store,
		navidrome: worker.navidrome,
		spotify:   spotify,
		downloads: worker,
		wishlist:  source,
		password:  cfg.Password,
	}
	if bc := booksConfigFromEnv(); bc.enabled() {
		srv.books = newBooksService(bc, store, worker.triggerScan)
		if source != nil {
			source.books = srv.books
			srv.books.remote = source
		}
	} else if bc.Dir != "" {
		log.Printf("books: DROME_BOOKS_DIR %s is not a directory — book downloads disabled", bc.Dir)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go worker.Run(ctx)
	go cleaner.Run(ctx)
	go source.run(ctx)
	go srv.books.run(ctx)

	httpSrv := &http.Server{Addr: cfg.ListenAddr, Handler: srv.routes()}
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shutdownCtx)
		worker.Close()
	}()

	log.Printf("drome-fulfiller listening on %s (navidrome: %s, db: %s, music: %s, downloads: %v)",
		cfg.ListenAddr, cfg.NavidromeURL, cfg.DBPath, cfg.Download.MusicDir, cfg.Download.Enabled)
	if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}

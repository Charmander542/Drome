// drome-server is the companion backend for the Drome iOS app.
//
// It keeps the wishlist (songs and books a listener wants but doesn't have),
// which cannot live in Navidrome because Subsonic playlists can only reference
// tracks that already exist in the library. Identity stays with Navidrome: every request carries Subsonic
// token credentials which are verified against the Navidrome server before
// being served. Spotify links are resolved from public page metadata by
// default (no API key); optional client-credentials improve metadata quality.
//
// Wanted items are checked against the library every few minutes; when one
// shows up it leaves the wishlist and is recorded as an arrival. Other software
// can read the wishlist through the integration API (integrations.go,
// docs/wishlist-protocol.md).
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
	Library             libraryConfig
	OutsidePlan         outsidePlanConfig
	IntegrationToken    string
}

func configFromEnv() config {
	cfg := config{
		ListenAddr:          envOr("DROME_LISTEN_ADDR", ":4534"),
		NavidromeURL:        envOr("DROME_NAVIDROME_URL", "http://navidrome:4533"),
		SpotifyClientID:     os.Getenv("DROME_SPOTIFY_CLIENT_ID"),
		SpotifyClientSecret: os.Getenv("DROME_SPOTIFY_CLIENT_SECRET"),
		SpotifyMarket:       envOr("DROME_SPOTIFY_MARKET", "US"),
		DBPath:              envOr("DROME_DB_PATH", "drome.db"),
		Library:             libraryConfigFromEnv(),
		OutsidePlan:         outsidePlanConfigFromEnv(),
		IntegrationToken:    os.Getenv("DROME_INTEGRATION_TOKEN"),
	}
	return cfg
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
		log.Printf("purge completed wishlist rows: %v", err)
	} else if n > 0 {
		log.Printf("purged %d wishlist entries marked done", n)
	}

	spotify := newSpotifyClient(cfg.SpotifyClientID, cfg.SpotifyClientSecret, cfg.SpotifyMarket)
	if spotify.hasAPICreds() {
		log.Printf("spotify metadata: Web API (client credentials)")
	} else {
		log.Printf("spotify metadata: public Open Graph / oEmbed (no API key)")
	}

	worker := newLibraryWorker(cfg.Library, store, newNavidromeVerifier(cfg.NavidromeURL, 5*time.Minute), spotify, cfg.NavidromeURL)
	lyrics := newLyricsIndex(cfg.Library.MusicDir)
	lyricsSync := newLyricsSyncer(
		lyricsSyncConfigFromEnv(cfg.Library.MusicDir, cfg.DBPath),
		cfg.Library.MusicDir,
		lyrics,
	)
	worker.setLyricsSyncer(lyricsSync)
	srv := &server{
		store:            store,
		navidrome:        worker.navidrome,
		spotify:          spotify,
		library:          worker,
		integrationToken: cfg.IntegrationToken,
		connect:          newConnectHub(),
		lyrics:           lyrics,
		lyricsSync:       lyricsSync,
		singalong:        newSingalongQueue(singalongConfigFromEnv(cfg.DBPath), cfg.NavidromeURL),
	}
	if srv.singalong != nil {
		srv.singalong.backfillCreds = worker.scanCreds
	}
	if envInt("DROME_OUTSIDE_PLAN_NEW_ARTISTS", 1) > 0 {
		srv.related = newDeezerRelated()
	}
	if bc := booksConfigFromEnv(); bc.enabled() {
		srv.books = newBooksService(bc, store)
	} else if bc.Dir != "" {
		log.Printf("books: DROME_BOOKS_DIR %s is not a directory — books disabled", bc.Dir)
	}
	meditation := newMeditationServiceFromEnv(worker.triggerScan)
	planner := newOutsidePlanner(cfg.OutsidePlan, srv)

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go worker.runWishlistCheck(ctx)
	go planner.Run(ctx)
	go lyrics.run(ctx.Done())
	go func() {
		lyricsSync.runBackfill(ctx)
		lyricsSync.runKaraokeBackfill(ctx)
		lyricsSync.runCensorRecheck(ctx)
	}()
	go lyricsSync.runAlignWorker(ctx)
	go srv.singalong.run(ctx)
	go meditation.run(ctx)

	httpSrv := &http.Server{Addr: cfg.ListenAddr, Handler: srv.routes()}
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shutdownCtx)
	}()

	log.Printf("drome-server listening on %s (navidrome: %s, db: %s, music: %s, wishlist check: %s, outsidePlan: %v/%s, integrations: %v)",
		cfg.ListenAddr, cfg.NavidromeURL, cfg.DBPath, cfg.Library.MusicDir,
		cfg.Library.CheckInterval, cfg.OutsidePlan.Enabled, cfg.OutsidePlan.Interval,
		cfg.IntegrationToken != "")
	if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}

package main

import (
	"net/http"
	"time"
)

func (s *server) registerMixRoutes(mux *http.ServeMux) {
	// Daily / vibe mixes moved on-device (MadeForYouStore). Companion serves
	// outside-library Spotify picks for the Discover review playlist.
	mux.HandleFunc("GET /recommendations/outside", s.requireAuth(s.handleOutsidePicks))
	mux.HandleFunc("GET /recommendations/discover", s.requireAuth(s.handleDiscoverInbox))
}

func radioDay(now time.Time, tzName string) string {
	loc, err := time.LoadLocation(tzName)
	if err != nil || tzName == "" {
		loc = time.Local
	}
	t := now.In(loc)
	if t.Hour() < 4 {
		t = t.AddDate(0, 0, -1)
	}
	return t.Format("2006-01-02")
}

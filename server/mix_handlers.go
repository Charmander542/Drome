package main

import (
	"net/http"
	"time"
)

func (s *server) registerMixRoutes(mux *http.ServeMux) {
	// Daily / vibe mixes moved on-device (MadeForYouStore). Companion only serves
	// outside-library Spotify picks here.
	mux.HandleFunc("GET /recommendations/outside", s.requireAuth(s.handleOutsidePicks))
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

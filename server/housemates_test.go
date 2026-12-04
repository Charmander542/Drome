package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func playAt(id string, at time.Time) sharedPlay {
	raw, _ := json.Marshal(map[string]any{"id": id, "title": "Song " + id, "userRating": 4, "starred": "x"})
	return sharedPlay{Song: raw, PlayedAt: at.UTC().Format(time.RFC3339)}
}

func TestHousematesAreReciprocal(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam", "alex")
	st, now := srv.store, time.Now()

	// Sam shares; Charlie doesn't yet — Charlie sees nobody.
	if err := st.setSharingPlays("Sam", true, now); err != nil {
		t.Fatal(err)
	}
	if n, err := st.addSharedPlays("sam", []sharedPlay{playAt("s1", now.Add(-time.Hour))}, now); err != nil || n != 1 {
		t.Fatalf("stored=%d err=%v", n, err)
	}
	sharing, people, err := st.housematesFor("charlie", now)
	if err != nil || sharing || len(people) != 0 {
		t.Fatalf("non-sharer sees: sharing=%v people=%+v err=%v", sharing, people, err)
	}

	// Once Charlie shares, Sam shows up; Alex (not sharing) and Charlie don't.
	if err := st.setSharingPlays("charlie", true, now); err != nil {
		t.Fatal(err)
	}
	sharing, people, err = st.housematesFor("charlie", now)
	if err != nil || !sharing || len(people) != 1 || people[0].Username != "sam" || len(people[0].Plays) != 1 {
		t.Fatalf("sharer sees: sharing=%v people=%+v err=%v", sharing, people, err)
	}
	// The sender's own rating and like never leave their device's view.
	if got := string(people[0].Plays[0].Song); strings.Contains(got, "userRating") || strings.Contains(got, "starred") {
		t.Fatalf("personal fields leaked: %s", got)
	}
}

func TestPausingDeletesSharedPlays(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	st, now := srv.store, time.Now()
	_ = st.setSharingPlays("charlie", true, now)
	_ = st.setSharingPlays("sam", true, now)
	_, _ = st.addSharedPlays("sam", []sharedPlay{playAt("s1", now.Add(-time.Minute))}, now)

	if err := st.setSharingPlays("sam", false, now); err != nil {
		t.Fatal(err)
	}
	if _, people, _ := st.housematesFor("charlie", now); len(people) != 0 {
		t.Fatalf("paused housemate still visible: %+v", people)
	}
	// Plays sent while paused are dropped, and nothing comes back on resume.
	if n, _ := st.addSharedPlays("sam", []sharedPlay{playAt("s2", now)}, now); n != 0 {
		t.Fatalf("stored %d plays while paused", n)
	}
	_ = st.setSharingPlays("sam", true, now)
	if mine, _ := st.recentSharedSongs("sam", 50, now); len(mine) != 0 {
		t.Fatalf("old plays came back after resume: %+v", mine)
	}
}

func TestSharedPlaysKeepLast50WithinAWeek(t *testing.T) {
	srv := newHandoffTestServer(t, "sam")
	st, now := srv.store, time.Now()
	_ = st.setSharingPlays("sam", true, now)

	var plays []sharedPlay
	plays = append(plays, playAt("old", now.Add(-8*24*time.Hour))) // too old
	plays = append(plays, playAt("future", now.Add(time.Hour)))    // clock skew
	for i := 0; i < 60; i++ {
		plays = append(plays, playAt(fmt.Sprintf("s%02d", i), now.Add(-time.Duration(60-i)*time.Minute)))
	}
	if _, err := st.addSharedPlays("sam", plays, now); err != nil {
		t.Fatal(err)
	}
	mine, err := st.recentSharedSongs("sam", 100, now)
	if err != nil {
		t.Fatal(err)
	}
	if len(mine) != sharedPlaysMax {
		t.Fatalf("kept %d plays, want %d", len(mine), sharedPlaysMax)
	}
	if !strings.Contains(string(mine[0].Song), `"s59"`) || strings.Contains(string(mine[len(mine)-1].Song), `"s09"`) {
		t.Fatalf("kept the wrong plays: newest=%s oldest=%s", mine[0].Song, mine[len(mine)-1].Song)
	}

	// A week later everything has aged out.
	_, _ = st.addSharedPlays("sam", nil, now.Add(8*24*time.Hour))
	if mine, _ := st.recentSharedSongs("sam", 100, now.Add(8*24*time.Hour)); len(mine) != 0 {
		t.Fatalf("plays survived past a week: %d", len(mine))
	}
}

func TestRepeatPlaysShowOnceAndHiddenSongsStayHidden(t *testing.T) {
	srv := newHandoffTestServer(t, "sam")
	st, now := srv.store, time.Now()
	_ = st.setSharingPlays("sam", true, now)
	_, _ = st.addSharedPlays("sam", []sharedPlay{
		playAt("a", now.Add(-3*time.Hour)),
		playAt("b", now.Add(-2*time.Hour)),
		playAt("a", now.Add(-1*time.Hour)),
	}, now)
	mine, _ := st.recentSharedSongs("sam", 10, now)
	if len(mine) != 2 || !strings.Contains(string(mine[0].Song), `"a"`) {
		t.Fatalf("want a then b once each, got %+v", mine)
	}

	if err := st.hideSharedSong("Sam", "a"); err != nil {
		t.Fatal(err)
	}
	_, _ = st.addSharedPlays("sam", []sharedPlay{playAt("a", now)}, now)
	mine, _ = st.recentSharedSongs("sam", 10, now)
	if len(mine) != 1 || !strings.Contains(string(mine[0].Song), `"b"`) {
		t.Fatalf("hidden song shared again: %+v", mine)
	}
	if n, _ := st.hiddenSharedCount("sam"); n != 1 {
		t.Fatalf("hidden=%d", n)
	}
	// Unhiding brings the song's earlier plays back without playing it again.
	_ = st.clearHiddenShared("sam")
	if mine, _ = st.recentSharedSongs("sam", 10, now); len(mine) != 2 {
		t.Fatalf("unhidden song not back: %+v", mine)
	}
	_, _ = st.addSharedPlays("sam", []sharedPlay{playAt("a", now)}, now)
	if mine, _ = st.recentSharedSongs("sam", 10, now); len(mine) != 2 ||
		!strings.Contains(string(mine[0].Song), `"a"`) {
		t.Fatalf("unhidden song not shared: %+v", mine)
	}
}

func TestHousemateWhoHidEverythingIsNotListed(t *testing.T) {
	srv := newHandoffTestServer(t, "sam")
	st, now := srv.store, time.Now()
	_ = st.setSharingPlays("sam", true, now)
	_ = st.setSharingPlays("alex", true, now)
	_, _ = st.addSharedPlays("alex", []sharedPlay{playAt("a", now.Add(-time.Hour))}, now)
	_ = st.hideSharedSong("alex", "a")
	if _, people, err := st.housematesFor("sam", now); err != nil || len(people) != 0 {
		t.Fatalf("want nobody listed, got %+v (%v)", people, err)
	}
	_ = st.clearHiddenShared("alex")
	if _, people, _ := st.housematesFor("sam", now); len(people) != 1 || len(people[0].Plays) != 1 {
		t.Fatalf("want alex back with 1 play, got %+v", people)
	}
}

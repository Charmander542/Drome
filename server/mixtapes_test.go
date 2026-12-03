package main

import (
	"encoding/json"
	"fmt"
	"testing"
	"time"
)

func playBy(id, artist string, at time.Time) sharedPlay {
	raw, _ := json.Marshal(map[string]any{"id": id, "title": "Song " + id, "artistId": artist})
	return sharedPlay{Song: raw, PlayedAt: at.UTC().Format(time.RFC3339)}
}

func tapeIDs(t *testing.T, songs []json.RawMessage) []string {
	t.Helper()
	ids := make([]string, len(songs))
	for i, s := range songs {
		id, err := handoffSongID(s)
		if err != nil {
			t.Fatal(err)
		}
		ids[i] = id
	}
	return ids
}

// Charlie: c0…c9 by artists ca0…ca9, plus "shared" (both played) and one
// song by Sam's artist "sa0". Sam: s0…s9 by sa0…sa9, plus "shared".
func seedMixtapePair(t *testing.T) (*wishlistStore, time.Time) {
	t.Helper()
	srv := newHandoffTestServer(t, "charlie", "sam")
	st, now := srv.store, time.Now()
	for _, u := range []string{"charlie", "sam"} {
		if err := st.setSharingPlays(u, true, now); err != nil {
			t.Fatal(err)
		}
	}
	var mine, theirs []sharedPlay
	for i := 0; i < 10; i++ {
		at := now.Add(-time.Duration(i+1) * time.Minute)
		mine = append(mine, playBy(fmt.Sprintf("c%d", i), fmt.Sprintf("ca%d", i), at))
		theirs = append(theirs, playBy(fmt.Sprintf("s%d", i), fmt.Sprintf("sa%d", i), at))
	}
	mine = append(mine, playBy("shared", "x", now.Add(-20*time.Minute)), playBy("near", "sa0", now.Add(-21*time.Minute)))
	theirs = append(theirs, playBy("shared", "x", now.Add(-30*time.Minute)))
	if _, err := st.addSharedPlays("charlie", mine, now); err != nil {
		t.Fatal(err)
	}
	if _, err := st.addSharedPlays("sam", theirs, now); err != nil {
		t.Fatal(err)
	}
	return st, now
}

func TestMixtapeIsTheSameForBothPeople(t *testing.T) {
	st, now := seedMixtapePair(t)
	mine, common, err := st.mixtapeFor("charlie", "sam", "2026-12-03", now)
	if err != nil || len(mine) == 0 {
		t.Fatalf("no tape: %v", err)
	}
	theirs, _, _ := st.mixtapeFor("Sam", "charlie", "2026-12-03", now)
	a, b := tapeIDs(t, mine), tapeIDs(t, theirs)
	if fmt.Sprint(a) != fmt.Sprint(b) {
		t.Fatalf("tapes differ:\n%v\n%v", a, b)
	}
	// Both-played first, then the song by an artist Sam plays, then the rest.
	if common != 1 || a[0] != "shared" || a[1] != "near" {
		t.Fatalf("order: common=%d %v", common, a)
	}
	if len(a) != 22 {
		t.Fatalf("want 22 distinct songs, got %d", len(a))
	}
	// Another day is a different tape.
	other, _, _ := st.mixtapeFor("charlie", "sam", "2026-12-04", now)
	if fmt.Sprint(tapeIDs(t, other)) == fmt.Sprint(a) {
		t.Fatal("tape didn't change with the day")
	}
}

func TestMixtapeKeepsItsOrderWhenSomeonePlaysMore(t *testing.T) {
	st, now := seedMixtapePair(t)
	before, _, _ := st.mixtapeFor("charlie", "sam", "2026-12-03", now)
	if _, err := st.addSharedPlays("sam", []sharedPlay{playBy("s-new", "sa-new", now)}, now); err != nil {
		t.Fatal(err)
	}
	after, _, _ := st.mixtapeFor("charlie", "sam", "2026-12-03", now)
	// Each person's songs keep their relative order; the new one just slots in.
	for _, prefix := range []string{"c", "s"} {
		var x, y []string
		for _, id := range tapeIDs(t, before) {
			if id[:1] == prefix {
				x = append(x, id)
			}
		}
		for _, id := range tapeIDs(t, after) {
			if id[:1] == prefix && id != "s-new" {
				y = append(y, id)
			}
		}
		if fmt.Sprint(x) != fmt.Sprint(y) {
			t.Fatalf("%s songs reshuffled:\n%v\n%v", prefix, x, y)
		}
	}
}

func TestMixtapeRespectsHidingAndPausing(t *testing.T) {
	st, now := seedMixtapePair(t)
	if err := st.hideSharedSong("sam", "s3"); err != nil {
		t.Fatal(err)
	}
	tape, _, _ := st.mixtapeFor("charlie", "sam", "2026-12-03", now)
	for _, id := range tapeIDs(t, tape) {
		if id == "s3" {
			t.Fatal("hidden song is still on the tape")
		}
	}

	// A viewer who stops sharing sees no housemates, so no tapes either.
	_ = st.setSharingPlays("charlie", false, now)
	_, people, _ := st.housematesFor("charlie", now)
	tapes, err := st.mixtapesFor("charlie", people, "2026-12-03", now)
	if err != nil || len(tapes) != 0 {
		t.Fatalf("non-sharer got tapes: %+v %v", tapes, err)
	}
	// And Sam's tape with Charlie is gone, since Charlie's plays were deleted.
	_, samSees, _ := st.housematesFor("sam", now)
	if tapes, _ := st.mixtapesFor("sam", samSees, "2026-12-03", now); len(tapes) != 0 {
		t.Fatalf("tape outlived pausing: %+v", tapes)
	}
}

func TestNoMixtapeUntilBothHavePlayedEnough(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	st, now := srv.store, time.Now()
	_ = st.setSharingPlays("charlie", true, now)
	_ = st.setSharingPlays("sam", true, now)
	var mine []sharedPlay
	for i := 0; i < 10; i++ {
		mine = append(mine, playBy(fmt.Sprintf("c%d", i), "a", now.Add(-time.Duration(i+1)*time.Minute)))
	}
	_, _ = st.addSharedPlays("charlie", mine, now)
	_, _ = st.addSharedPlays("sam", []sharedPlay{playBy("s0", "b", now.Add(-time.Minute))}, now)
	_, people, _ := st.housematesFor("charlie", now)
	if tapes, _ := st.mixtapesFor("charlie", people, "2026-12-03", now); len(tapes) != 0 {
		t.Fatalf("tape with only one song from Sam: %+v", tapes)
	}
}

func TestMixtapeDayFallsBackToServerDate(t *testing.T) {
	now := time.Date(2026, 12, 3, 22, 0, 0, 0, time.UTC)
	if got := mixtapeDay("2026-12-02", now); got != "2026-12-02" {
		t.Fatal(got)
	}
	for _, bad := range []string{"", "yesterday", "2026-13-40"} {
		if got := mixtapeDay(bad, now); got != "2026-12-03" {
			t.Fatalf("%q → %s", bad, got)
		}
	}
}

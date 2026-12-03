package main

import (
	"encoding/json"
	"hash/fnv"
	"sort"
	"strings"
	"time"
)

// Mixtapes: a daily blend of two housemates' shared plays. Both people get
// the same tape — it depends only on the pair and the day, never on who's
// asking — and it's built from live shared plays, so hiding a song or
// pausing sharing takes it out straight away.
//
// Order: songs you've both played, then songs by artists the other person
// played too, then everything else, alternating between the two people.
// Within a tier, songs sort by a hash of (day, pair, song), so a new play
// slots in without reshuffling the rest of the tape.

const (
	mixtapeLength  = 30
	mixtapeMinEach = 5 // distinct songs each person needs before there's a tape
)

type mixtape struct {
	Username    string            `json:"username"`
	DisplayName string            `json:"displayName"`
	Day         string            `json:"day"`
	InCommon    int               `json:"inCommon"`
	Songs       []json.RawMessage `json:"songs"`
}

type mixtapeSong struct {
	id     string
	artist string
	raw    json.RawMessage
}

func mixtapeSongs(plays []sharedPlay) []mixtapeSong {
	out := make([]mixtapeSong, 0, len(plays))
	for _, p := range plays {
		var meta struct {
			ID       string `json:"id"`
			ArtistID string `json:"artistId"`
			Artist   string `json:"artist"`
		}
		if json.Unmarshal(p.Song, &meta) != nil || meta.ID == "" {
			continue
		}
		artist := meta.ArtistID
		if artist == "" {
			artist = strings.ToLower(strings.TrimSpace(meta.Artist))
		}
		out = append(out, mixtapeSong{id: meta.ID, artist: artist, raw: p.Song})
	}
	return out
}

// mixtapeDay is the caller's local date when it sent a valid one, else the server's.
func mixtapeDay(raw string, now time.Time) string {
	if _, err := time.Parse("2006-01-02", raw); err == nil {
		return raw
	}
	return now.Format("2006-01-02")
}

// mixtapeFor blends viewer's and other's shared plays for `day`. Nil when
// either hasn't played enough this week.
func (s *wishlistStore) mixtapeFor(viewer, other, day string, now time.Time) ([]json.RawMessage, int, error) {
	lo, hi := normalizeUsername(viewer), normalizeUsername(other)
	if hi < lo {
		lo, hi = hi, lo
	}
	loPlays, err := s.recentSharedSongs(lo, sharedPlaysMax, now)
	if err != nil {
		return nil, 0, err
	}
	hiPlays, err := s.recentSharedSongs(hi, sharedPlaysMax, now)
	if err != nil {
		return nil, 0, err
	}
	a, b := mixtapeSongs(loPlays), mixtapeSongs(hiPlays)
	if len(a) < mixtapeMinEach || len(b) < mixtapeMinEach {
		return nil, 0, nil
	}

	key := func(id string) uint64 {
		h := fnv.New64a()
		h.Write([]byte(day + "|" + lo + "|" + hi + "|" + id))
		return h.Sum64()
	}
	order := func(songs []mixtapeSong) []mixtapeSong {
		sort.SliceStable(songs, func(i, j int) bool { return key(songs[i].id) < key(songs[j].id) })
		return songs
	}
	interleave := func(x, y []mixtapeSong) []mixtapeSong {
		x, y = order(x), order(y)
		out := make([]mixtapeSong, 0, len(x)+len(y))
		for i := 0; i < len(x) || i < len(y); i++ {
			if i < len(x) {
				out = append(out, x[i])
			}
			if i < len(y) {
				out = append(out, y[i])
			}
		}
		return out
	}

	idsB, artistsA, artistsB := map[string]bool{}, map[string]bool{}, map[string]bool{}
	for _, song := range a {
		if song.artist != "" {
			artistsA[song.artist] = true
		}
	}
	for _, song := range b {
		idsB[song.id] = true
		if song.artist != "" {
			artistsB[song.artist] = true
		}
	}

	var both, nearA, nearB, restA, restB []mixtapeSong
	for _, song := range a {
		switch {
		case idsB[song.id]:
			both = append(both, song)
		case artistsB[song.artist]:
			nearA = append(nearA, song)
		default:
			restA = append(restA, song)
		}
	}
	inBoth := map[string]bool{}
	for _, song := range both {
		inBoth[song.id] = true
	}
	for _, song := range b {
		switch {
		case inBoth[song.id]:
		case artistsA[song.artist]:
			nearB = append(nearB, song)
		default:
			restB = append(restB, song)
		}
	}

	tape := append(order(both), interleave(nearA, nearB)...)
	tape = append(tape, interleave(restA, restB)...)
	if len(tape) > mixtapeLength {
		tape = tape[:mixtapeLength]
	}
	out := make([]json.RawMessage, len(tape))
	for i, s := range tape {
		out[i] = s.raw
	}
	return out, len(both), nil
}

// mixtapesFor makes one tape per housemate the viewer can see.
func (s *wishlistStore) mixtapesFor(viewer string, people []housemate, day string, now time.Time) ([]mixtape, error) {
	out := []mixtape{}
	for _, h := range people {
		songs, common, err := s.mixtapeFor(viewer, h.Username, day, now)
		if err != nil {
			return nil, err
		}
		if len(songs) == 0 {
			continue
		}
		out = append(out, mixtape{
			Username: h.Username, DisplayName: h.DisplayName,
			Day: day, InCommon: common, Songs: songs,
		})
	}
	return out, nil
}

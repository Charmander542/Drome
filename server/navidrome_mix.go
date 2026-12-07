package main

import (
	"context"
	"encoding/json"
	"net/url"
	"strconv"
	"strings"
	"sync"
)

type ndSong struct {
	ID         flexString `json:"id"`
	Title      string     `json:"title"`
	Album      string     `json:"album"`
	AlbumID    flexString `json:"albumId"`
	Artist     string     `json:"artist"`
	ArtistID   flexString `json:"artistId"`
	Genre      string     `json:"genre"`
	CoverArt   flexString `json:"coverArt"`
	Duration   int        `json:"duration"`
	Year       int        `json:"year"`
	Track      int        `json:"track"`
	PlayCount  int        `json:"playCount"`
	UserRating int        `json:"userRating"`
	Starred    string     `json:"starred"`
}

func (s ndSong) asMix() mixTrack {
	cover := s.CoverArt.String()
	if cover == "" {
		cover = s.AlbumID.String()
	}
	return mixTrack{
		ID:         s.ID.String(),
		Title:      s.Title,
		Album:      s.Album,
		AlbumID:    s.AlbumID.String(),
		Artist:     s.Artist,
		ArtistID:   s.ArtistID.String(),
		Genre:      s.Genre,
		CoverArt:   cover,
		Duration:   s.Duration,
		Year:       s.Year,
		Track:      s.Track,
		PlayCount:  s.PlayCount,
		UserRating: s.UserRating,
		Starred:    s.Starred,
	}
}

type ndSongList []ndSong

func (p *ndSongList) UnmarshalJSON(b []byte) error {
	b = bytesTrim(b)
	if len(b) == 0 || string(b) == "null" {
		*p = nil
		return nil
	}
	if b[0] == '{' {
		var one ndSong
		if err := json.Unmarshal(b, &one); err != nil {
			return err
		}
		*p = []ndSong{one}
		return nil
	}
	var many []ndSong
	if err := json.Unmarshal(b, &many); err != nil {
		return err
	}
	*p = many
	return nil
}

func bytesTrim(b []byte) []byte {
	i, j := 0, len(b)
	for i < j && (b[i] == ' ' || b[i] == '\n' || b[i] == '\t' || b[i] == '\r') {
		i++
	}
	for j > i && (b[j-1] == ' ' || b[j-1] == '\n' || b[j-1] == '\t' || b[j-1] == '\r') {
		j--
	}
	return b[i:j]
}

// libraryLooksLikeAudiobooks mirrors the iOS rule (ListenModels.swift) for
// spotting a separate Navidrome audiobook library.
func libraryLooksLikeAudiobooks(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	return strings.Contains(lower, "audiobook") ||
		strings.Contains(lower, "audio book") ||
		lower == "books" ||
		strings.HasSuffix(lower, " books") ||
		strings.Contains(lower, "spoken")
}

// libraryLooksLikeMeditation mirrors MusicFolder.looksLikeMeditation in
// ListenModels.swift: meditation / sleep sessions stay out of music pools too.
func libraryLooksLikeMeditation(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	for _, w := range []string{"meditat", "mindful", "sleep", "relax", "breath"} {
		if strings.Contains(lower, w) {
			return true
		}
	}
	return false
}

// musicOnlyFolderIDs returns the library IDs to scope music pools to when an
// audiobook library exists, so chapters never land in mixes. Nil means "no
// audiobook library (or lookup failed) — don't scope".
func (v *navidromeVerifier) musicOnlyFolderIDs(ctx context.Context, creds subsonicCreds) []string {
	raw, err := v.subsonicGET(ctx, "getMusicFolders", creds, nil)
	if err != nil {
		return nil
	}
	var body struct {
		MusicFolders struct {
			MusicFolder []struct {
				ID   flexString `json:"id"`
				Name string     `json:"name"`
			} `json:"musicFolder"`
		} `json:"musicFolders"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return nil
	}
	var music []string
	hasBooks := false
	for _, f := range body.MusicFolders.MusicFolder {
		if libraryLooksLikeAudiobooks(f.Name) || libraryLooksLikeMeditation(f.Name) {
			hasBooks = true
			continue
		}
		if id := f.ID.String(); id != "" {
			music = append(music, id)
		}
	}
	if !hasBooks || len(music) == 0 {
		return nil
	}
	return music
}

func withMusicFolders(extra url.Values, folders []string) url.Values {
	if len(folders) == 0 {
		return extra
	}
	if extra == nil {
		extra = url.Values{}
	}
	for _, id := range folders {
		extra.Add("musicFolderId", id)
	}
	return extra
}

func (v *navidromeVerifier) mixSnapshot(ctx context.Context, creds subsonicCreds) []mixTrack {
	folders := v.musicOnlyFolderIDs(ctx, creds)
	var (
		mu    sync.Mutex
		songs []mixTrack
		seen  = map[string]struct{}{}
	)
	add := func(list []ndSong, star bool) {
		mu.Lock()
		defer mu.Unlock()
		for _, s := range list {
			t := s.asMix()
			if t.ID == "" {
				continue
			}
			if _, ok := seen[t.ID]; ok {
				if star && t.Starred == "" {
					for i := range songs {
						if songs[i].ID == t.ID {
							songs[i].Starred = "true"
							break
						}
					}
				}
				continue
			}
			seen[t.ID] = struct{}{}
			if star && t.Starred == "" {
				t.Starred = "true"
			}
			songs = append(songs, t)
		}
	}

	var wg sync.WaitGroup
	wg.Add(3)
	go func() {
		defer wg.Done()
		add(v.getStarredSongs(ctx, creds, folders), true)
	}()
	go func() {
		defer wg.Done()
		add(v.getRandomSongs(ctx, creds, 280, folders), false)
	}()
	go func() {
		defer wg.Done()
		add(v.frequentAlbumSongs(ctx, creds, 8, folders), false)
	}()
	wg.Wait()
	return songs
}

func (v *navidromeVerifier) getStarredSongs(ctx context.Context, creds subsonicCreds, folders []string) []ndSong {
	raw, err := v.subsonicGET(ctx, "getStarred2", creds, withMusicFolders(nil, folders))
	if err != nil {
		return nil
	}
	var body struct {
		Starred2 struct {
			Song ndSongList `json:"song"`
		} `json:"starred2"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return nil
	}
	return body.Starred2.Song
}

func (v *navidromeVerifier) getRandomSongs(ctx context.Context, creds subsonicCreds, size int, folders []string) []ndSong {
	extra := url.Values{}
	extra.Set("size", strconv.Itoa(size))
	raw, err := v.subsonicGET(ctx, "getRandomSongs", creds, withMusicFolders(extra, folders))
	if err != nil {
		return nil
	}
	var body struct {
		RandomSongs struct {
			Song ndSongList `json:"song"`
		} `json:"randomSongs"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return nil
	}
	return body.RandomSongs.Song
}

func (v *navidromeVerifier) frequentAlbumSongs(ctx context.Context, creds subsonicCreds, albumLimit int, folders []string) []ndSong {
	extra := url.Values{}
	extra.Set("type", "frequent")
	extra.Set("size", strconv.Itoa(albumLimit))
	raw, err := v.subsonicGET(ctx, "getAlbumList2", creds, withMusicFolders(extra, folders))
	if err != nil {
		return nil
	}
	var body struct {
		AlbumList2 struct {
			Album []struct {
				ID flexString `json:"id"`
			} `json:"album"`
		} `json:"albumList2"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return nil
	}
	ids := body.AlbumList2.Album
	if len(ids) > albumLimit {
		ids = ids[:albumLimit]
	}
	var (
		mu  sync.Mutex
		out []ndSong
		wg  sync.WaitGroup
	)
	for _, a := range ids {
		id := a.ID.String()
		if id == "" {
			continue
		}
		wg.Add(1)
		go func(albumID string) {
			defer wg.Done()
			songs := v.getAlbumSongs(ctx, creds, albumID)
			mu.Lock()
			out = append(out, songs...)
			mu.Unlock()
		}(id)
	}
	wg.Wait()
	return out
}

func (v *navidromeVerifier) getAlbumSongs(ctx context.Context, creds subsonicCreds, albumID string) []ndSong {
	extra := url.Values{}
	extra.Set("id", albumID)
	raw, err := v.subsonicGET(ctx, "getAlbum", creds, extra)
	if err != nil {
		return nil
	}
	var body struct {
		Album struct {
			Song ndSongList `json:"song"`
		} `json:"album"`
	}
	if json.Unmarshal(raw, &body) != nil {
		return nil
	}
	return body.Album.Song
}


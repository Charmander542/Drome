package main

// mixTrack is a library song snapshot used by outside picks (and formerly
// companion Daily Mixes). Daily/vibe mix generation now lives on-device.
type mixTrack struct {
	ID         string `json:"id"`
	Title      string `json:"title"`
	Album      string `json:"album,omitempty"`
	AlbumID    string `json:"albumId,omitempty"`
	Artist     string `json:"artist,omitempty"`
	ArtistID   string `json:"artistId,omitempty"`
	Genre      string `json:"genre,omitempty"`
	CoverArt   string `json:"coverArt,omitempty"`
	Duration   int    `json:"duration,omitempty"`
	Year       int    `json:"year,omitempty"`
	Track      int    `json:"track,omitempty"`
	PlayCount  int    `json:"playCount,omitempty"`
	UserRating int    `json:"userRating,omitempty"`
	Starred    string `json:"starred,omitempty"`
}

func (t mixTrack) isStarred() bool { return t.Starred != "" }

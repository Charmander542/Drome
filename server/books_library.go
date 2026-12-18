package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode"
)

var (
	bookAudioExts = map[string]int{".m4b": 0, ".m4a": 1, ".mp3": 2, ".flac": 3, ".opus": 4, ".ogg": 5, ".aac": 6}
	// Preferred ebook formats, best first. EPUB is what readers want; the rest
	// are fallbacks when a release only has those.
	bookEbookExts = []string{".epub", ".azw3", ".mobi", ".pdf"}
	natChunkRe    = regexp.MustCompile(`\d+|\D+`)
	badPathRunes  = strings.NewReplacer("/", "-", "\\", "-", ":", " -", "*", "", "?", "", "\"", "'", "<", "", ">", "", "|", "-")
)

// sanitizeBookPart makes one path component safe and readable.
func sanitizeBookPart(s string) string {
	s = badPathRunes.Replace(strings.TrimSpace(s))
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	s = strings.Trim(s, ". ")
	if len(s) > 120 {
		s = strings.TrimSpace(s[:120])
	}
	if s == "" {
		s = "Unknown"
	}
	return s
}

// bookFolder is Author/Title relative to the library root.
func bookFolder(b bookMeta) string {
	author := "Unknown Author"
	if len(b.Authors) > 0 && strings.TrimSpace(b.Authors[0]) != "" {
		author = b.Authors[0]
	}
	return filepath.Join(sanitizeBookPart(author), sanitizeBookPart(b.Title))
}

// naturalLess orders "Part 2" before "Part 10".
func naturalLess(a, b string) bool {
	ca := natChunkRe.FindAllString(strings.ToLower(a), -1)
	cb := natChunkRe.FindAllString(strings.ToLower(b), -1)
	for i := 0; i < len(ca) && i < len(cb); i++ {
		if ca[i] == cb[i] {
			continue
		}
		na, ea := strconv.Atoi(ca[i])
		nb, eb := strconv.Atoi(cb[i])
		if ea == nil && eb == nil {
			if na != nb {
				return na < nb
			}
			continue
		}
		return ca[i] < cb[i]
	}
	return len(ca) < len(cb)
}

type bookSidecar struct {
	Title          string   `json:"title"`
	Subtitle       string   `json:"subtitle,omitempty"`
	Authors        []string `json:"authors"`
	Narrators      []string `json:"narrators,omitempty"`
	Year           int      `json:"year,omitempty"`
	ISBN           string   `json:"isbn,omitempty"`
	Series         string   `json:"series,omitempty"`
	SeriesPosition string   `json:"seriesPosition,omitempty"`
	Description    string   `json:"description,omitempty"`
	Language       string   `json:"language,omitempty"`
	Publisher      string   `json:"publisher,omitempty"`
	Provider       string   `json:"provider,omitempty"`
	ProviderID     string   `json:"providerId,omitempty"`
	Ebook          string   `json:"ebook,omitempty"` // file name of the EPUB sidecar
	ImportedAt     string   `json:"importedAt"`
}

func readBookSidecar(dir string) (bookSidecar, bool) {
	var sc bookSidecar
	raw, err := os.ReadFile(filepath.Join(dir, "book.json"))
	if err != nil || json.Unmarshal(raw, &sc) != nil {
		return sc, false
	}
	return sc, true
}

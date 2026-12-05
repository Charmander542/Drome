package main

import (
	"crypto/sha1"
	"encoding/hex"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// shelfBook is one book folder in the library that holds an ebook sidecar
// (and maybe audiobook files too).
type shelfBook struct {
	ID       string   `json:"id"`
	Title    string   `json:"title"`
	Authors  []string `json:"authors"`
	Year     int      `json:"year,omitempty"`
	Series   string   `json:"series,omitempty"`
	Format   string   `json:"format"` // epub | azw3 | mobi | pdf
	Size     int64    `json:"size"`
	HasAudio bool     `json:"hasAudio"`
	HasCover bool     `json:"hasCover"`
	Folder   string   `json:"folder"`
	Added    string   `json:"added"`

	path string // absolute path of the ebook file
}

func shelfID(rel string) string {
	sum := sha1.Sum([]byte(rel))
	return hex.EncodeToString(sum[:8])
}

// scanShelf walks the library for ebook files. Book folders are shallow
// (Author/Title), so this stays cheap even for large libraries.
func scanShelf(cfg booksConfig) []shelfBook {
	if !cfg.enabled() {
		return nil
	}
	type folderInfo struct {
		ebook    string
		ext      string
		size     int64
		hasAudio bool
		hasCover bool
		mod      string
	}
	folders := map[string]*folderInfo{}
	_ = filepath.WalkDir(cfg.Dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != cfg.Dir && strings.HasPrefix(d.Name(), ".") {
				return filepath.SkipDir
			}
			return nil
		}
		dir := filepath.Dir(p)
		ext := strings.ToLower(filepath.Ext(d.Name()))
		fi := folders[dir]
		if fi == nil {
			fi = &folderInfo{}
			folders[dir] = fi
		}
		if _, ok := bookAudioExts[ext]; ok {
			fi.hasAudio = true
			return nil
		}
		if strings.EqualFold(d.Name(), "cover.jpg") {
			fi.hasCover = true
			return nil
		}
		rank := -1
		for i, e := range bookEbookExts {
			if e == ext {
				rank = i
			}
		}
		if rank < 0 {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		cur := -1
		for i, e := range bookEbookExts {
			if e == fi.ext {
				cur = i
			}
		}
		if fi.ebook == "" || rank < cur {
			fi.ebook, fi.ext, fi.size = p, ext, info.Size()
			fi.mod = info.ModTime().UTC().Format("2006-01-02T15:04:05Z")
		}
		return nil
	})
	var out []shelfBook
	for dir, fi := range folders {
		if fi.ebook == "" {
			continue
		}
		rel, _ := filepath.Rel(cfg.Dir, dir)
		sb := shelfBook{
			ID:       shelfID(rel),
			Format:   strings.TrimPrefix(fi.ext, "."),
			Size:     fi.size,
			HasAudio: fi.hasAudio,
			HasCover: fi.hasCover,
			Folder:   rel,
			Added:    fi.mod,
			path:     fi.ebook,
		}
		if sc, ok := readBookSidecar(dir); ok && sc.Title != "" {
			sb.Title, sb.Authors, sb.Year, sb.Series = sc.Title, sc.Authors, sc.Year, sc.Series
		} else {
			parts := strings.Split(rel, string(filepath.Separator))
			sb.Title = parts[len(parts)-1]
			if len(parts) >= 2 {
				sb.Authors = []string{parts[len(parts)-2]}
			}
		}
		out = append(out, sb)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Added > out[j].Added })
	return out
}

func findShelfBook(cfg booksConfig, id string) (shelfBook, bool) {
	for _, b := range scanShelf(cfg) {
		if b.ID == id {
			return b, true
		}
	}
	return shelfBook{}, false
}

// matchShelfBook finds the ebook sidecar for an audiobook by title/author —
// the same idea as findSidecarLRC for lyrics.
func matchShelfBook(books []shelfBook, title, author string) (shelfBook, bool) {
	wantTitle := lrclibNormalize(stripBookTitleNoise(title))
	if wantTitle == "" {
		return shelfBook{}, false
	}
	wantAuthor := lrclibNormalize(author)
	best, bestScore := shelfBook{}, 0
	for _, b := range books {
		got := lrclibNormalize(stripBookTitleNoise(b.Title))
		score := 0
		switch {
		case got == wantTitle:
			score = 3
		case lrclibTitlesMatch(got, wantTitle):
			score = 2
		default:
			continue
		}
		if wantAuthor != "" {
			for _, a := range b.Authors {
				na := lrclibNormalize(a)
				if na != "" && (strings.Contains(na, wantAuthor) || strings.Contains(wantAuthor, na)) {
					score += 2
					break
				}
			}
		}
		if score > bestScore {
			best, bestScore = b, score
		}
	}
	return best, bestScore > 0
}

func shelfCoverPath(cfg booksConfig, b shelfBook) string {
	p := filepath.Join(cfg.Dir, b.Folder, "cover.jpg")
	if _, err := os.Stat(p); err == nil {
		return p
	}
	return ""
}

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
		sb := describeBookFolder(dir, rel)
		sb.Format = strings.TrimPrefix(fi.ext, ".")
		sb.Size = fi.size
		sb.HasAudio = fi.hasAudio
		sb.HasCover = fi.hasCover
		sb.Added = fi.mod
		sb.path = fi.ebook
		out = append(out, sb)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Added > out[j].Added })
	return out
}

// describeBookFolder names a book folder: its book.json when there is one,
// else Author/Title from the path.
func describeBookFolder(dir, rel string) shelfBook {
	sb := shelfBook{ID: shelfID(rel), Folder: rel}
	if sc, ok := readBookSidecar(dir); ok && sc.Title != "" {
		sb.Title, sb.Authors, sb.Year, sb.Series = sc.Title, sc.Authors, sc.Year, sc.Series
	} else {
		parts := strings.Split(rel, string(filepath.Separator))
		sb.Title = parts[len(parts)-1]
		if len(parts) >= 2 {
			sb.Authors = []string{parts[len(parts)-2]}
		}
	}
	return sb
}

// scanAudioFolders lists the library folders that hold audiobook files.
func scanAudioFolders(cfg booksConfig) []shelfBook {
	if !cfg.enabled() {
		return nil
	}
	seen := map[string]bool{}
	var out []shelfBook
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
		if _, ok := bookAudioExts[strings.ToLower(filepath.Ext(d.Name()))]; !ok {
			return nil
		}
		dir := filepath.Dir(p)
		if dir == cfg.Dir || seen[dir] {
			return nil
		}
		seen[dir] = true
		rel, _ := filepath.Rel(cfg.Dir, dir)
		sb := describeBookFolder(dir, rel)
		sb.HasAudio = true
		out = append(out, sb)
		return nil
	})
	return out
}

// audiobookFolderFor finds the folder already holding this book as an
// audiobook, whatever it's called, so its EPUB can go right beside the
// audio. Same title matching as matchShelfBook; a book by someone else with
// the same title doesn't count.
func audiobookFolderFor(cfg booksConfig, b bookMeta) (string, bool) {
	wantTitle := lrclibNormalize(stripBookTitleNoise(b.Title))
	if wantTitle == "" {
		return "", false
	}
	wantAuthor := ""
	if len(b.Authors) > 0 {
		wantAuthor = lrclibNormalize(b.Authors[0])
	}
	best, bestScore := "", 0
	for _, f := range scanAudioFolders(cfg) {
		score := bookMatchScore(f.Title, f.Authors, wantTitle, wantAuthor)
		if score == 0 || (wantAuthor != "" && len(f.Authors) > 0 && !authorsInclude(f.Authors, wantAuthor)) {
			continue
		}
		if score > bestScore {
			best, bestScore = f.Folder, score
		}
	}
	return best, bestScore > 0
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
		if score := bookMatchScore(b.Title, b.Authors, wantTitle, wantAuthor); score > bestScore {
			best, bestScore = b, score
		}
	}
	return best, bestScore > 0
}

// matchPendingEbook finds the caller's ebook download for an audiobook that
// hasn't reached the shelf yet: still on its way, or failed. Jobs come
// newest first (as bookJobs lists them), so of equal matches the newest
// wins; when that one finished, its EPUB is on the shelf and nothing is
// pending.
func matchPendingEbook(jobs []bookJob, title, author string) (bookJob, bool) {
	wantTitle := lrclibNormalize(stripBookTitleNoise(title))
	if wantTitle == "" {
		return bookJob{}, false
	}
	wantAuthor := lrclibNormalize(author)
	best, bestScore := bookJob{}, 0
	for _, j := range jobs {
		if j.Kind != "ebook" {
			continue
		}
		if score := bookMatchScore(j.Book.Title, j.Book.Authors, wantTitle, wantAuthor); score > bestScore {
			best, bestScore = j, score
		}
	}
	if bestScore == 0 || best.Status == bookJobDone {
		return bookJob{}, false
	}
	return best, true
}

// bookMatchScore rates a book (title and authors) against an audiobook's
// title and author, both normalized already: 0 when the titles differ, 2
// for a near title, 3 for the same one, plus 2 when the author agrees.
func bookMatchScore(title string, authors []string, wantTitle, wantAuthor string) int {
	got := lrclibNormalize(stripBookTitleNoise(title))
	score := 0
	switch {
	case got == "" || wantTitle == "":
		return 0
	case got == wantTitle:
		score = 3
	case lrclibTitlesMatch(got, wantTitle):
		score = 2
	default:
		return 0
	}
	if wantAuthor != "" && authorsInclude(authors, wantAuthor) {
		score += 2
	}
	return score
}

func authorsInclude(authors []string, want string) bool {
	for _, a := range authors {
		na := lrclibNormalize(a)
		if na != "" && (strings.Contains(na, want) || strings.Contains(want, na)) {
			return true
		}
	}
	return false
}

func shelfCoverPath(cfg booksConfig, b shelfBook) string {
	p := filepath.Join(cfg.Dir, b.Folder, "cover.jpg")
	if _, err := os.Stat(p); err == nil {
		return p
	}
	return ""
}

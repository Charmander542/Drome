package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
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

type stagedFile struct {
	Path string
	Rel  string
	Size int64
	Ext  string
}

func listStaged(root string) ([]stagedFile, error) {
	var out []stagedFile
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		rel, _ := filepath.Rel(root, p)
		out = append(out, stagedFile{Path: p, Rel: rel, Size: info.Size(), Ext: strings.ToLower(filepath.Ext(p))})
		return nil
	})
	return out, err
}

// pickAudiobookFiles chooses the files that make up the book: a lone .m4b
// beats split parts; otherwise all files of the dominant audio format.
// Tiny files (samples, intros under 200 KB) are dropped.
func pickAudiobookFiles(files []stagedFile) []stagedFile {
	byExt := map[string][]stagedFile{}
	for _, f := range files {
		if _, ok := bookAudioExts[f.Ext]; !ok || f.Size < 200<<10 {
			continue
		}
		if strings.Contains(strings.ToLower(f.Rel), "sample") && f.Size < 20<<20 {
			continue
		}
		byExt[f.Ext] = append(byExt[f.Ext], f)
	}
	if len(byExt) == 0 {
		return nil
	}
	best := ""
	var bestBytes int64
	for ext, list := range byExt {
		var total int64
		for _, f := range list {
			total += f.Size
		}
		// .m4b wins whenever present (one file with chapters); otherwise the
		// format holding the most audio.
		if ext == ".m4b" {
			total += 1 << 50
		}
		if best == "" || total > bestBytes || (total == bestBytes && bookAudioExts[ext] < bookAudioExts[best]) {
			best, bestBytes = ext, total
		}
	}
	list := byExt[best]
	sort.Slice(list, func(i, j int) bool { return naturalLess(list[i].Rel, list[j].Rel) })
	return list
}

// pickEbookFile picks the best-format ebook, preferring the one whose name
// matches the title when a release is a pack of many books.
func pickEbookFile(files []stagedFile, title string) *stagedFile {
	for _, ext := range bookEbookExts {
		var cands []stagedFile
		for _, f := range files {
			if f.Ext == ext && f.Size > 10<<10 {
				cands = append(cands, f)
			}
		}
		if len(cands) == 0 {
			continue
		}
		if len(cands) == 1 {
			return &cands[0]
		}
		want := lrclibNormalize(title)
		bestIdx, bestScore := 0, -1.0
		for i, c := range cands {
			stem := lrclibNormalize(strings.TrimSuffix(filepath.Base(c.Rel), c.Ext))
			score := 0.0
			if want != "" && strings.Contains(stem, want) {
				score = 2 + float64(len(want))/float64(len(stem)+1)
			} else if want != "" && strings.Contains(want, stem) && len(stem) > 4 {
				score = 1
			}
			if score > bestScore {
				bestIdx, bestScore = i, score
			}
		}
		if bestScore <= 0 {
			return nil // a pack with nothing named like this book
		}
		return &cands[bestIdx]
	}
	return nil
}

// linkOrCopy hardlinks src to dst (so the torrent keeps seeding without
// doubling disk use), copying when linking isn't possible.
func linkOrCopy(src, dst string) error {
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	_ = os.Remove(dst)
	if err := os.Link(src, dst); err == nil {
		return nil
	}
	return copyFile(src, dst)
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	tmp := dst + ".part"
	out, err := os.Create(tmp)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		os.Remove(tmp)
		return err
	}
	if err := out.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dst)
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

func writeBookSidecar(dir string, b bookMeta, ebookName string) error {
	sc, _ := readBookSidecar(dir)
	sc.Title = b.Title
	sc.Subtitle = b.Subtitle
	sc.Authors = b.Authors
	if len(b.Narrators) > 0 {
		sc.Narrators = b.Narrators
	}
	sc.Year = b.Year
	sc.ISBN = b.ISBN
	sc.Series = b.Series
	sc.SeriesPosition = b.SeriesPosition
	sc.Description = b.Description
	sc.Language = b.Language
	sc.Publisher = b.Publisher
	sc.Provider = b.Provider
	sc.ProviderID = b.ProviderID
	if ebookName != "" {
		sc.Ebook = ebookName
	}
	sc.ImportedAt = time.Now().UTC().Format(time.RFC3339)
	raw, err := json.MarshalIndent(sc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "book.json"), append(raw, '\n'), 0o644)
}

func fetchCover(ctx context.Context, coverURL, dst string) {
	if coverURL == "" {
		return
	}
	if _, err := os.Stat(dst); err == nil {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, coverURL, nil)
	if err != nil {
		return
	}
	req.Header.Set("User-Agent", "DromeServer/1.0 (book covers)")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.HasPrefix(resp.Header.Get("Content-Type"), "image/") {
		return
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 10<<20))
	if err != nil || len(data) < 1024 {
		return // Open Library serves a 1x1 placeholder for missing covers
	}
	_ = os.WriteFile(dst, data, 0o644)
}

const booksTagBin = "/usr/local/bin/drome-books-tag"

type audioTagInfo struct {
	Album       string `json:"album"`
	AlbumArtist string `json:"albumartist"`
	Artist      string `json:"artist"`
}

func inspectAudioTags(ctx context.Context, paths []string) ([]audioTagInfo, error) {
	args := append([]string{booksTagBin, "inspect"}, paths...)
	out, err := exec.CommandContext(ctx, "python3", args...).Output()
	if err != nil {
		return nil, err
	}
	var infos []audioTagInfo
	if err := json.Unmarshal(out, &infos); err != nil {
		return nil, err
	}
	return infos, nil
}

// tagsGroupAsOneBook: every file already shares one non-empty album tag, so
// Navidrome will show them as a single book without rewriting anything.
func tagsGroupAsOneBook(infos []audioTagInfo) bool {
	if len(infos) == 0 {
		return false
	}
	album := strings.TrimSpace(infos[0].Album)
	aa := strings.TrimSpace(infos[0].AlbumArtist)
	if album == "" {
		return false
	}
	for _, in := range infos[1:] {
		if strings.TrimSpace(in.Album) != album || strings.TrimSpace(in.AlbumArtist) != aa {
			return false
		}
	}
	return true
}

// importBookJob moves a finished download from staging into the library.
// Returns the destination folder relative to the library root.
func importBookJob(ctx context.Context, cfg booksConfig, j bookJob) (string, error) {
	staging := filepath.Join(cfg.incomingDir(), strconv.FormatInt(j.ID, 10))
	files, err := listStaged(staging)
	if err != nil {
		return "", fmt.Errorf("read download folder: %w", err)
	}
	if len(files) == 0 {
		return "", errors.New("the download finished but no files are in its folder")
	}
	rel := bookFolder(j.Book)
	// An EPUB for a book that's here as an audiobook already goes into that
	// folder, whatever it's called, so the two stay together.
	besideAudio := false
	if j.Kind == "ebook" {
		if folder, ok := audiobookFolderFor(cfg, j.Book); ok {
			rel, besideAudio = folder, true
		}
	}
	dest := filepath.Join(cfg.Dir, rel)
	if err := os.MkdirAll(dest, 0o755); err != nil {
		return "", err
	}

	ebookName := ""
	switch j.Kind {
	case "ebook":
		f := pickEbookFile(files, j.Book.Title)
		if f == nil {
			return "", errors.New("no EPUB (or AZW3/MOBI/PDF) matching this book in the download")
		}
		ebookName = sanitizeBookPart(j.Book.Title) + f.Ext
		if err := linkOrCopy(f.Path, filepath.Join(dest, ebookName)); err != nil {
			return "", fmt.Errorf("place ebook: %w", err)
		}
	default:
		parts := pickAudiobookFiles(files)
		if len(parts) == 0 {
			return "", errors.New("no audiobook files (m4b/m4a/mp3/flac/opus) in the download")
		}
		srcPaths := make([]string, len(parts))
		for i, p := range parts {
			srcPaths[i] = p.Path
		}
		infos, _ := inspectAudioTags(ctx, srcPaths)
		retag := !tagsGroupAsOneBook(infos)
		var placed []string
		for i, p := range parts {
			name := sanitizeBookPart(j.Book.Title) + p.Ext
			if len(parts) > 1 {
				stem := sanitizeBookPart(strings.TrimSuffix(filepath.Base(p.Rel), p.Ext))
				name = fmt.Sprintf("%03d - %s%s", i+1, stem, p.Ext)
			}
			dst := filepath.Join(dest, name)
			if retag {
				// Rewriting tags would change the seeding torrent's data, so copy.
				err = copyFile(p.Path, dst)
			} else {
				err = linkOrCopy(p.Path, dst)
			}
			if err != nil {
				return "", fmt.Errorf("place %s: %w", filepath.Base(p.Rel), err)
			}
			placed = append(placed, dst)
		}
		if retag {
			author := "Unknown Author"
			if len(j.Book.Authors) > 0 {
				author = j.Book.Authors[0]
			}
			args := append([]string{booksTagBin, "tag", "--album", j.Book.Title, "--author", author}, placed...)
			if out, err := exec.CommandContext(ctx, "python3", args...).CombinedOutput(); err != nil {
				logf("books: tagging %s failed: %v %s", rel, err, truncate(string(out), 300))
			}
		}
	}
	writeSidecar := writeBookSidecar
	if besideAudio {
		// The audiobook keeps its own details and cover (Navidrome shows a
		// folder's cover.jpg before the art inside the files).
		writeSidecar = addEbookToSidecar
	} else {
		fetchCover(ctx, j.Book.CoverURL, filepath.Join(dest, "cover.jpg"))
	}
	if err := writeSidecar(dest, j.Book, ebookName); err != nil {
		logf("books: write book.json for %s: %v", rel, err)
	}
	return rel, nil
}

// addEbookToSidecar notes an EPUB in a folder's book.json, keeping what's
// there; a folder without one gets the EPUB's details.
func addEbookToSidecar(dir string, b bookMeta, ebookName string) error {
	sc, ok := readBookSidecar(dir)
	if !ok || sc.Title == "" {
		return writeBookSidecar(dir, b, ebookName)
	}
	sc.Ebook = ebookName
	raw, err := json.MarshalIndent(sc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "book.json"), append(raw, '\n'), 0o644)
}

// ensureIncoming creates the staging folder and hides it from Navidrome (an
// empty .ndignore ignores the whole folder).
func ensureIncoming(cfg booksConfig) error {
	dir := cfg.incomingDir()
	if err := os.MkdirAll(dir, 0o775); err != nil {
		return err
	}
	ignore := filepath.Join(dir, ".ndignore")
	if _, err := os.Stat(ignore); errors.Is(err, fs.ErrNotExist) {
		return os.WriteFile(ignore, nil, 0o644)
	}
	return nil
}

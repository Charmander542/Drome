package main

import (
	"context"
	"crypto/sha1"
	"encoding/base32"
	"encoding/hex"
	"errors"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

// magnetInfoHash extracts the btih from a magnet link as lowercase hex.
// Handles both 40-char hex and 32-char base32 forms.
func magnetInfoHash(magnet string) string {
	u, err := url.Parse(magnet)
	if err != nil || !strings.EqualFold(u.Scheme, "magnet") {
		return ""
	}
	for _, xt := range u.Query()["xt"] {
		const prefix = "urn:btih:"
		if !strings.HasPrefix(strings.ToLower(xt), prefix) {
			continue
		}
		h := xt[len(prefix):]
		switch len(h) {
		case 40:
			if _, err := hex.DecodeString(h); err == nil {
				return strings.ToLower(h)
			}
		case 32:
			if b, err := base32.StdEncoding.DecodeString(strings.ToUpper(h)); err == nil {
				return hex.EncodeToString(b)
			}
		}
	}
	return ""
}

// torrentInfoHash returns the SHA-1 of the bencoded "info" dictionary.
func torrentInfoHash(data []byte) (string, error) {
	if len(data) == 0 || data[0] != 'd' {
		return "", errors.New("not a bencoded torrent")
	}
	pos := 1
	for pos < len(data) && data[pos] != 'e' {
		key, next, err := bdecodeString(data, pos)
		if err != nil {
			return "", err
		}
		valStart := next
		valEnd, err := bskip(data, valStart, 0)
		if err != nil {
			return "", err
		}
		if key == "info" {
			sum := sha1.Sum(data[valStart:valEnd])
			return hex.EncodeToString(sum[:]), nil
		}
		pos = valEnd
	}
	return "", errors.New("torrent has no info dictionary")
}

func bdecodeString(data []byte, pos int) (string, int, error) {
	n := 0
	i := pos
	for i < len(data) && data[i] >= '0' && data[i] <= '9' {
		n = n*10 + int(data[i]-'0')
		i++
		if n > len(data) {
			return "", 0, errors.New("bencode: string too long")
		}
	}
	if i >= len(data) || data[i] != ':' || i == pos {
		return "", 0, errors.New("bencode: bad string")
	}
	i++
	if i+n > len(data) {
		return "", 0, errors.New("bencode: truncated string")
	}
	return string(data[i : i+n]), i + n, nil
}

// bskip returns the index just past the bencoded value starting at pos.
func bskip(data []byte, pos, depth int) (int, error) {
	if depth > 64 {
		return 0, errors.New("bencode: nested too deep")
	}
	if pos >= len(data) {
		return 0, errors.New("bencode: truncated")
	}
	switch c := data[pos]; {
	case c == 'i':
		end := pos + 1
		for end < len(data) && data[end] != 'e' {
			end++
		}
		if end >= len(data) {
			return 0, errors.New("bencode: truncated int")
		}
		return end + 1, nil
	case c == 'l' || c == 'd':
		i := pos + 1
		for i < len(data) && data[i] != 'e' {
			next, err := bskip(data, i, depth+1)
			if err != nil {
				return 0, err
			}
			i = next
		}
		if i >= len(data) {
			return 0, errors.New("bencode: truncated container")
		}
		return i + 1, nil
	case c >= '0' && c <= '9':
		_, next, err := bdecodeString(data, pos)
		return next, err
	default:
		return 0, fmt.Errorf("bencode: unexpected byte %q", c)
	}
}

var pageMagnetRe = regexp.MustCompile(`magnet:\?xt=urn:btih:[A-Za-z0-9]{32,40}[^"'<>\s]*`)

const torrentFetchUserAgent = "Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0"

// magnetInPage finds the first usable magnet link in an HTML page.
func magnetInPage(page []byte) string {
	for _, m := range pageMagnetRe.FindAll(page, 20) {
		link := html.UnescapeString(string(m))
		if magnetInfoHash(link) != "" {
			return link
		}
	}
	return ""
}

// resolvedTorrent is what a release link turned into: a magnet or .torrent bytes.
type resolvedTorrent struct {
	Magnet   string
	File     []byte
	InfoHash string
}

// resolveTorrentLink fetches an indexer download link. Prowlarr/Jackett links
// often 30x-redirect to a magnet: URI, which Go's client can't follow — catch
// that and return the magnet instead.
func resolveTorrentLink(ctx context.Context, link string) (*resolvedTorrent, error) {
	if strings.HasPrefix(strings.ToLower(link), "magnet:") {
		h := magnetInfoHash(link)
		if h == "" {
			return nil, errors.New("magnet link has no btih info hash")
		}
		return &resolvedTorrent{Magnet: link, InfoHash: h}, nil
	}
	var magnet string
	client := &http.Client{
		Timeout: 30 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if strings.EqualFold(req.URL.Scheme, "magnet") {
				magnet = req.URL.String()
				return http.ErrUseLastResponse
			}
			if len(via) > 8 {
				return errors.New("too many redirects")
			}
			return nil
		},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, link, nil)
	if err != nil {
		return nil, err
	}
	// Cloudflare-fronted indexers (limetorrents…) answer Go's default
	// User-Agent with 403 but serve a browser one.
	req.Header.Set("User-Agent", torrentFetchUserAgent)
	resp, err := client.Do(req)
	if err != nil && magnet == "" {
		return nil, fmt.Errorf("fetch torrent: %w", err)
	}
	if resp != nil {
		defer resp.Body.Close()
		if magnet == "" {
			if loc := resp.Header.Get("Location"); strings.HasPrefix(strings.ToLower(loc), "magnet:") {
				magnet = loc
			}
		}
	}
	if magnet != "" {
		h := magnetInfoHash(magnet)
		if h == "" {
			return nil, errors.New("indexer redirected to a magnet without an info hash")
		}
		return &resolvedTorrent{Magnet: magnet, InfoHash: h}, nil
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("fetch torrent: HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return nil, err
	}
	h, err := torrentInfoHash(data)
	if err != nil {
		// Some qBittorrent search plugins (limetorrents, torrentproject…)
		// link to a details page; take the magnet it carries.
		if m := magnetInPage(data); m != "" {
			return &resolvedTorrent{Magnet: m, InfoHash: magnetInfoHash(m)}, nil
		}
		return nil, fmt.Errorf("download link did not return a torrent: %w", err)
	}
	return &resolvedTorrent{File: data, InfoHash: h}, nil
}

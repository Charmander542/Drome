package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// qbitClient talks to the qBittorrent Web UI API (v2). qBittorrent runs on
// the host, so it sees host paths; savePath values here are host paths.
type qbitClient struct {
	baseURL  string
	user     string
	pass     string
	http     *http.Client
	mu       sync.Mutex
	loggedIn bool
}

func newQbitClient(baseURL, user, pass string) *qbitClient {
	jar, _ := cookiejar.New(nil)
	return &qbitClient{
		baseURL: strings.TrimRight(baseURL, "/"),
		user:    user,
		pass:    pass,
		http:    &http.Client{Timeout: 30 * time.Second, Jar: jar},
	}
}

var errQbitAuth = errors.New("qBittorrent rejected the login (check DROME_QBIT_USER / DROME_QBIT_PASS, or whitelist the Docker subnet in qBittorrent → Web UI)")

func (q *qbitClient) login(ctx context.Context) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.loggedIn {
		return nil
	}
	if q.user == "" {
		// Subnet-whitelisted Web UI: no login needed.
		q.loggedIn = true
		return nil
	}
	form := url.Values{"username": {q.user}, "password": {q.pass}}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, q.baseURL+"/api/v2/auth/login", strings.NewReader(form.Encode()))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	// CSRF protection checks Referer/Origin against the Web UI host.
	req.Header.Set("Referer", q.baseURL)
	resp, err := q.http.Do(req)
	if err != nil {
		return fmt.Errorf("qBittorrent unreachable at %s: %w", q.baseURL, err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 256))
	// qBittorrent returns 204 No Content on success (v5.3+).
	// Older versions returned 200 with "Ok" in the body.
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusNoContent {
		return errQbitAuth
	}
	// If there's a body (older versions), it should contain "Ok".
	bodyStr := strings.TrimSpace(string(body))
	if bodyStr != "" && !strings.Contains(bodyStr, "Ok") {
		return errQbitAuth
	}
	q.loggedIn = true
	return nil
}

// do sends a request, logging in first and retrying once on 403 (expired SID).
func (q *qbitClient) do(ctx context.Context, method, path string, form url.Values, build func() (*http.Request, error)) ([]byte, error) {
	for attempt := 0; attempt < 2; attempt++ {
		if err := q.login(ctx); err != nil {
			return nil, err
		}
		var req *http.Request
		var err error
		if build != nil {
			req, err = build()
		} else if method == http.MethodGet {
			u := q.baseURL + path
			if len(form) > 0 {
				u += "?" + form.Encode()
			}
			req, err = http.NewRequestWithContext(ctx, method, u, nil)
		} else {
			req, err = http.NewRequestWithContext(ctx, method, q.baseURL+path, strings.NewReader(form.Encode()))
			if req != nil {
				req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			}
		}
		if err != nil {
			return nil, err
		}
		req.Header.Set("Referer", q.baseURL)
		resp, err := q.http.Do(req)
		if err != nil {
			return nil, fmt.Errorf("qBittorrent unreachable at %s: %w", q.baseURL, err)
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		resp.Body.Close()
		if resp.StatusCode == http.StatusForbidden && attempt == 0 {
			q.mu.Lock()
			q.loggedIn = false
			q.mu.Unlock()
			if q.user == "" {
				return nil, errQbitAuth
			}
			continue
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, fmt.Errorf("qBittorrent %s %s: HTTP %d %s", method, path, resp.StatusCode, truncate(strings.TrimSpace(string(body)), 200))
		}
		return body, nil
	}
	return nil, errQbitAuth
}

func (q *qbitClient) version(ctx context.Context) (string, error) {
	b, err := q.do(ctx, http.MethodGet, "/api/v2/app/version", nil, nil)
	return strings.TrimSpace(string(b)), err
}

func (q *qbitClient) ensureCategory(ctx context.Context, name string) {
	if name == "" {
		return
	}
	// 409 when it already exists — fine.
	_, _ = q.do(ctx, http.MethodPost, "/api/v2/torrents/createCategory", url.Values{"category": {name}}, nil)
}

// qbitAddRefused reads a torrents/add reply. Older qBittorrent answers
// "Ok." / "Fails."; WebAPI 2.11+ answers JSON counts such as
// {"success_count":0,"failure_count":0,"pending_count":1} (pending means the
// magnet is still resolving — that is a success).
func qbitAddRefused(body []byte) bool {
	text := strings.TrimSpace(string(body))
	if strings.HasPrefix(text, "{") {
		var counts struct {
			Success int `json:"success_count"`
			Failure int `json:"failure_count"`
			Pending int `json:"pending_count"`
		}
		if err := json.Unmarshal([]byte(text), &counts); err == nil {
			return counts.Failure > 0 && counts.Success+counts.Pending == 0
		}
	}
	return strings.EqualFold(text, "Fails.")
}

// addMagnet adds a magnet link into savePath (host path) with a tag.
func (q *qbitClient) addMagnet(ctx context.Context, magnet, savePath, category, tag string) error {
	form := url.Values{
		"urls":     {magnet},
		"savepath": {savePath},
		"tags":     {tag},
		"paused":   {"false"},
		"stopped":  {"false"},
		"autoTMM":  {"false"},
	}
	if category != "" {
		form.Set("category", category)
	}
	b, err := q.do(ctx, http.MethodPost, "/api/v2/torrents/add", form, nil)
	if err != nil {
		return err
	}
	if qbitAddRefused(b) {
		return fmt.Errorf("qBittorrent refused the magnet link")
	}
	return nil
}

// addTorrentFile uploads .torrent bytes.
func (q *qbitClient) addTorrentFile(ctx context.Context, data []byte, savePath, category, tag string) error {
	build := func() (*http.Request, error) {
		var buf bytes.Buffer
		mw := multipart.NewWriter(&buf)
		fw, err := mw.CreateFormFile("torrents", "book.torrent")
		if err != nil {
			return nil, err
		}
		if _, err := fw.Write(data); err != nil {
			return nil, err
		}
		fields := map[string]string{
			"savepath": savePath, "tags": tag, "paused": "false", "stopped": "false", "autoTMM": "false",
		}
		if category != "" {
			fields["category"] = category
		}
		for k, v := range fields {
			_ = mw.WriteField(k, v)
		}
		if err := mw.Close(); err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, q.baseURL+"/api/v2/torrents/add", &buf)
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", mw.FormDataContentType())
		return req, nil
	}
	b, err := q.do(ctx, http.MethodPost, "/api/v2/torrents/add", nil, build)
	if err != nil {
		return err
	}
	if qbitAddRefused(b) {
		return fmt.Errorf("qBittorrent refused the .torrent file")
	}
	return nil
}

type qbitTorrent struct {
	Hash        string  `json:"hash"`
	Name        string  `json:"name"`
	State       string  `json:"state"`
	Progress    float64 `json:"progress"`
	Size        int64   `json:"size"`
	TotalSize   int64   `json:"total_size"`
	DlSpeed     int64   `json:"dlspeed"`
	ETA         int64   `json:"eta"`
	NumSeeds    int     `json:"num_seeds"`
	SavePath    string  `json:"save_path"`
	ContentPath string  `json:"content_path"`
	Tags        string  `json:"tags"`
}

func (t qbitTorrent) complete() bool {
	if t.Progress >= 0.9999 {
		return true
	}
	switch t.State {
	case "uploading", "stalledUP", "pausedUP", "stoppedUP", "queuedUP", "forcedUP", "checkingUP":
		return true
	}
	return false
}

func (t qbitTorrent) failed() bool {
	return t.State == "error" || t.State == "missingFiles"
}

// torrents lists torrents filtered by hash list and/or tag.
func (q *qbitClient) torrents(ctx context.Context, hashes []string, tag string) ([]qbitTorrent, error) {
	form := url.Values{}
	if len(hashes) > 0 {
		form.Set("hashes", strings.Join(hashes, "|"))
	}
	if tag != "" {
		form.Set("tag", tag)
	}
	b, err := q.do(ctx, http.MethodGet, "/api/v2/torrents/info", form, nil)
	if err != nil {
		return nil, err
	}
	var out []qbitTorrent
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, fmt.Errorf("qBittorrent torrents/info: %w", err)
	}
	return out, nil
}

func (q *qbitClient) deleteTorrent(ctx context.Context, hash string, deleteFiles bool) error {
	_, err := q.do(ctx, http.MethodPost, "/api/v2/torrents/delete", url.Values{
		"hashes":      {hash},
		"deleteFiles": {strconv.FormatBool(deleteFiles)},
	}, nil)
	return err
}

// --- qBittorrent search plugins -------------------------------------------

type qbitSearchResult struct {
	FileName   string `json:"fileName"`
	FileURL    string `json:"fileUrl"`
	FileSize   int64  `json:"fileSize"`
	NbSeeders  int    `json:"nbSeeders"`
	NbLeechers int    `json:"nbLeechers"`
	SiteURL    string `json:"siteUrl"`
	DescrLink  string `json:"descrLink"`
	EngineName string `json:"engineName"`
	PubDate    int64  `json:"pubDate"`
}

type qbitPlugin struct {
	Name     string `json:"name"`
	FullName string `json:"fullName"`
	Enabled  bool   `json:"enabled"`
}

func (q *qbitClient) searchPlugins(ctx context.Context) ([]qbitPlugin, error) {
	b, err := q.do(ctx, http.MethodGet, "/api/v2/search/plugins", nil, nil)
	if err != nil {
		return nil, err
	}
	var out []qbitPlugin
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// search runs one qBittorrent search across enabled plugins and collects
// results until the job stops or the deadline passes.
func (q *qbitClient) search(ctx context.Context, pattern, category string, wait time.Duration) ([]qbitSearchResult, error) {
	if category == "" {
		category = "all"
	}
	b, err := q.do(ctx, http.MethodPost, "/api/v2/search/start", url.Values{
		"pattern": {pattern}, "plugins": {"enabled"}, "category": {category},
	}, nil)
	if err != nil {
		return nil, err
	}
	var started struct {
		ID int `json:"id"`
	}
	if err := json.Unmarshal(b, &started); err != nil {
		return nil, fmt.Errorf("qBittorrent search/start: %w", err)
	}
	id := strconv.Itoa(started.ID)
	defer func() {
		bg, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = q.do(bg, http.MethodPost, "/api/v2/search/stop", url.Values{"id": {id}}, nil)
		_, _ = q.do(bg, http.MethodPost, "/api/v2/search/delete", url.Values{"id": {id}}, nil)
	}()
	deadline := time.Now().Add(wait)
	var results struct {
		Results []qbitSearchResult `json:"results"`
		Status  string             `json:"status"`
		Total   int                `json:"total"`
	}
	for {
		if err := sleepCtx(ctx, 700*time.Millisecond); err != nil {
			break
		}
		b, err := q.do(ctx, http.MethodGet, "/api/v2/search/results", url.Values{"id": {id}, "limit": {"500"}}, nil)
		if err == nil {
			_ = json.Unmarshal(b, &results)
		}
		if results.Status == "Stopped" || time.Now().After(deadline) {
			break
		}
	}
	return results.Results, nil
}

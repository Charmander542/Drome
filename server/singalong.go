package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Sing-along: instrumental (vocals removed) versions of library songs, made
// on request with Demucs and cached on disk. The app plays them in place of
// the normal stream while Karaoke is on in the lyrics view.
//
// Flow: POST /singalong/{id} queues the song with the caller's Subsonic
// credentials; one worker downloads the original from Navidrome, runs the
// separator (scripts/separate_vocals.py) and renames the finished .m4a into
// the cache. GET /singalong/{id} reports progress; GET
// /singalong/{id}/audio.m4a serves it with Range support for AVPlayer.
//
// One worker on purpose: separation saturates the CPU for a minute or more
// per song, and it shares the box with Navidrome (and the lyrics aligner).

type singalongConfig struct {
	Mode          string   // "auto" (on when the separator works), "true", "false"
	Dir           string   // cache: <Dir>/<songID>.v<level>.m4a, scratch under <Dir>/tmp
	Separator     []string // argv prefix; INPUT OUTPUT_PREFIX are appended
	Levels        []int    // vocal levels (percent) premixed per song; always starts with 0
	Timeout       time.Duration
	MaxCacheBytes int64
	FailureTTL    time.Duration
	MaxQueue      int
	Nice          bool // run the separator at low priority (Navidrome shares the CPU)
}

func singalongConfigFromEnv(dbPath string) singalongConfig {
	dir := envOr("DROME_SINGALONG_DIR", filepath.Join(filepath.Dir(dbPath), "singalong"))
	sep := strings.Fields(envOr("DROME_SINGALONG_SEPARATOR", ""))
	if len(sep) == 0 {
		script := "/usr/local/share/drome/separate_vocals.py"
		if _, err := os.Stat(script); err != nil {
			script = filepath.Join("scripts", "separate_vocals.py")
		}
		sep = []string{envOr("DROME_SINGALONG_PYTHON", "python3"), script}
	}
	return singalongConfig{
		Mode:          strings.ToLower(envOr("DROME_SINGALONG", "auto")),
		Dir:           dir,
		Separator:     sep,
		Timeout:       envDuration("DROME_SINGALONG_TIMEOUT", 30*time.Minute),
		Levels:        parseSingalongLevels(envOr("DROME_SINGALONG_LEVELS", "0,20,45")),
		MaxCacheBytes: int64(envInt("DROME_SINGALONG_CACHE_MB", 8192)) << 20,
		FailureTTL:    envDuration("DROME_SINGALONG_FAILURE_TTL", time.Hour),
		MaxQueue:      envInt("DROME_SINGALONG_MAX_QUEUE", 20),
		Nice:          strings.ToLower(envOr("DROME_SINGALONG_NICE", "true")) != "false",
	}
}

// parseSingalongLevels reads "0,20,45": distinct percentages below 100
// (100 is the normal track), sorted, always including 0.
func parseSingalongLevels(raw string) []int {
	seen := map[int]bool{0: true}
	for _, part := range strings.Split(raw, ",") {
		if n, err := strconv.Atoi(strings.TrimSpace(part)); err == nil && n > 0 && n < 100 {
			seen[n] = true
		}
	}
	levels := make([]int, 0, len(seen))
	for n := range seen {
		levels = append(levels, n)
	}
	sort.Ints(levels)
	return levels
}

func levelsCSV(levels []int) string {
	parts := make([]string, len(levels))
	for i, n := range levels {
		parts[i] = strconv.Itoa(n)
	}
	return strings.Join(parts, ",")
}

// Navidrome IDs are short base62/hex/numeric strings; anything else never
// reaches a path or a query.
var singalongIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`)

type singalongJob struct {
	songID string
	creds  subsonicCreds
	now    bool // requested for the playing song (vs a prefetch)
	// extras: the song's mixes exist but it predates v100 / vocals.json;
	// make just those (no Demucs, a few seconds).
	extras bool
}

type singalongFailure struct {
	at  time.Time
	msg string
}

type singalongStatus struct {
	State  string `json:"state"`            // ready | queued | processing | failed | none | unavailable
	Levels []int  `json:"levels,omitempty"` // vocal levels (percent) available when ready
	// Original: <id>.v100.m4a is ready — the unchanged song on the mixes'
	// timeline, for "Original" and for turning karaoke off mid-song.
	Original bool `json:"original,omitempty"`
	// Activity: /singalong/{id}/activity.json says when someone is singing.
	Activity bool    `json:"activity,omitempty"`
	Progress float64 `json:"progress,omitempty"`
	Ahead    int     `json:"ahead,omitempty"` // songs queued before this one
	Error    string  `json:"error,omitempty"`
}

type singalongQueue struct {
	cfg        singalongConfig
	navidrome  string // base URL, e.g. http://navidrome:4533
	httpClient *http.Client

	availOnce sync.Once
	avail     bool
	availWhy  string

	mu       sync.Mutex
	pending  []singalongJob
	current  string
	progress float64
	failures map[string]singalongFailure
	notify   chan struct{}

	// Extras (v100 + vocals.json for older songs) run on their own worker:
	// they take seconds, and shouldn't wait behind a minute-long separation.
	extrasPending []singalongJob
	extrasCurrent string
	extrasNotify  chan struct{}
}

func newSingalongQueue(cfg singalongConfig, navidromeURL string) *singalongQueue {
	if cfg.Mode == "false" || cfg.Mode == "0" || cfg.Mode == "off" {
		return nil
	}
	return &singalongQueue{
		cfg:          cfg,
		navidrome:    strings.TrimRight(navidromeURL, "/"),
		httpClient:   &http.Client{Timeout: 10 * time.Minute},
		failures:     map[string]singalongFailure{},
		notify:       make(chan struct{}, 1),
		extrasNotify: make(chan struct{}, 1),
	}
}

// available runs the separator's --check once (importing torch takes seconds).
func (q *singalongQueue) available() bool {
	if q == nil {
		return false
	}
	q.availOnce.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		defer cancel()
		args := append(append([]string{}, q.cfg.Separator[1:]...), "--check")
		var stderr bytes.Buffer
		cmd := exec.CommandContext(ctx, q.cfg.Separator[0], args...) //nolint:gosec // operator-configured argv
		cmd.Stderr = &stderr
		if err := cmd.Run(); err != nil {
			q.avail = false
			q.availWhy = strings.TrimSpace(stderr.String())
			if q.availWhy == "" {
				q.availWhy = err.Error()
			}
			logf("singalong: unavailable (%s)", q.availWhy)
			return
		}
		q.avail = true
		logf("singalong: separator ready (%s)", strings.Join(q.cfg.Separator, " "))
	})
	return q.avail
}

func (q *singalongQueue) levelPath(id string, level int) string {
	return filepath.Join(q.cfg.Dir, fmt.Sprintf("%s.v%d.m4a", id, level))
}

func (q *singalongQueue) hasLevel(level int) bool {
	for _, n := range q.cfg.Levels {
		if n == level {
			return true
		}
	}
	return false
}

func (q *singalongQueue) originalPath(id string) string {
	return q.levelPath(id, singalongOriginalLevel)
}

func (q *singalongQueue) activityPath(id string) string {
	return filepath.Join(q.cfg.Dir, id+".vocals.json")
}

func fileOK(path string, minSize int64) bool {
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular() && st.Size() >= minSize
}

func (q *singalongQueue) hasOriginal(id string) bool { return fileOK(q.originalPath(id), 1025) }
func (q *singalongQueue) hasActivity(id string) bool { return fileOK(q.activityPath(id), 2) }

// extrasKey keys an extras job's failure apart from the song's own.
func extrasKey(id string) string { return "extras:" + id }

// ensureExtras queues v100 + vocals.json for a ready song made before they
// existed, on the extras worker. A failure isn't retried until it expires.
func (q *singalongQueue) ensureExtras(id string, creds subsonicCreds) {
	if q == nil || !q.isReady(id) || (q.hasOriginal(id) && q.hasActivity(id)) {
		return
	}
	q.mu.Lock()
	if f, ok := q.failures[extrasKey(id)]; ok {
		if time.Since(f.at) < q.cfg.FailureTTL {
			q.mu.Unlock()
			return
		}
		delete(q.failures, extrasKey(id))
	}
	if q.extrasCurrent == id {
		q.mu.Unlock()
		return
	}
	for _, j := range q.extrasPending {
		if j.songID == id {
			q.mu.Unlock()
			return
		}
	}
	if len(q.extrasPending) >= q.cfg.MaxQueue {
		q.mu.Unlock()
		return
	}
	q.extrasPending = append(q.extrasPending, singalongJob{songID: id, creds: creds, extras: true})
	q.mu.Unlock()
	select {
	case q.extrasNotify <- struct{}{}:
	default:
	}
}

func (q *singalongQueue) runExtras(ctx context.Context) {
	for {
		q.mu.Lock()
		var job singalongJob
		ok := len(q.extrasPending) > 0
		if ok {
			job = q.extrasPending[0]
			q.extrasPending = q.extrasPending[1:]
			q.extrasCurrent = job.songID
		}
		q.mu.Unlock()
		if !ok {
			select {
			case <-ctx.Done():
				return
			case <-q.extrasNotify:
				continue
			}
		}
		start := time.Now()
		err := q.process(ctx, job)
		q.mu.Lock()
		q.extrasCurrent = ""
		if err != nil {
			q.failures[extrasKey(job.songID)] = singalongFailure{at: time.Now(), msg: err.Error()}
		} else {
			delete(q.failures, extrasKey(job.songID))
		}
		q.mu.Unlock()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			logf("singalong %s%s: failed after %s: %v", job.songID, extrasLabel(job), time.Since(start).Round(time.Second), err)
			continue
		}
		logf("singalong %s%s: ready in %s", job.songID, extrasLabel(job), time.Since(start).Round(time.Second))
	}
}

// isReady: every configured vocal level is on disk.
func (q *singalongQueue) isReady(id string) bool {
	for _, level := range q.cfg.Levels {
		st, err := os.Stat(q.levelPath(id, level))
		if err != nil || !st.Mode().IsRegular() || st.Size() <= 1024 {
			return false
		}
	}
	return true
}

func (q *singalongQueue) status(id string) singalongStatus {
	if !q.available() {
		return singalongStatus{State: "unavailable", Error: "Karaoke isn't set up on this server."}
	}
	if q.isReady(id) {
		return singalongStatus{
			State:    "ready",
			Levels:   q.cfg.Levels,
			Original: q.hasOriginal(id),
			Activity: q.hasActivity(id),
		}
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.current == id {
		return singalongStatus{State: "processing", Progress: q.progress}
	}
	for i, job := range q.pending {
		if job.songID == id {
			ahead := i
			if q.current != "" {
				ahead++
			}
			return singalongStatus{State: "queued", Ahead: ahead}
		}
	}
	if f, ok := q.failures[id]; ok {
		if time.Since(f.at) < q.cfg.FailureTTL {
			return singalongStatus{State: "failed", Error: f.msg}
		}
		delete(q.failures, id)
	}
	return singalongStatus{State: "none"}
}

// enqueue adds a song. `now` puts it at the front (the song playing);
// otherwise it waits at the back (prefetching the next one). A song that
// failed recently is not retried until the failure expires.
func (q *singalongQueue) enqueue(id string, creds subsonicCreds, now bool) singalongStatus {
	st := q.status(id)
	if st.State != "none" && st.State != "queued" {
		return st
	}
	q.mu.Lock()
	idx := -1
	for i, job := range q.pending {
		if job.songID == id {
			idx = i
			break
		}
	}
	job := singalongJob{songID: id, creds: creds, now: now}
	if now {
		// Skipping through songs shouldn't queue a separation for each one:
		// this person's earlier "playing now" requests are stale.
		kept := q.pending[:0]
		for _, j := range q.pending {
			if j.now && j.songID != id && j.creds.user == creds.user {
				continue
			}
			kept = append(kept, j)
		}
		q.pending = kept
		idx = -1
		for i, j := range q.pending {
			if j.songID == id {
				idx = i
				break
			}
		}
	}
	switch {
	case idx >= 0 && now && idx > 0:
		q.pending = append(q.pending[:idx], q.pending[idx+1:]...)
		q.pending = append([]singalongJob{job}, q.pending...)
	case idx >= 0:
		// already queued where it should be
	case len(q.pending) >= q.cfg.MaxQueue && !now:
		q.mu.Unlock()
		return singalongStatus{State: "none", Error: "queue full"}
	case now:
		q.pending = append([]singalongJob{job}, q.pending...)
		if len(q.pending) > q.cfg.MaxQueue {
			q.pending = q.pending[:q.cfg.MaxQueue]
		}
	default:
		q.pending = append(q.pending, job)
	}
	q.mu.Unlock()
	select {
	case q.notify <- struct{}{}:
	default:
	}
	return q.status(id)
}

func (q *singalongQueue) popNext() (singalongJob, bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.pending) == 0 {
		return singalongJob{}, false
	}
	job := q.pending[0]
	q.pending = q.pending[1:]
	q.current = job.songID
	q.progress = 0
	return job, true
}

func (q *singalongQueue) finish(id string, err error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.current = ""
	q.progress = 0
	if err != nil {
		q.failures[id] = singalongFailure{at: time.Now(), msg: err.Error()}
	} else {
		delete(q.failures, id)
	}
}

func (q *singalongQueue) setProgress(id string, p float64) {
	q.mu.Lock()
	if q.current == id && p > q.progress {
		q.progress = p
	}
	q.mu.Unlock()
}

func (q *singalongQueue) run(ctx context.Context) {
	if q == nil {
		return
	}
	tmp := filepath.Join(q.cfg.Dir, "tmp")
	_ = os.RemoveAll(tmp) // leftovers from a restart mid-job
	if err := os.MkdirAll(tmp, 0o755); err != nil {
		logf("singalong: %v", err)
		return
	}
	if !q.available() {
		return
	}
	go q.runExtras(ctx)
	for {
		job, ok := q.popNext()
		if !ok {
			select {
			case <-ctx.Done():
				return
			case <-q.notify:
				continue
			}
		}
		start := time.Now()
		err := q.process(ctx, job)
		q.finish(job.songID, err)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			logf("singalong %s: failed after %s: %v", job.songID, time.Since(start).Round(time.Second), err)
			continue
		}
		logf("singalong %s: ready in %s", job.songID, time.Since(start).Round(time.Second))
		q.evict(job.songID)
	}
}

func extrasLabel(job singalongJob) string {
	if job.extras {
		return " (original + singing timeline)"
	}
	return ""
}

func (q *singalongQueue) process(ctx context.Context, job singalongJob) error {
	if job.extras {
		if !q.isReady(job.songID) {
			return errors.New("mixes are gone")
		}
		if q.hasOriginal(job.songID) && q.hasActivity(job.songID) {
			return nil
		}
	} else if q.isReady(job.songID) {
		return nil
	}
	tmp := filepath.Join(q.cfg.Dir, "tmp")
	src, err := q.fetchOriginal(ctx, job, tmp)
	if err != nil {
		return err
	}
	defer os.Remove(src)

	// The separator writes <prefix>.v<level>.m4a per level (ffmpeg picks
	// the container from the extension); rename only once all are whole.
	prefix := filepath.Join(tmp, job.songID+".part")
	extraOut := []string{
		fmt.Sprintf("%s.v%d.m4a", prefix, singalongOriginalLevel),
		prefix + ".vocals.json",
	}
	defer func() {
		for _, level := range q.cfg.Levels {
			os.Remove(fmt.Sprintf("%s.v%d.m4a", prefix, level))
		}
		for _, p := range extraOut {
			os.Remove(p)
		}
	}()
	runCtx, cancel := context.WithTimeout(ctx, q.cfg.Timeout)
	defer cancel()
	argv := append([]string{}, q.cfg.Separator...)
	if job.extras {
		argv = append(argv, "--extras")
	}
	argv = append(argv, src, prefix)
	if q.cfg.Nice {
		if nice, err := exec.LookPath("nice"); err == nil {
			// Navidrome may be transcoding the song being listened to on
			// this same CPU; keep it ahead of separation.
			argv = append([]string{nice, "-n", "10"}, argv...)
		}
	}
	cmd := exec.CommandContext(runCtx, argv[0], argv[1:]...) //nolint:gosec // operator-configured argv
	cmd.Env = append(os.Environ(),
		"TORCH_HOME="+filepath.Join(q.cfg.Dir, "models"),
		"DROME_SINGALONG_LEVELS="+levelsCSV(q.cfg.Levels),
		"DROME_SINGALONG_MIX_PREFIX="+filepath.Join(q.cfg.Dir, job.songID))
	var stderr tailBuffer
	cmd.Stderr = &stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start separator: %w", err)
	}
	sc := bufio.NewScanner(stdout)
	for sc.Scan() {
		if rest, ok := strings.CutPrefix(sc.Text(), "PROGRESS "); ok {
			if p, err := strconv.ParseFloat(strings.TrimSpace(rest), 64); err == nil {
				q.setProgress(job.songID, clampUnit(p))
			}
		}
	}
	if err := cmd.Wait(); err != nil {
		if runCtx.Err() == context.DeadlineExceeded {
			return fmt.Errorf("separator timed out after %s", q.cfg.Timeout)
		}
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("separator: %s", lastLine(msg))
	}
	if job.extras {
		if !fileOK(extraOut[0], 1025) || !fileOK(extraOut[1], 2) {
			return errors.New("separator wrote no original / singing timeline")
		}
	} else {
		for _, level := range q.cfg.Levels {
			st, err := os.Stat(fmt.Sprintf("%s.v%d.m4a", prefix, level))
			if err != nil || st.Size() <= 1024 {
				return fmt.Errorf("separator wrote no audio for vocals %d%%", level)
			}
		}
		for _, level := range q.cfg.Levels {
			if err := os.Rename(fmt.Sprintf("%s.v%d.m4a", prefix, level), q.levelPath(job.songID, level)); err != nil {
				return err
			}
		}
	}
	// Optional for a full run: an older separator script won't write them,
	// and the song is still playable as karaoke without.
	if fileOK(extraOut[0], 1025) {
		if err := os.Rename(extraOut[0], q.originalPath(job.songID)); err != nil {
			return err
		}
	}
	if fileOK(extraOut[1], 2) {
		if err := os.Rename(extraOut[1], q.activityPath(job.songID)); err != nil {
			return err
		}
	}
	return nil
}

// fetchOriginal downloads the library file as the requester (Navidrome
// enforces their access). Falls back to stream?format=raw when downloads are
// disabled for the user.
func (q *singalongQueue) fetchOriginal(ctx context.Context, job singalongJob, dir string) (string, error) {
	var lastErr error
	for _, endpoint := range []string{"download", "stream"} {
		v := url.Values{}
		v.Set("u", job.creds.user)
		v.Set("t", job.creds.token)
		v.Set("s", job.creds.salt)
		v.Set("v", "1.16.1")
		v.Set("c", "drome-server")
		v.Set("id", job.songID)
		if endpoint == "stream" {
			v.Set("format", "raw")
		}
		path, err := q.download(ctx, q.navidrome+"/rest/"+endpoint+".view?"+v.Encode(), dir, job.songID)
		if err == nil {
			return path, nil
		}
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		lastErr = err
	}
	return "", fmt.Errorf("fetch original: %w", lastErr)
}

func (q *singalongQueue) download(ctx context.Context, rawURL, dir, id string) (string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return "", err
	}
	resp, err := q.httpClient.Do(req)
	if err != nil {
		return "", errors.New(redactCreds(err.Error()))
	}
	defer resp.Body.Close()
	ctype := resp.Header.Get("Content-Type")
	// Subsonic reports errors as a 200 with a JSON/XML body.
	if resp.StatusCode != http.StatusOK || strings.Contains(ctype, "json") || strings.Contains(ctype, "xml") {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return "", fmt.Errorf("HTTP %d %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	path := filepath.Join(dir, id+".src"+audioExtension(ctype))
	f, err := os.Create(path)
	if err != nil {
		return "", err
	}
	const maxBytes = 1 << 30
	n, err := io.Copy(f, io.LimitReader(resp.Body, maxBytes+1))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil && n > maxBytes {
		err = errors.New("original is over 1 GB")
	}
	if err == nil && n == 0 {
		err = errors.New("empty response")
	}
	if err != nil {
		os.Remove(path)
		return "", err
	}
	return path, nil
}

func audioExtension(ctype string) string {
	mt, _, _ := mime.ParseMediaType(ctype)
	switch mt {
	case "audio/flac", "audio/x-flac":
		return ".flac"
	case "audio/mpeg", "audio/mp3":
		return ".mp3"
	case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac":
		return ".m4a"
	case "audio/ogg", "audio/opus":
		return ".ogg"
	case "audio/wav", "audio/x-wav", "audio/wave":
		return ".wav"
	}
	return ".audio"
}

var credParamRe = regexp.MustCompile(`([?&](?:t|s)=)[^&\s"]+`)

func redactCreds(s string) string {
	return credParamRe.ReplaceAllString(s, "${1}…")
}

// evict deletes the least recently played songs (all their levels
// together) until the cache fits, never the one just made.
func (q *singalongQueue) evict(keep string) {
	entries, err := os.ReadDir(q.cfg.Dir)
	if err != nil {
		return
	}
	type song struct {
		id    string
		paths []string
		size  int64
		mod   time.Time
	}
	byID := map[string]*song{}
	var total int64
	for _, e := range entries {
		if e.IsDir() || !(strings.HasSuffix(e.Name(), ".m4a") || strings.HasSuffix(e.Name(), ".json")) {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		id, _, _ := strings.Cut(e.Name(), ".")
		sg := byID[id]
		if sg == nil {
			sg = &song{id: id}
			byID[id] = sg
		}
		sg.paths = append(sg.paths, filepath.Join(q.cfg.Dir, e.Name()))
		sg.size += info.Size()
		if info.ModTime().After(sg.mod) {
			sg.mod = info.ModTime()
		}
		total += info.Size()
	}
	songs := make([]*song, 0, len(byID))
	for _, sg := range byID {
		songs = append(songs, sg)
	}
	sort.Slice(songs, func(i, j int) bool { return songs[i].mod.Before(songs[j].mod) })
	for _, sg := range songs {
		if total <= q.cfg.MaxCacheBytes {
			return
		}
		if sg.id == keep {
			continue
		}
		for _, p := range sg.paths {
			os.Remove(p)
		}
		total -= sg.size
	}
}

// tailBuffer keeps the last few KB a subprocess wrote.
type tailBuffer struct{ b []byte }

func (t *tailBuffer) Write(p []byte) (int, error) {
	t.b = append(t.b, p...)
	if len(t.b) > 4096 {
		t.b = t.b[len(t.b)-4096:]
	}
	return len(p), nil
}

func (t *tailBuffer) String() string { return string(t.b) }

func clampUnit(p float64) float64 {
	if p < 0 {
		return 0
	}
	if p > 1 {
		return 1
	}
	return p
}

func lastLine(s string) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}

// MARK: - HTTP

func (s *server) registerSingalongRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /singalong", s.requireAuth(s.handleSingalongInfo))
	mux.HandleFunc("GET /singalong/{id}", s.requireAuth(s.handleSingalongStatus))
	mux.HandleFunc("POST /singalong/{id}", s.requireAuth(s.handleSingalongRequest))
	mux.HandleFunc("GET /singalong/{id}/audio.m4a", s.requireAuth(s.handleSingalongAudio))
	mux.HandleFunc("GET /singalong/{id}/activity.json", s.requireAuth(s.handleSingalongActivity))
}

// singalongOriginalLevel is the unchanged song, encoded like the mixes.
const singalongOriginalLevel = 100

// GET /singalong/{id}/activity.json — when someone is singing in the song:
// {"version":1,"segments":[[startMs,endMs],...]}.
func (s *server) handleSingalongActivity(w http.ResponseWriter, r *http.Request) {
	id, ok := singalongID(w, r)
	if !ok {
		return
	}
	if s.singalong == nil || !s.singalong.hasActivity(id) {
		writeError(w, http.StatusNotFound, "not ready")
		return
	}
	http.ServeFile(w, r, s.singalong.activityPath(id))
}

// GET /singalong → {"available": bool}
func (s *server) handleSingalongInfo(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]bool{"available": s.singalong.available()})
}

func singalongID(w http.ResponseWriter, r *http.Request) (string, bool) {
	id := r.PathValue("id")
	if !singalongIDRe.MatchString(id) {
		writeError(w, http.StatusBadRequest, "bad song id")
		return "", false
	}
	return id, true
}

// GET /singalong/{id} → singalongStatus
func (s *server) handleSingalongStatus(w http.ResponseWriter, r *http.Request) {
	id, ok := singalongID(w, r)
	if !ok {
		return
	}
	if s.singalong == nil {
		writeJSON(w, http.StatusOK, singalongStatus{State: "unavailable", Error: "Karaoke is turned off on this server."})
		return
	}
	st := s.singalong.status(id)
	if st.State == "ready" && (!st.Original || !st.Activity) {
		user, token, salt := requestCreds(r)
		s.singalong.ensureExtras(id, subsonicCreds{user: user, token: token, salt: salt})
	}
	writeJSON(w, http.StatusOK, st)
}

// POST /singalong/{id}?when=now|later → singalongStatus
func (s *server) handleSingalongRequest(w http.ResponseWriter, r *http.Request) {
	id, ok := singalongID(w, r)
	if !ok {
		return
	}
	if s.singalong == nil {
		writeJSON(w, http.StatusOK, singalongStatus{State: "unavailable", Error: "Karaoke is turned off on this server."})
		return
	}
	user, token, salt := requestCreds(r)
	creds := subsonicCreds{user: user, token: token, salt: salt}
	st := s.singalong.enqueue(id, creds, r.URL.Query().Get("when") != "later")
	if st.State == "ready" && (!st.Original || !st.Activity) {
		s.singalong.ensureExtras(id, creds)
	}
	writeJSON(w, http.StatusOK, st)
}

// GET /singalong/{id}/audio.m4a?vocals=N — the mix with vocals at N% (0 =
// instrumental; N must be one of the status's levels), with Range support.
func (s *server) handleSingalongAudio(w http.ResponseWriter, r *http.Request) {
	id, ok := singalongID(w, r)
	if !ok {
		return
	}
	if s.singalong == nil || !s.singalong.isReady(id) {
		writeError(w, http.StatusNotFound, "not ready")
		return
	}
	level := 0
	if raw := r.URL.Query().Get("vocals"); raw != "" {
		n, err := strconv.Atoi(raw)
		switch {
		case err == nil && n == singalongOriginalLevel && s.singalong.hasOriginal(id):
		case err != nil || !s.singalong.hasLevel(n):
			writeError(w, http.StatusBadRequest, "vocals must be one of the ready levels")
			return
		}
		level = n
	}
	path := s.singalong.levelPath(id, level)
	f, err := os.Open(path)
	if err != nil {
		writeError(w, http.StatusNotFound, "not ready")
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	// Mark as recently played for eviction (first request of a play only).
	if r.Header.Get("Range") == "" || strings.HasPrefix(r.Header.Get("Range"), "bytes=0-") {
		now := time.Now()
		_ = os.Chtimes(path, now, now)
	}
	// Set explicitly: slim images may lack a MIME table, and AVPlayer is strict.
	w.Header().Set("Content-Type", "audio/mp4")
	w.Header().Set("Cache-Control", "private, max-age=86400")
	http.ServeContent(w, r, filepath.Base(path), info.ModTime(), f)
}

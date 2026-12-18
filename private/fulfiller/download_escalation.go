package main

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// downloadIncident is the hand-off artifact for a Cursor agent (or a human).
// The server writes one JSON file per failing entry under IncidentDir; the
// host watcher scripts/download_incident_agent.py polls that directory and
// launches a local Cursor SDK agent to investigate and fix the root cause.
// An optional webhook POST carries the same payload (e.g. to a Cursor
// Automation webhook trigger).
type downloadIncident struct {
	Version           int    `json:"version"`
	EntryID           int64  `json:"entryId"`
	Owner             string `json:"owner"`
	Kind              string `json:"kind"`
	Title             string `json:"title"`
	Artist            string `json:"artist"`
	Album             string `json:"album"`
	SpotifyID         string `json:"spotifyId"`
	SpotifyURL        string `json:"spotifyUrl"`
	ISRC              string `json:"isrc,omitempty"`
	Error             string `json:"error"`
	ErrorClass        string `json:"errorClass"`
	ErrorHash         string `json:"errorHash"`
	Attempts          int    `json:"attempts"`
	TransientAttempts int    `json:"transientAttempts"`
	Terminal          bool   `json:"terminal"`
	CreatedAt         string `json:"createdAt"`
	Prompt            string `json:"prompt"`
}

// escalationDedupWindow suppresses repeat incidents for the same entry+error.
const escalationDedupWindow = 6 * time.Hour

func incidentPrompt(e *entry, inc downloadIncident) string {
	return fmt.Sprintf(`A Drome wishlist download is failing and auto-retry could not fix it.

Entry: id=%d %q — %q (album %q, owner %s)
Spotify: %s (id %s, ISRC %s)
Error class: %s (terminal=%v, attempts=%d, transientAttempts=%d)
Error: %s

Investigate on this host and fix the root cause:
1. Check live logs: docker logs drome-server --since 2h | grep 'id=%d'
2. Check the job row in data/drome-fulfiller/fulfiller.db and any file under /srv/storage/Media/Music for this track.
3. Classify: provider unavailable (genuinely not on TIDAL/Qobuz/Amazon/Deezer), transient infra, or a code bug in fulfiller/ (download.go, download-entry.sh, retag.py, lyrics/genre steps).
4. If it is a code bug: make the minimal fix on a new branch cursor/download-incident-%d, add/adjust tests, run the server Go tests, rebuild and redeploy drome-server (docker compose build/up drome-server), then requeue this entry and verify it completes (or fails with a clearer, correct reason).
5. If the track is genuinely unavailable everywhere, leave the entry failed with a clear status message — do not force a lossy/junk file into the library.
6. Never delete or overwrite the protected Father Stretch custom tracks, and never accept WebM-as-.opus or other junk audio as success.

Write a short summary of what you found and did when finished.`,
		e.ID, e.Artist, e.Title, e.Album, e.Owner,
		e.SpotifyURL, e.SpotifyID, e.ISRC,
		inc.ErrorClass, inc.Terminal, inc.Attempts, inc.TransientAttempts,
		inc.Error, e.ID, e.ID)
}

// escalateDownload files an agent incident (deduped per entry+error for 6h)
// and optionally POSTs it to the configured escalation webhook.
func (w *downloadWorker) escalateDownload(e *entry, msg string, class downloadErrorClass, transientCount int, terminal bool) {
	if w == nil || e == nil {
		return
	}
	sum := md5.Sum([]byte(msg))
	inc := downloadIncident{
		Version:           1,
		EntryID:           e.ID,
		Owner:             e.Owner,
		Kind:              e.Kind,
		Title:             e.Title,
		Artist:            e.Artist,
		Album:             e.Album,
		SpotifyID:         e.SpotifyID,
		SpotifyURL:        e.SpotifyURL,
		ISRC:              e.ISRC,
		Error:             msg,
		ErrorClass:        string(class),
		ErrorHash:         hex.EncodeToString(sum[:])[:12],
		Attempts:          e.Attempts,
		TransientAttempts: transientCount,
		Terminal:          terminal,
		CreatedAt:         time.Now().UTC().Format(time.RFC3339),
	}
	inc.Prompt = incidentPrompt(e, inc)

	wrote := false
	if dir := w.cfg.IncidentDir; dir != "" {
		path := filepath.Join(dir, fmt.Sprintf("incident-%d.json", e.ID))
		if existing, err := os.ReadFile(path); err == nil {
			var prev downloadIncident
			if json.Unmarshal(existing, &prev) == nil && prev.ErrorHash == inc.ErrorHash {
				if info, err := os.Stat(path); err == nil && time.Since(info.ModTime()) < escalationDedupWindow {
					logf("download escalation id=%d deduped (same error within %s)", e.ID, escalationDedupWindow)
					return
				}
			}
		}
		if err := os.MkdirAll(dir, 0o755); err != nil {
			logf("download escalation id=%d mkdir: %v", e.ID, err)
		} else {
			payload, err := json.MarshalIndent(inc, "", "  ")
			if err != nil {
				logf("download escalation id=%d marshal: %v", e.ID, err)
			} else if err := os.WriteFile(path+".tmp", payload, 0o644); err != nil {
				logf("download escalation id=%d write: %v", e.ID, err)
			} else if err := os.Rename(path+".tmp", path); err != nil {
				logf("download escalation id=%d rename: %v", e.ID, err)
			} else {
				wrote = true
				logf("download escalation id=%d incident written %s (class=%s terminal=%v)", e.ID, path, class, terminal)
			}
		}
	}

	if hook := w.cfg.EscalationWebhook; hook != "" {
		go postIncidentWebhook(hook, inc)
	}
	if !wrote && w.cfg.EscalationWebhook == "" {
		logf("download escalation id=%d: no incident dir/webhook configured (class=%s)", e.ID, class)
	}
}

func postIncidentWebhook(url string, inc downloadIncident) {
	payload, err := json.Marshal(inc)
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(payload))
	if err != nil {
		logf("download escalation webhook build: %v", err)
		return
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		logf("download escalation webhook: %v", err)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		logf("download escalation webhook: status %s", resp.Status)
	}
}

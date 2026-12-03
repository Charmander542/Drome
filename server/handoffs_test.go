package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newHandoffTestServer(t *testing.T, people ...string) *server {
	t.Helper()
	store, err := openStore(filepath.Join(t.TempDir(), "h.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	for _, p := range people {
		if err := store.touchProfile(p, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	return &server{store: store}
}

func songJSON(id, title string) json.RawMessage {
	raw, _ := json.Marshal(map[string]any{"id": id, "title": title, "artist": "Artist", "duration": 200})
	return raw
}

func postHandoff(t *testing.T, srv *server, from string, body any) *httptest.ResponseRecorder {
	t.Helper()
	raw, _ := json.Marshal(body)
	req := withRequestUser(httptest.NewRequest(http.MethodPost, "/handoffs", bytes.NewReader(raw)), from)
	rr := httptest.NewRecorder()
	srv.handleSendHandoff(rr, req)
	return rr
}

type inboxResponse struct {
	Handoffs []handoff `json:"handoffs"`
	Unseen   int       `json:"unseen"`
}

func getInbox(t *testing.T, srv *server, user string) inboxResponse {
	t.Helper()
	req := withRequestUser(httptest.NewRequest(http.MethodGet, "/handoffs/inbox", nil), user)
	rr := httptest.NewRecorder()
	srv.handleHandoffInbox(rr, req)
	if rr.Code != http.StatusOK {
		t.Fatalf("inbox status=%d body=%s", rr.Code, rr.Body.String())
	}
	var out inboxResponse
	if err := json.Unmarshal(rr.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestHandoffSendAndInbox(t *testing.T) {
	srv := newHandoffTestServer(t, "Charlie", "Sam")

	rr := postHandoff(t, srv, "charlie", map[string]any{
		"to": "SAM", "note": "  you'll love the bridge  ", "song": songJSON("s1", "One"),
	})
	if rr.Code != http.StatusCreated {
		t.Fatalf("send status=%d body=%s", rr.Code, rr.Body.String())
	}

	// Usernames are case-insensitive, like Navidrome's.
	inbox := getInbox(t, srv, "Sam")
	if len(inbox.Handoffs) != 1 || inbox.Unseen != 1 {
		t.Fatalf("inbox=%+v", inbox)
	}
	h := inbox.Handoffs[0]
	if h.From != "charlie" || h.FromName != "Charlie" || h.Note != "you'll love the bridge" || h.Seen {
		t.Fatalf("handoff=%+v", h)
	}
	var song struct{ ID, Title string }
	if err := json.Unmarshal(h.Song, &song); err != nil || song.ID != "s1" || song.Title != "One" {
		t.Fatalf("song=%s err=%v", h.Song, err)
	}

	// The sender's own inbox stays empty.
	if got := getInbox(t, srv, "charlie"); len(got.Handoffs) != 0 {
		t.Fatalf("sender inbox=%+v", got)
	}
}

func TestHandoffResendReplacesInsteadOfStacking(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	postHandoff(t, srv, "charlie", map[string]any{"to": "sam", "note": "first", "song": songJSON("s1", "One")})
	inbox := getInbox(t, srv, "sam")
	if err := srv.store.markHandoffsSeen("sam", []int64{inbox.Handoffs[0].ID}, time.Now()); err != nil {
		t.Fatal(err)
	}
	postHandoff(t, srv, "charlie", map[string]any{"to": "sam", "note": "again", "song": songJSON("s1", "One")})

	inbox = getInbox(t, srv, "sam")
	if len(inbox.Handoffs) != 1 || inbox.Handoffs[0].Note != "again" || inbox.Unseen != 1 {
		t.Fatalf("inbox=%+v", inbox)
	}
}

func TestHandoffRejections(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	cases := []struct {
		name   string
		body   map[string]any
		status int
		msg    string
	}{
		{"self", map[string]any{"to": "Charlie", "song": songJSON("s1", "One")}, http.StatusBadRequest, "yourself"},
		{"unknown", map[string]any{"to": "nobody", "song": songJSON("s1", "One")}, http.StatusNotFound, "nobody hasn't used Drome"},
		{"long note", map[string]any{"to": "sam", "note": strings.Repeat("é", handoffNoteMax+1), "song": songJSON("s1", "One")}, http.StatusBadRequest, "up to"},
		{"no song", map[string]any{"to": "sam"}, http.StatusBadRequest, "song"},
		{"song without id", map[string]any{"to": "sam", "song": map[string]any{"title": "x"}}, http.StatusBadRequest, "song"},
	}
	for _, c := range cases {
		rr := postHandoff(t, srv, "charlie", c.body)
		if rr.Code != c.status || !strings.Contains(rr.Body.String(), c.msg) {
			t.Errorf("%s: status=%d body=%s", c.name, rr.Code, rr.Body.String())
		}
	}
	// A note of exactly the limit is fine, counted in characters not bytes.
	rr := postHandoff(t, srv, "charlie", map[string]any{"to": "sam", "note": strings.Repeat("é", handoffNoteMax), "song": songJSON("s2", "Two")})
	if rr.Code != http.StatusCreated {
		t.Fatalf("max note: status=%d body=%s", rr.Code, rr.Body.String())
	}
}

func TestHandoffDailyLimit(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	now := time.Now()
	for i := 0; i < handoffDailyLimit; i++ {
		if _, err := srv.store.sendHandoff("charlie", "sam", "", songJSON(fmt.Sprintf("s%d", i), "x"), now); err != nil {
			t.Fatalf("send %d: %v", i, err)
		}
	}
	if _, err := srv.store.sendHandoff("charlie", "sam", "", songJSON("over", "x"), now); err != errHandoffRateLimited {
		t.Fatalf("err=%v, want rate limit", err)
	}
	// A day later the window has rolled over.
	if _, err := srv.store.sendHandoff("charlie", "sam", "", songJSON("later", "x"), now.Add(25*time.Hour)); err != nil {
		t.Fatalf("next day: %v", err)
	}
}

func TestHandoffSeenAndDismissOnlyAffectRecipient(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam", "alex")
	postHandoff(t, srv, "charlie", map[string]any{"to": "sam", "song": songJSON("s1", "One")})
	postHandoff(t, srv, "charlie", map[string]any{"to": "sam", "song": songJSON("s2", "Two")})
	inbox := getInbox(t, srv, "sam")
	ids := []int64{inbox.Handoffs[0].ID, inbox.Handoffs[1].ID}

	// Someone else can't mark Sam's hand-offs seen or dismiss them.
	if err := srv.store.markHandoffsSeen("alex", ids, time.Now()); err != nil {
		t.Fatal(err)
	}
	req := withRequestUser(httptest.NewRequest(http.MethodDelete, "/handoffs/x", nil), "alex")
	req.SetPathValue("id", jsonInt(ids[0]))
	rr := httptest.NewRecorder()
	srv.handleDismissHandoff(rr, req)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("foreign dismiss status=%d", rr.Code)
	}
	if got := getInbox(t, srv, "sam"); got.Unseen != 2 || len(got.Handoffs) != 2 {
		t.Fatalf("after foreign calls: %+v", got)
	}

	// Sam marks both seen, then dismisses one.
	raw, _ := json.Marshal(map[string]any{"ids": ids})
	req = withRequestUser(httptest.NewRequest(http.MethodPost, "/handoffs/seen", bytes.NewReader(raw)), "Sam")
	rr = httptest.NewRecorder()
	srv.handleHandoffsSeen(rr, req)
	if rr.Code != http.StatusNoContent {
		t.Fatalf("seen status=%d", rr.Code)
	}
	req = withRequestUser(httptest.NewRequest(http.MethodDelete, "/handoffs/x", nil), "sam")
	req.SetPathValue("id", jsonInt(ids[0]))
	rr = httptest.NewRecorder()
	srv.handleDismissHandoff(rr, req)
	if rr.Code != http.StatusNoContent {
		t.Fatalf("dismiss status=%d", rr.Code)
	}
	got := getInbox(t, srv, "sam")
	if got.Unseen != 0 || len(got.Handoffs) != 1 || got.Handoffs[0].ID != ids[1] {
		t.Fatalf("after seen+dismiss: %+v", got)
	}
}

func TestHandoffInboxDropsOldOnes(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	old := time.Now().Add(-handoffInboxWindow - time.Hour)
	if _, err := srv.store.sendHandoff("charlie", "sam", "", songJSON("old", "Old"), old); err != nil {
		t.Fatal(err)
	}
	if got := getInbox(t, srv, "sam"); len(got.Handoffs) != 0 {
		t.Fatalf("expired hand-off still listed: %+v", got)
	}
}

func TestPeopleListsOthersOnly(t *testing.T) {
	srv := newHandoffTestServer(t, "Charlie", "sam", "Alex")
	// Re-authenticating with different capitalization updates, not duplicates.
	if err := srv.store.touchProfile("CHARLIE", time.Now()); err != nil {
		t.Fatal(err)
	}
	req := withRequestUser(httptest.NewRequest(http.MethodGet, "/people", nil), "charlie")
	rr := httptest.NewRecorder()
	srv.handlePeople(rr, req)
	var out struct{ People []profile }
	if err := json.Unmarshal(rr.Body.Bytes(), &out); err != nil {
		t.Fatal(err)
	}
	if len(out.People) != 2 || out.People[0].Username != "alex" || out.People[1].Username != "sam" {
		t.Fatalf("people=%+v", out.People)
	}

	other := withRequestUser(httptest.NewRequest(http.MethodGet, "/people", nil), "sam")
	rr = httptest.NewRecorder()
	srv.handlePeople(rr, other)
	if !strings.Contains(rr.Body.String(), `"displayName":"CHARLIE"`) {
		t.Fatalf("display name not refreshed: %s", rr.Body.String())
	}
}

func jsonInt(v int64) string {
	raw, _ := json.Marshal(v)
	return string(raw)
}

func TestHandoffDropsSendersPersonalFields(t *testing.T) {
	srv := newHandoffTestServer(t, "charlie", "sam")
	song := json.RawMessage(`{"id":"s1","title":"One","userRating":5,"starred":"2026-01-01T00:00:00Z","playCount":40,"played":"2026-01-02T00:00:00Z"}`)
	if rr := postHandoff(t, srv, "charlie", map[string]any{"to": "sam", "song": song}); rr.Code != http.StatusCreated {
		t.Fatalf("send status=%d body=%s", rr.Code, rr.Body.String())
	}
	got := string(getInbox(t, srv, "sam").Handoffs[0].Song)
	for _, k := range personalSongFields {
		if strings.Contains(got, `"`+k+`"`) {
			t.Errorf("recipient sees sender's %s: %s", k, got)
		}
	}
	if !strings.Contains(got, `"title":"One"`) {
		t.Fatalf("song lost its metadata: %s", got)
	}
}

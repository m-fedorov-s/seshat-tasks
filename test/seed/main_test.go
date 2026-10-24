package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/oklog/ulid/v2"

	"seshat/internal/task"
	"seshat/internal/wire"
)

func TestImportGivesFreshIDsAndRewritesChildIDs(t *testing.T) {
	old := []task.Task{
		{ID: "01AAAAAAAAAAAAAAAAAAAAAAAA", Content: task.Content{Title: "parent", Status: task.StatusTodo,
			ChildIDs: []string{"01BBBBBBBBBBBBBBBBBBBBBBBB", "GHOST"}}, Meta: task.Meta{CreatedAt: 10, UpdatedAt: 20, Version: 7}},
		{ID: "01BBBBBBBBBBBBBBBBBBBBBBBB", Content: task.Content{Title: "child"}},
	}
	k := task.Key{1}
	got := importTasks(old, k)
	if len(got) != 2 {
		t.Fatalf("creates = %+v", got)
	}
	var read []task.Task
	for _, c := range got {
		if u, err := ulid.ParseStrict(c.ID); err != nil || u.String() != c.ID || c.ID == old[0].ID || c.ID == old[1].ID {
			t.Errorf("id %q is not a fresh canonical id", c.ID)
		}
		p, err := task.Open(k, c.ID, c.Payload)
		if err != nil {
			t.Fatalf("%s does not open under its new id: %v", c.ID, err)
		}
		read = append(read, task.FromWire(wire.Task{ID: c.ID, Version: 1, Payload: p}))
	}
	parent := read[0]
	if !slices.Equal(parent.Content.ChildIDs, []string{got[1].ID, "GHOST"}) {
		t.Errorf("child_ids = %v, want [%s GHOST]", parent.Content.ChildIDs, got[1].ID)
	}
	if parent.Content.Title != "parent" || parent.Meta.CreatedAt != 10 || parent.Meta.UpdatedAt != 20 || read[1].Content.Title != "child" {
		t.Errorf("payload lost the content or the timestamps: %+v", read)
	}
}

func TestChunksKeepEveryRequestUnderTheCap(t *testing.T) {
	var creates []wire.Create
	for i := range 10 {
		creates = append(creates, wire.Create{ID: task.NewID(), Payload: strings.Repeat(string(rune('a'+i)), 300<<10)})
	}
	got := chunks(creates, bodyLimit)
	var flat []wire.Create
	for _, c := range got {
		body, _ := json.Marshal(wire.WriteRequest{Create: c})
		if len(body) >= 1<<20 {
			t.Errorf("a request of %d bytes", len(body))
		}
		flat = append(flat, c...)
	}
	if len(got) < 4 || !slices.Equal(flat, creates) {
		t.Fatalf("%d chunks; order or content changed", len(got))
	}
}

// A 429 must not be fatal: postWrite retries the SAME request until the server stops
// throttling it, rather than dying and leaving the account half-imported.
func TestPostWriteRetries429(t *testing.T) {
	const throttled = 3 // number of 429s before the server accepts the request

	var requests int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/tasks/write" {
			t.Errorf("path = %s", r.URL.Path)
		}
		if atomic.AddInt64(&requests, 1) <= throttled {
			w.WriteHeader(http.StatusTooManyRequests)
			json.NewEncoder(w).Encode(map[string]string{"error": "rate limited"})
			return
		}
		json.NewEncoder(w).Encode(wire.Tasks{StateVersion: 1, Tasks: []wire.Task{}})
	}))
	defer srv.Close()

	req := wire.WriteRequest{Create: []wire.Create{{ID: task.NewID(), Payload: "{}"}}}
	if err := postWrite(&http.Client{}, srv.URL, "test-token", req); err != nil {
		t.Fatalf("postWrite: %v", err)
	}
	if got := atomic.LoadInt64(&requests); got != throttled+1 {
		t.Fatalf("server saw %d requests, want %d (throttled+1)", got, throttled+1)
	}
}

// Any other non-200 status fails at once, with no retry.
func TestPostWriteNonRetryableError(t *testing.T) {
	var requests int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt64(&requests, 1)
		w.WriteHeader(http.StatusBadRequest)
		json.NewEncoder(w).Encode(map[string]string{"error": "empty payload"})
	}))
	defer srv.Close()

	if err := postWrite(&http.Client{}, srv.URL, "test-token", wire.WriteRequest{}); err == nil {
		t.Fatal("postWrite: expected an error, got nil")
	}
	if got := atomic.LoadInt64(&requests); got != 1 {
		t.Fatalf("server saw %d requests, want exactly 1 (no retry on non-429)", got)
	}
}

// A failure after the first chunk says how much was already imported.
func TestPostChunksReportsAPartialImport(t *testing.T) {
	var requests int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if atomic.AddInt64(&requests, 1) > 1 {
			w.WriteHeader(http.StatusBadRequest)
			json.NewEncoder(w).Encode(map[string]string{"error": "empty request"})
			return
		}
		json.NewEncoder(w).Encode(wire.Tasks{StateVersion: 1, Tasks: []wire.Task{}})
	}))
	defer srv.Close()

	big := strings.Repeat("a", bodyLimit/2+10)
	creates := []wire.Create{{ID: task.NewID(), Payload: big}, {ID: task.NewID(), Payload: big}}
	err := postChunks(&http.Client{}, srv.URL, "test-token", creates)
	if err == nil || !strings.Contains(err.Error(), "new user") {
		t.Fatalf("postChunks: got %v, want a partial-import error", err)
	}
}

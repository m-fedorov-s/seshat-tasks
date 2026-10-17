package main

import (
	"bytes"
	"encoding/json"
	"log"
	"net/http"
	"strings"
	"testing"
)

// isolation_test.go — spec §11 "handlers_test.go" cross-tenant rows.

// stateVersion fetches a tenant's own state_version via GET /api/tasks/get.
func stateVersion(t *testing.T, srv *Server, u testUser) uint64 {
	t.Helper()
	rr := do(t, srv, "GET", "/api/tasks/get", u.token, "", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("GET /api/tasks/get: expected 200, got %d: %s", rr.Code, rr.Body.String())
	}
	var body struct {
		StateVersion uint64 `json:"state_version"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &body); err != nil {
		t.Fatalf("decode state_version: %v", err)
	}
	return body.StateVersion
}

// TestCrossTenantIdsAreNotFound pins that a task id is only meaningful inside the
// tenant that holds it: Bob cannot update, delete, or even see Alice's task by id,
// and Alice's copy is untouched by his attempts.
func TestCrossTenantIdsAreNotFound(t *testing.T) {
	srv, alice, bob := newTestServer(t)
	at := createTask(t, srv, alice, tid(1), "alice's")

	rr := do(t, srv, "POST", "/api/tasks/write", bob.token,
		`{"update":[{"id":"`+at.ID+`","expected_version":1,"payload":"stolen"}]}`, nil)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("Bob update Alice's task: expected 404, got %d: %s", rr.Code, rr.Body.String())
	}

	rr = do(t, srv, "POST", "/api/tasks/write", bob.token, `{"delete":[{"id":"`+at.ID+`","expected_version":1}]}`, nil)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("Bob delete Alice's task: expected 404, got %d: %s", rr.Code, rr.Body.String())
	}

	// Bob owns a task of his own too: a positive control, so the absence of Alice's
	// id below proves the list is populated and filtered, not just empty.
	bt := createTask(t, srv, bob, tid(2), "bob's")

	rr = do(t, srv, "GET", "/api/tasks/get", bob.token, "", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("Bob get: expected 200, got %d: %s", rr.Code, rr.Body.String())
	}
	body := rr.Body.String()
	if !strings.Contains(body, bt.ID) || strings.Contains(body, at.ID) {
		t.Fatalf("Bob's task list should contain %s and not %s: %s", bt.ID, at.ID, body)
	}

	if got := alice.store.Snapshot().Tasks[at.ID]; got != at {
		t.Fatalf("Alice's task was mutated by Bob's failed attempts: %+v", got)
	}
}

// Ids are scoped to the user: Bob can create the id Alice holds, which also shows that a
// create learns nothing about another user's ids.
func TestTheSameIDUnderTwoUsers(t *testing.T) {
	srv, alice, bob := newTestServer(t)
	at := createTask(t, srv, alice, tid(1), "alice's")
	bt := createTask(t, srv, bob, tid(1), "bob's")

	if got := alice.store.Snapshot().Tasks[tid(1)]; got != at {
		t.Fatalf("Alice's task = %+v, want %+v", got, at)
	}
	if got := bob.store.Snapshot().Tasks[tid(1)]; got != bt || got.Payload != "bob's" {
		t.Fatalf("Bob's task = %+v", got)
	}
}

// TestETagIsPerTenant pins that handleGet's ETag is derived from the CALLING
// tenant's own state_version: Alice writing does not move Bob's ETag, a 304 still
// works against Bob's own cached value, and the two tenants' ETags differ. If the
// server aliased the two stores, Alice's write would move Bob's ETag too.
func TestETagIsPerTenant(t *testing.T) {
	srv, alice, bob := newTestServer(t)
	rr := do(t, srv, "GET", "/api/tasks/get", bob.token, "", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("Bob's initial get: expected 200, got %d: %s", rr.Code, rr.Body.String())
	}
	bobETag := rr.Header().Get("ETag")
	if bobETag == "" {
		t.Fatalf("Bob's initial get returned no ETag")
	}

	createTask(t, srv, alice, tid(1), "alice writes")

	if got := do(t, srv, "GET", "/api/tasks/get", bob.token, "", nil).Header().Get("ETag"); got != bobETag {
		t.Fatalf("Bob's ETag moved after Alice's write: got %q, want %q", got, bobETag)
	}
	rr = do(t, srv, "GET", "/api/tasks/get", bob.token, "", map[string]string{"If-None-Match": bobETag})
	if rr.Code != http.StatusNotModified {
		t.Fatalf("Bob's If-None-Match against his own ETag: expected 304, got %d", rr.Code)
	}
	if got := do(t, srv, "GET", "/api/tasks/get", alice.token, "", nil).Header().Get("ETag"); got == bobETag {
		t.Fatalf("Alice's ETag equals Bob's stale ETag: %q", got)
	}
}

// TestDeletedUserTokenIsRejectedImmediately pins that admin deletion revokes a
// token's access on the very next request, and only that user's.
func TestDeletedUserTokenIsRejectedImmediately(t *testing.T) {
	srv, alice, bob := newTestServer(t)
	createTask(t, srv, alice, tid(1), "a")

	var buf bytes.Buffer
	prev := log.Writer()
	log.SetOutput(&buf) // users/delete logs; keep the test output clean
	defer log.SetOutput(prev)

	rr := do(t, srv, "POST", "/api/admin/users/delete", testAdminToken, `{"id":"`+alice.id.String()+`"}`, nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("delete Alice: expected 200, got %d: %s", rr.Code, rr.Body.String())
	}

	if rr := do(t, srv, "GET", "/api/tasks/get", alice.token, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("Alice's token after her own deletion: expected 403, got %d", rr.Code)
	}
	if rr := do(t, srv, "GET", "/api/tasks/get", bob.token, "", nil); rr.Code != http.StatusOK {
		t.Fatalf("Bob affected by Alice's deletion: expected 200, got %d", rr.Code)
	}
}

// TestDotSegmentsDoNotCrossBranches pins the architecture note in handlers.go: there
// is no ServeMux anywhere, so neither branch cleans or decodes the path. A
// dot-segment or percent-encoded path is looked up EXACTLY as sent and misses its
// branch's route table. The property under test: a credential valid on one branch
// never yields the other branch's data, and nothing at all is answered without one.
func TestDotSegmentsDoNotCrossBranches(t *testing.T) {
	srv, alice, _ := newTestServer(t)

	var buf bytes.Buffer
	prev := log.Writer()
	log.SetOutput(&buf) // the admin-branch auth failures below each log; keep the test output clean
	defer log.SetOutput(prev)

	// prefix picks the admin branch (starts with "/api/admin/"); admin auth passes;
	// the uncleaned path is not a route -> 404, no task data.
	rr := do(t, srv, "GET", "/api/admin/../tasks/get", testAdminToken, "", nil)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("admin token on dot-segment path: expected 404, got %d: %s", rr.Code, rr.Body.String())
	}
	if strings.Contains(rr.Body.String(), `"tasks"`) {
		t.Fatalf("dot-segment path leaked task data: %s", rr.Body.String())
	}
	// a user token on the admin branch: still 403, dot segments don't help it either.
	if rr := do(t, srv, "GET", "/api/admin/../tasks/get", alice.token, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("user token on dot-segment admin path: expected 403, got %d", rr.Code)
	}

	// prefix picks the tenant branch (does not start with "/api/admin/"); user auth
	// passes; the uncleaned path is not a route -> 404, no user ids.
	rr = do(t, srv, "GET", "/api/tasks/../admin/users/list", alice.token, "", nil)
	if rr.Code != http.StatusNotFound {
		t.Fatalf("user token on dot-segment path: expected 404, got %d: %s", rr.Code, rr.Body.String())
	}
	if strings.Contains(rr.Body.String(), `"ids"`) {
		t.Fatalf("dot-segment path leaked user ids: %s", rr.Body.String())
	}
	// nothing at all is answered without a credential.
	if rr := do(t, srv, "GET", "/api/tasks/../admin/users/list", "", "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("no credential on dot-segment path: expected 403, got %d", rr.Code)
	}
	// subtree root without its trailing slash: does not match the "/api/admin/"
	// prefix, so it lands on the tenant branch -> 403, no redirect (no ServeMux).
	if rr := do(t, srv, "GET", "/api/admin", "", "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("admin subtree root, no credential: expected 403, got %d", rr.Code)
	}
	// double slash: "//api/admin/users/list" does not have the "/api/admin/" prefix
	// (it starts with "//"), so it lands on the tenant branch and an admin token
	// there is just the wrong credential.
	if rr := do(t, srv, "GET", "//api/admin/users/list", testAdminToken, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("double-slash admin path with admin token: expected 403, got %d", rr.Code)
	}
	// percent-encoded variants are NOT decoded before the prefix check (EscapedPath),
	// so they too miss the "/api/admin/" prefix and land on the tenant branch, where
	// the admin token is simply the wrong credential.
	if rr := do(t, srv, "GET", "/api/%61dmin/users/list", testAdminToken, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("percent-encoded 'a' in admin path with admin token: expected 403, got %d", rr.Code)
	}
	if rr := do(t, srv, "GET", "/api/admin%2fusers/list", testAdminToken, "", nil); rr.Code != http.StatusForbidden {
		t.Fatalf("percent-encoded slash in admin path with admin token: expected 403, got %d", rr.Code)
	}
}

// TestAdminBodyCap pins that MaxBytesHandler sits outermost and covers the admin
// branch too, not just the tenant branch.
func TestAdminBodyCap(t *testing.T) {
	srv, _, _ := newTestServer(t)
	body := `{"id":"` + strings.Repeat("a", (1<<20)+1024) + `"}`
	rr := do(t, srv, "POST", "/api/admin/users/delete", testAdminToken, body, nil)
	if rr.Code != http.StatusRequestEntityTooLarge {
		snippet := rr.Body.String()
		if len(snippet) > 200 {
			snippet = snippet[:200] + "...(truncated)"
		}
		t.Fatalf("oversized admin body: expected 413, got %d: %s", rr.Code, snippet)
	}
}

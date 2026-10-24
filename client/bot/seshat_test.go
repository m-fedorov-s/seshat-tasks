package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"seshat/internal/task"
	"seshat/internal/wire"
)

// serving answers every request with ws.
func serving(ws ...wire.Task) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(wire.Tasks{StateVersion: 1, Tasks: ws})
	}))
}

func TestGetSendsBareAuthHeaderAndDecodesEachPayload(t *testing.T) {
	var gotAuth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		if r.URL.Path != "/api/tasks/get" {
			t.Errorf("path = %q", r.URL.Path)
		}
		json.NewEncoder(w).Encode(wire.Tasks{StateVersion: 7, Tasks: []wire.Task{
			{ID: "a", Version: 2, Payload: task.Seal(testKey, "a", `{"title":"one"}`)},
			sealedTask(otherKey, "b", `{"title":"two"}`),
			{ID: "c", Version: 1, Payload: `{"title":"three"}`},
		}})
	}))
	defer srv.Close()

	got, err := NewClient(srv.URL).Get(context.Background(), testAcct)
	if err != nil {
		t.Fatal(err)
	}
	// No "Bearer " prefix — the seshat contract is a bare shared secret.
	if gotAuth != "sekrit" {
		t.Errorf("Authorization = %q, want %q", gotAuth, "sekrit")
	}
	if len(got) != 3 || got[0].Content.Title != "one" || got[0].Meta.Version != 2 || got[0].Unreadable || !got[1].Unreadable || !got[2].Unreadable {
		t.Fatalf("decoded %+v", got)
	}
}

func TestGetStopsWhenNoTaskOpens(t *testing.T) {
	srv := serving(sealedTask(otherKey, "A", `{"title":"one"}`), wire.Task{ID: "B", Version: 1, Payload: `{"title":"two"}`})
	defer srv.Close()
	_, err := NewClient(srv.URL).Get(context.Background(), testAcct)
	stop, ok := err.(*noTaskOpensError)
	if !ok || *stop != (noTaskOpensError{42, 2}) {
		t.Fatalf("err = %v", err)
	}

	// An empty account passes, and so does one in which only a non-task opens.
	for _, ws := range [][]wire.Task{nil, {sealedTask(otherKey, "A", "{}"), sealedTask(testKey, "B", "[]")}} {
		srv := serving(ws...)
		if _, err := NewClient(srv.URL).Get(context.Background(), testAcct); err != nil {
			t.Errorf("%d tasks: %v", len(ws), err)
		}
		srv.Close()
	}
}

func TestGetRefusesAMalformedEnvelope(t *testing.T) {
	for _, bad := range []wire.Task{
		{ID: "", Version: 1, Payload: "{}"},
		{ID: "a", Version: 0, Payload: "{}"},
		{ID: "a", Version: 1, Payload: ""},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			json.NewEncoder(w).Encode(wire.Tasks{StateVersion: 1, Tasks: []wire.Task{bad}})
		}))
		if _, err := NewClient(srv.URL).Get(context.Background(), testAcct); err == nil {
			t.Errorf("%+v was accepted", bad)
		}
		srv.Close()
	}
}

func TestWriteSendsTheRequestAndDecodesTasks(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/tasks/write" {
			t.Errorf("path = %q", r.URL.Path)
		}
		req := openWrite(t, r)
		if len(req.Update) != 1 || req.Update[0].ExpectedVersion != 4 || strings.TrimRight(req.Update[0].Payload, " ") != `{"title":"t"}` {
			t.Errorf("request = %+v", req)
		}
		json.NewEncoder(w).Encode(wire.Tasks{StateVersion: 9, Tasks: []wire.Task{{ID: "a", Version: 5, Payload: task.Seal(testKey, "a", `{"title":"t"}`)}}})
	}))
	defer srv.Close()

	req := wire.WriteRequest{Update: []wire.Update{{ID: "a", ExpectedVersion: 4, Payload: `{"title":"t"}`}}}
	got, err := NewClient(srv.URL).Write(context.Background(), testAcct, req)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Meta.Version != 5 || got[0].Content.Title != "t" {
		t.Fatalf("got %+v", got)
	}
	if req.Update[0].Payload != `{"title":"t"}` {
		t.Errorf("Write sealed the caller's request: %+v", req)
	}
}

func TestErrorStatusMapping(t *testing.T) {
	cases := []struct {
		status int
		body   string
		want   string // expected APIError.Msg
	}{
		{http.StatusBadRequest, `{"error":"empty payload"}`, "empty payload"},
		{http.StatusForbidden, `{"error":"access denied"}`, "access denied"},
		{http.StatusNotFound, `{"error":"not found"}`, "not found"},
		{http.StatusTooManyRequests, `{"error":"rate limited"}`, "rate limited"},
		// A 409 carries NO "error" key, only {"conflicts":[...]}. The decoder must
		// tolerate that and not report an empty message.
		{http.StatusConflict, `{"conflicts":[{"id":"a"}]}`, "version conflict"},
		// A truncated or empty body must not panic or produce "".
		{http.StatusInternalServerError, ``, "server error"},
		{http.StatusBadGateway, `not json at all`, "server error"},
	}
	for _, c := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(c.status)
			w.Write([]byte(c.body))
		}))
		_, err := NewClient(srv.URL).Get(context.Background(), testAcct)
		srv.Close()

		var ae *APIError
		if !errorsAs(err, &ae) {
			t.Errorf("status %d: want *APIError, got %v", c.status, err)
			continue
		}
		if ae.Status != c.status {
			t.Errorf("status %d: APIError.Status = %d", c.status, ae.Status)
		}
		if ae.Msg != c.want {
			t.Errorf("status %d: Msg = %q, want %q", c.status, ae.Msg, c.want)
		}
	}
}

func errorsAs(err error, target **APIError) bool {
	for err != nil {
		if ae, ok := err.(*APIError); ok {
			*target = ae
			return true
		}
		u, ok := err.(interface{ Unwrap() error })
		if !ok {
			return false
		}
		err = u.Unwrap()
	}
	return false
}

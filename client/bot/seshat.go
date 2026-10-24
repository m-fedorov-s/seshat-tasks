package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"

	"seshat/internal/task"
	"seshat/internal/wire"
)

// APIError is a non-2xx response from seshat, carrying the status so callers can
// branch (409 retry policy, 404 "gone", 403 config problem) and the server's own
// message so it can be surfaced verbatim — the project rule is that clients show
// the server's error text.
type APIError struct {
	Status int
	Msg    string
}

func (e *APIError) Error() string { return fmt.Sprintf("seshat %d: %s", e.Status, e.Msg) }

type Client struct {
	base string
	hc   *http.Client
}

func NewClient(baseURL string) *Client {
	return &Client{
		base: baseURL,
		// An explicit timeout: without one a hung server holds a goroutine and the
		// user sees nothing at all.
		hc: &http.Client{Timeout: 15 * time.Second},
	}
}

// maxErrBody caps how much of an error body we read before giving up on it.
const maxErrBody = 8 << 10

// classify turns a non-2xx response into an *APIError. It must tolerate a body
// that is empty, truncated, not JSON, or JSON without an "error" key — a 409
// from this server carries {"conflicts":[...]} and nothing else.
func classify(resp *http.Response) error {
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, maxErrBody))
	var body struct {
		Error string `json:"error"`
	}
	_ = json.Unmarshal(raw, &body)
	msg := body.Error
	if msg == "" {
		switch resp.StatusCode {
		case http.StatusConflict:
			msg = "version conflict"
		default:
			msg = "server error"
		}
	}
	return &APIError{Status: resp.StatusCode, Msg: msg}
}

// do issues one request with the bare Authorization header and decodes a 2xx body
// into out (which may be nil).
func (c *Client) do(ctx context.Context, path, token string, in, out any) error {
	var body io.Reader
	method := http.MethodGet
	if in != nil {
		enc, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(enc)
		method = http.MethodPost
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, body)
	if err != nil {
		return err
	}
	// No "Bearer " prefix: seshat's contract is a bare shared secret.
	req.Header.Set("Authorization", token)
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return classify(resp)
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func (c *Client) Get(ctx context.Context, acct Account) ([]task.Task, error) {
	var out wire.Tasks
	if err := c.do(ctx, "/api/tasks/get", acct.Token, nil, &out); err != nil {
		return nil, err
	}
	return fromWire(out.Tasks)
}

// Write sends one atomic write and returns the created and updated tasks, as stored.
func (c *Client) Write(ctx context.Context, acct Account, req wire.WriteRequest) ([]task.Task, error) {
	var out wire.Tasks
	if err := c.do(ctx, "/api/tasks/write", acct.Token, req, &out); err != nil {
		return nil, err
	}
	return fromWire(out.Tasks)
}

// fromWire decodes each payload on its own, so one bad payload is one unreadable task. The
// envelope is strict: a task without an id, a version or a payload fails the whole response.
func fromWire(ws []wire.Task) ([]task.Task, error) {
	out := make([]task.Task, 0, len(ws))
	for _, w := range ws {
		if w.ID == "" || w.Version == 0 || w.Payload == "" {
			return nil, fmt.Errorf("malformed task %q in the server's response", w.ID)
		}
		out = append(out, task.FromWire(w))
	}
	return out, nil
}

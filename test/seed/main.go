// Command seshat-seed imports tasks into a seshat server through POST /api/tasks/write. It
// reads the body of the old server's GET /api/tasks/get, `{"tasks": [{id, content, meta}, …]}`,
// gives every task a fresh id, rewrites every child_ids entry through the old-to-new map (an
// entry naming no task in the file is kept as it is), moves the timestamps into the payload,
// and seals each payload under the account key given as -key. It validates nothing. A second
// run imports every task again, so a failed import is redone on a new user.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"seshat/internal/task"
	"seshat/internal/wire"
)

// retryDelay/maxRetries bound how long postWrite waits out a 429 before giving up: a
// fixed 150ms backoff, up to 200 attempts (~30s).
const (
	retryDelay = 150 * time.Millisecond
	maxRetries = 200
)

// bodyLimit keeps every request under the server's 1 MiB body cap, with room for the
// `{"create":[…]}` around the creates.
const bodyLimit = 1<<20 - 64

func die(format string, args ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", args...)
	os.Exit(1)
}

// importTasks gives every task a fresh id, rewrites child_ids through the old-to-new map and
// seals each payload under k.
func importTasks(old []task.Task, k task.Key) []wire.Create {
	ids := make(map[string]string, len(old))
	for _, t := range old {
		ids[t.ID] = task.NewID()
	}
	out := make([]wire.Create, 0, len(old))
	for _, t := range old {
		t.ID = ids[t.ID]
		kids := make([]string, len(t.Content.ChildIDs))
		for i, c := range t.Content.ChildIDs {
			if n, ok := ids[c]; ok {
				kids[i] = n
			} else {
				kids[i] = c
			}
		}
		t.Content.ChildIDs = kids
		out = append(out, wire.Create{ID: t.ID, Payload: task.Seal(k, t.ID, task.EncodePayload(t))})
	}
	return out
}

// chunks splits creates into requests whose bodies stay under limit bytes, in order. A
// create over the limit on its own goes alone, and the server refuses it.
func chunks(creates []wire.Create, limit int) [][]wire.Create {
	var out [][]wire.Create
	var cur []wire.Create
	size := 0
	for _, c := range creates {
		b, _ := json.Marshal(c)
		if len(cur) > 0 && size+len(b)+1 > limit {
			out = append(out, cur)
			cur, size = nil, 0
		}
		cur = append(cur, c)
		size += len(b) + 1
	}
	if len(cur) > 0 {
		out = append(out, cur)
	}
	return out
}

// postChunks writes creates chunk by chunk. A failure after earlier chunks were written leaves a
// partial import, which the error says.
func postChunks(client *http.Client, url, token string, creates []wire.Create) error {
	done := 0
	for _, c := range chunks(creates, bodyLimit) {
		if err := postWrite(client, url, token, wire.WriteRequest{Create: c}); err != nil {
			if done > 0 {
				return fmt.Errorf("import: %v: %d of %d tasks were already imported; redo the import on a new user", err, done, len(creates))
			}
			return fmt.Errorf("import: %v", err)
		}
		done += len(c)
	}
	return nil
}

// postWrite posts one write request, retrying the SAME request on a 429 with a fixed
// backoff. Any other non-200 status is returned immediately as an error.
func postWrite(client *http.Client, url, token string, req wire.WriteRequest) error {
	body, err := json.Marshal(req)
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	for attempt := 0; ; attempt++ {
		httpReq, err := http.NewRequest(http.MethodPost, url+"/api/tasks/write", bytes.NewReader(body))
		if err != nil {
			return fmt.Errorf("build request: %w", err)
		}
		httpReq.Header.Set("Authorization", token)
		httpReq.Header.Set("Content-Type", "application/json")

		resp, err := client.Do(httpReq)
		if err != nil {
			return fmt.Errorf("do request: %w", err)
		}
		respBody, _ := io.ReadAll(resp.Body)
		resp.Body.Close()

		if resp.StatusCode == http.StatusTooManyRequests {
			if attempt >= maxRetries {
				return fmt.Errorf("still rate limited after %d attempts: %s", attempt+1, respBody)
			}
			time.Sleep(retryDelay)
			continue
		}
		if resp.StatusCode != http.StatusOK {
			return fmt.Errorf("%d %s", resp.StatusCode, respBody)
		}
		return nil
	}
}

func main() {
	url := flag.String("url", "http://127.0.0.1:8799", "seshat server base URL")
	token := flag.String("token", "", "auth token (sent verbatim in the Authorization header)")
	key := flag.String("key", "", "the account key, 64 hex characters")
	flag.Parse()

	if *token == "" {
		die("-token is required")
	}
	k, err := task.ParseKey(*key)
	if err != nil {
		die("-key: %v", err)
	}
	args := flag.Args()
	if len(args) != 1 {
		die("usage: seshat-seed -url URL -token TOKEN -key KEY FILE.json")
	}
	raw, err := os.ReadFile(args[0])
	if err != nil {
		die("read %s: %v", args[0], err)
	}
	var old struct {
		Tasks []task.Task `json:"tasks"`
	}
	if err := json.Unmarshal(raw, &old); err != nil {
		die("parse %s: %v", args[0], err)
	}

	creates := importTasks(old.Tasks, k)
	client := &http.Client{Timeout: 30 * time.Second}
	if err := postChunks(client, *url, *token, creates); err != nil {
		die("%v", err)
	}
	fmt.Fprintf(os.Stderr, "seeded %d tasks\n", len(creates))
}

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"sync"

	"github.com/oklog/ulid/v2"
	bolt "go.etcd.io/bbolt"

	"seshat/internal/wire"
)

// ErrNotFound is returned when a referenced task id does not exist (HTTP 404).
var ErrNotFound = errors.New("task not found")

// ValidationError reports bad client input (HTTP 400).
type ValidationError struct{ Msg string }

func (e *ValidationError) Error() string { return e.Msg }

// ConflictError reports an optimistic-concurrency failure (HTTP 409), with the stored
// tasks the request conflicted with.
type ConflictError struct{ Conflicts []wire.Task }

func (e *ConflictError) Error() string { return "version conflict" }

// TooLargeError reports a request body over the size limit (HTTP 413).
type TooLargeError struct{}

func (e *TooLargeError) Error() string { return "request body too large" }

// ErrUserDeleted reports a write against a user whose data blob is gone — the
// registry's Delete ran while a request still held this Store. The request fails;
// the user is never resurrected.
var ErrUserDeleted = errors.New("user deleted")

// userBlob is the on-disk value of data[id]. data_format_version is per FILE (it
// lives in the meta bucket), so it is deliberately not a field here.
type userBlob struct {
	StateVersion uint64               `json:"state_version"`
	Tasks        map[string]wire.Task `json:"tasks"`
}

// Store holds one user's tasks. It never reads a payload.
type Store struct {
	mu    sync.RWMutex
	state State
	db    *bolt.DB
	id    UserID
}

// newStore loads one user's blob out of the shared bbolt file. It must never be
// called from inside a bbolt transaction: load opens its own View, and bbolt
// deadlocks on a nested transaction.
func newStore(db *bolt.DB, id UserID) (*Store, error) {
	st := &Store{db: db, id: id}
	if err := st.load(); err != nil {
		return nil, err
	}
	return st, nil
}

// newEmptyStore builds the Store for a user whose blob is known to be the empty
// state — used by Tenants.Create right after writing that blob, so Create has no
// read-back that could fail between "committed to disk" and "registered in
// memory". The result is exactly what newStore+load would produce on a fresh
// {"state_version":0,"tasks":{}} blob.
func newEmptyStore(db *bolt.DB, id UserID) *Store {
	return &Store{db: db, id: id, state: State{
		DataFormatVersion: CurrentDataFormatVersion,
		Tasks:             map[string]wire.Task{},
	}}
}

func (st *Store) load() error {
	var blob userBlob
	err := st.db.View(func(tx *bolt.Tx) error {
		raw := tx.Bucket([]byte(bucketData)).Get(st.id[:])
		if raw == nil {
			return fmt.Errorf("no data for user %s", st.id)
		}
		// Unmarshalled INSIDE the transaction: raw is only valid for its lifetime.
		return json.Unmarshal(raw, &blob)
	})
	if err != nil {
		return err
	}
	if blob.Tasks == nil {
		blob.Tasks = map[string]wire.Task{}
	}
	st.state = State{
		// Hardcoded rather than read back: OpenTenants refused every other version.
		DataFormatVersion: CurrentDataFormatVersion,
		StateVersion:      blob.StateVersion,
		Tasks:             blob.Tasks,
	}
	return nil
}

// saveState persists the candidate state into this user's blob. Callers persist a
// candidate BEFORE committing it to st.state, so a save failure leaves the
// in-memory state untouched (no memory/disk divergence).
func (st *Store) saveState(s State) error {
	b, err := json.Marshal(userBlob{StateVersion: s.StateVersion, Tasks: s.Tasks})
	if err != nil {
		return err
	}
	return st.db.Update(func(tx *bolt.Tx) error {
		data := tx.Bucket([]byte(bucketData))
		if data.Get(st.id[:]) == nil {
			return ErrUserDeleted
		}
		return data.Put(st.id[:], b)
	})
}

// Snapshot returns a copy of the current state, safe to read and serialize.
func (st *Store) Snapshot() State {
	st.mu.RLock()
	defer st.mu.RUnlock()
	return cloneState(st.state)
}

// cloneState copies the task map; a wire.Task holds no pointers, so that is a deep copy.
func cloneState(s State) State {
	return State{DataFormatVersion: s.DataFormatVersion, StateVersion: s.StateVersion, Tasks: maps.Clone(s.Tasks)}
}

// Write applies req whole or not at all, bumping state_version once. It returns the
// created and then the updated tasks, as stored, in request order. The checks run in the
// order of the spec: 400 (checkRequest), then 404, then 409 with every offender.
func (st *Store) Write(req wire.WriteRequest) ([]wire.Task, uint64, error) {
	if err := checkRequest(req); err != nil {
		return nil, 0, err
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	stored := st.state.Tasks

	for _, u := range req.Update {
		if _, ok := stored[u.ID]; !ok {
			return nil, 0, ErrNotFound
		}
	}
	for _, d := range req.Delete {
		if _, ok := stored[d.ID]; !ok {
			return nil, 0, ErrNotFound
		}
	}

	var conflicts []wire.Task
	for _, c := range req.Create {
		if cur, ok := stored[c.ID]; ok {
			conflicts = append(conflicts, cur)
		}
	}
	for _, u := range req.Update {
		if cur := stored[u.ID]; cur.Version != u.ExpectedVersion {
			conflicts = append(conflicts, cur)
		}
	}
	for _, d := range req.Delete {
		if cur := stored[d.ID]; cur.Version != d.ExpectedVersion {
			conflicts = append(conflicts, cur)
		}
	}
	if len(conflicts) > 0 {
		return nil, 0, &ConflictError{Conflicts: conflicts}
	}

	cand := cloneState(st.state)
	out := make([]wire.Task, 0, len(req.Create)+len(req.Update))
	for _, c := range req.Create {
		t := wire.Task{ID: c.ID, Version: 1, Payload: c.Payload}
		cand.Tasks[t.ID] = t
		out = append(out, t)
	}
	for _, u := range req.Update {
		t := wire.Task{ID: u.ID, Version: stored[u.ID].Version + 1, Payload: u.Payload}
		cand.Tasks[t.ID] = t
		out = append(out, t)
	}
	for _, d := range req.Delete {
		delete(cand.Tasks, d.ID)
	}
	cand.StateVersion++
	if err := st.saveState(cand); err != nil {
		return nil, 0, err
	}
	st.state = cand
	return out, cand.StateVersion, nil
}

// checkRequest is every 400 that needs no stored task: nothing to do, an id twice in the
// request, a create id that is not canonical, an empty payload.
func checkRequest(req wire.WriteRequest) error {
	if len(req.Create)+len(req.Update)+len(req.Delete) == 0 {
		return &ValidationError{"empty request"}
	}
	seen := map[string]bool{}
	once := func(id string) error {
		if seen[id] {
			return &ValidationError{fmt.Sprintf("id %q twice in one request", id)}
		}
		seen[id] = true
		return nil
	}
	for _, c := range req.Create {
		if err := once(c.ID); err != nil {
			return err
		}
		if u, err := ulid.ParseStrict(c.ID); err != nil || u.String() != c.ID {
			return &ValidationError{fmt.Sprintf("id %q is not canonical", c.ID)}
		}
		if c.Payload == "" {
			return &ValidationError{fmt.Sprintf("empty payload for %q", c.ID)}
		}
	}
	for _, u := range req.Update {
		if err := once(u.ID); err != nil {
			return err
		}
		if u.Payload == "" {
			return &ValidationError{fmt.Sprintf("empty payload for %q", u.ID)}
		}
	}
	for _, d := range req.Delete {
		if err := once(d.ID); err != nil {
			return err
		}
	}
	return nil
}

package main

import (
	"errors"
	"reflect"
	"strings"
	"testing"

	"github.com/oklog/ulid/v2"
	bolt "go.etcd.io/bbolt"

	"seshat/internal/wire"
)

// putBlob writes data[id] directly, with NO matching users record. loadUsers
// classifies that shape as corruption on reopen, so use it ONLY in tests that
// never reopen the file. Anything that reopens must go through tn.Create().
func putBlob(t *testing.T, tn *Tenants, id UserID, body string) {
	t.Helper()
	if err := tn.db.Update(func(tx *bolt.Tx) error {
		return tx.Bucket([]byte(bucketData)).Put(id[:], []byte(body))
	}); err != nil {
		t.Fatalf("putBlob: %v", err)
	}
}

// newTestStore returns the store of a freshly created user.
func newTestStore(t *testing.T) *Store {
	t.Helper()
	tn := openTestTenants(t)
	_, id, err := tn.Create()
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	return tn.byID[id].store
}

// tid is a canonical task id with n in its last byte.
func tid(n byte) string {
	var u ulid.ULID
	u[15] = n
	return u.String()
}

func creates(ids ...string) wire.WriteRequest {
	var req wire.WriteRequest
	for _, id := range ids {
		req.Create = append(req.Create, wire.Create{ID: id, Payload: "payload of " + id})
	}
	return req
}

func mustWrite(t *testing.T, st *Store, req wire.WriteRequest) ([]wire.Task, uint64) {
	t.Helper()
	tasks, sv, err := st.Write(req)
	if err != nil {
		t.Fatalf("Write(%+v): %v", req, err)
	}
	return tasks, sv
}

func TestNewStoreLoadsEmptyBlob(t *testing.T) {
	st := newTestStore(t)
	snap := st.Snapshot()
	if snap.StateVersion != 0 {
		t.Fatalf("expected fresh state_version 0, got %d", snap.StateVersion)
	}
	if len(snap.Tasks) != 0 {
		t.Fatalf("expected no tasks, got %d", len(snap.Tasks))
	}
	// Pins the constant against cloneState zeroing it; nothing more.
	if snap.DataFormatVersion != CurrentDataFormatVersion {
		t.Fatalf("data_format_version = %d, want %d", snap.DataFormatVersion, CurrentDataFormatVersion)
	}
}

func TestNewStoreRefusesMissingBlob(t *testing.T) {
	tn := openTestTenants(t)
	_, err := newStore(tn.db, UserID{9})
	if err == nil || !strings.Contains(err.Error(), "no data for user") {
		t.Fatalf("newStore: got err %v, want one mentioning \"no data for user\"", err)
	}
}

func TestSaveStateRefusesWhenBlobGone(t *testing.T) {
	st := newTestStore(t)
	mustWrite(t, st, creates(tid(1)))
	before := st.Snapshot()

	// Simulate Delete(id) having run while this store is still referenced.
	if err := st.db.Update(func(tx *bolt.Tx) error {
		return tx.Bucket([]byte(bucketData)).Delete(st.id[:])
	}); err != nil {
		t.Fatalf("deleting blob: %v", err)
	}

	if _, _, err := st.Write(creates(tid(2))); !errors.Is(err, ErrUserDeleted) {
		t.Fatalf("Write after delete: got err %v, want ErrUserDeleted", err)
	}
	if !reflect.DeepEqual(st.Snapshot(), before) {
		t.Fatal("a failed persist must leave the in-memory state untouched")
	}
}

func TestDataFormatVersionSurvivesAWrite(t *testing.T) {
	// Guards the cloneState trap: cloneState rebuilds State field-by-field, so a
	// field it forgets is zeroed on the first mutation.
	st := newTestStore(t)
	mustWrite(t, st, creates(tid(1)))
	if got := st.Snapshot().DataFormatVersion; got != CurrentDataFormatVersion {
		t.Fatalf("in-memory version zeroed by a write: got %d", got)
	}
}

func TestWriteSetsVersionsAndAnswersInRequestOrder(t *testing.T) {
	st := newTestStore(t)
	created, sv := mustWrite(t, st, creates(tid(2), tid(1)))
	if sv != 1 || len(created) != 2 || created[0].ID != tid(2) || created[0].Version != 1 || created[1].Version != 1 {
		t.Fatalf("create: sv %d, tasks %+v", sv, created)
	}

	tasks, sv := mustWrite(t, st, wire.WriteRequest{
		Update: []wire.Update{{ID: tid(1), ExpectedVersion: 1, Payload: "edited"}},
		Create: []wire.Create{{ID: tid(3), Payload: "new"}},
		Delete: []wire.Delete{{ID: tid(2), ExpectedVersion: 1}},
	})
	want := []wire.Task{{ID: tid(3), Version: 1, Payload: "new"}, {ID: tid(1), Version: 2, Payload: "edited"}}
	if sv != 2 || !reflect.DeepEqual(tasks, want) {
		t.Fatalf("got sv %d, tasks %+v; want sv 2, %+v", sv, tasks, want)
	}
	if _, ok := st.Snapshot().Tasks[tid(2)]; ok {
		t.Fatal("the deleted task is still stored")
	}

	tasks, _ = mustWrite(t, st, wire.WriteRequest{Delete: []wire.Delete{{ID: tid(3), ExpectedVersion: 1}}})
	if tasks == nil || len(tasks) != 0 {
		t.Fatalf("a delete-only write answers an empty, non-nil list, got %#v", tasks)
	}
}

func TestWriteRejectsMalformedRequestsWith400(t *testing.T) {
	st := newTestStore(t)
	mustWrite(t, st, creates(tid(1)))
	before := st.Snapshot()
	cases := map[string]wire.WriteRequest{
		"nothing to do":           {},
		"an id twice":             {Create: []wire.Create{{ID: tid(2), Payload: "x"}}, Delete: []wire.Delete{{ID: tid(2)}}},
		"an update twice":         {Update: []wire.Update{{ID: tid(1), ExpectedVersion: 1, Payload: "x"}, {ID: tid(1), ExpectedVersion: 1, Payload: "y"}}},
		"not an id":               creates("x"),
		"a lowercase id":          creates(strings.ToLower(tid(10))),
		"an id over 128 bits":     creates("8" + tid(2)[1:]),
		"an id of 27 characters":  creates(tid(2) + "0"),
		"an empty create payload": {Create: []wire.Create{{ID: tid(2)}}},
		"an empty update payload": {Update: []wire.Update{{ID: tid(1), ExpectedVersion: 1}}},
	}
	for name, req := range cases {
		_, _, err := st.Write(req)
		var ve *ValidationError
		if !errors.As(err, &ve) {
			t.Errorf("%s: got %v, want a *ValidationError", name, err)
		}
	}
	if !reflect.DeepEqual(st.Snapshot(), before) {
		t.Fatal("a refused request changed the state")
	}
}

func TestWriteAnswers404BeforeAnyConflict(t *testing.T) {
	st := newTestStore(t)
	mustWrite(t, st, creates(tid(1)))
	_, _, err := st.Write(wire.WriteRequest{
		Update: []wire.Update{{ID: tid(1), ExpectedVersion: 99, Payload: "stale"}},
		Delete: []wire.Delete{{ID: tid(7), ExpectedVersion: 1}},
	})
	if !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v, want ErrNotFound", err)
	}
}

func TestWriteCollectsEveryConflictAndAppliesNothing(t *testing.T) {
	st := newTestStore(t)
	mustWrite(t, st, creates(tid(1), tid(2), tid(3)))
	before := st.Snapshot()
	_, _, err := st.Write(wire.WriteRequest{
		Create: []wire.Create{{ID: tid(1), Payload: "again"}, {ID: tid(4), Payload: "fine"}},
		Update: []wire.Update{{ID: tid(2), ExpectedVersion: 2, Payload: "stale"}},
		// expected_version absent: it decodes to 0, which no stored task has.
		Delete: []wire.Delete{{ID: tid(3)}},
	})
	var ce *ConflictError
	if !errors.As(err, &ce) {
		t.Fatalf("got %v, want a *ConflictError", err)
	}
	want := []wire.Task{before.Tasks[tid(1)], before.Tasks[tid(2)], before.Tasks[tid(3)]}
	if !reflect.DeepEqual(ce.Conflicts, want) {
		t.Fatalf("conflicts = %+v, want the stored %+v", ce.Conflicts, want)
	}
	if !reflect.DeepEqual(st.Snapshot(), before) {
		t.Fatal("a conflicting request changed the state")
	}
}

package task

import (
	"slices"
	"testing"

	"github.com/oklog/ulid/v2"

	"seshat/internal/wire"
)

func TestNewIDIsCanonicalAndFresh(t *testing.T) {
	seen := map[string]bool{}
	for range 100 {
		id := NewID()
		u, err := ulid.ParseStrict(id)
		if err != nil || u.String() != id {
			t.Fatalf("%q is not a canonical id: %v", id, err)
		}
		if seen[id] {
			t.Fatalf("%q generated twice", id)
		}
		seen[id] = true
	}
}

func TestCreatedStampsTheTimes(t *testing.T) {
	todo := Created(Content{Title: "t", Status: StatusTodo}, 1000)
	if todo.Meta.CreatedAt != 1000 || todo.Meta.UpdatedAt != 1000 || todo.Meta.CompletedAt != nil || todo.ID == "" {
		t.Fatalf("todo: %+v", todo)
	}
	done := Created(Content{Title: "t", Status: StatusDone}, 1000)
	if done.Meta.CompletedAt == nil || *done.Meta.CompletedAt != 1000 {
		t.Fatal("a task created done is completed now")
	}
}

func TestEditedAppliesTheCompletionRule(t *testing.T) {
	earlier := int64(500)
	cases := []struct {
		from, to Status
		at       *int64
		want     *int64
	}{
		{StatusTodo, StatusDone, nil, ptr(1000)},
		{StatusInProgress, StatusCancelled, nil, ptr(1000)},
		{StatusDone, StatusTodo, &earlier, nil},
		{StatusDone, StatusCancelled, &earlier, &earlier},
		{StatusTodo, StatusInProgress, nil, nil},
	}
	for _, c := range cases {
		old := Task{ID: "A", Content: Content{Status: c.from}, Meta: Meta{CreatedAt: 1, UpdatedAt: 2, CompletedAt: c.at, Version: 7}}
		got := Edited(old, Content{Status: c.to}, 1000)
		if got.Meta.UpdatedAt != 1000 || got.Meta.CreatedAt != 1 || got.Meta.Version != 7 || got.ID != "A" {
			t.Errorf("%s -> %s: meta %+v", c.from, c.to, got.Meta)
		}
		if (got.Meta.CompletedAt == nil) != (c.want == nil) || (c.want != nil && *got.Meta.CompletedAt != *c.want) {
			t.Errorf("%s -> %s: completed_at = %v, want %v", c.from, c.to, got.Meta.CompletedAt, c.want)
		}
	}
}

func ptr(v int64) *int64 { return &v }

func TestPlanDeleteRewritesEveryListHoldingTheTarget(t *testing.T) {
	mk := func(id string, version uint64, kids ...string) Task {
		return Task{ID: id, Content: Content{Title: id, Status: StatusTodo, Priority: PriorityNone, ChildIDs: kids},
			Meta: Meta{CreatedAt: 1, UpdatedAt: 1, Version: version}}
	}
	tasks := []Task{mk("P", 2, "X", "Y"), mk("Q", 5, "X"), mk("X", 3, "C"), mk("Y", 1), mk("C", 1)}
	req := PlanDelete(tasks, tasks[2], 1000)

	if !slices.Equal(req.Delete, []wire.Delete{{ID: "X", ExpectedVersion: 3}}) || req.Create != nil {
		t.Fatalf("request = %+v", req)
	}
	if len(req.Update) != 2 {
		t.Fatalf("updates = %+v, want P and Q", req.Update)
	}
	want := map[string][]string{"P": {"Y"}, "Q": {}}
	for _, u := range req.Update {
		got := FromWire(wire.Task{ID: u.ID, Version: u.ExpectedVersion, Payload: u.Payload})
		if !slices.Equal(got.Content.ChildIDs, want[u.ID]) || got.Meta.UpdatedAt != 1000 || got.Content.Title != u.ID {
			t.Errorf("update of %s: %+v", u.ID, got)
		}
	}
	if req.Update[0].ExpectedVersion != 2 || req.Update[1].ExpectedVersion != 5 {
		t.Errorf("expected versions = %d, %d; want 2, 5", req.Update[0].ExpectedVersion, req.Update[1].ExpectedVersion)
	}
	if !slices.Equal(tasks[0].Content.ChildIDs, []string{"X", "Y"}) {
		t.Error("PlanDelete changed its input")
	}
}

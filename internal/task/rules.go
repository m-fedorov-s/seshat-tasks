package task

import (
	"crypto/rand"
	"slices"

	"github.com/oklog/ulid/v2"

	"seshat/internal/wire"
)

// NewID returns a fresh task id: 128 random bits in the 26-character text form of a ULID.
func NewID() string {
	var u ulid.ULID
	rand.Read(u[:]) // never fails: crypto/rand.Read crashes the program instead
	return u.String()
}

// Created returns a new task, under a fresh id, holding c and stamped as created at now.
func Created(c Content, now int64) Task {
	return Task{ID: NewID(), Content: c, Meta: Meta{
		CreatedAt:   now,
		UpdatedAt:   now,
		CompletedAt: completedAt(StatusTodo, nil, c.Status, now),
	}}
}

// Edited returns old holding c, stamped as written at now. Meta.Version stays old's: it
// is the update's expected version.
func Edited(old Task, c Content, now int64) Task {
	t := old
	t.Content = c
	t.Meta.UpdatedAt = now
	t.Meta.CompletedAt = completedAt(old.Content.Status, old.Meta.CompletedAt, c.Status, now)
	return t
}

// completedAt is set when a task closes, cleared when it reopens, and otherwise kept.
func completedAt(from Status, at *int64, to Status, now int64) *int64 {
	switch {
	case !from.Terminal() && to.Terminal():
		return &now
	case from.Terminal() && !to.Terminal():
		return nil
	}
	return at
}

func ToCreate(t Task) wire.Create { return wire.Create{ID: t.ID, Payload: EncodePayload(t)} }

func ToUpdate(t Task) wire.Update {
	return wire.Update{ID: t.ID, ExpectedVersion: t.Meta.Version, Payload: EncodePayload(t)}
}

// PlanDelete is the request that deletes target: the delete, and an update of every other
// task whose child_ids lists target, with it removed. target's children become roots.
func PlanDelete(tasks []Task, target Task, now int64) wire.WriteRequest {
	req := wire.WriteRequest{Delete: []wire.Delete{{ID: target.ID, ExpectedVersion: target.Meta.Version}}}
	for _, t := range tasks {
		if t.ID == target.ID || !slices.Contains(t.Content.ChildIDs, target.ID) {
			continue
		}
		t.Content.ChildIDs = slices.DeleteFunc(slices.Clone(t.Content.ChildIDs),
			func(id string) bool { return id == target.ID })
		t.Meta.UpdatedAt = now
		req.Update = append(req.Update, ToUpdate(t))
	}
	return req
}

// Unreachable is the set of tasks no root reaches. A root is a task in no child_ids list,
// so every member of a cycle is unreachable unless a root reaches the cycle.
func Unreachable(tasks []Task) map[string]bool {
	byID := make(map[string]Task, len(tasks))
	listed := map[string]bool{}
	for _, t := range tasks {
		byID[t.ID] = t
		for _, c := range t.Content.ChildIDs {
			listed[c] = true
		}
	}
	reached := map[string]bool{}
	var walk func(id string)
	walk = func(id string) {
		t, ok := byID[id]
		if !ok || reached[id] {
			return
		}
		reached[id] = true
		for _, c := range t.Content.ChildIDs {
			walk(c)
		}
	}
	for _, t := range tasks {
		if !listed[t.ID] {
			walk(t.ID)
		}
	}
	out := map[string]bool{}
	for _, t := range tasks {
		if !reached[t.ID] {
			out[t.ID] = true
		}
	}
	return out
}

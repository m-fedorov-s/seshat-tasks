// Package task is the client side of the task model (schema/SCHEMA.md): the in-memory
// task, the payload codec, validation, ids, the timestamp rules, PlanDelete and the
// unreachable set.
package task

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"seshat/internal/wire"
)

// Status is the lifecycle state of a task. Wire form: lowercase string.
type Status string

const (
	StatusTodo       Status = "todo"
	StatusInProgress Status = "in_progress"
	StatusDone       Status = "done"
	StatusCancelled  Status = "cancelled"
)

func (s Status) Valid() bool {
	switch s {
	case StatusTodo, StatusInProgress, StatusDone, StatusCancelled:
		return true
	}
	return false
}

func (s Status) Terminal() bool { return s == StatusDone || s == StatusCancelled }

// Priority is a bounded priority. Wire form: lowercase string.
type Priority string

const (
	PriorityNone   Priority = "none"
	PriorityLow    Priority = "low"
	PriorityMedium Priority = "medium"
	PriorityHigh   Priority = "high"
)

func (p Priority) Valid() bool {
	switch p {
	case PriorityNone, PriorityLow, PriorityMedium, PriorityHigh:
		return true
	}
	return false
}

// Content is the user-editable part of a task. The whole block is replaced on update.
type Content struct {
	Title       string   `json:"title"`
	Description string   `json:"description"`
	Status      Status   `json:"status"`
	Priority    Priority `json:"priority"`
	ChildIDs    []string `json:"child_ids"`
	Tags        []string `json:"tags"`
	DueAt       *int64   `json:"due_at"`
	ScheduledAt *int64   `json:"scheduled_at"`
}

// Meta is the task's version, from the envelope, and its timestamps, from the payload.
type Meta struct {
	CreatedAt   int64  `json:"created_at"`
	UpdatedAt   int64  `json:"updated_at"`
	CompletedAt *int64 `json:"completed_at"`
	Version     uint64 `json:"version"`
}

type Task struct {
	ID      string  `json:"id"`
	Content Content `json:"content"`
	Meta    Meta    `json:"meta"`
	// Unreadable is set when the payload did not decode. Such a task can be deleted,
	// never updated.
	Unreadable bool `json:"-"`
}

// AddRequest is the body of POST /api/tasks/add.
type AddRequest struct {
	Content  Content `json:"content"`
	ParentID *string `json:"parent_id"`
	Position *int    `json:"position"`
}

// UpdateOp is one element of the "updates" array in POST /api/tasks/update.
// Content replaces the task's content wholesale; ExpectedVersion is the
// optimistic-concurrency guard checked against meta.version.
type UpdateOp struct {
	ID              string  `json:"id"`
	Content         Content `json:"content"`
	ExpectedVersion uint64  `json:"expected_version"`
}

// payload is what a task's payload holds: Content's fields and the three timestamps, flat.
type payload struct {
	Content
	CreatedAt   int64  `json:"created_at"`
	UpdatedAt   int64  `json:"updated_at"`
	CompletedAt *int64 `json:"completed_at"`
}

// FromWire decodes w's payload by the reading rules of schema/SCHEMA.md. A payload that
// is not a JSON object, or holds a known key with the wrong type, gives an Unreadable
// task with default content.
func FromWire(w wire.Task) Task {
	t := Task{ID: w.ID, Meta: Meta{Version: w.Version}}
	// Decoded through a pointer so that the payload `null` stays nil and is refused.
	var p *payload
	if err := json.Unmarshal([]byte(w.Payload), &p); err != nil || p == nil {
		t.Unreadable = true
		p = &payload{}
	}
	if !p.Status.Valid() {
		p.Status = StatusTodo
	}
	if !p.Priority.Valid() {
		p.Priority = PriorityNone
	}
	t.Content = p.Content
	t.Meta.CreatedAt, t.Meta.UpdatedAt, t.Meta.CompletedAt = p.CreatedAt, p.UpdatedAt, p.CompletedAt
	return t
}

// EncodePayload is t's content and timestamps as a payload. Arrays are never null.
func EncodePayload(t Task) string {
	c := t.Content
	if c.ChildIDs == nil {
		c.ChildIDs = []string{}
	}
	if c.Tags == nil {
		c.Tags = []string{}
	}
	b, _ := json.Marshal(payload{c, t.Meta.CreatedAt, t.Meta.UpdatedAt, t.Meta.CompletedAt}) // cannot fail for these types
	return string(b)
}

// Blank reports whether s holds nothing but space, tab, CR and LF.
func Blank(s string) bool { return strings.Trim(s, " \t\r\n") == "" }

// Validate is the check a client runs on every task whose user fields a request sets.
func Validate(c Content) error {
	switch {
	case Blank(c.Title):
		return errors.New("a task needs a title")
	case !c.Status.Valid():
		return fmt.Errorf("unknown status %q", c.Status)
	case !c.Priority.Valid():
		return fmt.Errorf("unknown priority %q", c.Priority)
	}
	return nil
}

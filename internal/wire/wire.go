// Package wire is a task as the server stores and serves it, and the bodies of the task
// endpoints. The payload is opaque here: the server never parses it.
package wire

// Task is one task on the wire and on disk.
type Task struct {
	ID      string `json:"id"`
	Version uint64 `json:"version"`
	Payload string `json:"payload"`
}

// WriteRequest is the body of POST /api/tasks/write. It applies whole or not at all.
type WriteRequest struct {
	Create []Create `json:"create,omitempty"`
	Update []Update `json:"update,omitempty"`
	Delete []Delete `json:"delete,omitempty"`
}

type Create struct {
	ID      string `json:"id"`
	Payload string `json:"payload"`
}

type Update struct {
	ID              string `json:"id"`
	ExpectedVersion uint64 `json:"expected_version"`
	Payload         string `json:"payload"`
}

type Delete struct {
	ID              string `json:"id"`
	ExpectedVersion uint64 `json:"expected_version"`
}

// Tasks is the 200 body of get and of write.
type Tasks struct {
	StateVersion uint64 `json:"state_version"`
	Tasks        []Task `json:"tasks"`
}

// Conflicts is the 409 body of write: the stored tasks the request conflicted with.
type Conflicts struct {
	Conflicts []Task `json:"conflicts"`
}

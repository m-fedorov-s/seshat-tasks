package task

import (
	"reflect"
	"strings"
	"testing"

	"seshat/internal/wire"
)

func TestStatusValid(t *testing.T) {
	valid := []Status{StatusTodo, StatusInProgress, StatusDone, StatusCancelled}
	for _, s := range valid {
		if !s.Valid() {
			t.Errorf("expected %q valid", s)
		}
	}
	if Status("bogus").Valid() {
		t.Error("expected bogus status invalid")
	}
}

func TestPriorityValid(t *testing.T) {
	for _, p := range []Priority{PriorityNone, PriorityLow, PriorityMedium, PriorityHigh} {
		if !p.Valid() {
			t.Errorf("expected %q valid", p)
		}
	}
	if Priority("bogus").Valid() {
		t.Error("expected bogus priority invalid")
	}
}

func TestPayloadRoundTrip(t *testing.T) {
	due, done := int64(1718200000), int64(1718150000)
	in := Task{ID: "A", Content: Content{
		Title: "Prepare <omelet>", Description: "d", Status: StatusDone, Priority: PriorityHigh,
		ChildIDs: []string{"B"}, Tags: []string{"cooking"}, DueAt: &due,
	}, Meta: Meta{CreatedAt: 1718100000, UpdatedAt: 1718150000, CompletedAt: &done, Version: 3}}
	out := FromWire(wire.Task{ID: "A", Version: 3, Payload: EncodePayload(in)})
	if !reflect.DeepEqual(out, in) {
		t.Fatalf("round trip:\n got %+v\nwant %+v", out, in)
	}
}

func TestEncodePayloadWritesArraysNotNull(t *testing.T) {
	p := EncodePayload(Task{Content: Content{Title: "t", Status: StatusTodo, Priority: PriorityNone}})
	if !strings.HasPrefix(p, "{") || !strings.Contains(p, `"child_ids":[]`) || !strings.Contains(p, `"tags":[]`) {
		t.Fatalf("payload = %s", p)
	}
}

// encoding/json leaves a nil pointer for `null`; Zig refuses it like any non-object.
func TestFromWireRefusesANonObject(t *testing.T) {
	for _, p := range []string{"null", "[]", `"title"`, "1"} {
		if !FromWire(wire.Task{ID: "A", Version: 1, Payload: p}).Unreadable {
			t.Errorf("payload %s read as readable", p)
		}
	}
}

func TestValidate(t *testing.T) {
	ok := Content{Title: "t", Status: StatusTodo, Priority: PriorityNone}
	if err := Validate(ok); err != nil {
		t.Fatal(err)
	}
	for _, c := range []Content{
		{Title: " \t\r\n", Status: StatusTodo, Priority: PriorityNone},
		{Title: "t", Status: "snoozed", Priority: PriorityNone},
		{Title: "t", Status: StatusTodo, Priority: "critical"},
	} {
		if Validate(c) == nil {
			t.Errorf("Validate(%+v) = nil", c)
		}
	}
}

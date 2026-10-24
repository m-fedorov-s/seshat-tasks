package task

import (
	"encoding/hex"
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/santhosh-tekuri/jsonschema/v5"

	"seshat/internal/wire"
)

const schemaDir = "../../schema"

func readFixture(t *testing.T, path ...string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(append([]string{schemaDir, "fixtures"}, path...)...))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func payloadFixture(t *testing.T, name string) Task {
	t.Helper()
	return FromWire(wire.Task{ID: "X", Version: 1, Payload: string(readFixture(t, "payload", name))})
}

// The Zig half (client/zig/src/schema_test.zig) holds the same table.
func TestSchemaPayloadFixtures(t *testing.T) {
	cases := []struct {
		name           string
		unreadable     bool
		title          string
		status         Status
		priority       Priority
		children, tags int
		createdAt      int64
		valid          bool
	}{
		{"minimal.json", false, "a task", StatusTodo, PriorityNone, 0, 0, 1718100000, true},
		{"full.json", false, "Prepare omelet", StatusInProgress, PriorityHigh, 2, 2, 1718100000, true},
		{"forest.json", false, "root with subtree", StatusTodo, PriorityMedium, 2, 0, 1718100000, true},
		{"optional-absent.json", false, "sparse", StatusTodo, PriorityLow, 0, 0, 1718100000, true},
		{"unicode.json", false, "café ☕ — réveil", StatusTodo, PriorityNone, 0, 2, 1718100000, true},
		{"unknown-enum.json", false, "from the future", StatusTodo, PriorityNone, 0, 0, 1718100000, true},
		{"unknown-fields.json", false, "future", StatusTodo, PriorityNone, 0, 0, 1718100000, true},
		{"null-arrays.json", false, "null arrays", StatusTodo, PriorityNone, 0, 0, 1718100000, true},
		{"null-scalars.json", false, "", StatusTodo, PriorityNone, 0, 0, 0, false},
		{"missing-fields.json", false, "only a title", StatusTodo, PriorityNone, 0, 0, 0, true},
		{"duplicate-key.json", false, "second", StatusTodo, PriorityNone, 0, 0, 0, true},
		{"blank-title.json", false, " \t\r\n", StatusTodo, PriorityNone, 0, 0, 0, false},
		{"vt-title.json", false, "\v", StatusTodo, PriorityNone, 0, 0, 0, true},
		{"wrong-type.json", true, "", StatusTodo, PriorityNone, 0, 0, 0, false},
		{"not-json.json", true, "", StatusTodo, PriorityNone, 0, 0, 0, false},
	}
	for _, c := range cases {
		got := payloadFixture(t, c.name)
		if got.Unreadable != c.unreadable || got.Content.Title != c.title ||
			got.Content.Status != c.status || got.Content.Priority != c.priority ||
			len(got.Content.ChildIDs) != c.children || len(got.Content.Tags) != c.tags ||
			got.Meta.CreatedAt != c.createdAt {
			t.Errorf("%s decoded as %+v", c.name, got)
		}
		if valid := Validate(got.Content) == nil; valid != c.valid {
			t.Errorf("%s: valid = %v, want %v", c.name, valid, c.valid)
		}
	}
}

func compileSchema(t *testing.T, fragment string) *jsonschema.Schema {
	t.Helper()
	sch, err := jsonschema.NewCompiler().Compile(filepath.Join(schemaDir, "task.schema.json") + fragment)
	if err != nil {
		t.Fatal(err)
	}
	return sch
}

// The payloads a client could have written match the schema's payload.
func TestSchemaPayloadFixturesValidate(t *testing.T) {
	sch := compileSchema(t, "#/$defs/payload")
	for _, name := range []string{"minimal.json", "full.json", "forest.json", "optional-absent.json", "unicode.json", "unknown-fields.json"} {
		var v any
		if err := json.Unmarshal(readFixture(t, "payload", name), &v); err != nil {
			t.Fatal(err)
		}
		if err := sch.Validate(v); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestSchemaWireTask(t *testing.T) {
	id := NewID()
	v := map[string]any{"id": id, "version": 1, "payload": Seal(Key{}, id, string(readFixture(t, "payload", "minimal.json")))}
	if err := compileSchema(t, "").Validate(v); err != nil {
		t.Fatal(err)
	}
}

// The Zig half (client/zig/src/schema_test.zig) reads the same file.
func TestSchemaSealed(t *testing.T) {
	var f struct {
		Key    string
		Sealed []struct {
			ID, Nonce, Plaintext, Title, Payload string
			PaddedLength                         int `json:"padded_length"`
		}
		Refused []struct{ ID, Payload, Outcome string }
	}
	if err := json.Unmarshal(readFixture(t, "sealed.json"), &f); err != nil {
		t.Fatal(err)
	}
	k, err := ParseKey(f.Key)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range f.Sealed {
		var nonce [24]byte
		if _, err := hex.Decode(nonce[:], []byte(c.Nonce)); err != nil {
			t.Fatal(err)
		}
		if got := seal(k, nonce, c.ID, c.Plaintext); got != c.Payload {
			t.Errorf("%s: seal = %s", c.ID, got)
		}
		opened, err := Open(k, c.ID, c.Payload)
		if err != nil || opened != c.Plaintext+strings.Repeat(" ", c.PaddedLength-len(c.Plaintext)) {
			t.Errorf("%s: Open = %q, %v", c.ID, opened, err)
		}
		if got := FromWire(wire.Task{ID: c.ID, Version: 1, Payload: opened}); got.Unreadable || got.Content.Title != c.Title {
			t.Errorf("%s: the opened payload decoded as %+v", c.ID, got)
		}
	}
	outcomes := map[string]error{"not_ciphertext": ErrNotCiphertext, "does_not_decrypt": ErrDoesNotDecrypt}
	for i, c := range f.Refused {
		if _, err := Open(k, c.ID, c.Payload); err == nil || err != outcomes[c.Outcome] {
			t.Errorf("refused case %d: Open = %v, want %s", i, err, c.Outcome)
		}
	}
}

// Go reports only the unreachable set; the Zig half checks every kind.
func TestSchemaForestFixtures(t *testing.T) {
	entries, err := os.ReadDir(filepath.Join(schemaDir, "fixtures", "forest"))
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		var f struct {
			Children   map[string][]string `json:"children"`
			Violations []struct {
				Kind string   `json:"kind"`
				IDs  []string `json:"ids"`
			} `json:"violations"`
		}
		if err := json.Unmarshal(readFixture(t, "forest", e.Name()), &f); err != nil {
			t.Fatal(err)
		}
		var tasks []Task
		for id, kids := range f.Children {
			tasks = append(tasks, Task{ID: id, Content: Content{Title: id, ChildIDs: kids}})
		}
		want := map[string]bool{}
		for _, v := range f.Violations {
			if v.Kind == "unreachable" {
				want[v.IDs[0]] = true
			}
		}
		if got := Unreachable(tasks); !maps.Equal(got, want) {
			t.Errorf("%s: unreachable = %v, want %v", e.Name(), got, want)
		}
	}
}

package main

import (
	"go/parser"
	"go/token"
	"path/filepath"
	"testing"
)

// D4: the server stores payloads it never reads, so no file here, test files included,
// may import the client side of the task model.
func TestServerDoesNotImportTheTaskModel(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range files {
		f, err := parser.ParseFile(token.NewFileSet(), name, nil, parser.ImportsOnly)
		if err != nil {
			t.Fatal(err)
		}
		for _, imp := range f.Imports {
			if imp.Path.Value == `"seshat/internal/task"` {
				t.Errorf("%s imports seshat/internal/task", name)
			}
		}
	}
}

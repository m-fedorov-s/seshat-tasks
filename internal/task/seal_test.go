package task

import (
	"strings"
	"testing"
)

var testKey = Key{1, 2, 3}

// The padding, the malformed forms and the id binding are TestSchemaSealed's vectors.
func TestOpenRefusesAnotherKey(t *testing.T) {
	if _, err := Open(Key{9}, "ID", Seal(testKey, "ID", "{}")); err != ErrDoesNotDecrypt {
		t.Fatalf("Open under another key = %v", err)
	}
}

func TestTwoSealsOfOnePayloadDiffer(t *testing.T) {
	if Seal(testKey, "ID", "{}") == Seal(testKey, "ID", "{}") {
		t.Fatal("two seals are equal: the nonce repeats")
	}
}

func TestParseKey(t *testing.T) {
	lower := strings.Repeat("0a", 32)
	for _, s := range []string{lower[:63], lower + "0", lower[:63] + "z"} {
		if _, err := ParseKey(s); err == nil || strings.Contains(err.Error(), s) {
			t.Errorf("ParseKey(%s) = %v", s, err)
		}
	}
}

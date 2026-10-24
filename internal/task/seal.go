package task

import (
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"strings"

	"golang.org/x/crypto/chacha20poly1305"
)

// Key is an account's payload key (schema/SCHEMA.md → Encryption).
type Key [32]byte

var (
	ErrNotCiphertext  = errors.New("not seshat ciphertext")
	ErrDoesNotDecrypt = errors.New("does not decrypt with this key")
)

const sealedTag = "e1:"

// ParseKey reads a key written as 64 hex characters, in either case. Its error never
// echoes s: test/seed prints it.
func ParseKey(s string) (Key, error) {
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != len(Key{}) {
		return Key{}, errors.New("a key is 64 hex characters")
	}
	return Key(b), nil
}

// Seal pads payload with spaces to a multiple of 256 bytes and seals it under k for the
// task id, with a fresh random nonce.
func Seal(k Key, id, payload string) string {
	var nonce [chacha20poly1305.NonceSizeX]byte
	rand.Read(nonce[:]) // never returns an error
	return seal(k, nonce, id, payload)
}

func seal(k Key, nonce [chacha20poly1305.NonceSizeX]byte, id, payload string) string {
	padded := payload + strings.Repeat(" ", (256-len(payload)%256)%256)
	return sealedTag + base64.StdEncoding.EncodeToString(aead(k).Seal(nonce[:], nonce[:], []byte(padded), []byte(id)))
}

// Open returns the padded plaintext of a payload sealed under k for the task id.
func Open(k Key, id, payload string) (string, error) {
	text, ok := strings.CutPrefix(payload, sealedTag)
	if !ok {
		return "", ErrNotCiphertext
	}
	b, err := base64.StdEncoding.DecodeString(text)
	// The decoder skips line breaks and accepts non-zero padding bits; only the canonical
	// form encodes back to the same text.
	if err != nil || base64.StdEncoding.EncodeToString(b) != text || len(b) < chacha20poly1305.NonceSizeX+chacha20poly1305.Overhead {
		return "", ErrNotCiphertext
	}
	p, err := aead(k).Open(nil, b[:chacha20poly1305.NonceSizeX], b[chacha20poly1305.NonceSizeX:], []byte(id))
	if err != nil {
		return "", ErrDoesNotDecrypt
	}
	return string(p), nil
}

func aead(k Key) cipher.AEAD {
	a, err := chacha20poly1305.NewX(k[:])
	if err != nil {
		panic(err) // a 32-byte key fails only under GODEBUG=fips140=only
	}
	return a
}

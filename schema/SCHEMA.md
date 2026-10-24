# seshat task schema (contract)

A task as the server stores and serves it, and the payload inside it, shared by the server,
the Go clients and the Zig client. The machine-checkable version is `task.schema.json`;
`fixtures/payload/` pins how clients read payloads, `fixtures/forest/` what `seshat check`
reports and `fixtures/sealed.json` the sealed form. This file is the prose.

## Task

`{"id": "…", "version": 3, "payload": "…"}`

- `id`: 128 random bits chosen by the client, as 26 uppercase Crockford base32 characters
  (the text form of a ULID, so the first character is 0–7). It encodes nothing, never
  changes, and is never reused: every new task gets fresh bits. The server accepts a create
  only if the id is canonical.
- `version`: set by the server, 1 on create and +1 on every update. It is the
  `expected_version` a write names.
- `payload`: a non-empty string of valid UTF-8, which clients write sealed (Encryption). The
  server never parses it and returns the same string.

## Payload

The plaintext a client seals: a JSON object, written with no leading whitespace and no
duplicate keys:

| field | type | read as, when absent or `null` | written by |
|---|---|---|---|
| `title` | string | `""` | the user; must be non-blank on write |
| `description` | string | `""` | the user |
| `status` | `todo` \| `in_progress` \| `done` \| `cancelled` | `todo` | the user |
| `priority` | `none` \| `low` \| `medium` \| `high` | `none` | the user |
| `child_ids` | ordered string[] | `[]` | clients, on tree edits |
| `tags` | string[] | `[]` | the user |
| `due_at`, `scheduled_at` | int (unix s) \| null | `null` | the user |
| `created_at` | int (unix s) | `0` | the client that creates the task |
| `updated_at` | int (unix s) | `0` | every client that writes the task |
| `completed_at` | int (unix s) \| null | `null` | the client that changes `status` |

A title is blank if it is empty or holds only space, tab, CR and LF (a vertical tab is not
blank).

## Encryption

Every client of an account holds its key: 32 bytes, written as 64 hex characters in either
case. The server never sees it.

- **Form:** `"e1:"` followed by the base64 of nonce ‖ ciphertext ‖ tag, under
  XChaCha20-Poly1305 (a 24-byte nonce, a 16-byte tag). base64 is the standard alphabet with
  `=` padding (RFC 4648 §4), canonical only: no line breaks, and zero padding bits.
- **Padding:** before sealing, ASCII spaces extend the plaintext to the next multiple of 256
  bytes; a plaintext already a multiple of 256 gets none. Opening returns it padded.
- **Associated data:** the task's id, as its 26 ASCII bytes.
- **Nonce:** 24 fresh bytes from the operating system for every seal. Every write seals
  again, a task that a delete rewrites only for `child_ids` included.
- `e1:` is outside the AEAD: a later format under the same key binds its tag into the
  associated data.

Opening a payload under a key and an id has three outcomes:

| the payload | outcome |
|---|---|
| does not start with `e1:`, is not canonical base64 after it, or decodes to fewer than 40 bytes | not ciphertext |
| fails authentication: another key, another task's payload, or changed bytes | does not decrypt |
| anything else | the padded plaintext |

**The stop.** A full fetch that returns at least one task, none of which opens, fails, and
the client writes nothing. A task opens if it is readable or decrypts but is not a task. An
empty account passes.

## Reading

A fetch fails unless every task has an id, a `version` ≥ 1 and a non-empty payload. Each
payload is then opened on its own, and the padded plaintext decoded; JSON whitespace after
the object is ignored, which the padding relies on:

| the payload | it reads as |
|---|---|
| is not ciphertext | an unreadable task, `not_ciphertext` |
| does not decrypt | an unreadable task, `does_not_decrypt` |
| opens to no JSON object, or to a known key with the wrong JSON type | an unreadable task, `not_a_task` |
| has an absent key, or `null` on any key | the default above |
| has a key twice | the last value |
| has an unknown key | ignored; the next write drops it |
| has an unknown `status` or `priority` | `todo` or `none` |
| has a blank title | a readable task, shown with a placeholder title |

A plaintext payload is never read as a task: a server could plant one. An unreadable task is
listed as a placeholder, ranked after every other task. It can be deleted, never updated.
Integers written as floats, keys that differ only in case, lone UTF-16 surrogates, a plaintext
that is not valid UTF-8 (Zig refuses it, Go replaces the bad bytes with U+FFFD), a key
repeated with `null` as the later value (`{"title":"x","title":null}`) and a `null` element
inside `child_ids` or `tags` are out of contract: clients never write them, and Go and Zig
read them differently.

## Writing

Before a request, a client validates each task whose user fields the request sets: the
title is not blank, and `status` and `priority` are known. A task that a delete rewrites only
for `child_ids` and `updated_at` is sent as it was read. Arrays are written as `[]`, never
`null`.

A create sets `created_at` and `updated_at` to now; every task a request writes gets
`updated_at` = now. `completed_at` is set to now when `status` goes from `todo` or
`in_progress` to `done` or `cancelled`, cleared on the way back, and otherwise kept; a create
counts as a move from `todo`.

Deleting a task updates, in the same request, every task whose `child_ids` lists it; its
children become roots.

## Forest

A root is a task in no `child_ids` list. A task is unreachable if no root reaches it, as
every member of a cycle is unless a root reaches the cycle. `seshat check` reports:

| problem | ids | meaning |
|---|---|---|
| `dangling` | [parent, child] | a `child_ids` entry names no task; once per list holding it |
| `duplicate` | [parent, child] | an id appears twice in one list |
| `multi_parent` | [child] | a task appears in two or more lists |
| `unreachable` | [task] | no root reaches the task |
| `unreadable` | [task] | the payload did not open or decode |
| `blank_title` | [task] | the title is blank |

## Version numbers

- `version`, per task: the optimistic-concurrency token.
- `state_version`, per user: the ETag of `GET /api/tasks/get`, +1 on every write request.
- `format_version`, per data file: the on-disk format generation. The server refuses a file
  of any other generation.

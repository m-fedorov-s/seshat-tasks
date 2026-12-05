# seshat

A personal task manager. A small Go server owns the data; a Zig client reads and edits it, from
the command line or a full-screen TUI.

Tasks form a **forest** — any task can have subtasks — and the client's job is to make sure
nothing important is buried in it.

```
▾ ▸ ○ Ship the release                                    (+4 · ⚠2)      #7f3a
    ├─ ● Cut the changelog                    ⚠ 2 days overdue          #b104
    └─ ○ Tag and push                                 due in 3 days     #22e9
  ○ Renew the domain                                       overdue      #c8d1
```

## Why it looks like this

The ledger ranks by **subtree urgency**, not a task's own. A calm-looking parent holding an
overdue high-priority child outranks a mildly urgent leaf, and **auto-expands** so the child is
on screen without a keypress. Parents whose children need nothing stay folded behind a `(+n · ⚠m)`
badge. Nothing is ever silently hidden: tasks unreachable from any root — a cycle, say — are
surfaced under their own header rather than vanishing.

Editing is **navigation, not hotkeys**. `⏎` descends: list → field → editor. `Esc` climbs back.
You pick a status from a list instead of remembering which key sets it.

## Quick start

> **Running a server for real?** Use Docker: [`docker/README.md`](docker/README.md) goes from
> one `compose.yaml` to a first user in a handful of commands, with the admin token in a secret
> file and the port on loopback behind your reverse proxy. The steps below build and run the
> binaries directly, which is what you want for development or a quick look.

**1. Build both halves.**

```sh
cd server && go build -o seshat . && cd ..
cd client/zig && zig build && cd ../..     # needs Zig 0.17
```

`make install` builds the client in `ReleaseSafe` mode and installs it to `~/.local/bin` (set
`SESHAT_INSTALL_DIR` to an absolute path for another directory); step 4 expects it on your
`PATH`.

**2. Configure the server** — a YAML file, environment variables, or both. Every key is
optional, and so is the file itself at its default path (`config.yaml` in the working directory;
`-config <path>` names another, and that one must exist):

```yaml
admin_token_file: /etc/seshat/admin_token   # the recommended way to hold the admin token
bind: 127.0.0.1                             # default; only change if you know you want to
port: 8799                                  # default
data_file: /var/lib/seshat/seshat.db        # default seshat.db; the directory must exist
rate_limit: 10                              # requests per second per user; default 10
```

Generate the token once and keep it out of the config file. The token file must belong to the
user the server runs as; the `umask` creates it at mode `600`:

```sh
sh -c 'umask 077; openssl rand -hex 32 > /etc/seshat/admin_token'
```

An inline `admin_token: <at least 32 characters>` still works, but not both keys at once. Keep
such a file at mode `600` (the server warns otherwise) and out of git (`config.yaml` is
gitignored). `~` is not expanded in any path. Relative paths resolve against the server's
working directory, not the config file's; use absolute paths in anything deployed.

Each key has an environment variable that overrides it, so a container needs no config file:

| Variable | Overrides |
| --- | --- |
| `SESHAT_BIND` | `bind` |
| `SESHAT_PORT` | `port` |
| `SESHAT_DATA_FILE` | `data_file` |
| `SESHAT_RATE_LIMIT` | `rate_limit` |
| `SESHAT_ADMIN_TOKEN_FILE` | `admin_token_file` |
| `SESHAT_ADMIN_TOKEN` | `admin_token` — works, with a warning: `docker inspect` and `/proc` can read the environment |

Precedence is environment > file > default, per key, and an empty variable counts as unset.
Either token variable replaces both token keys, whatever the file holds; if both variables are
set, the file form wins. The startup log lists every effective value with where it came from —
`config port=8799 (config.yaml)`,
`admin token from SESHAT_ADMIN_TOKEN_FILE (/run/secrets/admin_token)` — so a forgotten
`export` is one `grep` away, even on a start the server then refuses. The token the server uses
is never logged; a startup error for a config that does not parse, or for a value in the wrong
place, may quote part of what you typed.

**3. Configure the client** (`~/.config/seshat/config.json`, or point `SESHAT_CONFIG` at one):

```json
{
  "url": "http://localhost:8799",
  "secret": "<the token you were given>",
  "key": "<your account's key: 64 hex characters>",
  "utc_offset": "+02:00",
  "timeout_ms": 10000
}
```

`secret` is the per-user token — you'll get one from the admin API once the server is running
— see just below step 4; the field name is unchanged, its meaning is now per user.

`key` encrypts your tasks (see [Encryption](#encryption)). Make it once per account with
`openssl rand -hex 32` and copy it to every machine like `secret`: a machine with another key
cannot read the tasks. A key belongs to one account; never reuse it for another. The client
never writes this file, so keep it private: `chmod 600 ~/.config/seshat/config.json`. **Lose
the key on every machine and the tasks are gone; the server cannot help.**

`utc_offset` is applied when **parsing and rendering** dates only — everything is stored in UTC.
It defaults to `+00:00`, and a malformed value is a startup error rather than a silent fallback.

`timeout_ms` is a wall-clock deadline on every request (default 10000). Set it to `0` to disable
the deadline entirely — a very slow link, or a debugging session. A request that hits the
deadline may still have been applied by the server — check with `seshat show` before re-running
a mutation.

**4. Run it.**

```sh
./server/seshat &
seshat add "Try seshat" --priority high --due +2d
seshat tui
```

With the server running, create a user:

> **Users and the admin API.** The server knows a user as a token; there are no usernames.
> Create one:
> ```sh
> printf 'Authorization: %s\n' "$(cat /etc/seshat/admin_token)" |
>   curl -sS -X POST -H @- http://127.0.0.1:8799/api/admin/users/add
> ```
> Hand the returned `token` to the user (it goes into their client config as `secret`) and
> forget it — the server stores only a hash, and **a lost token is lost data**: there is no
> recovery and no rotation; deleting a user (`/api/admin/users/delete` with `{"id": …}`)
> deletes their tasks. `/api/admin/users/list` shows ids. The admin token can create and
> delete users, nothing else — but deleting is destructive, so **deny `/api/admin/` at your
> reverse proxy** unless you want remote administration (the server matches the request path
> exactly as sent, without decoding, so a rule on the raw target is sufficient), and treat the
> token like a root password.

`./server/seshat -version` prints `seshat-server <tag>` on a release build and
`seshat-server dev (<git revision>)` on a local one, and exits without reading any config.

To poke at it without touching real data, `make dev-server` and `make dev-seed` spin up a
throwaway server on port 8799 with a realistic dataset — see [`dev/README.md`](dev/README.md).

## The TUI

`seshat tui` takes `--sort`, `--filter` and `--open`, parsed exactly as `show` does.

| Mode | Keys |
| --- | --- |
| list | `j`/`k` move · `l`/`h` expand/collapse · `Ctrl-D`/`Ctrl-U` page · `g`/`G` first/last · `Space` cycle status · `a` add · `x` delete · `/` filter · `Tab` detail pane · `R` refresh · `⏎` descend · `q` quit |
| field | `↑`/`↓` pick a field · `⏎` edit · `Esc` back to the list |
| editing | `⏎` save · `Esc` cancel · arrows choose in a picker |
| prompts | `⏎` apply · `Esc` cancel · normal line editing |

Arrow keys work everywhere the letter keys do. The footer always shows the keys for where you are.

Four editors sit behind `⏎`: a line editor for the title, a picker for status and priority, a
date editor (`2026-08-14`, `+3d`, `+2w`, `none`), and **`$EDITOR`** for the description — the TUI
suspends, hands over the terminal, and takes the result back. `$VISUAL` then `$EDITOR` then the
first of `vi`/`vim`/`nvim`/`nano` actually on your `PATH`. Quitting without saving cancels.

Edits commit **one field at a time** with optimistic concurrency, and nothing is shown until the
server confirms it. If a write fails or conflicts, your text stays in the editor — a dropped
connection never costs a retype. Refresh is manual (`R`); there is no polling yet.

## The CLI

```sh
seshat show                          # the forest, urgency-ranked
seshat show --open --sort due        # only todo/in_progress
seshat show --filter tag:work --filter overdue     # repeatable, AND-combined
seshat show --detailed               # git-log-style blocks
seshat show --json                   # machine-readable
seshat show --limit 5                # at most 5 task rows, then "… and N more"
seshat show --open --flat --limit 5  # …and at most 6 LINES: the prompt-block spelling

seshat add "Write the docs" --priority high --due 2026-08-14 --tags work,writing
seshat update a1b2 --status in_progress --dry-run
seshat done a1b2
seshat delete a1b2
seshat check                         # report broken tasks and structure

seshat completions fish > ~/.config/fish/completions/seshat.fish
seshat init fish > ~/.config/fish/conf.d/seshat.fish
```

Every command that takes an id accepts a **tail** of it, or the `#handle` shown in the output —
whatever is unambiguous. Filters match **subtrees**: `--filter tag:ops` keeps a root whose child
is tagged `ops`, rather than erasing it.

`seshat check` prints one line per problem — a child id that names no task, an id twice in one
list, a task in two lists, a task no root reaches, a task whose data cannot be read (with the
reason), a blank title — exits 1 if it printed any, and changes nothing. Deleting tasks is
the only way to undo a broken structure.

`seshat --version` reports a build-time `git describe`. Piping into something that closes early
(`seshat show | head`) exits 0, as Unix expects.

`--limit N` bounds *rows*, not lines: a root is never split from its subtree, so add `--flat` when
you need a hard line count (in the default compact layout, `--flat --limit N` is at most N+1
lines). `completions` and `init` print files that are compiled into the binary, and both work
before any config exists.

## Shell integration

In fish, `seshat` completes every subcommand, flag and value, and a short block of your most
urgent open tasks appears above the prompt when you come back to a terminal after a quiet quarter
hour — cached, refreshed in the background, never delaying a prompt.
`seshat-prompt pause|resume|now|status` controls it. bash and zsh get completions. Nothing sets
this up for you: the `seshat` binary prints the files and you put them in place, two or three
commands per shell — see [`client/shell/README.md`](client/shell/README.md).

## Encryption

The client seals every task under your `key` before it leaves the machine. Whoever runs the
server or copies its data file cannot read a task's title, description, status, priority, tags,
dates or subtasks, cannot change a task unnoticed, and cannot move one task's data onto another.

The server still learns how many tasks you have, when each is written and how often, which tasks
are written together (deleting a task also rewrites its parent), and each task's size in steps of
256 bytes. It can still delete or withhold a task, or hand back an older version of one task or
of the whole account.

If the account has tasks and none of them opens with the config's `key`, every command that
reads them stops with an error and writes nothing.

Your own machines hold the key and plaintext: the config file, the prompt block's cache under
`~/.cache/seshat/`, and the shell history of `seshat add` and `update`. A Telegram bot you use
holds your key too, so whoever runs it can read and change your tasks: see
[`client/bot/README.md`](client/bot/README.md).

## Layout

| | |
| --- | --- |
| `server/` | Go HTTP server. Per-user isolated stores in one bbolt file; per-user tokens in the `Authorization` header; an admin API creates and deletes users. It stores each task as an id, a version and a payload it never reads; per-task versions give optimistic concurrency. |
| `internal/wire/` | A task as the server stores and serves it, and the bodies of the task endpoints: shared by the server, the bot and `test/seed`. |
| `internal/task/` | The client side of the task model as Go types: the payload codec and cipher, and the rules the clients enforce, shared by the bot and `test/seed`. |
| `schema/` | The `Task` contract shared across languages — JSON Schema, prose, and golden fixtures. |
| `client/zig/` | The canonical client (Zig 0.17). CLI plus TUI; see [`client/zig/CLAUDE.md`](client/zig/CLAUDE.md). |
| `client/shell/` | Shell integration files (fish in fisher layout, bash, zsh); a required build input of `client/zig/`, embedded and printed by `seshat completions`/`init`. |
| `client/bot/` | A Go Telegram bot: capture a task from any message, browse with `/list`/`/find`, edit per-field through inline keyboards. Long-polling, no inbound port. See [`client/bot/README.md`](client/bot/README.md). |
| `docker/` | The server and bot images, the compose stack that runs them, and the operator guide: [`docker/README.md`](docker/README.md). |
| `test/` | Integration tests that need a real server and client. |
| `dev/` | A throwaway local environment. |

The client is split so the interesting parts are testable without a terminal: ranking, folding,
filtering, row layout, key dispatch and all the editors are I/O-free modules with unit tests,
while the libvaxis shell only paints what they decide.

## Tests

```sh
make server-test              # Go server
make schema-test              # the shared Task contract, both halves
make client-integration-test  # a real server and client through a pipe
make bot-test                 # the Telegram bot client
make shell-test               # the shell files, driven under fish/bash/zsh (no server)
cd client/zig && zig build test
```

All six must pass before a commit. Note that `zig build test` does **not** typecheck the CLI
entry point — run `zig build` as well.

`make docker-build` and `make docker-smoke` build the two images and test them in a container.
They need Docker with buildx (the smoke test also the compose plugin) and are run by hand before
a release, not before every commit.

## Status

The server, the CLI and the TUI work, and a Telegram bot client (`client/bot/`) can capture,
browse and edit tasks, and several users can share one server with fully isolated data. Not built
yet: client-side caching and offline use, and background refresh. Hierarchy is read-only in the
TUI and the bot — you can see and edit a forest, but not restructure one.

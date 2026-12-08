#!/usr/bin/env bash
# Regression test: piping client output to a consumer that closes early (`| head`)
# must exit 0 with no stack trace. Unix convention treats EPIPE as a clean stop.
# Blocks Stage 3 (the prompt hook captures output through a pipe).
set -euo pipefail
# The server reads SESHAT_* as well as its config; do not inherit them from the operator's
# shell (an exported SESHAT_DATA_FILE would seed fixtures into a real DB).
unset SESHAT_BIND SESHAT_PORT SESHAT_DATA_FILE SESHAT_RATE_LIMIT SESHAT_ADMIN_TOKEN SESHAT_ADMIN_TOKEN_FILE

root=$(cd "$(dirname "$0")/.." && pwd)
port=8811
admin=integration-admin-token-integration-admin-token     # >= 32 chars
# Account keys, public on purpose like $admin. other_key seals tasks that `key` cannot open.
key=0bb83e83d78faa605cb4f3784723f568c95eb51ec55a4ae8a13ce0808f5012c1
other_key=fd65281455a76b0c6df86527fb5c084fd47ddf7bf176f007109ed58c9d9885cc
tmp=$(mktemp -d)
pid=""
cleanup() {
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# A task file big enough that the client's output cannot fit in the pipe buffer, in the shape
# test/seed imports: the old server's GET /api/tasks/get body.
awk 'BEGIN {
  printf "{\n  \"tasks\": [\n"
  for (i = 0; i < 2000; i++) {
    id = sprintf("01ABCDEFGHJKMNPQRSTV%06d", i)
    if (i > 0) printf ",\n"
    if (i == 0) {
      # This one task carries a real due_at (2026-08-02T22:00:00Z = 1785708000) and a
      # "tzcheck" tag, so it doubles as coverage for the client config -> CLI ->
      # formatter offset seam: 22:00 UTC is late enough in the day that the +03:00
      # offset configured in client.json below rolls it to the next local date
      # (2026-08-03) — see the local-timezone assertion after the broken-pipe check.
      printf "    {\"id\": \"%s\", \"content\": {\"title\": \"integration fixture task %d, deliberately long so the rendered output overflows the pipe buffer\", \"description\": \"\", \"status\": \"todo\", \"priority\": \"none\", \"child_ids\": [], \"tags\": [\"tzcheck\"], \"due_at\": 1785708000, \"scheduled_at\": null}, \"meta\": {\"created_at\": 1750000000, \"updated_at\": 1750000000, \"completed_at\": null, \"version\": 1}}", id, i
    } else {
      printf "    {\"id\": \"%s\", \"content\": {\"title\": \"integration fixture task %d, deliberately long so the rendered output overflows the pipe buffer\", \"description\": \"\", \"status\": \"todo\", \"priority\": \"none\", \"child_ids\": [], \"tags\": [], \"due_at\": null, \"scheduled_at\": null}, \"meta\": {\"created_at\": 1750000000, \"updated_at\": 1750000000, \"completed_at\": null, \"version\": 1}}", id, i
    }
  }
  printf "\n  ]\n}\n"
}' > "$tmp/fixture.json"

# rate_limit raised so the suite's requests are never throttled.
cat > "$tmp/server.yaml" <<EOF
admin_token: $admin
bind: 127.0.0.1
port: $port
data_file: $tmp/seshat.db
rate_limit: 5000
EOF
# Otherwise warnIfPermissive fires on every run and clutters server.log.
chmod 600 "$tmp/server.yaml"

echo "building server + seeder + client..."
(cd "$root/server" && go build -o "$tmp/seshat-server" .)
(cd "$root" && go build -o "$tmp/seshat-seed" ./test/seed)
(cd "$root/client/zig" && zig build)

bin="$root/client/zig/zig-out/bin/seshat"

# The only check that can catch build.zig's gitDescribe reading an uninitialised `code`:
# a unit test sees build_options after it has already been baked.
v=$("$bin" --version)
[ -n "$v" ] || { echo "FAIL: --version printed nothing"; exit 1; }
want="seshat $(git -C "$root" describe --tags --always --dirty)"
[ "$v" = "$want" ] || { echo "FAIL: --version is '$v', want '$want'"; exit 1; }
[ "$v" != "seshat dev" ] || { echo "FAIL: --version is '$v' — the git describe fallback is broken"; exit 1; }
echo "PASS: --version is '$v' (git describe, not the dev fallback)"

# -version reads no config, opens no data file, binds no port. Unstamped, it must print
# "dev (<revision>)", never a bare "dev".
sv=$("$tmp/seshat-server" -version)
[[ $sv == "seshat-server dev ("*")" ]] || { echo "FAIL: server -version printed '$sv'"; exit 1; }
echo "PASS: server -version is '$sv'"

# main() has no unit test: pin its order, its bind, port and rate_limit defaults and its warning
# call sites on starts it must refuse. Every data file sits under a missing directory, so a
# start that gets past its refusal still dies before it listens, and timeout bounds anything
# else. Files are 0644 on purpose.
start() { timeout 5 env SESHAT_DATA_FILE="$tmp/none/x.db" "$@" 2>&1 || true; }
expect() { grep -qF "$1" <<<"$out" || { echo "FAIL: $2"; echo "$out"; exit 1; }; }
printf 'short-token\n' > "$tmp/admin_token"
printf 'admin_token_file: %s\ndata_file: %s/none/x.db\n' "$tmp/admin_token" "$tmp" > "$tmp/ref.yaml"
printf 'admin_token: %s\ndata_file: %s/none/x.db\n' "$admin" "$tmp" > "$tmp/inline.yaml"
chmod 644 "$tmp/admin_token" "$tmp/ref.yaml" "$tmp/inline.yaml"

out=$(start SESHAT_PORT=0 "$tmp/seshat-server" -config "$tmp/ref.yaml")
expect "config bind=127.0.0.1 (default)" "bind not defaulted to loopback, or no settings logged before the fatal"
expect "config port=8799 (SESHAT_PORT)" "SESHAT_PORT=0 did not get the default port"
expect "config data_file=$tmp/none/x.db (SESHAT_DATA_FILE)" "an env value was logged as the file's"
expect "WARNING: $tmp/admin_token has mode 0644" "no warning on a 0644 admin_token_file"
expect "admin token from $tmp/ref.yaml ($tmp/admin_token)" "the token's source was not logged before the fatal"
expect "admin_token must be at least 32 characters, got 11" "main must load the token file, then validate it"
if grep -qF "short-token" <<<"$out"; then
  echo "FAIL: the token file's contents were logged"; echo "$out"; exit 1
fi
if grep -qF "WARNING: $tmp/ref.yaml" <<<"$out"; then
  echo "FAIL: warned on a config that holds no token"; echo "$out"; exit 1
fi

out=$(start SESHAT_ADMIN_TOKEN_FILE="$tmp/admin_token" "$tmp/seshat-server" -config "$tmp/inline.yaml")
expect "WARNING: $tmp/inline.yaml has mode 0644" "a 0644 config with an inline token was not warned on"
expect "WARNING: $tmp/admin_token has mode 0644" "no warning on a token file named by the environment"
expect "config rate_limit=10 (default)" "rate_limit not defaulted before it is logged"

out=$(start "$tmp/seshat-server" -config "$tmp/nope.yaml")
expect "config $tmp/nope.yaml: open" "a missing -config path was tolerated"
out=$(start "$tmp/seshat-server" "$tmp/ref.yaml")
expect "unexpected argument" "a config path given without -config was not refused"
out=$(cd "$tmp" && start "$tmp/seshat-server")
expect "no config file at $tmp/config.yaml" "a missing default config was not reported by its absolute path"
expect "admin_token required (or admin_token_file, SESHAT_ADMIN_TOKEN_FILE, SESHAT_ADMIN_TOKEN)" \
  "the no-token fatal does not name the ways to supply a token"
: > "$tmp/empty_token"; chmod 644 "$tmp/empty_token"
out=$(start SESHAT_ADMIN_TOKEN_FILE="$tmp/empty_token" "$tmp/seshat-server" -config "$tmp/inline.yaml")
expect "config bind=127.0.0.1 (default)" "no settings logged before a token file that cannot be used"
expect "WARNING: $tmp/empty_token has mode 0644" "the token-file warning did not precede the token-file fatal"
expect "admin_token_file $tmp/empty_token is empty" "an empty token file was not refused"
out=$(start SESHAT_ADMIN_TOKEN_FILE="$tmp/pasted-token-not-a-path" "$tmp/seshat-server" -config "$tmp/inline.yaml")
expect "admin_token_file from SESHAT_ADMIN_TOKEN_FILE: no such file" "an unreadable token file was not reported by its source"
if grep -qF "pasted-token-not-a-path" <<<"$out"; then
  echo "FAIL: an unreadable token file was reported by its path"; echo "$out"; exit 1
fi
echo "PASS: main's order, defaults, warnings and refusals"

"$tmp/seshat-server" -config "$tmp/server.yaml" >"$tmp/server.log" 2>&1 &
pid=$!

ready=0
for _ in $(seq 1 50); do
  # The task path needs a user token we do not have yet, so probe the admin branch.
  if curl -sf -X POST -H "Authorization: $admin" "http://127.0.0.1:$port/api/admin/users/list" -o /dev/null; then
    ready=1
    break
  fi
  sleep 0.2
done
if [ "$ready" -ne 1 ]; then
  if grep -q "address already in use" "$tmp/server.log"; then
    echo "FAIL: port $port is already in use — stop whatever is bound to it and re-run"
  else
    echo "FAIL: server did not become ready"
  fi
  cat "$tmp/server.log"
  exit 1
fi

for want in "config port=$port ($tmp/server.yaml)" "config bind=127.0.0.1 ($tmp/server.yaml)" \
  "config rate_limit=5000 ($tmp/server.yaml)" "admin token from $tmp/server.yaml" \
  "seshat server listening on 127.0.0.1:$port, users=0, version=dev ("; do
  grep -qF "$want" "$tmp/server.log" \
    || { echo "FAIL: startup log lacks '$want'"; cat "$tmp/server.log"; exit 1; }
done
if grep -qF "$admin" "$tmp/server.log"; then
  echo "FAIL: the admin token value appears in the server log"; exit 1
fi
echo "PASS: startup log reports config provenance and the token source, not the token"

echo "creating the integration user..."
# Two steps, so a curl transport failure (set -e) and an empty/odd body both reach a
# message. sed rather than jq: the script's stated prerequisites are curl, awk, seq and
# timeout (dev/README.md); jq is only required by dev/seed.sh.
resp=$(curl -fsS -X POST -H "Authorization: $admin" "http://127.0.0.1:$port/api/admin/users/add") \
  || { echo "FAIL: users/add"; cat "$tmp/server.log"; exit 1; }
token=$(printf '%s' "$resp" | sed -n 's/.*"token":"\([0-9a-f]\{64\}\)".*/\1/p')
[ -n "$token" ] || { echo "FAIL: users/add returned no token: $resp"; cat "$tmp/server.log"; exit 1; }

# Written only now: the client authenticates as the user, not as the admin.
cat > "$tmp/client.json" <<EOF
{"url": "http://127.0.0.1:$port", "secret": "$token", "key": "$key", "utc_offset": "+03:00"}
EOF

echo "seeding fixture through the API..."
"$tmp/seshat-seed" -url "http://127.0.0.1:$port" -token "$token" -key "$key" "$tmp/fixture.json" \
  || { echo "FAIL: seeding"; cat "$tmp/server.log"; exit 1; }

raw=$(curl -fsS -H "Authorization: $token" "http://127.0.0.1:$port/api/tasks/get")
sealed=$(grep -o '"payload":"e1:' <<<"$raw" | wc -l)
[ "$sealed" -eq 2000 ] || { echo "FAIL: the server holds $sealed sealed payloads, not 2000"; exit 1; }
[[ $raw != *"integration fixture task"* ]] || { echo "FAIL: a title reached the server in plaintext"; exit 1; }
echo "PASS: the server holds 2000 sealed payloads and none of the fixture's text"

# Guard against the fixture silently shrinking below the pipe buffer over time (e.g. a
# future edit trims the task count). If the unpiped output doesn't comfortably exceed the
# ~64 KiB pipe buffer, `head -1` below would never see EPIPE and this test would pass for
# the wrong reason — testing nothing. Require > 2x the buffer as a safety margin.
min_bytes=131072
actual_bytes=$(SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 "$root/client/zig/zig-out/bin/seshat" show | wc -c)
if [ "$actual_bytes" -le "$min_bytes" ]; then
  echo "FAIL: unpiped 'show' output is only $actual_bytes bytes (need > $min_bytes)."
  echo "      The fixture is too small to reliably exceed the pipe buffer, which makes"
  echo "      the EPIPE assertion below vacuous — it would pass without exercising the"
  echo "      broken-pipe path at all. Raise the task count or title length in the fixture."
  exit 1
fi
echo "unpiped show output: $actual_bytes bytes (> $min_bytes, non-vacuous)"

# The pipeline itself is expected to "fail" under pipefail, so disable errexit and
# read the client's own status out of PIPESTATUS.
set +e
SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 \
  "$root/client/zig/zig-out/bin/seshat" show 2>"$tmp/client.err" | head -1 >/dev/null
code=${PIPESTATUS[0]}
set -e

if [ "$code" -ne 0 ]; then
  echo "FAIL: 'seshat show | head -1' exited $code, expected 0"
  cat "$tmp/client.err"
  exit 1
fi
if [ -s "$tmp/client.err" ]; then
  echo "FAIL: expected empty stderr, got:"
  cat "$tmp/client.err"
  exit 1
fi

echo "PASS: broken pipe exits 0 with no stack trace"

# Coverage for the client config -> CLI -> formatter offset seam (client.json's
# utc_offset above): the fixture task's due_at is 2026-08-02T22:00:00Z, which the
# configured +03:00 offset rolls to 2026-08-03 local. If any of the main.zig call
# sites that thread client.config.offset_minutes into RenderOptions were dropped,
# this would render the UTC date (2026-08-02) instead.
detailed_out=$(SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 \
  "$root/client/zig/zig-out/bin/seshat" show --detailed --filter tag:tzcheck)
if [[ "$detailed_out" != *"due 2026-08-03"* ]]; then
  echo "FAIL: expected 'due 2026-08-03' (local, +03:00) in --detailed output, got:"
  echo "$detailed_out"
  exit 1
fi
if [[ "$detailed_out" == *"due 2026-08-02"* ]]; then
  echo "FAIL: --detailed rendered the UTC date (2026-08-02) instead of the local (+03:00) date:"
  echo "$detailed_out"
  exit 1
fi
echo "PASS: --detailed renders due_at in the configured local (+03:00) offset"

# --- Stage 3 (b): `completions` and `init` -------------------------------------------
# Dispatched before the config load, so they must work with no config and no $HOME —
# which is how the installer calls them.

for sh_name in fish bash zsh; do
  set +e
  out=$(env -u HOME SESHAT_CONFIG=/nonexistent/seshat.json "$bin" completions "$sh_name" 2>"$tmp/comp.err")
  code=$?
  set -e
  [ "$code" -eq 0 ] || { echo "FAIL: 'completions $sh_name' exited $code, expected 0"; cat "$tmp/comp.err"; exit 1; }
  [ -n "$out" ] || { echo "FAIL: 'completions $sh_name' printed nothing"; exit 1; }
  printf '%s' "$out" | grep -q "seshat $sh_name completions" \
    || { echo "FAIL: 'completions $sh_name' printed the wrong blob"; exit 1; }
done
echo "PASS: completions fish|bash|zsh print to stdout with no config"

set +e
"$bin" completions tcsh >/dev/null 2>"$tmp/comp.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: 'completions tcsh' exited $code, expected 1"; exit 1; }
grep -q 'unknown shell "tcsh"' "$tmp/comp.err" \
  || { echo "FAIL: 'completions tcsh' did not name the shell:"; cat "$tmp/comp.err"; exit 1; }

set +e
"$bin" completions >/dev/null 2>"$tmp/comp.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: bare 'completions' exited $code, expected 1"; exit 1; }
grep -q 'Usage: seshat completions' "$tmp/comp.err" \
  || { echo "FAIL: bare 'completions' printed no usage line"; exit 1; }

set +e
"$bin" completions fish bash >/dev/null 2>"$tmp/comp.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: 'completions fish bash' exited $code, expected 1"; exit 1; }
echo "PASS: completions rejects an unknown shell, no argument, and two arguments"

set +e
init_out=$(env -u HOME SESHAT_CONFIG=/nonexistent/seshat.json "$bin" init fish 2>"$tmp/comp.err"); code=$?
set -e
[ "$code" -eq 0 ] || { echo "FAIL: 'init fish' exited $code, expected 0"; cat "$tmp/comp.err"; exit 1; }
[ -n "$init_out" ] || { echo "FAIL: 'init fish' printed nothing"; exit 1; }
# Order is load-bearing: the function definitions must precede conf.d's
# `status is-interactive; or exit` guard, which aborts sourcing at that point.
func_line=$(printf '%s\n' "$init_out" | grep -n 'function seshat-prompt' | sed -n '1s/:.*//p')
guard_line=$(printf '%s\n' "$init_out" | grep -n 'status is-interactive' | sed -n '1s/:.*//p')
[ -n "$func_line" ] && [ -n "$guard_line" ] && [ "$func_line" -lt "$guard_line" ] \
  || { echo "FAIL: 'init fish' must emit the functions file BEFORE conf.d (func=$func_line guard=$guard_line)"; exit 1; }

set +e
"$bin" init bash >/dev/null 2>"$tmp/comp.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: 'init bash' exited $code, expected 1"; exit 1; }
grep -q 'only "fish" is supported' "$tmp/comp.err" \
  || { echo "FAIL: 'init bash' printed the wrong message:"; cat "$tmp/comp.err"; exit 1; }

set +e
"$bin" init >/dev/null 2>"$tmp/comp.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: bare 'init' exited $code, expected 1"; exit 1; }
grep -q 'Usage: seshat init fish' "$tmp/comp.err" \
  || { echo "FAIL: bare 'init' printed no usage line"; exit 1; }
echo "PASS: init fish emits functions before conf.d; init bash and bare init exit 1"

# Exit status only. The blob is under a kilobyte, so it fits the pipe buffer whole and
# EPIPE is unreachable here — the real broken-pipe coverage is the `show` assertion above,
# which is guarded by min_bytes for exactly this reason.
set +e
"$bin" completions fish 2>"$tmp/comp.err" | head -1 >/dev/null
code=${PIPESTATUS[0]}
set -e
[ "$code" -eq 0 ] || { echo "FAIL: 'completions fish | head -1' exited $code, expected 0"; exit 1; }
echo "PASS: completions exits 0 when stdout is a pipe"

# --- Stage 3 (b): show --limit ---------------------------------------------------------
lines=$(SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 "$bin" show --limit 5 | wc -l)
[ "$lines" -eq 6 ] || { echo "FAIL: 'show --limit 5' printed $lines lines, expected 6 (5 rows + trailer)"; exit 1; }
trailer=$(SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 "$bin" show --limit 5 | sed -n '$p')
[ "$trailer" = "… and 1995 more" ] \
  || { echo "FAIL: trailer was '$trailer', expected '… and 1995 more'"; exit 1; }
echo "PASS: show --limit 5 is 5 rows plus '… and 1995 more'"

flat_lines=$(SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 "$bin" show --flat --limit 3 | wc -l)
[ "$flat_lines" -eq 4 ] || { echo "FAIL: 'show --flat --limit 3' printed $flat_lines lines, expected 4"; exit 1; }
echo "PASS: show --flat --limit 3 is at most N+1 lines"

json_out=$(SESHAT_CONFIG="$tmp/client.json" COLUMNS=120 "$bin" show --limit 5 --json)
ids=$(printf '%s' "$json_out" | grep -o '"id"' | wc -l)
[ "$ids" -eq 5 ] || { echo "FAIL: 'show --limit 5 --json' has $ids \"id\" keys, expected 5"; exit 1; }
case "$json_out" in *…*) echo "FAIL: --json output carries the '…' trailer, which would break the JSON"; exit 1;; esac
echo "PASS: show --limit 5 --json is 5 elements with no trailer"

for bad in 0 abc -1; do
  set +e
  SESHAT_CONFIG="$tmp/client.json" "$bin" show --limit "$bad" >/dev/null 2>"$tmp/limit.err"; code=$?
  set -e
  [ "$code" -eq 1 ] || { echo "FAIL: 'show --limit $bad' exited $code, expected 1"; exit 1; }
  grep -q 'error: --limit must be a positive integer' "$tmp/limit.err" \
    || { echo "FAIL: --limit $bad did not print the positive-integer error"; exit 1; }
done
set +e
SESHAT_CONFIG="$tmp/client.json" "$bin" show --limit >/dev/null 2>"$tmp/limit.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: trailing 'show --limit' exited $code, expected 1"; exit 1; }
echo "PASS: show rejects --limit 0, abc, -1 and a missing value"

# D7: the TUI rejects --limit as an unknown flag, before the terminal is touched.
set +e
SESHAT_CONFIG="$tmp/client.json" "$bin" tui --limit 5 >/dev/null 2>"$tmp/limit.err"; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: 'tui --limit 5' exited $code, expected 1"; exit 1; }
grep -q 'Bad arguments to `tui`' "$tmp/limit.err" \
  || { echo "FAIL: 'tui --limit 5' was not rejected as a bad argument:"; cat "$tmp/limit.err"; exit 1; }
echo "PASS: tui rejects --limit"

# --- E2E step 1: a write from the Zig client, checked at the server --------------------
c() { SESHAT_CONFIG="$tmp/client.json" "$bin" "$@"; }
c add "integration write check" --tags writecheck
added=$(c show --json --filter tag:writecheck)
id=$(printf '%s' "$added" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[[ $id =~ ^[0-7][0-9A-HJKMNP-TV-Z]{25}$ ]] || { echo "FAIL: add made the id '$id', not a canonical one: $added"; exit 1; }
[[ $added == *'"version":1}'* ]] || { echo "FAIL: a new task is not at version 1: $added"; exit 1; }
c done "$id"
done_json=$(c show --json --filter tag:writecheck)
[[ $done_json == *'"status":"done"'* && $done_json == *'"version":2}'* ]] \
  || { echo "FAIL: done did not write version 2: $done_json"; exit 1; }
[[ $done_json =~ \"completed_at\":[0-9]+ ]] || { echo "FAIL: done set no completed_at: $done_json"; exit 1; }
echo "PASS: add writes a canonical id at version 1; done writes version 2 with completed_at"

# --- E2E step 2: a key that opens none of the account's tasks --------------------------
printf '{"url": "http://127.0.0.1:%s", "secret": "%s", "key": "%s"}\n' "$port" "$token" "$other_key" > "$tmp/wrong.json"
total=$(( $(curl -fsS -H "Authorization: $token" "http://127.0.0.1:$port/api/tasks/get" | grep -o '"payload":' | wc -l) ))
set +e
out=$(SESHAT_CONFIG="$tmp/wrong.json" "$bin" show 2>"$tmp/wrong.err"); code=$?
set -e
[ "$code" -eq 1 ] && [ -z "$out" ] \
  && [ "$(cat "$tmp/wrong.err")" = "none of this account's tasks opens with the key in config.json (tasks: $total)" ] \
  || { echo "FAIL: show under another key exited $code, with stderr:"; cat "$tmp/wrong.err"; exit 1; }
set +e
SESHAT_CONFIG="$tmp/wrong.json" "$bin" add "wrong key write" 2>/dev/null; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: add under another key exited $code"; exit 1; }
[[ $(c show --flat) != *"wrong key write"* ]] || { echo "FAIL: add under another key wrote a task"; exit 1; }
echo "PASS: under another key, show and add stop with the task count and write nothing"

# --- seshat check, on a clean forest and on a broken one -------------------------------
set +e
check_out=$(c check); code=$?
set -e
[ "$code" -eq 0 ] && [ -z "$check_out" ] || { echo "FAIL: check on the clean user exited $code: $check_out"; exit 1; }
echo "PASS: check exits 0 and prints nothing on the imported fixture"

# A second user whose forest no server would have let through: test/seed validates nothing.
resp=$(curl -fsS -X POST -H "Authorization: $admin" "http://127.0.0.1:$port/api/admin/users/add") \
  || { echo "FAIL: users/add for the broken user"; exit 1; }
token2=$(printf '%s' "$resp" | sed -n 's/.*"token":"\([0-9a-f]\{64\}\)".*/\1/p')
printf '{"url": "http://127.0.0.1:%s", "secret": "%s", "key": "%s"}\n' "$port" "$token2" "$key" > "$tmp/broken.json"
b() { SESHAT_CONFIG="$tmp/broken.json" "$bin" "$@"; }
cat > "$tmp/broken-fixture.json" <<'EOF'
{"tasks": [
  {"id": "p", "content": {"title": "broken parent", "status": "todo", "priority": "none", "child_ids": ["c1", "c2"]}, "meta": {}},
  {"id": "c1", "content": {"title": "child one", "status": "todo", "priority": "none", "child_ids": []}, "meta": {}},
  {"id": "c2", "content": {"title": "child two", "status": "todo", "priority": "none", "child_ids": []}, "meta": {}},
  {"id": "a", "content": {"title": "cycle a", "status": "todo", "priority": "none", "child_ids": ["b"]}, "meta": {}},
  {"id": "b", "content": {"title": "cycle b", "status": "todo", "priority": "none", "child_ids": ["a"]}, "meta": {}},
  {"id": "h", "content": {"title": "dangling holder", "status": "todo", "priority": "none", "child_ids": ["MISSINGTASK"]}, "meta": {}},
  {"id": "s1", "content": {"title": "first holder", "status": "todo", "priority": "none", "child_ids": ["s"]}, "meta": {}},
  {"id": "s2", "content": {"title": "second holder", "status": "todo", "priority": "none", "child_ids": ["s"]}, "meta": {}},
  {"id": "s", "content": {"title": "shared task", "status": "todo", "priority": "none", "child_ids": []}, "meta": {}}
]}
EOF
"$tmp/seshat-seed" -url "http://127.0.0.1:$port" -token "$token2" -key "$key" "$tmp/broken-fixture.json" 2>/dev/null \
  || { echo "FAIL: seeding the broken forest"; cat "$tmp/server.log"; exit 1; }
printf '{"tasks": [{"id": "o", "content": {"title": "under another key"}, "meta": {}}]}\n' > "$tmp/other-fixture.json"
"$tmp/seshat-seed" -url "http://127.0.0.1:$port" -token "$token2" -key "$other_key" "$tmp/other-fixture.json" 2>/dev/null \
  || { echo "FAIL: seeding a task under another key"; exit 1; }
curl -fsS -H "Authorization: $token2" -d '{"create":[{"id":"7ZZZZZZZZZZZZZZZZZZZZZZZZZ","payload":"not json"}]}' \
  "http://127.0.0.1:$port/api/tasks/write" >/dev/null || { echo "FAIL: writing an unreadable payload"; exit 1; }

shown=$(b show)
for want in "broken parent" "child one" "child two" "cycle a" "cycle b" "dangling holder" \
  "first holder" "second holder" "shared task" "(unreadable)"; do
  [[ $shown == *"$want"* ]] || { echo "FAIL: show lacks '$want':"; echo "$shown"; exit 1; }
done
echo "PASS: show lists every task of a broken forest, an unreadable one as a placeholder"

set +e
check_out=$(b check); code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: check on a broken forest exited $code"; exit 1; }
for want in '^dangling #[0-9a-z]* dangling holder -> #[0-9a-z]*$' '^multi_parent #[0-9a-z]* shared task$' \
  '^unreachable #[0-9a-z]* cycle a$' '^unreachable #[0-9a-z]* cycle b$' \
  '^unreadable #[0-9a-z]* does not decrypt with this key$' '^unreadable #[0-9a-z]* not seshat ciphertext$'; do
  grep -q "$want" <<<"$check_out" || { echo "FAIL: check printed no line matching $want:"; echo "$check_out"; exit 1; }
done
[ "$(wc -l <<<"$check_out")" -eq 6 ] || { echo "FAIL: check printed more than the six problems:"; echo "$check_out"; exit 1; }
echo "PASS: check exits 1 naming the dangling id, the task in two lists, the cycle and both unreadable tasks with their reasons"

json=$(b show --json --flat)
idof() { printf '%s' "$json" | grep -o "\"id\":\"[0-9A-Z]*\",\"content\":{\"title\":\"$1\"" | sed 's/"id":"\([0-9A-Z]*\)".*/\1/'; }
c1=$(idof "child one"); c2=$(idof "child two")
[ -n "$c1" ] && [ -n "$c2" ] || { echo "FAIL: found no ids for the children in: $json"; exit 1; }
b delete "$c1"
parent=$(b show --json --flat | grep -o '"title":"broken parent"[^]]*]')
[ "$parent" = "\"title\":\"broken parent\",\"description\":\"\",\"status\":\"todo\",\"priority\":\"none\",\"child_ids\":[\"$c2\"]" ] \
  || { echo "FAIL: deleting a child left its parent as: $parent"; exit 1; }
echo "PASS: deleting a child removes it from its parent's list"

set +e
b done '#zzzzzz' 2>/dev/null; code=$?
set -e
[ "$code" -eq 1 ] || { echo "FAIL: done on an unreadable task exited $code, expected 1"; exit 1; }
echo "PASS: done refuses an unreadable task"

b delete '#zzzzzz'
set +e
check_out=$(b check)
set -e
[[ $check_out != *"not seshat ciphertext"* ]] || { echo "FAIL: the unreadable task survived its delete: $check_out"; exit 1; }
echo "PASS: an unreadable task is deleted by its handle"

#!/usr/bin/env bash
# Seed a realistic task dataset into the running dev server, through test/seed.
# Creates (or rotates) the dev user first: the previous dev user recorded in dev/.user-id is
# deleted, a fresh one is created, and its token and the dev key are written into
# dev/client.json.
# Requires: a running dev server (dev/run-server.sh), Go and `jq`.
# Usage: dev/seed.sh        (override SESHAT_DEV_URL / SESHAT_DEV_ADMIN_TOKEN via env if needed)
# SESHAT_DEV_*, not SESHAT_*: those names are the server's own inputs, and an export meant
# for this script would reconfigure a server started from the same shell.
set -euo pipefail
URL=${SESHAT_DEV_URL:-http://localhost:8799}
ADMIN=${SESHAT_DEV_ADMIN_TOKEN:-devadmin-devadmin-devadmin-devadmin}
# The dev account key, public on purpose like the admin token in dev/server.yaml.
KEY=aab138575765b6a5f8ec0a3e5bb3ddc5e23b78d0afdcead22b48b607c84e912e
root=$(cd "$(dirname "$0")/.." && pwd)

command -v jq >/dev/null || { echo "this script needs 'jq'"; exit 1; }

if [ -f "$root/dev/.user-id" ]; then
  curl -sS -H "Authorization: $ADMIN" -d "{\"id\":\"$(cat "$root/dev/.user-id")\"}" "$URL/api/admin/users/delete" >/dev/null || true   # 404 on a reset db is fine
fi
created=$(curl -fsS -X POST -H "Authorization: $ADMIN" "$URL/api/admin/users/add")
TOKEN=$(jq -r .token <<<"$created"); jq -r .id <<<"$created" > "$root/dev/.user-id"
printf '{\n  "url": "%s",\n  "secret": "%s",\n  "key": "%s"\n}\n' "$URL" "$TOKEN" "$KEY" > "$root/dev/client.json"
echo "dev user $(cat "$root/dev/.user-id") created; token written to dev/client.json"

now=$(date +%s); day=86400
overdue=$((now - 3*day)); soon=$((now + 2*day)); later=$((now + 6*day)); tomorrow=$((now + day))

# The dataset in the shape test/seed reads (the old server's get response). The ids are
# placeholders: test/seed gives every task a fresh one.
data=$(mktemp)
trap 'rm -f "$data"' EXIT
cat > "$data" <<DATA
{"tasks": [
  {"id": "work", "content": {"title": "Work", "status": "in_progress", "priority": "high", "tags": ["work"], "description": "Main work project for Q3", "child_ids": ["report", "prs", "sync"]}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "report", "content": {"title": "Write Q3 report", "status": "in_progress", "priority": "high", "tags": ["work", "reports"], "due_at": $soon, "description": "Cover all KPIs and team metrics"}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "prs", "content": {"title": "Review PRs from Alice", "status": "todo", "priority": "medium", "tags": ["work", "review"], "due_at": $later}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "sync", "content": {"title": "Sync with manager", "status": "done", "priority": "low", "tags": ["work"]}, "meta": {"created_at": $now, "updated_at": $now, "completed_at": $now}},
  {"id": "personal", "content": {"title": "Personal", "status": "todo", "priority": "medium", "tags": ["home"], "child_ids": ["gift"]}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "gift", "content": {"title": "Buy birthday gift for Sam", "status": "todo", "priority": "medium", "tags": ["home", "shopping"], "due_at": $later, "scheduled_at": $tomorrow, "description": "He likes hiking gear"}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "tax", "content": {"title": "Submit tax extension", "status": "todo", "priority": "high", "tags": ["finance", "urgent"], "due_at": $overdue, "description": "Need to file by the deadline!"}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "nas", "content": {"title": "Set up home lab NAS", "status": "in_progress", "priority": "medium", "tags": ["home", "tech"], "description": "Install TrueNAS on the old Dell"}, "meta": {"created_at": $now, "updated_at": $now}},
  {"id": "book", "content": {"title": "Read \"Deep Work\" book", "status": "todo", "priority": "low", "tags": ["reading"], "scheduled_at": $((now + 5*day))}, "meta": {"created_at": $now, "updated_at": $now}}
]}
DATA

echo "Seeding $URL ..."
(cd "$root" && go run ./test/seed -url "$URL" -token "$TOKEN" -key "$KEY" "$data")
echo "Done. Try: dev/seshat.sh show   |   dev/seshat.sh show --detailed"

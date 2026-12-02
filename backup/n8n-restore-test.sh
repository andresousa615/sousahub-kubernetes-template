#!/bin/bash
# Restore test: loads an n8n backup into a THROWAWAY n8n in Docker on the laptop (never touches the server).
# Also the basis for a real restore (README, "Restoring n8n").
#
# Usage (in a real terminal: the key is read with `read -s` and is never written anywhere):
#   backup/n8n-restore-test.sh ~/Backups/n8n/auto-YYYY-MM-DD_HHMM   # restore and open the editor on http://127.0.0.1:5679
#   backup/n8n-restore-test.sh --delete                              # remove the test container and volume
#   N8N_IMAGE=n8nio/n8n:2.x@sha256:... backup/n8n-restore-test.sh <backup>   # rehearse another version (default: the server's)
#
# Safety: every workflow is DEACTIVATED before n8n starts, and the main process runs no triggers
# (N8N_DISABLE_PRODUCTION_MAIN_PROCESS). Without this, the 14-day clean-up would run on the copy at 4 a.m. and
# delete real e-mails and calendar events.

set -euo pipefail
# Default: the same image as the server (k8s/n8n/n8n.yaml). Keep the two in sync.
IMAGE="${N8N_IMAGE:-n8nio/n8n:2.47.7@sha256:b4b90747b81fcda7e76550c0d3aa7f0f64917a1e9573cff40d6834eaf2e0f8ea}"
NAME="n8n-restore-test"
VOLUME="n8n-restore-test"
PLAT="--platform linux/amd64"   # the server's architecture; on Apple Silicon it runs emulated (slower, same result)
# The server settings that change behaviour (k8s/n8n/n8n.yaml)
ENVS="-e N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true -e DB_SQLITE_POOL_SIZE=2 -e N8N_RUNNERS_ENABLED=true -e N8N_BLOCK_ENV_ACCESS_IN_NODE=true -e GENERIC_TIMEZONE=Europe/Lisbon -e TZ=Europe/Lisbon"

if [[ "${1:-}" == "--delete" ]]; then
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker volume rm "$VOLUME" >/dev/null 2>&1 || true
  echo "Test container and volume deleted."
  docker ps -a --filter "name=$NAME" --format '{{.Names}}'; docker volume ls --filter "name=$VOLUME" --format '{{.Name}}'
  exit 0
fi

BACKUP="${1:?give the backup folder, e.g. ~/Backups/n8n/auto-2026-11-13_1155}"
BACKUP="$(cd "$BACKUP" && pwd)"
(cd "$BACKUP" && shasum -a 256 -c SHA256SUMS) || { echo "Checksums do not match."; exit 1; }

if docker volume inspect "$VOLUME" >/dev/null 2>&1; then
  echo "A test volume already exists. Run first: $0 --delete"; exit 1
fi

read -r -s -p "n8n encryption key (N8N_ENCRYPTION_KEY, not echoed): " N8N_ENCRYPTION_KEY; echo
[[ -n "$N8N_ENCRYPTION_KEY" ]] || { echo "Empty key."; exit 1; }
export N8N_ENCRYPTION_KEY

docker volume create "$VOLUME" >/dev/null
# N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS as on the server; without it the permissions warning lands on stdout and breaks the JSON
run() { docker run --rm $PLAT -e N8N_ENCRYPTION_KEY $ENVS \
  -v "$VOLUME":/home/node/.n8n -v "$BACKUP":/backup:ro "$IMAGE" "$@"; }

echo "1/4 Importing credentials (they stay encrypted)..."
run import:credentials --input=/backup/credentials.json
echo "2/4 Importing workflows..."
run import:workflow --input=/backup/workflows.json
echo "3/4 Deactivating every workflow..."
# In 2.x "activate" became "publish" and update:workflow is deprecated
if [[ "$(run --version 2>/dev/null | tail -1)" == 1.* ]]; then
  run update:workflow --all --active=false
else
  run unpublish:workflow --all
fi
run list:workflow --active=true --onlyId | grep -q . && { echo "  x a workflow is still active: not starting."; exit 1; }

echo "4/4 Proving the key decrypts the credentials (field NAMES only, never values):"
expected=$(jq length "$BACKUP/credentials.json")
# The decrypted JSON only flows through the pipe, in memory; jq lets nothing out but the field names.
# 2.x prints warnings before the JSON: sed drops everything up to the "["
fields=$(run export:credentials --all --decrypted 2>/dev/null | sed -n '/^\[/,$p' \
  | jq -r '.[] | select(.data | type == "object") | "  ok \(.name) (\(.type)): \(.data | keys | join(", "))"' 2>/dev/null) || true
if [[ $(printf '%s' "$fields" | grep -c '^  ok ' || true) -ne "$expected" ]]; then
  echo "  x could not decrypt the $expected credentials: wrong key?"
  echo "  Clean up: $0 --delete"; exit 1
fi
echo "$fields"

docker run -d --name "$NAME" $PLAT -e N8N_ENCRYPTION_KEY -e N8N_DISABLE_PRODUCTION_MAIN_PROCESS=true \
  $ENVS \
  -p 127.0.0.1:5679:5678 -v "$VOLUME":/home/node/.n8n "$IMAGE" >/dev/null
unset N8N_ENCRYPTION_KEY
echo
echo "Test n8n ($(basename "${IMAGE%@*}")) starting on http://127.0.0.1:5679 (may take a minute)."
echo "Create a temporary owner account, look at the workflows and open each credential. When done: $0 --delete"

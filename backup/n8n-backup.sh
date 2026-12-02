#!/bin/bash
# Weekly n8n backup from the cluster to the laptop.
#
# What:      workflows + ENCRYPTED credentials (never --decrypted) + the list of community nodes.
# Not saved: execution history (it holds phone numbers; the privacy policy promises deletion after 14 days),
#            the database, and n8n's config file (it contains the encryption key, which lives in the password manager).
# Where:     ~/Backups/n8n/auto-YYYY-MM-DD_HHMM/ (the last 4 are kept). Manual folders (no "auto-") are never touched.
# When:      launchd runs this hourly and at login (local.sousahub.n8n-backup.plist); the script only copies when the
#            last good backup is 7 days old or more. So if the laptop was off or off the tailnet, the backup happens
#            at the first hour it can.
# Workflows in git: each workflow is also written, normalised and without credentials, to n8n/workflows/ in this
#            repo. If one changed you get a notification; review with `git diff n8n/` and commit by hand.
#
# Usage: n8n-backup.sh           (normal: only copies if 7 days have passed)
#        n8n-backup.sh --force   (copy now)

set -euo pipefail
umask 077
export PATH="$HOME/.docker/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config:$HOME/.kube/sousahub.yaml}"

DEST="${N8N_BACKUP_DEST:-$HOME/Backups/n8n}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
CONTEXT="sousahub"
KEEP=4
INTERVAL=$((7 * 24 * 3600))
LATE_WARNING=$((9 * 24 * 3600))   # no good backup for 9 days: notify (at most once a day)

# n8n workflow id -> file in n8n/workflows/. New workflows go to new-<id>.json (and trigger a notification).
# (macOS ships bash 3.2, without associative arrays: hence the case)
workflow_file() {
  case "$1" in
    75HWjnizn4qLDgEo) echo contact-form.json ;;
    7Loi8YhXIB3GlOhP) echo contact-cleanup.json ;;
    p1i3NK1o9aiiNaZI) echo error-alerts.json ;;
    *) echo "new-$1.json" ;;
  esac
}

mkdir -p "$DEST"; chmod 700 "$DEST"
LOG="$DEST/backup.log"
LAST_OK="$DEST/.last-ok"
LAST_WARNING="$DEST/.last-warning"
now=$(date +%s)

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
notify() { osascript -e "display notification \"$1\" with title \"n8n backup\"" >/dev/null 2>&1 || true; }

last=$(cat "$LAST_OK" 2>/dev/null || echo 0)
if [[ "${1:-}" != "--force" ]] && (( now - last < INTERVAL )); then
  exit 0
fi

fail() {
  log "FAILED: $1"
  [[ -n "${TMP:-}" ]] && rm -rf "$TMP"
  warned=$(cat "$LAST_WARNING" 2>/dev/null || echo 0)
  # A failed check is always reported; anything else only once the backup is late, and at most once a day.
  if [[ "${1:-}" == *"check"* ]] || { (( now - last >= LATE_WARNING )) && (( now - warned >= 86400 )); }; then
    notify "Failed: $1. Last good backup: $( ((last)) && date -r "$last" '+%Y-%m-%d' || echo never)."
    echo "$now" > "$LAST_WARNING"
  fi
  exit 1
}

K="kubectl --context $CONTEXT --request-timeout=20s -n n8n"
POD=$($K get pod -l app=n8n -o name 2>/dev/null | head -1) || true
[[ -n "$POD" ]] || fail "the cluster does not answer (tailnet down?)"

TMP=$(mktemp -d "$DEST/.copying.XXXXXX")
# Straight to stdout: nothing is written on the server. n8n 2.x prints warnings before the JSON on export,
# so sed drops everything up to the line that starts with "[" (--pretty puts it on its own line).
$K exec "$POD" -c n8n -- n8n export:workflow --all --pretty 2>/dev/null | sed -n '/^\[/,$p' > "$TMP/workflows.json" || fail "workflow export"
$K exec "$POD" -c n8n -- n8n export:credentials --all --pretty 2>/dev/null | sed -n '/^\[/,$p' > "$TMP/credentials.json" || fail "credential export"
$K exec "$POD" -c n8n -- cat /home/node/.n8n/nodes/package.json > "$TMP/nodes-package.json" 2>/dev/null || echo '{}' > "$TMP/nodes-package.json"
$K exec "$POD" -c n8n -- n8n --version > "$TMP/version.txt" 2>/dev/null || true

# Checks: valid JSON, at least one workflow, and every credential still encrypted, i.e. a base64-only string
# (the "Salted__" format, U2FsdGVkX1...). A decrypted credential is a JSON object with braces and quotes and fails.
jq -e 'type=="array" and length>0' "$TMP/workflows.json" >/dev/null || fail "workflow check"
jq -e 'type=="array" and all(.[]; (.data|type)=="string" and (.data|test("^[A-Za-z0-9+/=:._-]{40,}$")))' "$TMP/credentials.json" >/dev/null \
  || fail "credential check (NOT encrypted!)"
(cd "$TMP" && shasum -a 256 workflows.json credentials.json nodes-package.json > SHA256SUMS)

FOLDER="$DEST/auto-$(date +%Y-%m-%d_%H%M)"
mv "$TMP" "$FOLDER"; TMP=""
chmod 700 "$FOLDER"; chmod 600 "$FOLDER"/*
echo "$now" > "$LAST_OK"
nworkflows=$(jq length "$FOLDER/workflows.json"); ncreds=$(jq length "$FOLDER/credentials.json")
log "ok: $FOLDER ($nworkflows workflows, $ncreds encrypted credentials, n8n $(cat "$FOLDER/version.txt" 2>/dev/null))"

# Retention: only the last $KEEP automatic backups.
ls -1d "$DEST"/auto-* 2>/dev/null | sort -r | tail -n +"$((KEEP + 1))" | while read -r old; do
  rm -rf "$old"; log "deleted: $old"
done

# Workflows in git, normalised like the files already there: name, nodes without credentials, connections, settings.
mkdir -p "$REPO/n8n/workflows"
changed=""
while read -r id; do
  f="$REPO/n8n/workflows/$(workflow_file "$id")"
  jq --arg id "$id" '.[] | select(.id==$id) | {name, nodes: [.nodes[] | del(.credentials)], connections, settings}' \
    "$FOLDER/workflows.json" > "$f.tmp"
  if ! cmp -s "$f.tmp" "$f" 2>/dev/null; then changed+=" $(basename "$f")"; fi
  mv "$f.tmp" "$f"
done < <(jq -r '.[] | select(.isArchived != true) | .id' "$FOLDER/workflows.json")

if [[ -n "$changed" ]]; then
  log "workflows changed in n8n:$changed (see git -C $REPO diff n8n/)"
  notify "Workflows changed:$changed. Review with git diff n8n/."
fi

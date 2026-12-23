#!/usr/bin/env bash

#   ./prefix_directories.sh dry-run    # reporting only
#   ./prefix_directories.sh rename     # actual renaming
#
# Prefixes directories that are DIRECT children of SEARCH_ROOT and whose
# name starts with "c" + 5 digits, renaming <name> -> <PREFIX><name>.
# Subdirectories deeper in the tree are never touched. Already-prefixed
# directories start with "MC001", so they no longer match and a re-run
# will not double-prefix them.

set -euo pipefail

# === CONFIGURE BEFORE RUNNING ===
SEARCH_ROOT="/media/archives/MC001 (Gale project)/MC001.02.04"   # parent of the directories to prefix
PREFIX="MC001.02.04_"
# ==================================

WORKDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
READY_FILE="$WORKDIR/prefix_ready.tsv"
SKIPPED_LOG="$WORKDIR/prefix_skipped.log"
CONFLICTS_LOG="$WORKDIR/prefix_conflicts.log"
RENAMED_LOG="$WORKDIR/prefix_renamed.log"

MODE="${1:-}"
if [[ "$MODE" != "dry-run" && "$MODE" != "rename" ]]; then
  echo "Usage: $0 {dry-run|rename}" >&2
  exit 1
fi

if [[ ! -d "$SEARCH_ROOT" ]]; then
  echo "ERROR: SEARCH_ROOT '$SEARCH_ROOT' does not exist or is not a directory." >&2
  exit 1
fi

echo "== Step 1: Scanning direct children of $SEARCH_ROOT =="
: > "$READY_FILE"
: > "$SKIPPED_LOG"
: > "$CONFLICTS_LOG"

ready_count=0
skipped_count=0
conflict_count=0

while IFS= read -r dir_path; do
  name="$(basename "$dir_path")"

  if [[ ! "$name" =~ ^c[0-9]{5} ]]; then
    printf '%s\n' "$name" >> "$SKIPPED_LOG"
    skipped_count=$((skipped_count + 1))
    continue
  fi

  new_path="$SEARCH_ROOT/$PREFIX$name"

  if [[ -e "$new_path" ]]; then
    printf '%s\t%s\n' "$dir_path" "$new_path" >> "$CONFLICTS_LOG"
    conflict_count=$((conflict_count + 1))
    continue
  fi

  printf '%s\t%s\n' "$dir_path" "$new_path" >> "$READY_FILE"
  ready_count=$((ready_count + 1))
done < <(find "$SEARCH_ROOT" -mindepth 1 -maxdepth 1 -type d)

echo "== Summary =="
echo "  Ready to prefix:    $ready_count"
echo "  Skipped (no match): $skipped_count  (see $SKIPPED_LOG)"
echo "  Name conflicts:     $conflict_count (see $CONFLICTS_LOG)"

if [[ "$MODE" == "dry-run" ]]; then
  echo
  echo "Dry run complete. No directories were renamed."
  echo "Review $READY_FILE and $SKIPPED_LOG, then rerun with: $0 rename"
  exit 0
fi

if [[ "$ready_count" -eq 0 ]]; then
  echo
  echo "Nothing ready to rename. Nothing to do."
  exit 0
fi

echo
read -r -p "About to prefix $ready_count directories under $SEARCH_ROOT with '$PREFIX'. Type YES to proceed: " confirm
if [[ "$confirm" != "YES" ]]; then
  echo "Aborted. No directories were renamed."
  exit 1
fi

echo "== Step 2: Renaming $ready_count directories =="
: > "$RENAMED_LOG"
renamed_count=0
while IFS=$'\t' read -r old_path new_path; do
  [[ -z "$old_path" ]] && continue
  if mv -n -- "$old_path" "$new_path"; then
    printf '%s\t%s\t%s\n' "$(date -Iseconds)" "$old_path" "$new_path" >> "$RENAMED_LOG"
    renamed_count=$((renamed_count + 1))
  else
    echo "ERROR renaming '$old_path' -> '$new_path'" >&2
  fi
done < "$READY_FILE"

echo "Renamed $renamed_count / $ready_count directories. See $RENAMED_LOG"

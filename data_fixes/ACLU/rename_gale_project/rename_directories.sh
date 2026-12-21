#!/usr/bin/env bash

#   ./rename_directories.sh dry-run    # reporting only
#   ./rename_directories.sh rename     # actual renaming

set -euo pipefail

# === CONFIGURE BEFORE RUNNING ===
SEARCH_ROOT="/media/archives/MC001 (Gale project)/MC001.01"   # directory to replace files in
CSV_FILE="./MC001.01_combined_clean.csv"
# ==================================

WORKDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLEAN_CSV="$WORKDIR/mc001_clean.tsv"
INDEX_FILE="$WORKDIR/dir_index.tsv"
MISSING_LOG="$WORKDIR/missing.log"
CONFLICTS_LOG="$WORKDIR/conflicts.log"
AMBIGUOUS_LOG="$WORKDIR/ambiguous.log"
RENAMED_LOG="$WORKDIR/renamed.log"
READY_FILE="$WORKDIR/ready.tsv"

MODE="${1:-}"
if [[ "$MODE" != "dry-run" && "$MODE" != "rename" ]]; then
  echo "Usage: $0 {dry-run|rename}" >&2
  exit 1
fi

if [[ ! -d "$SEARCH_ROOT" ]]; then
  echo "ERROR: SEARCH_ROOT '$SEARCH_ROOT' does not exist or is not a directory." >&2
  exit 1
fi

if [[ ! -f "$CSV_FILE" ]]; then
  echo "ERROR: CSV file '$CSV_FILE' not found." >&2
  exit 1
fi

echo "== Step 1: Cleaning CSV =="
# CSV says "Volume 1" / "Volume 159A" but on disk the directories are
# "Volume_0001" / "Volume_0159A". Skip .DS_Store junk rows.
sed '1s/^\xef\xbb\xbf//' "$CSV_FILE" | tr -d '\r' | tail -n +2 \
  | awk -F',' 'BEGIN{OFS="\t"}
      $1 == ".DS_Store" {next}
      $1 ~ /^Volume [0-9]+[A-Za-z]?$/ {
        s=$1; sub(/^Volume /,"",s)
        letter=""
        if (s ~ /[A-Za-z]$/) { letter=substr(s,length(s)); s=substr(s,1,length(s)-1) }
        $1=sprintf("Volume_%04d%s", s, letter)
      }
      $1 ~ /^Volume / { gsub(/ /,"_",$1) }  # ranges ("Volume 2395-2396") and notes ("Volume 2400 incomplete")
      {print $1, $2}' > "$CLEAN_CSV"
csv_rows=$(wc -l < "$CLEAN_CSV")
echo "  $csv_rows rows to process"

echo "== Step 2: Indexing directories under $SEARCH_ROOT =="
: > "$INDEX_FILE"
while IFS= read -r dir_path; do
  printf '%s\t%s\n' "$(basename "$dir_path")" "$dir_path" >> "$INDEX_FILE"
done < <(find "$SEARCH_ROOT" -mindepth 1 -type d)
echo "  Indexed $(wc -l < "$INDEX_FILE") directories"

echo "== Step 3: Matching CSV rows against index =="
: > "$MISSING_LOG"
: > "$CONFLICTS_LOG"
: > "$AMBIGUOUS_LOG"
: > "$READY_FILE"

ready_count=0
missing_count=0
conflict_count=0
ambiguous_count=0

while IFS=$'\t' read -r old_name new_name; do
  [[ -z "$old_name" ]] && continue

  matches="$(awk -F'\t' -v name="$old_name" '$1 == name {print $2}' "$INDEX_FILE")"

  if [[ -z "$matches" ]]; then
    printf '%s\t%s\n' "$old_name" "$new_name" >> "$MISSING_LOG"
    missing_count=$((missing_count + 1))
    continue
  fi

  match_count="$(printf '%s\n' "$matches" | grep -c '^')"

  if [[ "$match_count" -gt 1 ]]; then
    {
      printf '%s\t%s\t' "$old_name" "$new_name"
      printf '%s\n' "$matches" | tr '\n' '|'
      printf '\n'
    } >> "$AMBIGUOUS_LOG"
    ambiguous_count=$((ambiguous_count + 1))
    continue
  fi

  old_path="$matches"
  parent_dir="$(dirname "$old_path")"
  new_path="$parent_dir/$new_name"

  if [[ -e "$new_path" ]]; then
    printf '%s\t%s\t%s\t%s\n' "$old_name" "$new_name" "$old_path" "$new_path" >> "$CONFLICTS_LOG"
    conflict_count=$((conflict_count + 1))
    continue
  fi

  printf '%s\t%s\n' "$old_path" "$new_path" >> "$READY_FILE"
  ready_count=$((ready_count + 1))
done < "$CLEAN_CSV"

echo "== Summary =="
echo "  Ready to rename: $ready_count"
echo "  Missing source:  $missing_count   (see $MISSING_LOG)"
echo "  Name conflicts:  $conflict_count  (see $CONFLICTS_LOG)"
echo "  Ambiguous match: $ambiguous_count (see $AMBIGUOUS_LOG)"

if [[ "$MODE" == "dry-run" ]]; then
  echo
  echo "Dry run complete. No directories were renamed."
  echo "Review the log files above, then rerun with: $0 rename"
  exit 0
fi

if [[ "$ready_count" -eq 0 ]]; then
  echo
  echo "Nothing ready to rename. Nothing to do."
  exit 0
fi

echo
read -r -p "About to rename $ready_count directories under $SEARCH_ROOT. Type YES to proceed: " confirm
if [[ "$confirm" != "YES" ]]; then
  echo "Aborted. No directories were renamed."
  exit 1
fi

echo "== Step 4: Renaming $ready_count directories =="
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

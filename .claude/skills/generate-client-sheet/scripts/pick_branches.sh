#!/usr/bin/env bash
# Usage: pick_branches.sh OWNER REPO START_DATE END_DATE [MAX_BRANCHES]
# Picks the fewest branches whose commits (in the date range) cover every commit on every branch.
# Integration branches (where others were merged: staging, main, release...) naturally win the greedy pick.
set -euo pipefail
owner=$1 repo=$2 start=$3 end=$4 max=${5:-5}
since="${start}T00:00:00Z"
until="$(date -u -d "$end +1 day" +%Y-%m-%d)T00:00:00Z"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

gh api "repos/$owner/$repo/branches?per_page=100" --paginate --jq '.[].name' | while read -r b; do
  f="$dir/$(printf %s "$b" | base64 | tr '/+' '_-')"
  gh api "repos/$owner/$repo/commits?sha=$b&since=$since&until=$until&per_page=100" --paginate \
    --jq '.[] | "\(.sha) \(.author.login // .commit.author.name)"' > "$f.c" || true
  [ -s "$f.c" ] && { cut -d' ' -f1 "$f.c" | sort -u > "$f"; echo "$b" > "$f.name"; }
  rm -f "$f.c"
done

ls "$dir"/*.name >/dev/null 2>&1 || { echo "NO_COMMITS"; exit 0; }
cat $(ls "$dir"/* | grep -v '\.name$') | sort -u > "$dir/all.txt"
total=$(wc -l < "$dir/all.txt")
: > "$dir/covered.txt"
picked=()
while [ "$(wc -l < "$dir/covered.txt")" -lt "$total" ]; do
  best="" bestn=0
  for n in "$dir"/*.name; do
    f=${n%.name}
    gain=$(comm -23 "$f" "$dir/covered.txt" | wc -l)
    if [ "$gain" -gt "$bestn" ] || { [ "$gain" -eq "$bestn" ] && [ "$gain" -gt 0 ] && grep -qE '^(staging|main|master|develop|dev|release)' "$n"; }; then
      best=$f; bestn=$gain
    fi
  done
  [ -z "$best" ] && break
  picked+=("$(cat "$best.name")")
  sort -u "$dir/covered.txt" "$best" -o "$dir/covered.txt"
done

covered=$(wc -l < "$dir/covered.txt")
echo "TOTAL_COMMITS=$total COVERED=$covered BRANCHES_NEEDED=${#picked[@]} MAX=$max"
printf 'BRANCH %s\n' "${picked[@]}"
[ "${#picked[@]}" -le "$max" ] || echo "OVER_LIMIT: needs ${#picked[@]} branches, split the repo across sprints or ask the user"

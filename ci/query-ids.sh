#!/usr/bin/env bash
# Compares X's live query IDs with the fallbacks built into unrager, and opens a
# GitHub issue (or comments on the open one) when they differ. Runs on Mondays
# from unrager-query-ids.timer.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

WORK="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/unrager-query-ids.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
git -C "$ROOT" fetch -q origin master
unpack origin/master "$WORK/src"
cd "$WORK/src"
cargo +stable build -q --release --example check_query_ids
code=0
./target/release/examples/check_query_ids >"$WORK/diff.txt" 2>&1 || code=$?
cat "$WORK/diff.txt"
[ $code != 0 ] || exit 0

{
  echo "X's live query IDs differ from \`FALLBACK_QUERY_IDS\` in \`src/gql/query_ids.rs\` (exit code $code: 1 is rotated or missing operations, 2 is a broken scraper)."
  echo; echo '```'; head -c 8192 "$WORK/diff.txt"; echo; echo '```'; echo
  echo "Put the live values in \`src/gql/query_ids.rs\` and \`examples/check_query_ids.rs\`, then ship a patch release (\`CLAUDE.md\` has the steps)."
} >"$WORK/body.md"
R=(-R guitaripod/unrager)
gh label create query-ids "${R[@]}" --color d93f0b --description "fallback query IDs drifted from live" 2>/dev/null || true
open="$(gh issue list "${R[@]}" --label query-ids --state open --json number --jq '.[0].number // empty')"
if [ -n "$open" ]; then gh issue comment "$open" "${R[@]}" --body-file "$WORK/body.md"
else gh issue create "${R[@]}" --title "query IDs drifted from fallbacks" --label query-ids --body-file "$WORK/body.md"; fi

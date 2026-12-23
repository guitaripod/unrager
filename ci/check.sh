#!/usr/bin/env bash
# Every check a commit has to pass, on arch and on the Mac at the same time:
# formatting, lints in all three flavors, the Rust, extension and UnragerKit
# tests, and what crates.io would receive.
#
#   ci/check.sh [commit]      default HEAD; uncommitted changes are not seen
#   ci/check.sh --no-mac      only what runs here
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MAC_TOO=1
[ "${1:-}" = "--no-mac" ] && { MAC_TOO=0; shift; }
COMMIT="$(git -C "$ROOT" rev-parse --verify "${1:-HEAD}^{commit}")"
WORK="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/unrager-check.XXXXXX")"
MAC_WORK="Library/Caches/unrager-check-$COMMIT-$$"
LOGS="$WORK/logs"; mkdir -p "$LOGS"
cleanup() {
  rm -rf "$WORK"
  [ $MAC_TOO = 0 ] || ssh "$MAC" "rm -rf '$MAC_WORK'" || true
}
trap cleanup EXIT

export CARGO_TERM_COLOR=never RUSTFLAGS="-D warnings"

rust_here() {
  cd "$WORK/src"
  ulimit -n 4096
  cargo +stable fmt --all -- --check
  local flavor
  for flavor in "${FLAVORS[@]}"; do
    cargo +stable clippy --workspace --all-targets $(features "$flavor") -- -D warnings
  done
  cargo +stable test --workspace --all-targets
}

extension() { cd "$WORK/src" && node --test browser/test/*.test.mjs; }

# The full dry run of `unrager` needs its `unrager-model` on crates.io, so
# before a release only its file list can be checked.
packages() {
  cd "$WORK/src"
  export CARGO_TARGET_DIR="$WORK/package-target"
  cargo +stable publish --dry-run --allow-dirty -p unrager-model
  local version
  version="$(cargo +stable metadata --format-version=1 --no-deps | jq -r '.packages[]|select(.name=="unrager-model").version')"
  if curl -sfL -o /dev/null "https://crates.io/api/v1/crates/unrager-model/$version"; then
    cargo +stable publish --dry-run --allow-dirty -p unrager
  else
    cargo +stable package --list --allow-dirty -p unrager
  fi
}

on_mac() {
  unpack_on_mac "$COMMIT" "$MAC_WORK"
  ssh "$MAC" "bash -lc 'set -euo pipefail
    export PATH=\"\$HOME/.cargo/bin:\$PATH\" RUSTFLAGS=\"-D warnings\" CARGO_TERM_COLOR=never
    cd \"$MAC_WORK\"; ulimit -n 4096
    nice -n 5 cargo +stable clippy --workspace --all-targets -- -D warnings
    nice -n 5 cargo +stable test --workspace --all-targets
    cd UnragerKit && nice -n 5 swift test'"
}

say "checking $(git -C "$ROOT" log -1 --format='%h %s' "$COMMIT")"
unpack "$COMMIT" "$WORK/src"
job rust rust_here
job extension extension
job packages packages
[ $MAC_TOO = 0 ] || job mac on_mac
finish_jobs
say "all checks passed"

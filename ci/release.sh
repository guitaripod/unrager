#!/usr/bin/env bash
# Releases a version from here: checks it, builds the twelve downloads (Linux in
# an old Ubuntu so they run on older systems, macOS on the Mac), tries them out,
# then pushes master and the tag, makes the GitHub release with the changelog as
# its text, and publishes both crates.
#
#   git tag 1.2.3 && ci/release.sh 1.2.3
#   ci/release.sh 1.2.3 --build-only      stops before anything is public
#
# Nothing is public until every check and build has passed. A release that
# stopped part way is finished by running it again: what is already out is
# skipped. The crates.io login is cargo's own (`cargo login`).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

VERSION="${1:?usage: ci/release.sh VERSION [--build-only]}"
BUILD_ONLY=0; [ "${2:-}" = "--build-only" ] && BUILD_ONLY=1
REPO=guitaripod/unrager
IMAGE=localhost/unrager-build
WORK="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/unrager-release.XXXXXX")"
MAC_WORK="Library/Caches/unrager-release-$VERSION-$$"
LOGS="$WORK/logs"; DIST="$WORK/dist"; mkdir -p "$LOGS" "$DIST"
cleanup() { rm -rf "$WORK"; ssh "$MAC" "rm -rf '$MAC_WORK'" || true; }
trap cleanup EXIT

cd "$ROOT"
COMMIT="$(git rev-parse --verify "refs/tags/$VERSION^{commit}")" || die "there is no tag $VERSION"
git merge-base --is-ancestor "$COMMIT" master || die "$VERSION is not on master"
grep -q "^version = \"$VERSION\"" <(git show "$COMMIT:Cargo.toml") || die "Cargo.toml at $VERSION names another version"
NOTES="$WORK/notes.md"
git show "$COMMIT:CHANGELOG.md" | awk -v v="## [$VERSION]" 'index($0,v)==1{f=1;next} /^## \[/{f=0} f' | sed '/./,$!d' >"$NOTES"
[ -s "$NOTES" ] || die "CHANGELOG.md has no section for $VERSION"

# Builds and packs all flavors of the given targets in the current folder.
BUILD_TARGETS="$(declare -f features asset)"'
build_targets() {
  local version="$1" out="$2"; shift 2
  local target flavor
  mkdir -p "$out"
  for target in "$@"; do for flavor in full tui cli; do
    cargo build --locked --release --target "$target" $(features "$flavor")
    if grep -aq "git-lfs.github.com/spec" "target/$target/release/unrager"; then
      echo "$flavor $target carries an LFS pointer instead of a picture"; exit 1
    fi
    tar czf "$out/$(asset "$version" "$flavor" "$target")" -C "target/$target/release" unrager
  done; done
}'

linux_builds() {
  podman build -q --pull=newer --layers -t "$IMAGE" -f ci/Containerfile ci
  podman run --rm -v "$WORK/src:/src:Z" -v "$DIST:/dist:Z" -w /src -e CARGO_TERM_COLOR=never "$IMAGE" \
    bash -euo pipefail -c "$BUILD_TARGETS
build_targets $VERSION /dist x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu"
  podman image prune -f >/dev/null
}

# What every download must do on a machine that has never seen unrager.
TRY='
try() {
  ./unrager --version; ./unrager --help >/dev/null
  if [ "$1" = full ]; then ./unrager serve --help >/dev/null; ./unrager setup --help >/dev/null; fi
}'

mac_builds() {
  unpack_on_mac "$COMMIT" "$MAC_WORK"
  ssh "$MAC" "cat > '$MAC_WORK/build.sh'" <<<"set -euo pipefail
export PATH=\"\$HOME/.cargo/bin:\$PATH\" CARGO_TERM_COLOR=never RUSTUP_TOOLCHAIN=stable
$BUILD_TARGETS
$TRY
build_targets $VERSION dist aarch64-apple-darwin x86_64-apple-darwin
for flavor in full tui cli; do
  mkdir -p try && tar xzf \"dist/\$(asset $VERSION \$flavor aarch64-apple-darwin)\" -C try
  (cd try && try \$flavor)
done"
  ssh "$MAC" "cd '$MAC_WORK' && nice -n 5 bash build.sh"
  scp -q "$MAC:$MAC_WORK/dist/*.tar.gz" "$DIST/"
}

try_on() {
  local distro="$1" flavor
  for flavor in "${FLAVORS[@]}"; do
    podman run --rm -v "$DIST:/dist:ro,Z" "$distro" sh -euc "$TRY
cd /tmp; tar xzf /dist/$(asset "$VERSION" "$flavor" x86_64-unknown-linux-gnu); try $flavor"
  done
}

publish_crate() {
  local crate="$1"
  if curl -sfL -o /dev/null "https://crates.io/api/v1/crates/$crate/$VERSION"; then
    echo "$crate $VERSION is on crates.io already"; return
  fi
  (cd "$WORK/src" && CARGO_TARGET_DIR="$WORK/publish-target" cargo +stable publish --allow-dirty -p "$crate")
}

say "building $VERSION ($(git rev-parse --short "$COMMIT"))"
unpack "$COMMIT" "$WORK/src"
job checks "$ROOT/ci/check.sh" "$COMMIT"
job linux-builds linux_builds
job mac-builds mac_builds
finish_jobs || die "nothing was published"

say "trying the downloads"
for distro in debian:12 ubuntu:24.04 archlinux:latest; do
  job "try-${distro%%:*}" try_on "docker.io/library/$distro"
done
finish_jobs || die "nothing was published"
(cd "$DIST" && sha256sum ./*.tar.gz | sed 's|\./||' >SHA256SUMS && cat SHA256SUMS)
[ "$(wc -l <"$DIST/SHA256SUMS")" = 12 ] || die "expected twelve downloads"
[ $BUILD_ONLY = 0 ] || { say "built, nothing published"; exit 0; }

say "publishing"
git push origin master "refs/tags/$VERSION"
if gh release view "$VERSION" -R "$REPO" >/dev/null 2>&1; then
  echo "the GitHub release exists already"
else
  gh release create "$VERSION" -R "$REPO" --verify-tag --title "$VERSION" --notes-file "$NOTES" "$DIST"/*.tar.gz "$DIST/SHA256SUMS"
fi
publish_crate unrager-model
publish_crate unrager
say "$VERSION is out: https://github.com/$REPO/releases/tag/$VERSION"

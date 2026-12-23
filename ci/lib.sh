# Shared by the scripts in this folder: where things are and how a commit gets
# to the Mac.

ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
MAC="${UNRAGER_MAC:-mac}"
FLAVORS=(full tui cli)

say() { printf '\033[1m== %s\033[0m\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# The cargo flags of a flavor.
features() {
  case "$1" in
    full) ;;
    tui) echo "--no-default-features --features tui" ;;
    cli) echo "--no-default-features" ;;
  esac
}

# The name a flavor's download has carried since the first release.
# install.sh and `unrager update` look for exactly this.
asset() {
  local version="$1" flavor="$2" target="$3"
  if [ "$flavor" = full ]; then echo "unrager-$version-$target.tar.gz"
  else echo "unrager-$version-$flavor-$target.tar.gz"; fi
}

# Unpacks a commit, large files included, into a folder here.
unpack() { mkdir -p "$2" && git -C "$ROOT" archive "$1" | tar x -C "$2"; }

# Unpacks a commit into a folder on the Mac, whose path is relative to its home.
unpack_on_mac() {
  git -C "$ROOT" archive "$1" | ssh "$MAC" "rm -rf '$2' && mkdir -p '$2' && tar x -C '$2'"
}

# Waits for every job started with `job` and names the ones that failed.
declare -A JOBS=()
job() {
  local name="$1"; shift
  "$@" >"$LOGS/$name.log" 2>&1 &
  JOBS[$!]="$name"
}
finish_jobs() {
  local pid failed=0
  for pid in "${!JOBS[@]}"; do
    if wait "$pid"; then echo "ok      ${JOBS[$pid]}"
    else failed=1; echo "FAILED  ${JOBS[$pid]}"; tail -n 25 "$LOGS/${JOBS[$pid]}.log" | sed 's/^/        /'; fi
  done
  JOBS=()
  return $failed
}

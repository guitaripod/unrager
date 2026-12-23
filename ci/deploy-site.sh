#!/usr/bin/env bash
# Deploys unrager.com from the site/ of a commit (default HEAD): draws the share
# card again, stamps the asset addresses so browsers drop their old copies, and
# uploads to Cloudflare Pages with wrangler's own login.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

COMMIT="$(git -C "$ROOT" rev-parse --verify "${1:-HEAD}^{commit}")"
SHA="${COMMIT::8}"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
unpack "$COMMIT" "$WORK"
cd "$WORK"
python3 site/og/render.py
sed -i -e "s|href=\"/style\.css\"|href=\"/style.css?v=$SHA\"|" \
       -e "s|src=\"/site\.js\"|src=\"/site.js?v=$SHA\"|" \
       -e "s|https://unrager\.com/og\.png|https://unrager.com/og.png?v=$SHA|g" site/public/index.html
[ "$(grep -c "?v=$SHA" site/public/index.html)" -ge 3 ] || die "the page's asset addresses were not stamped"
cd site
wrangler pages deploy public --project-name=unrager --branch=main --commit-hash="$COMMIT" --commit-dirty=true

#!/usr/bin/env bash
# Git subdirectory casks must resolve offline without an HTTP redirect probe.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d /tmp/mt-git-cask.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
export MALT_PREFIX="$tmp" MALT_CACHE="$tmp/cache" MALT_OFFLINE=1
mkdir -p "$MALT_CACHE/api"
cat >"$MALT_CACHE/api/cask_samples.json" <<'JSON'
{"token":"samples","version":"latest","sha256":"no_check",
 "url":"https://example.invalid/assets.git",
 "url_specs":{"branch":"main","only_path":"assets/type"},
 "artifacts":[{"font":["Sample.ttf"]}]}
JSON
out=$(zig-out/bin/malt install --dry-run --cask samples 2>&1)
echo "$out"
grep -Fq '(tar_gz)' <<<"$out"

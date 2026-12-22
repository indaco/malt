#!/usr/bin/env bash
# Regression: a git subtree cask (a `.git` URL with `url_specs` branch and
# only_path) resolves as a tar.gz with no HTTP redirect probe. The probe would
# GET the repository URL, which is not the artefact.
#
# Hermetic: the cask document lives under `$MALT_CACHE/api`, and
# `MALT_OFFLINE=1` makes any probe fail, so the dry run reaches its line only
# when malt resolved the type without the network.
#
# Requirements: built malt at $MALT_BIN or zig-out/bin/mt.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BIN="${MALT_BIN:-$ROOT/zig-out/bin/mt}"
[[ -x "$BIN" ]] || {
  echo "build malt first: zig build" >&2
  exit 2
}

PREFIX=""
trap '[[ -n "$PREFIX" ]] && command rm -rf "$PREFIX"' EXIT
PREFIX=$(mktemp -d /tmp/mt_cask_git_subtree.XXXXXX)
export MALT_PREFIX="$PREFIX"
export MALT_CACHE="$PREFIX/cache"
export MALT_OFFLINE=1
export NO_COLOR=1
export MALT_NO_EMOJI=1
mkdir -p "$MALT_CACHE/api"

cat >"$MALT_CACHE/api/cask_samples.json" <<'JSON'
{"token":"samples","version":"latest","sha256":"no_check",
 "url":"https://example.invalid/assets.git",
 "url_specs":{"branch":"main","only_path":"assets/type"},
 "artifacts":[{"font":["Sample.ttf"]}]}
JSON
rc=0
out=$("$BIN" install --dry-run --cask samples 2>&1) || rc=$?
expected='Dry run: would install cask samples latest (tar_gz) from https://example.invalid/assets.git'
if [[ $rc -ne 0 || "$out" != *"$expected"* ]]; then
  printf '  FAIL: git subtree cask did not resolve offline (rc=%s): %s\n' "$rc" "$out" >&2
  exit 1
fi
printf '  ok: git subtree cask resolves as tar_gz offline\n'

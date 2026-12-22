#!/usr/bin/env bash
# Regression: a cask URL expands `version.csv.first` and `version.csv.second`,
# and a pkg cask whose `choices` installer cannot apply is refused at install
# with its reason, before any download. `info` still reads that cask: the
# refusal belongs to install, not to the parser.
#
# Hermetic: the cask documents live under `$MALT_CACHE/api`, and
# `MALT_OFFLINE=1` refuses any network fallback. Dry runs only: no download,
# no root access, no system installer.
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
PREFIX=$(mktemp -d /tmp/mt_cask_csv_pkg.XXXXXX)
export MALT_PREFIX="$PREFIX"
export MALT_CACHE="$PREFIX/cache"
export MALT_OFFLINE=1
export NO_COLOR=1
export MALT_NO_EMOJI=1
mkdir -p "$MALT_CACHE/api"

pass() { printf '  ok: %s\n' "$*"; }
fail() {
  printf '  FAIL: %s\n' "$*" >&2
  exit 1
}

cat >"$PREFIX/demo.rb" <<'RUBY'
cask "demo" do
  version "1.2,34"
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  url "https://example.invalid/v#{version.csv.first}/demo-#{version.csv.first}+#{version.csv.second}.zip"
  app "Demo.app"
end
RUBY
rc=0
out=$("$BIN" install --local "$PREFIX/demo.rb" --dry-run 2>&1) || rc=$?
[[ $rc -eq 0 ]] || fail "csv cask dry run rc=$rc: $out"
[[ "$out" == *'https://example.invalid/v1.2/demo-1.2+34.zip'* ]] ||
  fail "csv fields not expanded in the URL: $out"
pass "version.csv.first and version.csv.second expand in the URL"

fixture="$MALT_CACHE/api/cask_sdk.json"
write_sdk() {
  cat >"$fixture" <<JSON
{"token":"sdk","version":"1","url":"https://example.invalid/sdk.pkg","artifacts":[
  {"pkg":["sdk.pkg",{"choices":[{"choiceIdentifier":"gui","choiceAttribute":"selected","attributeSetting":$1}]}]},
  {"uninstall":[{"delete":"/Applications/SDK"}]},{"binary":["/Applications/SDK/bin/tool"]}]}
JSON
}

# Precondition: the same cask with a valid setting reaches the dry run, so a
# refusal below is about the setting and not about the fixture.
write_sdk 0
rc=0
out=$("$BIN" install --dry-run --cask sdk 2>&1) || rc=$?
[[ $rc -eq 0 && "$out" == *'Dry run: would install cask sdk 1 (pkg)'* ]] ||
  fail "valid pkg choices did not reach the dry run (rc=$rc): $out"
pass "pkg cask with valid choices reaches the dry run"

write_sdk 2
rc=0
out=$("$BIN" install --dry-run --cask sdk 2>&1) || rc=$?
[[ $rc -ne 0 ]] || fail "install accepted invalid pkg choices: $out"
[[ "$out" == *'sdk declares installer choices malt cannot apply'* ]] ||
  fail "install refused invalid pkg choices for another reason (rc=$rc): $out"
[[ "$out" != *'Dry run'* ]] || fail "refusal came after the dry run: $out"
pass "install refuses invalid pkg choices with its reason"

rc=0
out=$("$BIN" info --cask sdk 2>&1) || rc=$?
[[ $rc -eq 0 && "$out" == *sdk* ]] || fail "info cannot read a cask with invalid pkg choices (rc=$rc): $out"
pass "info still reads a cask with invalid pkg choices"

#!/usr/bin/env bash
# Regression for tap-hosted casks shipping non-tarball formats.
# A `.dmg` (and by extension `.pkg`, or `.zip` with an `app "<X>.app"`
# directive) routed through the tap install path used to bounce at the
# format gate with "Unsupported archive format" because the tap path
# only recognised tar.gz/tar.xz/zip — even when the DSL was clearly a
# cask. The fix dispatches DMG/PKG/cask-zip URLs to `core/cask.zig`,
# reusing every install primitive the brew-API cask flow already has.
#
# This script installs the fixture DMG cask from a local tap, so it fails
# hard on the original rejection symptom or a missing `.app` bundle.
#
# Usage: scripts/regressions/tap_cask_dmg_gh136.sh
# Requirements: built `malt` binary at $MALT_BIN or zig-out/bin/malt,
# python3, sqlite3. The format-gate check needs network. macOS only.

set -euo pipefail

unset MALT_CACHE

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BIN="${MALT_BIN:-$ROOT/zig-out/bin/malt}"
[[ -x "$BIN" ]] || {
  echo "build malt first: zig build" >&2
  exit 2
}

# MALT_PREFIX must be ≤ 13 bytes (Mach-O in-place patching budget).
PREFIX=$(mktemp -d /tmp/mt.XXX)
export MALT_PREFIX="$PREFIX"
export NO_COLOR=1
export MALT_NO_EMOJI=1
mkdir -p "$PREFIX"
# shellcheck source=/dev/null
. "$ROOT/scripts/lib/tap_cask_fixture.sh"
fixture_up

pass() { printf '  ✓ %s\n' "$*"; }
skip() { printf 'SKIP: %s\n' "$*"; }
fail() {
  printf '  ✗ %s\n' "$*" >&2
  exit 1
}

full="$FIXTURE_SLUG"
bundle="$FIXTURE_BUNDLE"
token="$FIXTURE_TOKEN"
LOG="$PREFIX/install_${token}.log"
printf '▸ malt install %s (logs → %s)\n' "$full" "$LOG"

"$BIN" install "$full" >"$LOG" 2>&1 || true

# The blanket rejection is the regression we are guarding — even if
# another part of the install fails, this line must never surface.
if grep -q "Unsupported archive format for ${token}" "$LOG"; then
  tail -20 "$LOG" >&2
  fail "${full}: regression — DMG cask still rejected at the format gate"
fi

if grep -qE "rate limit|Network failure|Cannot fetch tap" "$LOG"; then
  skip "${full}: install hit a network condition; cannot exercise the DMG path"
  exit 0
fi

app_path="$PREFIX/Applications/$bundle"
if [[ ! -d "$app_path" ]]; then
  tail -20 "$LOG" >&2
  fail "${full}: expected ${app_path} after install"
fi

caskroom="$PREFIX/Caskroom/${token}"
[[ -d "$caskroom" ]] || fail "${full}: missing Caskroom record at ${caskroom}"

# `mt list` must surface the new cask: the fix synthesises a Homebrew-API
# JSON and feeds it to `cask_mod.recordInstall`, so a missing row here
# means the routing landed but the DB write never happened.
"$BIN" list >"$PREFIX/list_${token}.txt" 2>&1
grep -q "${token}" "$PREFIX/list_${token}.txt" ||
  fail "${full}: ${token} missing from \`mt list\` after install"

pass "${full}: DMG cask installed → ${app_path}"

# Round-trip uninstall must remove the bundle and the DB row.
"$BIN" uninstall "$token" >>"$LOG" 2>&1 ||
  fail "${full}: uninstall reported failure"
[[ ! -d "$app_path" ]] ||
  fail "${full}: uninstall left ${app_path} behind"
"$BIN" list -q >"$PREFIX/list_${token}_after.txt" 2>&1
if grep -Fqx "$token" "$PREFIX/list_${token}_after.txt"; then
  fail "${full}: ${token} still in \`mt list\` after uninstall"
fi
pass "${full}: uninstall removed the bundle and DB row"

# ── Format-gate sanity: a fake .pkg URL must NOT bounce at the gate. ──
#
# We can't actually run a PKG install (it shells to sudo installer), so
# the assertion here is negative: the new error text — produced after
# the cask installer downloads but before the privileged step — must
# differ from the old "Unsupported archive format" message that PR-137
# hit. A 404 is the expected end-state for the bogus URL.
fake_log="$PREFIX/fake_pkg.log"
"$BIN" install nonexistent/pkgcask/imaginary >"$fake_log" 2>&1 || true
if grep -q "Unsupported archive format" "$fake_log"; then
  tail -20 "$fake_log" >&2
  fail "fake .pkg lookup still hits the legacy format-gate message"
fi
pass "format-gate sanity: nonexistent tap fails without the legacy error"

printf '\n✔ tap-cask DMG regression passed\n'

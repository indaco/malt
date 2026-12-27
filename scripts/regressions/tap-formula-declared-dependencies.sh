#!/usr/bin/env bash
# Regression for `depends_on` on tap and local formulas.
#
# Tap formulas name their runtime dependencies in the `.rb`, not in the
# JSON API. The tap install path never read them, so a formula declaring
# `depends_on "flac"` installed as a bare binary with none of the
# libraries it links against — and `mt cleanup` then saw those libraries
# as orphans and reaped them.
#
# Asserts three things on a local `.rb` (no network, no live tap):
#   1. `--dry-run` names every declared dependency it would pull in.
#   2. `:build` and `:optional` deps are NOT named — Homebrew installs
#      neither by default, so neither describes the keg on disk.
#   3. A dependency that cannot be resolved fails the install rather than
#      landing a keg linked against libraries that are absent.
#
# Usage: scripts/regressions/tap-formula-declared-dependencies.sh
# Requirements: built `malt` at $MALT_BIN or zig-out/bin/malt. Offline.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BIN="${MALT_BIN:-$ROOT/zig-out/bin/malt}"
[[ -x "$BIN" ]] || {
  echo "build malt first: zig build" >&2
  exit 2
}

# MALT_PREFIX must be ≤ 13 bytes (Mach-O in-place patching budget).
unset MALT_CACHE MALT_OFFLINE
PREFIX=$(mktemp -d /tmp/mt.XXX)
export MALT_PREFIX="$PREFIX"
export NO_COLOR=1
export MALT_NO_EMOJI=1
mkdir -p "$PREFIX"
trap 'rm -rf "$PREFIX"' EXIT

pass() { printf '  ✓ %s\n' "$*"; }
fail() {
  printf '  ✗ %s\n' "$*" >&2
  exit 1
}

RB="$PREFIX/deptool.rb"
cat >"$RB" <<'FORMULA'
class Deptool < Formula
  desc "Fixture formula declaring a mix of dependency kinds"
  homepage "https://example.invalid/deptool"
  version "1.0.0"

  depends_on "flac"
  depends_on "libvorbis" => :recommended
  depends_on "cmake" => :build
  depends_on "lua" => :optional
  depends_on :xcode

  on_macos do
    on_arm do
      url "https://example.invalid/releases/download/v1.0.0/deptool-darwin-arm64"
      sha256 "0000000000000000000000000000000000000000000000000000000000000000"
    end
    on_intel do
      url "https://example.invalid/releases/download/v1.0.0/deptool-darwin-amd64"
      sha256 "0000000000000000000000000000000000000000000000000000000000000000"
    end
  end
end
FORMULA

# ── 1 + 2: the plan names runtime deps only ─────────────────────────────
LOG="$PREFIX/dryrun.log"
"$BIN" install --local "$RB" --dry-run >"$LOG" 2>&1 || {
  cat "$LOG" >&2
  fail "--dry-run on a local .rb reported a failure"
}

for dep in flac libvorbis; do
  grep -q "$dep" "$LOG" || {
    cat "$LOG" >&2
    fail "--dry-run did not name the runtime dependency '$dep'"
  }
done
pass "runtime and recommended dependencies appear in the plan"

for dep in cmake lua; do
  if grep -q "$dep" "$LOG"; then
    cat "$LOG" >&2
    fail "--dry-run named '$dep', which malt must not install by default"
  fi
done
pass "build-only and optional dependencies stay out of the plan"

# ── 3: an unresolvable dependency fails the install ─────────────────────
#
# The cache already holds the archive, so the run passes the download. Only the
# dependency layer can then refuse the formula. The keg exists at that point,
# so the refusal must also remove it.
mkdir -p "$PREFIX/cache/Tap" "$PREFIX/src/ghosttool-1.0.0"
printf 'prebuilt\n' >"$PREFIX/src/ghosttool-1.0.0/ghosttool"
chmod +x "$PREFIX/src/ghosttool-1.0.0/ghosttool"
COPYFILE_DISABLE=1 tar -czf "$PREFIX/ghost.tgz" -C "$PREFIX/src" ghosttool-1.0.0
SHA=$(shasum -a 256 "$PREFIX/ghost.tgz" | cut -d' ' -f1)
cp "$PREFIX/ghost.tgz" "$PREFIX/cache/Tap/$SHA.tar.gz"

RB2="$PREFIX/ghosttool.rb"
sed -e 's/Deptool/Ghosttool/' \
  -e 's/deptool/ghosttool/g' \
  -e 's/depends_on "flac"/depends_on "malt-no-such-dependency"/' \
  -e "s|url \".*\"|url \"https://example.invalid/ghosttool-1.0.0.tar.gz\"|" \
  -e "s/sha256 \".*\"/sha256 \"$SHA\"/" "$RB" >"$RB2"

export MALT_CACHE="$PREFIX/cache" MALT_OFFLINE=1

LOG2="$PREFIX/ghost.log"
if "$BIN" install --local "$RB2" >"$LOG2" 2>&1; then
  cat "$LOG2" >&2
  fail "a formula depending on a nonexistent package installed anyway"
fi
grep -qi "depend" "$LOG2" || {
  cat "$LOG2" >&2
  fail "install failed without naming the dependency layer"
}
[[ ! -e "$PREFIX/Cellar/ghosttool" ]] || fail "refused install left a keg behind"
pass "an unresolvable dependency fails the install and leaves no keg"

printf '\n✔ tap formula dependency regression passed\n'

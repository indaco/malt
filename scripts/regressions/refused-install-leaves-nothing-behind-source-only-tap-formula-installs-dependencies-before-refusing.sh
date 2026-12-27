#!/usr/bin/env bash
# Regression: a refused source-only formula must leave the prefix as it was.
#
# Asserts, offline:
#   1. the source-build refusal comes before any dependency install.
#   2. the refusal leaves no Cellar/<name>.
#   3. a later `install --formula <name>` is not reported as installed.
#   4. an empty Cellar/<name> left by an older malt is not read as installed.
#
# Usage: scripts/regressions/<this file>
# Requirements: MALT_BIN, or a zig toolchain to build malt.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
unset MALT_CACHE MALT_PREFIX MALT_OFFLINE
BIN="${MALT_BIN:-$ROOT/zig-out/bin/malt}"
if [[ -z "${MALT_BIN:-}" ]]; then
  (cd "$ROOT" && zig build) || {
    echo "FAIL: could not build malt" >&2
    exit 1
  }
fi

PREFIX=""
trap '[[ -z "$PREFIX" ]] || rm -rf "$PREFIX"' EXIT
PREFIX=$(mktemp -d /tmp/mt.XXXXXX)
mkdir -p "$PREFIX"/{cache/Tap,db,tmp,w/src-1.0/src}

echo 'int main(void){return 0;}' >"$PREFIX/w/src-1.0/src/main.c"
COPYFILE_DISABLE=1 tar -czf "$PREFIX/w/a.tgz" -C "$PREFIX/w" src-1.0
SHA=$(shasum -a 256 "$PREFIX/w/a.tgz" | cut -d' ' -f1)
# The cache already holds this entry, so malt never fetches the url below.
cp "$PREFIX/w/a.tgz" "$PREFIX/cache/Tap/$SHA.tar.gz"

formula() {
  cat >"$PREFIX/w/$1.rb" <<RUBY
class $2 < Formula
  url "https://example.invalid/a-1.0.tar.gz"
  version "1.0"
  sha256 "$SHA"
  $3
  def install
    system "make"
  end
end
RUBY
}
formula withdep Withdep 'depends_on "malt-no-such-dep"'
formula nodep Nodep ''

run() {
  env -i HOME="$PREFIX" PATH=/usr/bin:/bin NO_COLOR=1 MALT_PREFIX="$PREFIX" \
    MALT_CACHE="$PREFIX/cache" MALT_OFFLINE=1 "$BIN" "$@" 2>&1
}

failed=0
fail() {
  echo "FAIL: $1" >&2
  failed=1
}

out=$(run install --local "$PREFIX/w/withdep.rb") && fail "a source-only formula installed"
[[ "$out" == *"builds from source"* ]] || fail "not refused as a source build"
[[ "$out" != *"Installing 1 dependency"* ]] || fail "dependencies ran before the refusal"

out=$(run install --local "$PREFIX/w/nodep.rb") && fail "a source-only formula installed"
[[ "$out" == *"builds from source"* ]] || fail "nodep not refused as a source build"
[[ ! -e "$PREFIX/Cellar/nodep" ]] || fail "empty Cellar/nodep left behind"

mkdir -p "$PREFIX/Cellar/ghost"
for n in nodep ghost; do
  out=$(run install --formula "$n") && fail "$n reported as installed"
  [[ "$out" == *"not cached"* ]] || fail "$n did not reach the formula lookup"
done

[[ $failed -eq 0 ]] || exit 1
echo "OK: a refused install leaves nothing behind"

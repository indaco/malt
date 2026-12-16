#!/usr/bin/env bash
# Regression: `mt rollback <cask> --to <current>` must put the files back when
# the recorded version is current but its app is gone from disk.
#
# After a failed cask upgrade whose put-back also fails, the casks row is at
# the old version and the app is missing. malt names `mt rollback <cask> --to
# <old>` as the fix; that command used to print "already at" and exit 0 with
# nothing restored. A cask whose app is present, and a pkg cask whose cached
# file was pruned, must still get the no-op.
#
# Usage: scripts/regressions/rollback-restores-a-lost-cask-app-rollback-to-the-current-version-does-not-restore-a-lost-cask-app.sh
# Requirements: built `malt` at $MALT_BIN or zig-out/bin/malt; sqlite3, ditto,
# shasum. Offline: the archive sits in the cache, the URL host never resolves.

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BIN="${MALT_BIN:-$ROOT/zig-out/bin/malt}"
[[ -x "$BIN" ]] || {
  echo "build malt first: zig build" >&2
  exit 2
}
for tool in sqlite3 ditto shasum; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "this regression needs $tool on PATH" >&2
    exit 2
  }
done

PREFIX=$(mktemp -d /tmp/mt.XXXXXXXX)
trap 'rm -rf "$PREFIX"' EXIT
export MALT_PREFIX="$PREFIX" MALT_CACHE="$PREFIX/cache" MALT_APPDIR="$PREFIX/Applications"
export MALT_OFFLINE=1 NO_COLOR=1 MALT_NO_EMOJI=1
# The reinstall stages under <prefix>/tmp.
mkdir -p "$PREFIX"/{cache/Cask,Applications,db,tmp}

pass() { printf '  \xe2\x9c\x93 %s\n' "$*"; }
fail() {
  printf '  \xe2\x9c\x97 %s\n' "$*" >&2
  exit 1
}

DB="$PREFIX/db/malt.db"
"$BIN" list --quiet >/dev/null 2>&1 || true
[[ -f "$DB" ]] || fail "DB was not initialised by mt list"

make_zip() { # <version>
  rm -rf "$PREFIX/src"
  mkdir -p "$PREFIX/src/Test.app/Contents/MacOS"
  echo "$1" >"$PREFIX/src/Test.app/Contents/MacOS/test"
  ditto -c -k "$PREFIX/src" "$MALT_CACHE/Cask/box-$1.zip"
}

seed_row_and_history() { # <token> <version> <type> <app_path> [cache_path] [sha]
  local cache=${5:-$MALT_CACHE/Cask/$1-$2.$3} sha=${6:-}
  sqlite3 "$DB" "
    INSERT INTO casks(token,name,version,url,sha256,app_path)
      VALUES('$1','$1','$2','https://e.invalid/$2.$3','$sha','$4');
    INSERT INTO cask_versions(token,version,url,sha256,artifact_type,cache_path)
      VALUES('$1','$2','https://e.invalid/$2.$3','$sha','$3','$cache');"
}

make_zip 1.0
sha=$(shasum -a 256 "$MALT_CACHE/Cask/box-1.0.zip" | cut -d' ' -f1)
seed_row_and_history box 1.0 zip "$MALT_APPDIR/Test.app" "" "$sha"

out=$("$BIN" rollback box --to 1.0 --dry-run 2>&1) || fail "dry run: $out"
[[ ! -e $MALT_APPDIR/Test.app ]] || fail "the dry run changed the disk"
pass "dry run leaves the disk alone"

out=$("$BIN" rollback box --to 1.0 2>&1) || fail "restore: $out"
[[ -e $MALT_APPDIR/Test.app ]] || fail "the app is still missing: $out"
pass "--to <current> restores a lost app"

out=$("$BIN" rollback box --to 1.0 2>&1) || fail "no-op: $out"
[[ $out == *"already at 1.0"* ]] || fail "a present app was installed again: $out"
pass "a present app still gets the no-op"

rm -rf "$MALT_APPDIR/Test.app"
out=$("$BIN" rollback box 2>&1) || fail "bare rollback: $out"
[[ -e $MALT_APPDIR/Test.app ]] || fail "bare rollback did not restore: $out"
pass "bare rollback restores when history has no other version"

# A pkg records its cached file as app_path: a pruned cache is not a lost install.
seed_row_and_history pkgbox 1.0 pkg "$MALT_CACHE/Cask/pkgbox-1.0.pkg"
mkdir -p "$PREFIX/Caskroom/pkgbox/1.0"
out=$("$BIN" rollback pkgbox --to 1.0 </dev/null 2>&1) || fail "pruned pkg cache: $out"
[[ $out == *"already at 1.0"* ]] || fail "a pruned pkg cache reads as lost: $out"
pass "a pkg with a pruned cache still gets the no-op"

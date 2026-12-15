#!/usr/bin/env bash
# A DMG with a license agreement must install with no terminal to answer it.
# `hdiutil attach` shows the agreement and cancels when nothing accepts it.
# The install must also say that the agreement was not shown.
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
bin="${MALT_BIN:-$ROOT/zig-out/bin/malt}"
prefix=$(mktemp -d /tmp/mt.XXXXXXXX)
trap 'rm -rf "$prefix"' EXIT
export MALT_PREFIX="$prefix" MALT_CACHE="$prefix/cache" MALT_APPDIR="$prefix/Applications"
mkdir -p "$prefix/src/Test.app" "$MALT_CACHE"/{api,Cask}
echo payload >"$prefix/src/Test.app/marker"
image="$MALT_CACHE/Cask/test-license-1.dmg"
hdiutil create -quiet -fs HFS+ -srcfolder "$prefix/src" "$image"
python3 - "$prefix/license.plist" <<'PY'
import plistlib, sys
def resource(data):
    return [dict(Attributes="0x0000", ID="5000", Name="English", Data=data)]
labels = [b"English", b"Agree", b"Disagree", b"Print", b"Save", b"Test"]
strings = b"\x00\x06" + b"".join(bytes([len(s)]) + s for s in labels)
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"LPic": resource(bytes.fromhex("00000001000000000000")),
                   "STR#": resource(strings), "TEXT": resource(b"Fixture agreement")}, f)
PY
hdiutil udifrez "$image" -xml "$prefix/license.plist"
sha=$(shasum -a 256 "$image" | cut -d' ' -f1)
cat >"$MALT_CACHE/api/cask_test-license.json" <<JSON
{"token":"test-license","version":"1","url":"https://example.invalid/test.dmg","sha256":"$sha","artifacts":[{"app":["Test.app"]}]}
JSON
rc=0
out=$("$bin" --offline install --cask test-license </dev/null 2>&1) || rc=$?
[[ $rc -eq 0 ]] || fail "the install exited $rc: $out"
[[ $(cat "$MALT_APPDIR/Test.app/marker") == payload ]] || fail "the app was not installed"
[[ $(shasum -a 256 "$image" | cut -d' ' -f1) == "$sha" ]] || fail "the cached image changed"
[[ -z $(find "$prefix/tmp" -name 'cask_*' -print) ]] || fail "scratch files stayed in the prefix"
[[ $out == *"test-license comes with a license agreement that malt did not show"* ]] ||
  fail "the install did not name the agreement it skipped: $out"
echo "PASS: a licensed DMG installs unattended and the install names the skipped agreement"

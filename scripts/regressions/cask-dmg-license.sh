#!/usr/bin/env bash
# A DMG with a license resource must install offline without reading answers.
set -euo pipefail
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
"$bin" --offline install --cask test-license </dev/null
[[ $(cat "$MALT_APPDIR/Test.app/marker") == payload ]]
[[ $(shasum -a 256 "$image" | cut -d' ' -f1) == "$sha" ]]
[[ -z $(find "$prefix/tmp" -name 'cask_*' -print) ]]

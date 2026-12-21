#!/usr/bin/env bash
# An unpinned cask whose DMG embeds a license agreement must install and
# upgrade with no terminal to answer it. `hdiutil attach` cancels on the
# prompt when nothing accepts it. The install must name the agreement it
# skipped. The body is served gzip-encoded from loopback, so the script
# does not depend on how a plain-http download is framed.
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
bin="${MALT_BIN:-$ROOT/zig-out/bin/malt}"
# The hermetic CI job runs no build step, and `zig build test-bin` installs
# no binary.
if [[ -z "${MALT_BIN:-}" ]]; then
  (cd "$ROOT" && zig build >/dev/null 2>&1) || fail "could not build malt"
fi
[[ -x "$bin" ]] || fail "malt binary not found at $bin - run \"zig build\" first."
prefix=$(mktemp -d /tmp/mt.XXXXXXXX)
srv=""
trap '[[ -z $srv ]] || kill "$srv" 2>/dev/null; rm -rf "$prefix"' EXIT
export MALT_PREFIX="$prefix" MALT_CACHE="$prefix/cache" MALT_APPDIR="$prefix/Applications"
mkdir -p "$prefix/www" "$MALT_CACHE/api"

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

# make_image <name> <version> [--license]
make_image() {
  local src="$prefix/src-$1"
  mkdir -p "$src/Test.app/Contents/MacOS"
  printf '%s' "$2" >"$src/Test.app/Contents/MacOS/test"
  hdiutil create -quiet -fs HFS+ -srcfolder "$src" "$prefix/www/$1"
  [[ ${3:-} != --license ]] || hdiutil udifrez "$prefix/www/$1" -xml "$prefix/license.plist"
  gzip -n -k -f "$prefix/www/$1"
}

cat >"$prefix/server.py" <<'PY'
import http.server, sys, os
www = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = os.path.join(www, os.path.basename(self.path) + ".gz")
        if not os.path.exists(p):
            self.send_error(404)
            return
        body = open(p, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY

make_image plain-1.dmg 1.0
make_image licensed-2.dmg 2.0 --license
make_image cached-3.dmg 3.0
python3 "$prefix/server.py" "$prefix/port" "$prefix/www" &
srv=$!
for _ in $(seq 50); do
  [[ -s $prefix/port ]] && break
  sleep 0.1
done
port=$(cat "$prefix/port")

# seed_json <token> <version> <image> [sha256]
seed_json() {
  cat >"$MALT_CACHE/api/cask_$1.json" <<JSON
{"token":"$1","version":"$2","url":"http://127.0.0.1:$port/$3","sha256":"${4:-no_check}","artifacts":[{"app":["Test.app"]}]}
JSON
}

seed_json fresh 2.0 licensed-2.dmg
out=$("$bin" install --cask fresh </dev/null 2>&1) || fail "install: $out"
[[ $out == *"fresh comes with a license agreement that malt did not show"* ]] ||
  fail "the install did not name the agreement it skipped: $out"
"$bin" uninstall --cask fresh </dev/null >/dev/null 2>&1 || fail "uninstall failed"

# A download that fails is not done, in any progress mode.
seed_json gone 1.0 missing.dmg
out=$(MALT_PROGRESS=plain "$bin" install --cask gone </dev/null 2>&1) && fail "install of a missing artifact passed: $out"
[[ $out != *"gone: done"* ]] || fail "a failed download reported done: $out"

seed_json up 1.0 plain-1.dmg
"$bin" install --cask up </dev/null >/dev/null 2>&1 || fail "install of the unlicensed version failed"
seed_json up 2.0 licensed-2.dmg
out=$(MALT_PROGRESS=plain "$bin" upgrade --cask up </dev/null 2>&1) || fail "upgrade: $out"
[[ $out == *"up: starting"*"up: done"* ]] || fail "missing cask download progress: $out"
[[ $(cat "$MALT_APPDIR/Test.app/Contents/MacOS/test") == 2.0 ]] || fail "the old version is still in place: $out"
[[ -z $(find "$prefix/tmp" -name 'cask_*' -print 2>/dev/null) ]] || fail "scratch files stayed in the prefix"

# A pinned artifact that is already cached is not downloaded. The server no
# longer has it, so a download would fail. Plain mode closes the row with
# "done" and no "starting", as install and migrate do.
mkdir -p "$MALT_CACHE/Cask"
mv "$prefix/www/cached-3.dmg" "$MALT_CACHE/Cask/up-3.0.dmg"
rm "$prefix/www/cached-3.dmg.gz"
seed_json up 3.0 cached-3.dmg "$(shasum -a 256 "$MALT_CACHE/Cask/up-3.0.dmg" | cut -d' ' -f1)"
out=$(MALT_PROGRESS=plain "$bin" upgrade --cask up </dev/null 2>&1) || fail "cached upgrade: $out"
[[ $out == *"up: done"* && $out != *"up: starting"* ]] || fail "a cache hit did not close its row: $out"
[[ $(cat "$MALT_APPDIR/Test.app/Contents/MacOS/test") == 3.0 ]] || fail "the cached version is not in place: $out"
hdiutil info -plist >"$prefix/info.plist"
if grep -qF "$prefix/" "$prefix/info.plist"; then fail "an image stayed attached"; fi
echo "PASS: an unpinned licensed DMG installs and upgrades unattended"

#!/usr/bin/env bash
# Pin that a plain-http body arriving after its headers downloads intact.
#
# The streaming body copy handed std an unbuffered writer. For http:// the
# socket reader needs buffer space in that writer, so any body still on the
# wire when the headers were parsed tripped a std assertion and killed malt
# with exit 133 or 134. A small body is a race; a large body always failed.
#
# Pinned behaviour: for a small and a multi-megabyte body, a cask download
# over loopback http completes and the cached bytes match the pinned SHA256.
#
# Hermetic: loopback only. A python3 peer sends the headers, waits, then
# sends the body.
#
# Usage: scripts/regressions/http-late-body-plain-http-download-panics-when-the-body-arrives-after-the-headers.sh

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BIN=${MALT_BIN:-$ROOT/zig-out/bin/malt}
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}
# The hermetic CI job runs no build step, and `zig build test-bin` installs
# no binary.
if [[ -z "${MALT_BIN:-}" ]]; then
  (cd "$ROOT" && zig build >/dev/null 2>&1) || fail "could not build malt"
fi
[[ -x "$BIN" ]] || fail "malt binary not found at $BIN - run \"zig build\" first."
command -v python3 >/dev/null || fail "python3 not on PATH"

P=$(mktemp -d /tmp/mt_late_body.XXXXXX)
srv=""
cleanup() {
  [[ -z "$srv" ]] || kill "$srv" 2>/dev/null || true
  rm -rf "$P"
}
trap cleanup EXIT
mkdir -p "$P/tmp" "$P/cache/api"

cat >"$P/peer.py" <<'PY'
import socket, sys, time

body = open(sys.argv[1], "rb").read()
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(1)
s.settimeout(20)
open(sys.argv[2], "w").write(str(s.getsockname()[1]))
c, _ = s.accept()
c.recv(65536)
c.sendall(b"HTTP/1.1 200 OK\r\ncontent-length: %d\r\n\r\n" % len(body))
time.sleep(0.3)
c.sendall(body)
time.sleep(0.5)
c.close()
PY

for size in 100 5000000; do
  head -c "$size" /dev/urandom >"$P/body"
  sha=$(shasum -a 256 "$P/body" | cut -d' ' -f1)
  rm -f "$P/port"
  python3 "$P/peer.py" "$P/body" "$P/port" &
  srv=$!
  for _ in $(seq 1 50); do
    [[ -s "$P/port" ]] && break
    sleep 0.1
  done
  [[ -s "$P/port" ]] || fail "peer did not start"
  printf '{"token":"t","name":["t"],"version":"1.0","url":"http://127.0.0.1:%s/t.zip","sha256":"%s","desc":"t","homepage":"http://127.0.0.1/","artifacts":[{"app":["T.app"]}],"auto_updates":false}\n' \
    "$(cat "$P/port")" "$sha" >"$P/cache/api/cask_t.json"

  rc=0
  # A proxy variable would route the loopback fetch away from the peer.
  env -u http_proxy -u HTTP_PROXY -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY -u MALT_OFFLINE \
    MALT_PREFIX="$P" MALT_CACHE="$P/cache" NO_COLOR=1 \
    timeout 25 "$BIN" install --cask --download-only t >"$P/out" 2>&1 || rc=$?
  case $rc in
  133 | 134) fail "malt trapped (rc=$rc) on a $size-byte body that came after the headers" ;;
  esac
  [[ "$rc" -eq 0 ]] || fail "download failed with rc=$rc: $(tail -3 "$P/out")"
  got=$(shasum -a 256 "$P/cache/Cask/t-1.0.zip" | cut -d' ' -f1)
  [[ "$got" == "$sha" ]] || fail "cached bytes differ for a $size-byte body"

  wait "$srv" 2>/dev/null || true
  srv=""
  rm -rf "$P/cache/Cask"
done

echo "PASS: a late plain-http body downloads intact"

#!/usr/bin/env bash
# Offline preflight. No download, root access, or system installer.
set -euo pipefail
cd "$(dirname "$0")/../.."
mt=zig-out/bin/malt
tmp=$(mktemp -d /tmp/mt-cask.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
export MALT_PREFIX="$tmp" MALT_CACHE="$tmp/cache" MALT_OFFLINE=1
mkdir -p "$MALT_CACHE/api"
cat >"$tmp/demo.rb" <<'RUBY'
cask "demo" do
  version "1.2,34"
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  url "https://example.invalid/v#{version.csv.first}/demo-#{version.csv.first}+#{version.csv.second}.zip"
  app "Demo.app"
end
RUBY
out=$("$mt" install --local "$tmp/demo.rb" --dry-run 2>&1)
grep -Fq 'https://example.invalid/v1.2/demo-1.2+34.zip' <<<"$out"

fixture="$MALT_CACHE/api/cask_sdk.json"
cat >"$fixture" <<'JSON'
{"token":"sdk","version":"1","url":"https://example.invalid/sdk.pkg","artifacts":[
  {"pkg":["sdk.pkg",{"choices":[{"choiceIdentifier":"gui","choiceAttribute":"selected","attributeSetting":0}]}]},
  {"uninstall":[{"delete":"/Applications/SDK"}]},{"binary":["/Applications/SDK/bin/tool"]}]}
JSON
"$mt" install --dry-run --cask sdk
sed 's/Setting":0/Setting":2/' "$fixture" >"$tmp/invalid"
mv "$tmp/invalid" "$fixture"
if "$mt" install --dry-run --cask sdk; then
  echo 'FAIL: accepted invalid component choices' >&2
  exit 1
fi

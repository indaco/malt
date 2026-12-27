#!/usr/bin/env bash
# Only literal values for the running CPU should reach a formula dry run.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
bin="${MALT_BIN:-$root/zig-out/bin/malt}"
prefix=$(mktemp -d /tmp/mt.XXXX)
trap 'rm -rf "$prefix"' EXIT
export MALT_PREFIX="$prefix" MALT_CACHE="$prefix/cache"
cat >"$prefix/tool.rb" <<'RB'
class Tool < Formula
  url on_arch_conditional(
    arm: "https://example.invalid/releases/download/v1.2.3/arm.tar.gz",
    intel: "https://example.invalid/releases/download/v1.2.3/intel.tar.gz",
  )
  sha256 on_arch_conditional(intel: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", arm: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
end
RB
cpu=intel
if [[ $(uname -m) == arm64 ]]; then cpu=arm; fi
out=$("$bin" --offline install --dry-run --local "$prefix/tool.rb" 2>&1) || {
  echo "$out"; exit 1
}
[[ "$out" == *"v1.2.3/$cpu.tar.gz"* ]]

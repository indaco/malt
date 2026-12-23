#!/usr/bin/env bash
# Regression: each file step opens the parent directory once and changes files
# through that handle. A static fence names the steps that must not use a
# path-based change, and the inline tests cover the handle behaviour.
#
# Exits 0 when the bug is absent, non-zero (with the line or test) when
# present. No network; runs in well under 30 s with a warm cache.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SRC="$ROOT/src/core/post_install_steps.zig"
STUBS=$(mktemp -d)
trap 'rm -rf "$STUBS"' EXIT

# 1. Fence: each listed step changes files only through an open directory.
steps=(
  mkParent stepMkdirP stepMkdir stepTouch stepWrite stepSymlink clearForLink
  placeLink symlinkGlob stepRemove removeTrees stepInreplace stepLinkChildren
  linkDirRecursive chmodConfined chownConfined stepCopy stepMove
  stepMoveContents stepInstallGzippedExecutable gunzipConfined
  writeClangConfigs setModeIfPresent linkPeclDir mergePearTree repairPearConf
  enableOpcache stepConfigurePhp stepInitDataDir buildCaBundle
)
calls='cwd\(\)\.(createDirPath|deleteTree|deleteFile|symLink|rename)|deleteFileAbsolute|createDirAbsolute|symLinkAbsolute|renameAbsolute|createFileAbsolute|openTargetNoFollow\(|atomicReplaceFile\(|atomicRename\(|cloneTree\(|atomicWriteFile\(|atomicWriteFileMode\('
bad=0
for fn in "${steps[@]}"; do
  body=$(awk -v f="fn $fn(" '
    index($0, f) == 1 { on = 1 }
    on { print }
    on && $0 == "}" { exit }' "$SRC")
  if [ -z "$body" ]; then
    echo "FAIL: step function $fn not found" >&2
    bad=1
    continue
  fi
  hit=$(grep -nE "$calls" <<<"$body" || true)
  if [ -n "$hit" ]; then
    echo "FAIL: $fn changes a file through a path:" >&2
    echo "$hit" >&2
    bad=1
  fi
done
[ "$bad" -eq 0 ] || exit 1

# 2. Behaviour: a step keeps to the directory it opened.
cat >"$STUBS/c_clonefile.zig" <<'ZIG'
pub extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: c_uint) c_int;
ZIG
cat >"$STUBS/c_mount.zig" <<'ZIG'
pub const struct_statfs = extern struct { f_fstypename: [16]u8 };
pub extern "c" fn statfs(path: [*:0]const u8, buf: *struct_statfs) c_int;
ZIG

# The harness sits at the repo root: the module's sibling imports only
# resolve from inside the source tree.
HARNESS="$ROOT/.steps-change-only-checked-files.$$.zig"
trap 'rm -rf "$STUBS" "$HARNESS"' EXIT
cat >"$HARNESS" <<'ZIG'
test {
    _ = @import("src/core/post_install_steps.zig");
    _ = @import("src/fs/atomic.zig");
    _ = @import("src/fs/clonefile.zig");
}
ZIG

if ! out=$(cd "$ROOT" && zig test -lc -framework Security -framework CoreFoundation \
  --dep c_clonefile --dep c_mount \
  -Mroot="$HARNESS" \
  -Mc_clonefile="$STUBS/c_clonefile.zig" \
  -Mc_mount="$STUBS/c_mount.zig" \
  --test-filter "planted after the open" \
  --test-filter "linked out of bounds" 2>&1); then
  echo "$out" | tail -20 >&2
  echo "FAIL: a step did not keep to the directory it opened" >&2
  exit 1
fi
echo "PASS: steps change files through the directory they checked"

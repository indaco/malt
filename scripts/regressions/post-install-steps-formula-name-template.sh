#!/usr/bin/env bash
# Regression: the `{{formula_name}}` placeholder in a post_install step must
# expand to the formula name. Left as written, malt creates directories with
# that literal name and the data directory initialiser does not find its files.
#
# The assertion lives in the harness below, so a source tree with no matching
# inline test cannot pass by running nothing.
#
# Exits 0 when the bug is absent, non-zero when present. No network; runs in
# well under 30 s with a warm cache.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
STUBS=$(mktemp -d /tmp/mt_formula_name.XXXXXX)
# The harness sits at the repo root: the module's sibling imports only
# resolve from inside the source tree.
HARNESS="$ROOT/.post-install-steps-formula-name-template.$$.zig"
trap 'rm -rf "$STUBS" "$HARNESS"' EXIT

cat >"$STUBS/c_clonefile.zig" <<'ZIG'
pub extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: c_uint) c_int;
ZIG
cat >"$STUBS/c_mount.zig" <<'ZIG'
pub const struct_statfs = extern struct { f_fstypename: [16]u8 };
pub extern "c" fn statfs(path: [*:0]const u8, buf: *struct_statfs) c_int;
ZIG

cat >"$HARNESS" <<'ZIG'
const std = @import("std");
const steps = @import("src/core/post_install_steps.zig");

test "formula_name placeholder expands to the formula name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: steps.StepsCtx = .{
        .io = undefined,
        .allocator = arena.allocator(),
        .name = "glow@2",
        .version = "1.0",
        .prefix = "/tmp/p",
        .keg_path = "/tmp/p/Cellar/glow@2/1.0",
        .flog = undefined,
    };
    try std.testing.expectEqualStrings(
        "var/glow@2",
        try steps.expandTemplates(ctx, "var/{{formula_name}}"),
    );
}
ZIG

if ! out=$(cd "$ROOT" && zig test -lc -framework Security -framework CoreFoundation \
  --dep c_clonefile --dep c_mount \
  -Mroot="$HARNESS" \
  -Mc_clonefile="$STUBS/c_clonefile.zig" \
  -Mc_mount="$STUBS/c_mount.zig" \
  --test-filter "formula_name placeholder expands" 2>&1); then
  echo "$out" | tail -20 >&2
  echo "FAIL: {{formula_name}} is not expanded in post_install steps" >&2
  exit 1
fi
echo "PASS: post_install steps expand {{formula_name}}"

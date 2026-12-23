#!/usr/bin/env bash
# Regression: path placeholders in a post_install step must expand. Left as
# written, malt creates files and directories with the literal placeholder in
# their names, and the tools that run next do not find their files.
#
# The assertion lives in the harness below, so a source tree with no matching
# inline test cannot pass by running nothing.
#
# Exits 0 when the bug is absent, non-zero when present. No network; runs in
# well under 30 s with a warm cache.

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
STUBS=$(mktemp -d /tmp/mt_templates.XXXXXX)
# The harness sits at the repo root: the module's sibling imports only
# resolve from inside the source tree.
HARNESS="$ROOT/.post-install-steps-path-templates.$$.zig"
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

test "path placeholders expand" {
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
    const cases = [_][2][]const u8{
        .{ "{{formula_name}}", "glow@2" },
        .{ "{{prefix}}", "/tmp/p/Cellar/glow@2/1.0" },
        .{ "{{lib}}", "/tmp/p/Cellar/glow@2/1.0/lib" },
        .{ "{{sbin}}", "/tmp/p/Cellar/glow@2/1.0/sbin" },
        .{ "{{share}}", "/tmp/p/Cellar/glow@2/1.0/share" },
        .{ "{{opt_prefix}}", "/tmp/p/opt/glow@2" },
        .{ "{{HOMEBREW_CELLAR}}", "/tmp/p/Cellar" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try steps.expandTemplates(ctx, c[0]));
}
ZIG

if ! out=$(cd "$ROOT" && zig test -lc -framework Security -framework CoreFoundation \
  --dep c_clonefile --dep c_mount \
  -Mroot="$HARNESS" \
  -Mc_clonefile="$STUBS/c_clonefile.zig" \
  -Mc_mount="$STUBS/c_mount.zig" \
  --test-filter "path placeholders expand" 2>&1); then
  echo "$out" | tail -20 >&2
  echo "FAIL: a path placeholder is not expanded in post_install steps" >&2
  exit 1
fi
echo "PASS: post_install steps expand path placeholders"

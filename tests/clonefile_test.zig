//! malt — APFS clonefile tests
//!
//! These exercise the copy-tree and isApfs helpers with real temp dirs.
//! On the common macOS dev box the prefix volume IS APFS, so cloneTree
//! takes the fast path; on non-APFS volumes we still hit the fallback.

const std = @import("std");
const malt = @import("malt");
const test_io = @import("test_io");
const testing = std.testing;
const clonefile = @import("malt").clonefile;

const c = struct {
    extern "c" fn getpid() c_int;
};

// Per-init counter; with the pid it makes every temp root unique across both
// concurrent processes and repeated inits within one process, so overlapping
// runs never race on setup/teardown of a shared tree.
var temp_seq = std.atomic.Value(u32).init(0);

fn tmpRoot(allocator: std.mem.Allocator, tag: []const u8) ![]const u8 {
    return allocator.print("/tmp/malt_clonefile_test_{s}_{d}_{d}", .{
        tag, c.getpid(), temp_seq.fetchAdd(1, .monotonic),
    });
}

test "tmpRoot yields a unique path per init even for the same tag" {
    const a = try tmpRoot(testing.allocator, "uniq");
    defer testing.allocator.free(a);
    const b = try tmpRoot(testing.allocator, "uniq");
    defer testing.allocator.free(b);
    try testing.expect(!std.mem.eql(u8, a, b));
}

fn setupSourceTree(root: []const u8) !void {
    test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    try test_io.makeDirAbsolute(std.Options.debug_io, root);
    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{root});
    try test_io.makeDirAbsolute(std.Options.debug_io, src);

    // A regular file.
    var f_buf: [512]u8 = undefined;
    const fpath = try std.mem.print(&f_buf, "{s}/hello.txt", .{src});
    const f = try test_io.cwd().createFile(std.Options.debug_io, fpath, .{});
    defer f.close(std.Options.debug_io);
    try f.writeStreamingAll(std.Options.debug_io, "hi\n");

    // A nested file.
    var sub_buf: [512]u8 = undefined;
    const sub = try std.mem.print(&sub_buf, "{s}/inner", .{src});
    try test_io.makeDirAbsolute(std.Options.debug_io, sub);
    var sub_f_buf: [512]u8 = undefined;
    const sf_path = try std.mem.print(&sub_f_buf, "{s}/world.txt", .{sub});
    const sf = try test_io.cwd().createFile(std.Options.debug_io, sf_path, .{});
    defer sf.close(std.Options.debug_io);
    try sf.writeStreamingAll(std.Options.debug_io, "nested\n");
}

test "isApfs returns a plausible bool for the repo tmp dir" {
    // Just assert it runs without crashing. The actual bool depends on
    // the host filesystem.
    const apfs = clonefile.isApfs("/tmp");
    _ = apfs;
}

test "isApfs returns true for a path that cannot be stat'd (fallback assumption)" {
    // The implementation defensively returns `true` when statfs fails so
    // callers assume APFS and try clonefile first. An impossible path is
    // the simplest way to take that branch.
    try testing.expect(clonefile.isApfs("/this/does/not/exist/ever"));
}

test "cloneTree duplicates a small directory tree" {
    const root = try tmpRoot(testing.allocator, "basic");
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    try setupSourceTree(root);

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/dst", .{root});

    try clonefile.cloneTree(std.Options.debug_io, testing.allocator, src, dst);

    // Verify the cloned top-level file exists with the same contents.
    var verify_buf: [512]u8 = undefined;
    const cloned = try std.mem.print(&verify_buf, "{s}/hello.txt", .{dst});
    const f = try test_io.cwd().openFile(std.Options.debug_io, cloned, .{});
    defer f.close(std.Options.debug_io);
    var contents: [16]u8 = undefined;
    const n = try f.readPositionalAll(std.Options.debug_io, &contents, 0);
    try testing.expectEqualStrings("hi\n", contents[0..n]);

    // And the nested file.
    var nested_buf: [512]u8 = undefined;
    const nested = try std.mem.print(&nested_buf, "{s}/inner/world.txt", .{dst});
    const nf = try test_io.cwd().openFile(std.Options.debug_io, nested, .{});
    defer nf.close(std.Options.debug_io);
    var nb: [16]u8 = undefined;
    const nn = try nf.readPositionalAll(std.Options.debug_io, &nb, 0);
    try testing.expectEqualStrings("nested\n", nb[0..nn]);
}

test "cloneTree fails with AlreadyExists when dst already exists" {
    const root = try tmpRoot(testing.allocator, "exists");
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    try setupSourceTree(root);

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/dst", .{root});

    // Pre-create dst — clonefile(2) EEXIST → CloneError.AlreadyExists on APFS.
    // On non-APFS filesystems the fallback may overwrite gracefully, so we
    // only assert the error on APFS.
    try test_io.makeDirAbsolute(std.Options.debug_io, dst);
    const result = clonefile.cloneTree(std.Options.debug_io, testing.allocator, src, dst);
    if (clonefile.isApfs("/tmp")) {
        try testing.expectError(clonefile.CloneError.AlreadyExists, result);
    } else {
        // Non-APFS takes the fallback path, which makeDir's idempotently.
        result catch {};
    }
}

test "cloneTree errors on a missing source when the fallback path is taken" {
    // Force the fallback branch by targeting a dst path whose parent does
    // not exist. clonefile(2) will fail with ENOENT → IoError. We also
    // cover the non-APFS fallback with a missing src below.
    const dst = try tmpRoot(testing.allocator, "missing_dst");
    defer testing.allocator.free(dst);
    const result = clonefile.cloneTree(
        std.Options.debug_io,
        testing.allocator,
        "/definitely/not/a/real/path",
        dst,
    );
    try testing.expectError(clonefile.CloneError.IoError, result);
}

// --- copyTreeFallback tests (exercise the non-APFS path explicitly) ---

test "copyTreeFallback duplicates files, subdirs, and symlinks" {
    const root = try tmpRoot(testing.allocator, "fallback");
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    try setupSourceTree(root);

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/dst_fallback", .{root});

    // Add a symlink into the source tree so the sym_link branch runs.
    var link_path_buf: [512]u8 = undefined;
    const link_path = try std.mem.print(&link_path_buf, "{s}/link.txt", .{src});
    test_io.cwd().symLink(std.Options.debug_io, "hello.txt", link_path, .{}) catch {};

    try clonefile.copyTreeFallback(std.Options.debug_io, testing.allocator, src, dst);

    // Verify the top-level file is present.
    var check_buf: [512]u8 = undefined;
    const check = try std.mem.print(&check_buf, "{s}/hello.txt", .{dst});
    const f = try test_io.cwd().openFile(std.Options.debug_io, check, .{});
    defer f.close(std.Options.debug_io);
    var contents: [16]u8 = undefined;
    const n = try f.readPositionalAll(std.Options.debug_io, &contents, 0);
    try testing.expectEqualStrings("hi\n", contents[0..n]);

    // And the nested file.
    var nested_buf: [512]u8 = undefined;
    const nested = try std.mem.print(&nested_buf, "{s}/inner/world.txt", .{dst});
    const nf = try test_io.cwd().openFile(std.Options.debug_io, nested, .{});
    defer nf.close(std.Options.debug_io);
}

test "copyTreeFallback is idempotent when the destination already exists" {
    const root = try tmpRoot(testing.allocator, "fallback_idem");
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    try setupSourceTree(root);

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/dst_idem", .{root});

    try test_io.makeDirAbsolute(std.Options.debug_io, dst);
    try clonefile.copyTreeFallback(std.Options.debug_io, testing.allocator, src, dst);

    // Verify the nested file was still copied.
    var check_buf: [512]u8 = undefined;
    const check = try std.mem.print(&check_buf, "{s}/inner/world.txt", .{dst});
    const f = try test_io.cwd().openFile(std.Options.debug_io, check, .{});
    defer f.close(std.Options.debug_io);
}

// Before per-entry failure capture, a non-APFS materialise that lost
// `inner/` (e.g. because the destination already had a regular file
// there) returned success — the keg landed missing files and the
// install pipeline relocated/re-signed over a partial tree. The
// function now surfaces the first per-entry failure so callers can
// treat partial copies as failure rather than silently proceeding.
test "copyTreeFallback surfaces a per-entry failure as an error" {
    const root = try tmpRoot(testing.allocator, "fallback_partial");
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    try setupSourceTree(root);

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/dst_partial", .{root});

    // Pre-stage dst so the walker's `inner/` directory entry collides
    // with an existing regular file — createDirPath then fails on the
    // file collision, and the prior best-effort behaviour would swallow
    // it. The new code captures and returns it.
    try test_io.makeDirAbsolute(std.Options.debug_io, dst);
    var collision_buf: [512]u8 = undefined;
    const collision = try std.mem.print(&collision_buf, "{s}/inner", .{dst});
    const cf = try test_io.cwd().createFile(std.Options.debug_io, collision, .{});
    cf.close(std.Options.debug_io);

    try testing.expectError(
        error.NotDir,
        clonefile.copyTreeFallback(std.Options.debug_io, testing.allocator, src, dst),
    );

    // The top-level non-colliding file should still have been copied —
    // capture-and-continue preserves the partial-tree contract.
    var top_buf: [512]u8 = undefined;
    const top = try std.mem.print(&top_buf, "{s}/hello.txt", .{dst});
    const f = try test_io.cwd().openFile(std.Options.debug_io, top, .{});
    f.close(std.Options.debug_io);
}

test "copyTreeFallback errors when source directory does not exist" {
    const dst = try tmpRoot(testing.allocator, "nowhere");
    defer testing.allocator.free(dst);
    try testing.expectError(
        error.FileNotFound,
        clonefile.copyTreeFallback(std.Options.debug_io, testing.allocator, "/not/a/real/source/dir", dst),
    );
}

// BUG-014 regression: before the errno fix, clonefile(2)'s -1 return was
// passed to std.posix.errno, which on some stdlib versions never surfaced
// OPNOTSUPP — non-APFS volumes errored instead of falling back. The test
// needs a writable non-APFS mount to actually run; CI points at one via
// MALT_TEST_NON_APFS_DIR. On the common macOS dev box every visible mount
// is APFS, so we skip with a clear message instead of inventing one.
test "cloneTree falls back to copyTree on a non-APFS volume" {
    // Skip notes use std.log.debug so default `zig build test` output stays
    // quiet; run with `-Dlog-level=debug` (or set MALT_TEST_NON_APFS_DIR)
    // when actively wiring up the non-APFS path.
    const non_apfs_dir = test_io.getenv("MALT_TEST_NON_APFS_DIR") orelse {
        std.log.debug(
            "skipping non-APFS fallback test: set MALT_TEST_NON_APFS_DIR to a writable non-APFS mount to enable",
            .{},
        );
        return error.SkipZigTest;
    };
    if (clonefile.isApfs(non_apfs_dir)) {
        std.log.debug(
            "skipping non-APFS fallback test: MALT_TEST_NON_APFS_DIR={s} is APFS",
            .{non_apfs_dir},
        );
        return error.SkipZigTest;
    }

    // Source on the repo tmp root (APFS in CI's macOS runner); dst on the
    // caller-provided non-APFS mount so clonefile(2) returns ENOTSUP.
    const src_root = try tmpRoot(testing.allocator, "nonapfs_src");
    defer testing.allocator.free(src_root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, src_root) catch {};
    try setupSourceTree(src_root);

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src", .{src_root});

    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(
        &dst_buf,
        "{s}/malt_clonefile_nonapfs_dst",
        .{non_apfs_dir},
    );
    test_io.deleteTreeAbsolute(std.Options.debug_io, dst) catch {};
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, dst) catch {};

    // Without the fix, OPNOTSUPP is misclassified and this returns IoError.
    try clonefile.cloneTree(std.Options.debug_io, testing.allocator, src, dst);

    var verify_buf: [512]u8 = undefined;
    const copied = try std.mem.print(&verify_buf, "{s}/hello.txt", .{dst});
    const f = try test_io.cwd().openFile(std.Options.debug_io, copied, .{});
    defer f.close(std.Options.debug_io);
    var contents: [16]u8 = undefined;
    const n = try f.readPositionalAll(std.Options.debug_io, &contents, 0);
    try testing.expectEqualStrings("hi\n", contents[0..n]);
}

test "cloneFile copies the bytes and leaves the source unchanged" {
    const root = try tmpRoot(testing.allocator, "file_ok");
    defer testing.allocator.free(root);
    try setupSourceTree(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src/hello.txt", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/copy.txt", .{root});
    try clonefile.cloneFile(std.Options.debug_io, src, dst, null);

    // A write to the copy must not reach the source: a clone shares blocks.
    const f = try test_io.cwd().openFile(std.Options.debug_io, dst, .{ .mode = .read_write });
    try f.writePositionalAll(std.Options.debug_io, "XX", 0);
    f.close(std.Options.debug_io);
    var out: [8]u8 = undefined;
    const sf = try test_io.cwd().openFile(std.Options.debug_io, src, .{});
    defer sf.close(std.Options.debug_io);
    const n = try sf.readPositionalAll(std.Options.debug_io, &out, 0);
    try testing.expectEqualStrings("hi\n", out[0..n]);
}

test "cloneFile refuses an existing destination and a missing source" {
    const root = try tmpRoot(testing.allocator, "file_err");
    defer testing.allocator.free(root);
    try setupSourceTree(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};

    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src/hello.txt", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/copy.txt", .{root});
    try clonefile.cloneFile(std.Options.debug_io, src, dst, null);
    // A planted destination must not be written through.
    try testing.expectError(error.AlreadyExists, clonefile.cloneFile(std.Options.debug_io, src, dst, null));

    var gone_buf: [512]u8 = undefined;
    const gone = try std.mem.print(&gone_buf, "{s}/nope.txt", .{root});
    var dst2_buf: [512]u8 = undefined;
    const dst2 = try std.mem.print(&dst2_buf, "{s}/copy2.txt", .{root});
    try testing.expectError(error.IoError, clonefile.cloneFile(std.Options.debug_io, gone, dst2, null));
}

test "cloneFile falls back to a copy on a non-APFS volume" {
    const non_apfs_dir = test_io.getenv("MALT_TEST_NON_APFS_DIR") orelse return error.SkipZigTest;
    if (clonefile.isApfs(non_apfs_dir)) return error.SkipZigTest;

    const root = try tmpRoot(testing.allocator, "file_nonapfs");
    defer testing.allocator.free(root);
    try setupSourceTree(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    var src_buf: [512]u8 = undefined;
    const src = try std.mem.print(&src_buf, "{s}/src/hello.txt", .{root});
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/malt_clonefile_nonapfs_file", .{non_apfs_dir});
    test_io.deleteTreeAbsolute(std.Options.debug_io, dst) catch {};
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, dst) catch {};
    try clonefile.cloneFile(std.Options.debug_io, src, dst, null);
    // A second call must not replace the first copy.
    try testing.expectError(error.AlreadyExists, clonefile.cloneFile(std.Options.debug_io, src, dst, null));
}

test "cloneFile copies across volumes when clonefile(2) answers XDEV" {
    // The sealed system volume is a different volume from /tmp on every
    // supported macOS, so this reaches the copy arm without a mounted image.
    const root = try tmpRoot(testing.allocator, "file_xdev");
    defer testing.allocator.free(root);
    try test_io.cwd().createDirPath(std.Options.debug_io, root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    var dst_buf: [512]u8 = undefined;
    const dst = try std.mem.print(&dst_buf, "{s}/echo", .{root});

    try clonefile.cloneFile(std.Options.debug_io, "/bin/echo", dst, null);

    const src_stat = try std.Io.Dir.cwd().statFile(std.Options.debug_io, "/bin/echo", .{});
    const dst_stat = try std.Io.Dir.cwd().statFile(std.Options.debug_io, dst, .{});
    try testing.expectEqual(src_stat.size, dst_stat.size);
    // A copy must not replace a file that is already there.
    try testing.expectError(error.AlreadyExists, clonefile.cloneFile(std.Options.debug_io, "/bin/echo", dst, null));
}

// The copy step runs in-process after the uninstall of an upgrade, so it
// must make no partial file, replace no file, and stop when told to.
var stop_after_polls: usize = 0;
fn stopAfterPolls() bool {
    if (stop_after_polls == 0) return true;
    stop_after_polls -= 1;
    return false;
}

fn writeFile(path: []const u8, body: []const u8) !void {
    const f = try test_io.createFileAbsolute(std.Options.debug_io, path, .{});
    defer f.close(std.Options.debug_io);
    try f.writeStreamingAll(std.Options.debug_io, body);
}

fn copyFixture(comptime tag: []const u8, size: usize, root_out: *[]const u8, src_out: *[512]u8, dst_out: *[512]u8) !void {
    const root = try tmpRoot(testing.allocator, tag);
    root_out.* = root;
    try test_io.cwd().createDirPath(std.Options.debug_io, root);
    const body = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
    const src = try std.mem.print(src_out, "{s}/src.bin", .{root});
    try writeFile(src, body);
    _ = try std.mem.print(dst_out, "{s}/dst.bin", .{root});
}

test "copyFileExclusive copies a file longer than one chunk byte for byte" {
    var root: []const u8 = undefined;
    var src_buf: [512]u8 = @splat(0);
    var dst_buf: [512]u8 = @splat(0);
    try copyFixture("copy_chunks", 3 * (128 << 10) + 17, &root, &src_buf, &dst_buf);
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    const src = std.mem.sliceTo(&src_buf, 0);
    const dst = std.mem.sliceTo(&dst_buf, 0);

    try clonefile.copyFileExclusive(std.Options.debug_io, src, dst, null);

    const want = try test_io.readFileAbsoluteAlloc(std.Options.debug_io, testing.allocator, src, 1 << 20);
    defer testing.allocator.free(want);
    const got = try test_io.readFileAbsoluteAlloc(std.Options.debug_io, testing.allocator, dst, 1 << 20);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, want, got);
}

test "copyFileExclusive leaves an existing destination untouched" {
    // A planted destination must never be written through or replaced.
    var root: []const u8 = undefined;
    var src_buf: [512]u8 = @splat(0);
    var dst_buf: [512]u8 = @splat(0);
    try copyFixture("copy_exists", 1000, &root, &src_buf, &dst_buf);
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    const src = std.mem.sliceTo(&src_buf, 0);
    const dst = std.mem.sliceTo(&dst_buf, 0);
    try writeFile(dst, "planted");

    try testing.expectError(error.AlreadyExists, clonefile.copyFileExclusive(std.Options.debug_io, src, dst, null));

    const got = try test_io.readFileAbsoluteAlloc(std.Options.debug_io, testing.allocator, dst, 64);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("planted", got);
}

test "copyFileExclusive stops between chunks and removes the partial file" {
    // A multi-GB image must not run to its end after a Ctrl-C.
    var root: []const u8 = undefined;
    var src_buf: [512]u8 = @splat(0);
    var dst_buf: [512]u8 = @splat(0);
    try copyFixture("copy_stop", 4 * (128 << 10), &root, &src_buf, &dst_buf);
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    const src = std.mem.sliceTo(&src_buf, 0);
    const dst = std.mem.sliceTo(&dst_buf, 0);

    stop_after_polls = 2;
    try testing.expectError(error.Stopped, clonefile.copyFileExclusive(std.Options.debug_io, src, dst, stopAfterPolls));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.Options.debug_io, dst, .{}));
}

test "copyFileExclusive copies an empty source to an empty file" {
    // A zero-byte image must not skip the exclusive create or fail on no chunk.
    var root: []const u8 = undefined;
    var src_buf: [512]u8 = @splat(0);
    var dst_buf: [512]u8 = @splat(0);
    try copyFixture("copy_empty", 0, &root, &src_buf, &dst_buf);
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    const src = std.mem.sliceTo(&src_buf, 0);
    const dst = std.mem.sliceTo(&dst_buf, 0);

    try clonefile.copyFileExclusive(std.Options.debug_io, src, dst, null);

    const stat = try std.Io.Dir.cwd().statFile(std.Options.debug_io, dst, .{});
    try testing.expectEqual(@as(u64, 0), stat.size);
}

test "copyFileExclusive reports a full volume and removes the partial file" {
    // A half-written image left behind would fill the disk for good.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var root: []const u8 = undefined;
    var src_buf: [512]u8 = @splat(0);
    var dst_buf: [512]u8 = @splat(0);
    try copyFixture("copy_full", 8 << 20, &root, &src_buf, &dst_buf);
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    const src = std.mem.sliceTo(&src_buf, 0);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const volume = try a.print("{s}/volume", .{root});
    const image = try a.print("{s}/small.dmg", .{root});
    const dst = try a.print("{s}/dst.bin", .{volume});
    try test_io.cwd().createDirPath(io, volume);
    try malt.child.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "smallcopy", image });
    // The registered detach also cleans up after a failed attach.
    defer _ = malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "detach", volume, "-quiet", "-force" }) catch {};
    // A parallel run can hold the disk image service: retry before failing.
    var attempt: u6 = 0;
    while (true) : (attempt += 1) {
        const report = try malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", volume, image });
        if (report.code == 0) break;
        _ = malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "detach", volume, "-quiet", "-force" }) catch {};
        if (attempt == 4) return error.SmallVolumeAttachFailed;
        try io.sleep(.fromMilliseconds(@as(i64, 250) << attempt), .awake);
    }

    try testing.expectError(error.NoSpace, clonefile.copyFileExclusive(io, src, dst, null));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
}

test "copyFileExclusive reports a missing source and makes no destination" {
    var root: []const u8 = undefined;
    var src_buf: [512]u8 = @splat(0);
    var dst_buf: [512]u8 = @splat(0);
    try copyFixture("copy_missing", 10, &root, &src_buf, &dst_buf);
    defer testing.allocator.free(root);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, root) catch {};
    const dst = std.mem.sliceTo(&dst_buf, 0);
    var gone_buf: [512]u8 = undefined;
    const gone = try std.mem.print(&gone_buf, "{s}/nope.bin", .{root});

    try testing.expectError(error.IoError, clonefile.copyFileExclusive(std.Options.debug_io, gone, dst, null));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.Options.debug_io, dst, .{}));
}

test "canClone is false across volumes and true beside the source" {
    // An upgrade asks this before it removes the old version: a full copy
    // needs room that a clone does not.
    try testing.expect(!clonefile.canClone("/bin/echo", "/tmp"));
    if (clonefile.isApfs("/tmp")) try testing.expect(clonefile.canClone("/tmp", "/tmp"));
    try testing.expect(!clonefile.canClone("/no/such/path", "/tmp"));
}

test "freeBytes reports room for a real path and null for a missing one" {
    try testing.expect((clonefile.freeBytes("/tmp") orelse 0) > 0);
    try testing.expect(clonefile.freeBytes("/no/such/path") == null);
}

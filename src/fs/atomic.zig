const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile.zig");
const prefix_path = @import("prefix_path.zig");

/// Re-exported from `fs/prefix_path.zig`, which owns the prefix bound, its
/// charset and its validator alongside the path-join buffer size.
pub const max_prefix_len = prefix_path.max_prefix_len;

/// Direct getenv from `std.c.environ`; the prefix/cache helpers are read at
/// process startup so tying them to the parent block keeps the API
/// arg-free without re-introducing a `fs/compat` shim dep.
fn getenvLocal(name: []const u8) ?[:0]const u8 {
    var n: usize = 0;
    while (std.c.environ[n] != null) : (n += 1) {}
    const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..n :null]);
    const env: std.process.Environ = .{ .block = .{ .slice = slice } };
    return std.process.Environ.getPosix(env, name);
}

const libc_env = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

/// Test support: point `MALT_PREFIX` at `prefix` and hand back what it
/// replaced for `restorePrefixEnv`. Tests must restore rather than unset:
/// later tests need the harness value, not the shared test fallback.
pub fn overridePrefixEnv(prefix: [:0]const u8) !?[:0]u8 {
    const prev: ?[:0]u8 = if (getenvLocal("MALT_PREFIX")) |v| try std.heap.c_allocator.dupeSentinel(u8, v, 0) else null;
    _ = libc_env.setenv("MALT_PREFIX", prefix.ptr, 1);
    return prev;
}

pub fn restorePrefixEnv(prev: ?[:0]u8) void {
    if (prev) |v| {
        _ = libc_env.setenv("MALT_PREFIX", v.ptr, 1);
        std.heap.c_allocator.free(v);
        return;
    }
    // libc compacts the env block in place and the test runner's failure
    // printer walks it lazily; touching stderr first keeps a later failing
    // assertion reported instead of crashing on a null entry.
    _ = std.debug.lockStderr(&.{});
    std.debug.unlockStderr();
    _ = libc_env.unsetenv("MALT_PREFIX");
}

/// Production default. Test builds never fall back to it.
pub const default_prefix = "/opt/malt";
/// The prefix to use when `MALT_PREFIX` is not set. Tests can lose the harness
/// env. They then use the throwaway root that `build.zig` sets, not the live install.
pub const fallback_prefix = if (builtin.is_test) "/tmp/malt-test-prefix" else default_prefix;

/// Test builds honour MALT_CACHE only under /tmp, where every fixture lives.
/// An inherited developer cache then falls back to `{prefix}/cache`.
pub fn testHonoursCache(cache: []const u8) bool {
    return !builtin.is_test or std.mem.startsWith(u8, cache, "/tmp/");
}

/// Validated form of `maltPrefixOrAbort`, returns an error on bad env so tests
/// can inspect the failure without the process exiting.
pub fn maltPrefixChecked() prefix_path.PrefixError![:0]const u8 {
    const raw = getenvLocal("MALT_PREFIX") orelse return fallback_prefix;
    try prefix_path.validatePrefix(raw);
    return raw;
}

/// Install prefix with a fail-closed env check. A malformed MALT_PREFIX
/// is a startup misconfig or traversal attempt — abort loudly rather
/// than falling back silently. Callers that hold an AppCtx and want to
/// surface the error should use `maltPrefixChecked` instead.
pub fn maltPrefixOrAbort() [:0]const u8 {
    return maltPrefixChecked() catch |e| refuseEnv("MALT_PREFIX", e);
}

/// Shared fail-closed exit for the two env-provided roots so their
/// wording and exit code cannot drift apart.
fn refuseEnv(name: []const u8, e: prefix_path.PrefixError) noreturn {
    const raw = getenvLocal(name) orelse "<unset>";
    // Bypass the UI layer — atomic.zig sits below it in the dep graph.
    var buf: [1024]u8 = undefined;
    const msg = std.mem.print(
        &buf,
        "malt: refusing to use {s}='{s}': {s}\n",
        .{ name, raw, prefix_path.describePrefixError(e) },
    ) catch "malt: env root rejected; refusing to proceed\n";
    _ = std.c.write(std.c.STDERR_FILENO, msg.ptr, msg.len);
    std.process.exit(78); // EX_CONFIG
}

/// Rename `src_path` to `dst_path`. Tries a single `rename(2)` first — the
/// atomic, crash-safe path that every caller wants on the happy case. If
/// the kernel returns EXDEV (src and dst live on different filesystems,
/// which `rename(2)` cannot span) we fall back to a clone-or-copy of the
/// tree followed by removal of the source. The fallback is not atomic
/// from a crash standpoint, but the end state (dst present, src absent)
/// matches `rename` semantics; a crash mid-way leaves the tmp source
/// intact for the next housekeeping sweep to clean up.
pub fn atomicRename(io: std.Io, allocator: std.mem.Allocator, src_path: []const u8, dst_path: []const u8) !void {
    std.Io.Dir.renameAbsolute(src_path, dst_path, io) catch |e| switch (e) {
        error.CrossDevice => {
            try clonefile.cloneTree(io, allocator, src_path, dst_path);
            // Source cleanup after a successful cross-device clone; a leftover
            // src is tolerable and gets reaped by the next housekeeping sweep.
            std.Io.Dir.cwd().deleteTree(io, src_path) catch {};
        },
        else => return e,
    };
}

/// `atomicRename` between open directories: both names are looked up in the
/// handles, so a link planted over a path meanwhile is not followed.
pub fn atomicRenameAt(io: std.Io, allocator: std.mem.Allocator, src_dir: std.Io.Dir, src_leaf: []const u8, dst_dir: std.Io.Dir, dst_leaf: []const u8) !void {
    src_dir.rename(src_leaf, dst_dir, dst_leaf, io) catch |e| switch (e) {
        error.CrossDevice => {
            try clonefile.cloneTreeAt(io, allocator, src_dir, src_leaf, dst_dir, dst_leaf);
            src_dir.deleteTree(io, src_leaf) catch {};
        },
        else => return e,
    };
}

/// Real fsync ops; inline tests pass a mock with the same shape so they can
/// observe fsync was issued without a syscall tracer.
const DefaultSyncOps = struct {
    fn syncFile(_: @This(), io: std.Io, f: std.Io.File) !void {
        return f.sync(io);
    }
    fn syncDir(_: @This(), io: std.Io, d: std.Io.Dir) !void {
        const file: std.Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
        return file.sync(io);
    }
};

const default_sync_ops: DefaultSyncOps = .{};

/// Write `data` to `dst_path` via a uniquely-named sibling tempfile
/// and a single `rename(2)`. Readers see either the old contents or
/// the new ones — never a partial write. A crash before the rename
/// leaves the tempfile behind; the next call writes its own and
/// overwrites atomically.
///
/// Preconditions: `dst_path` must be absolute and its parent directory must
/// already exist (the tempfile is a sibling and the parent is fsync'd). For an
/// arbitrary user-supplied path that may need parents created, use
/// `fs/path_write.zig` instead (non-atomic).
pub fn atomicWriteFile(io: std.Io, dst_path: []const u8, data: []const u8) !void {
    return atomicWriteFileImpl(io, dst_path, data, default_sync_ops, .default_file, .umask);
}

/// Atomic write that publishes `data` under an explicit mode, for content
/// whose permissions are part of its contract rather than inherited from
/// whatever was there before or from the caller's umask. Set at create time
/// so the rename stays the only observable transition.
pub fn atomicWriteFileMode(
    io: std.Io,
    dst_path: []const u8,
    data: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    return atomicWriteFileImpl(io, dst_path, data, default_sync_ops, permissions, .exact);
}

/// Atomic write that publishes `data` under the existing file's
/// permissions. The tempfile is created with the snapshotted mode so
/// the rename itself is the single observable transition — no window
/// where the new file carries the platform default. Use this when
/// overwriting a live file whose mode bits (exec on shebangs, libtool
/// archives, pkgconfig fragments) must survive the swap. A missing
/// `dst_path` falls back to the platform default, matching
/// `atomicWriteFile`.
pub fn atomicReplaceFile(io: std.Io, dst_path: []const u8, data: []const u8) !void {
    const perms: std.Io.File.Permissions = blk: {
        const existing = std.Io.Dir.openFileAbsolute(io, dst_path, .{}) catch break :blk .default_file;
        defer existing.close(io);
        const s = existing.stat(io) catch break :blk .default_file;
        break :blk s.permissions;
    };
    return atomicWriteFileImpl(io, dst_path, data, default_sync_ops, perms, .umask);
}

/// `atomicReplaceFile` through an open directory: `leaf` is read and replaced
/// in `dir` itself, so no path is resolved a second time. A link at `leaf` is
/// replaced, not followed.
pub fn atomicReplaceFileAt(io: std.Io, dir: std.Io.Dir, leaf: []const u8, data: []const u8) !void {
    // A stat, not an open: a FIFO left at `leaf` would block an open for read.
    const perms: std.Io.File.Permissions = if (dir.statFile(io, leaf, .{ .follow_symlinks = false })) |st| (if (st.kind == .file) st.permissions else .default_file) else |_| .default_file;
    return atomicWriteAt(io, dir, leaf, data, default_sync_ops, perms, .umask);
}

/// `atomicReplaceFileAt` with an exact mode, umask notwithstanding.
pub fn atomicWriteFileModeAt(io: std.Io, dir: std.Io.Dir, leaf: []const u8, data: []const u8, permissions: std.Io.File.Permissions) !void {
    return atomicWriteAt(io, dir, leaf, data, default_sync_ops, permissions, .exact);
}

const ModePolicy = enum { umask, exact };

fn atomicWriteFileImpl(
    io: std.Io,
    dst_path: []const u8,
    data: []const u8,
    sync_ops: anytype,
    permissions: std.Io.File.Permissions,
    /// `open(2)` masks the requested mode with the caller's umask. `.exact`
    /// chmods it back before the rename publishes the file, for content whose
    /// permissions are a contract; `.umask` keeps the platform behaviour every
    /// other caller expects.
    mode_policy: ModePolicy,
) !void {
    const parent = std.Io.Dir.path.dirname(dst_path) orelse "/";
    var parent_dir = try std.Io.Dir.openDirAbsolute(io, parent, .{});
    defer parent_dir.close(io);
    return atomicWriteAt(io, parent_dir, std.Io.Dir.path.basename(dst_path), data, sync_ops, permissions, mode_policy);
}

fn atomicWriteAt(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    data: []const u8,
    sync_ops: anytype,
    permissions: std.Io.File.Permissions,
    mode_policy: ModePolicy,
) !void {
    var rand_bytes: [4]u8 = undefined;
    std.c.arc4random_buf(&rand_bytes, rand_bytes.len);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);

    var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_name = std.mem.print(&tmp_buf, "{s}.{s}.tmp", .{ name, &hex }) catch
        return error.NameTooLong;

    {
        const f = try dir.createFile(io, tmp_name, .{
            .truncate = true,
            .permissions = permissions,
        });
        defer f.close(io);
        // Drop the tempfile on any failure before rename publishes it.
        errdefer dir.deleteFile(io, tmp_name) catch {};
        if (mode_policy == .exact) try f.setPermissions(io, permissions);
        try f.writeStreamingAll(io, data);
        // fsync before close so the bytes are durable BEFORE rename publishes them.
        try sync_ops.syncFile(io, f);
    }

    {
        // rename failure leaves the tempfile at the original name; clean it up.
        errdefer dir.deleteFile(io, tmp_name) catch {};
        try dir.rename(tmp_name, dir, name, io);
    }

    // fsync the parent dir so the renamed dirent itself survives a kernel crash.
    try sync_ops.syncDir(io, dir);
}

/// Create a temporary directory under {prefix}/tmp/ with the given label and
/// a random hex suffix.  The returned path is allocated via `allocator` and
/// the caller owns the memory.
pub fn createTempDir(io: std.Io, allocator: std.mem.Allocator, label: []const u8) ![]const u8 {
    const prefix = maltPrefixOrAbort();

    // Ensure the tmp base directory exists. If makePath fails, makeDirAbsolute
    // below surfaces the real error on the final dir.
    const tmp_base = try allocator.print("{s}/tmp", .{prefix});
    defer allocator.free(tmp_base);
    std.Io.Dir.cwd().createDirPath(io, tmp_base) catch {};

    // Generate 8 random bytes -> 16 hex chars.
    var rand_bytes: [8]u8 = undefined;
    std.c.arc4random_buf(&rand_bytes, rand_bytes.len);
    const hex_buf = std.fmt.bytesToHex(rand_bytes, .lower);

    const dir_path = try allocator.print("{s}/tmp/{s}_{s}", .{ prefix, label, &hex_buf });

    std.Io.Dir.createDirAbsolute(io, dir_path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {}, // unlikely but harmless
        else => {
            allocator.free(dir_path);
            return err;
        },
    };

    return dir_path;
}

/// Remove a temporary directory recursively.  Best-effort: errors are ignored.
pub fn cleanupTempDir(io: std.Io, dir_path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
}

/// Return "{prefix}/tmp", allocated via `allocator`.
pub fn maltTmpDir(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.print("{s}/tmp", .{maltPrefixOrAbort()});
}

/// Return "{prefix}/db", allocated via `allocator`.
pub fn maltDbDir(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.print("{s}/db", .{maltPrefixOrAbort()});
}

/// Validated form of `maltCacheDir`: MALT_CACHE is checked at the env
/// boundary like MALT_PREFIX, since `purge --wipe` deleteTree's it and
/// every reader assumes an absolute root. Shape only: the cache dir never
/// reaches a Ruby literal or sandbox profile, so the charset stays off.
pub fn maltCacheDirChecked(allocator: std.mem.Allocator) (prefix_path.PrefixError || std.mem.Allocator.Error)![]const u8 {
    if (getenvLocal("MALT_CACHE")) |cache| {
        try prefix_path.validateShape(cache);
        if (testHonoursCache(cache)) return allocator.dupe(u8, cache);
    }
    return allocator.print("{s}/cache", .{try maltPrefixChecked()});
}

/// Return the cache directory, honouring MALT_CACHE env var.
/// Falls back to "{prefix}/cache". A malformed value is refused the
/// way a malformed MALT_PREFIX is.
pub fn maltCacheDir(allocator: std.mem.Allocator) ![]const u8 {
    if (getenvLocal("MALT_CACHE")) |cache| {
        prefix_path.validateShape(cache) catch |e| refuseEnv("MALT_CACHE", e);
        if (testHonoursCache(cache)) return allocator.dupe(u8, cache);
    }
    return allocator.print("{s}/cache", .{maltPrefixOrAbort()});
}

// Inline tests for the atomicWriteFileImpl durability seam.
// Observable-behaviour coverage lives in tests/atomic_test.zig.

const SyncCounters = struct {
    file: usize = 0,
    dir: usize = 0,
};

var test_sync_counters: SyncCounters = .{};

const dbg_io = std.Options.debug_io;

fn rmrf(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(dbg_io, path) catch {};
}

var scratch_seq: std.atomic.Value(u32) = .init(0);

/// Scratch tree under a process- and call-unique base: overlapping test runs
/// share /tmp and would otherwise delete each other's fixtures.
const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,

    fn init(comptime tag: []const u8) !Scratch {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const base = try arena.allocator().printSentinel(
            "/tmp/malt_" ++ tag ++ "_{d}_{d}",
            .{ std.c.getpid(), scratch_seq.fetchAdd(1, .monotonic) },
            0,
        );
        rmrf(base);
        try std.Io.Dir.createDirAbsolute(dbg_io, base, .default_dir);
        return .{ .arena = arena, .base = base };
    }

    /// Absolute path to `sub` (leading slash included) inside the scratch
    /// tree; valid until `deinit`.
    fn p(self: *Scratch, sub: []const u8) [:0]const u8 {
        return self.arena.allocator().printSentinel(
            "{s}{s}",
            .{ self.base, sub },
            0,
        ) catch @panic("OOM");
    }

    fn deinit(self: *Scratch) void {
        rmrf(self.base);
        self.arena.deinit();
    }
};

const TestSyncOps = struct {
    fail_file: bool = false,
    fail_dir: bool = false,

    fn syncFile(self: @This(), _: std.Io, _: std.Io.File) !void {
        if (self.fail_file) return error.AccessDenied;
        test_sync_counters.file += 1;
    }
    fn syncDir(self: @This(), _: std.Io, _: std.Io.Dir) !void {
        if (self.fail_dir) return error.AccessDenied;
        test_sync_counters.dir += 1;
    }
};

test "fallback_prefix passes the checks an env-provided prefix must pass" {
    // The fallback does not go through `validatePrefix` at runtime. This test applies it.
    try prefix_path.validatePrefix(fallback_prefix);
}

test "an exact-mode atomic write survives a restrictive umask" {
    var s = try Scratch.init("atomic_mode");
    defer s.deinit();
    const io = std.Options.debug_io;

    // open(2) masks the requested mode; content whose permissions are a
    // contract must land on the right bits anyway.
    const prev = std.c.umask(0o077);
    defer _ = std.c.umask(prev);

    const path = s.p("/bundle.pem");
    try atomicWriteFileMode(io, path, "data", @fromBackingInt(@intCast(0o644)));

    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    try std.testing.expectEqual(@as(u32, 0o644), @backingInt(st.permissions) & 0o777);
}

test "a default-mode atomic write still honours the umask" {
    var s = try Scratch.init("atomic_umask");
    defer s.deinit();
    const io = std.Options.debug_io;

    const prev = std.c.umask(0o077);
    defer _ = std.c.umask(prev);

    const path = s.p("/plain.bin");
    try atomicWriteFile(io, path, "data");

    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    // Widening this for every caller would be a security change, not a fix.
    try std.testing.expectEqual(@as(u32, 0), @backingInt(st.permissions) & 0o077);
}

test "atomicWriteFileImpl fsyncs the tempfile via the injected sync ops" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("atomic_inline_sync_file");
    defer s.deinit();

    test_sync_counters = .{};
    try atomicWriteFileImpl(io, s.p("/data.bin"), "abc", TestSyncOps{}, .default_file, .umask);
    try std.testing.expectEqual(@as(usize, 1), test_sync_counters.file);
}

test "atomicWriteFileImpl fsyncs the parent directory via the injected sync ops" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("atomic_inline_sync_dir");
    defer s.deinit();

    test_sync_counters = .{};
    try atomicWriteFileImpl(io, s.p("/data.bin"), "abc", TestSyncOps{}, .default_file, .umask);
    try std.testing.expectEqual(@as(usize, 1), test_sync_counters.dir);
}

test "atomicWriteFileImpl propagates syncFile errors and removes the tempfile" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("atomic_inline_sync_file_err");
    defer s.deinit();
    const base = s.base;

    const dst = s.p("/data.bin");
    try std.testing.expectError(
        error.AccessDenied,
        atomicWriteFileImpl(io, dst, "abc", TestSyncOps{ .fail_file = true }, .default_file, .umask),
    );

    // dst was never renamed in; tempfiles must not accumulate either.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, dst, .{}));
    var dir = try std.Io.Dir.openDirAbsolute(io, base, .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try iter.next(io));
}

test "atomicWriteFileImpl propagates syncDir errors but leaves the renamed file in place" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("atomic_inline_sync_dir_err");
    defer s.deinit();

    const dst = s.p("/data.bin");
    try std.testing.expectError(
        error.AccessDenied,
        atomicWriteFileImpl(io, dst, "abc", TestSyncOps{ .fail_dir = true }, .default_file, .umask),
    );

    // syncDir runs after rename, so dst_path must hold the durable bytes.
    const f = try std.Io.Dir.openFileAbsolute(io, dst, .{});
    defer f.close(io);
    var buf: [8]u8 = undefined;
    const n = try f.readPositionalAll(io, &buf, 0);
    try std.testing.expectEqualStrings("abc", buf[0..n]);
}

test "atomicReplaceFileAt replaces through the open directory and keeps the mode" {
    const io = std.Options.debug_io;
    const root = "/tmp/malt_atomic_at";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/in/dir");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/out");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/in/dir/f", .data = "old", .flags = .{ .permissions = .fromMode(0o755) } });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/out/f", .data = "outside" });

    var dir = try std.Io.Dir.cwd().openDir(io, root ++ "/in/dir", .{});
    defer dir.close(io);
    // The directory is swapped for a link to an outside place after the open.
    try std.Io.Dir.cwd().rename(root ++ "/in/dir", std.Io.Dir.cwd(), root ++ "/in/moved", io);
    try std.Io.Dir.cwd().symLink(io, root ++ "/out", root ++ "/in/dir", .{});

    try atomicReplaceFileAt(io, dir, "f", "new");

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("outside", try std.Io.Dir.cwd().readFile(io, root ++ "/out/f", &buf));
    try std.testing.expectEqualStrings("new", try std.Io.Dir.cwd().readFile(io, root ++ "/in/moved/f", &buf));
    const st = try std.Io.Dir.cwd().statFile(io, root ++ "/in/moved/f", .{});
    try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "atomicWriteFileModeAt sets the exact mode in the opened directory under a restrictive umask" {
    const io = std.Options.debug_io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old = std.c.umask(0o077);
    defer _ = std.c.umask(old);

    try atomicWriteFileModeAt(io, tmp.dir, "bundle", "x", @fromBackingInt(@intCast(0o644)));
    const st = try tmp.dir.statFile(io, "bundle", .{});
    try std.testing.expectEqual(0o644, st.permissions.toMode() & 0o777);
}

test "atomicReplaceFileAt does not block on a FIFO at the leaf" {
    const io = std.Options.debug_io;
    const root = "/tmp/malt_atomic_at_fifo";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(root ++ "/f", 0o644));

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    try atomicReplaceFileAt(io, dir, "f", "new");

    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("new", try std.Io.Dir.cwd().readFile(io, root ++ "/f", &buf));
}

test "atomicRenameAt moves into the opened directory, not through a link planted after the open" {
    const io = std.Options.debug_io;
    const root = "/tmp/malt_rename_at";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/in/dir");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/out");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/in/dir/a", .data = "x" });

    var dir = try std.Io.Dir.cwd().openDir(io, root ++ "/in/dir", .{});
    defer dir.close(io);
    try std.Io.Dir.cwd().rename(root ++ "/in/dir", std.Io.Dir.cwd(), root ++ "/in/moved", io);
    try std.Io.Dir.cwd().symLink(io, root ++ "/out", root ++ "/in/dir", .{});

    try atomicRenameAt(io, std.testing.allocator, dir, "a", dir, "b");

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, root ++ "/out/b", .{}));
    try std.Io.Dir.cwd().access(io, root ++ "/in/moved/b", .{});
}

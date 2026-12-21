const std = @import("std");
const c = @import("c_clonefile");
const statfs_c = @import("c_mount");

// The translated header exposes `clonefile` only.
extern "c" fn clonefileat(src_fd: c_int, src: [*:0]const u8, dst_fd: c_int, dst: [*:0]const u8, flags: c_uint) c_int;

pub const CloneError = error{
    AlreadyExists,
    NotSupported,
    PermissionDenied,
    // Kept apart from IoError so a full disk is not reported as a broken file.
    NoSpace,
    // The caller's stop check fired between chunks of a copy.
    Stopped,
    IoError,
};

/// Polled between chunks of a copy; true ends the copy. The caller owns what
/// stops it, so this layer reads no interrupt flag.
pub const StopFn = *const fn () bool;

/// Clone a directory tree using the macOS APFS clonefile(2) syscall.
/// Falls back to a recursive copy when the filesystem does not support
/// copy-on-write clones (ENOTSUP). `allocator` only participates in the
/// fallback path (for the directory walker); APFS-native clones are a
/// single syscall and do not allocate.
pub fn cloneTree(io: std.Io, allocator: std.mem.Allocator, src_path: []const u8, dst_path: []const u8) CloneError!void {
    const src_z = std.posix.toPosixPath(src_path) catch return error.IoError;
    const dst_z = std.posix.toPosixPath(dst_path) catch return error.IoError;

    const rc = c.clonefile(&src_z, &dst_z, 0);
    if (rc == 0) return;

    // clonefile(2) is libc-style: -1 on error with errno set globally.
    // Read errno directly; std.posix.errno expects a Zig-syscall return.
    const e: std.c.E = @fromBackingInt(@intCast(std.c._errno().*));
    switch (e) {
        .OPNOTSUPP => {
            copyTreeFallback(io, allocator, src_path, dst_path) catch return error.IoError;
        },
        .EXIST => return error.AlreadyExists,
        .ACCES, .PERM => return error.PermissionDenied,
        else => return error.IoError,
    }
}

/// `cloneTree` into an open directory: `dst_name` is made in `dst_dir` itself,
/// so a link planted over the directory's path after it was opened is not
/// followed. `src_name` is read from `src_dir` (a path that is absolute
/// ignores the handle).
pub fn cloneTreeAt(io: std.Io, allocator: std.mem.Allocator, src_dir: std.Io.Dir, src_name: []const u8, dst_dir: std.Io.Dir, dst_name: []const u8) CloneError!void {
    const src_z = std.posix.toPosixPath(src_name) catch return error.IoError;
    const dst_z = std.posix.toPosixPath(dst_name) catch return error.IoError;

    // CLONE_NOFOLLOW: a link swapped in at the source leaf is not followed.
    if (clonefileat(src_dir.handle, &src_z, dst_dir.handle, &dst_z, 1) == 0) return;

    const e: std.c.E = @fromBackingInt(@intCast(std.c._errno().*));
    switch (e) {
        .OPNOTSUPP => copyTreeFallbackAt(io, allocator, src_dir, src_name, dst_dir, dst_name) catch return error.IoError,
        .EXIST => return error.AlreadyExists,
        .ACCES, .PERM => return error.PermissionDenied,
        else => return error.IoError,
    }
}

/// Clone one regular file. The cache and the prefix can sit on different
/// volumes, so a cross-device or non-COW target gets a plain copy, which
/// polls `stop` between chunks.
pub fn cloneFile(io: std.Io, src_path: []const u8, dst_path: []const u8, stop: ?StopFn) CloneError!void {
    const src_z = std.posix.toPosixPath(src_path) catch return error.IoError;
    const dst_z = std.posix.toPosixPath(dst_path) catch return error.IoError;
    if (c.clonefile(&src_z, &dst_z, 0) == 0) return;

    const e: std.c.E = @fromBackingInt(@intCast(std.c._errno().*));
    switch (e) {
        // The copy must not replace a file that is already there.
        .OPNOTSUPP, .XDEV => return copyFileExclusive(io, src_path, dst_path, stop),
        .EXIST => return error.AlreadyExists,
        .NOSPC, .DQUOT => return error.NoSpace,
        .ACCES, .PERM => return error.PermissionDenied,
        else => return error.IoError,
    }
}

/// Whether a copy of `src_path` placed in the directory `dst_dir` is a
/// clone, so it takes no new space. False when the paths are on different
/// volumes, the target is not APFS, or a path cannot be read.
pub fn canClone(src_path: []const u8, dst_dir: []const u8) bool {
    const src = statfsOf(src_path) orelse return false;
    const dst = statfsOf(dst_dir) orelse return false;
    if (!std.mem.eql(u8, std.mem.asBytes(&src.f_fsid), std.mem.asBytes(&dst.f_fsid))) return false;
    return isApfs(dst_dir);
}

fn statfsOf(path: []const u8) ?statfs_c.struct_statfs {
    const posix_path = std.posix.toPosixPath(path) catch return null;
    var stat_buf: statfs_c.struct_statfs = undefined;
    if (statfs_c.statfs(&posix_path, &stat_buf) != 0) return null;
    return stat_buf;
}

const copy_chunk = 128 << 10;

/// Copy `src_path` to a new file. The destination is created exclusively, so
/// a planted file is never replaced, and a copy that fails or stops leaves no
/// partial file. Chunks are written with the real disk-full error, because
/// the stdlib copy can report a full disk as success.
pub fn copyFileExclusive(io: std.Io, src_path: []const u8, dst_path: []const u8, stop: ?StopFn) CloneError!void {
    const src = std.Io.Dir.openFileAbsolute(io, src_path, .{}) catch return error.IoError;
    defer src.close(io);
    const size = (src.stat(io) catch return error.IoError).size;
    const dst = std.Io.Dir.createFileAbsolute(io, dst_path, .{
        .exclusive = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    }) catch |err| return switch (err) {
        error.PathAlreadyExists => error.AlreadyExists,
        error.AccessDenied, error.PermissionDenied => error.PermissionDenied,
        error.NoSpaceLeft => error.NoSpace,
        else => error.IoError,
    };
    var whole = false;
    defer {
        dst.close(io);
        if (!whole) std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    }
    var buf: [copy_chunk]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        if (stop) |f| if (f()) return error.Stopped;
        const n: usize = @intCast(@min(buf.len, size - offset));
        if ((src.readPositionalAll(io, buf[0..n], offset) catch return error.IoError) != n) return error.IoError;
        dst.writePositionalAll(io, buf[0..n], offset) catch |err| return switch (err) {
            error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
            else => error.IoError,
        };
        offset += n;
    }
    whole = true;
}

/// The bytes a normal user can still write on the volume at `path`; null when
/// statfs(2) cannot tell.
pub fn freeBytes(path: []const u8) ?u64 {
    const st = statfsOf(path) orelse return null;
    return @as(u64, @intCast(st.f_bavail)) *| @as(u64, @intCast(st.f_bsize));
}

/// Check whether the volume at `path` is APFS using statfs(2).
pub fn isApfs(path: []const u8) bool {
    const posix_path = std.posix.toPosixPath(path) catch return true;
    var stat_buf: statfs_c.struct_statfs = undefined;
    const rc = statfs_c.statfs(&posix_path, &stat_buf);
    if (rc != 0) return true; // assume APFS if probe fails

    // f_fstypename is a fixed-size array; compare the leading bytes
    const fs_name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&stat_buf.f_fstypename)), 0);
    return std.mem.eql(u8, fs_name, "apfs");
}

pub fn copyTreeFallback(io: std.Io, allocator: std.mem.Allocator, src_path: []const u8, dst_path: []const u8) !void {
    return copyTreeFallbackAt(io, allocator, std.Io.Dir.cwd(), src_path, std.Io.Dir.cwd(), dst_path);
}

/// The copy for `cloneTreeAt` on a volume without clones: `dst_name` is made in
/// `dst_dir` itself, and every entry below it goes through handles.
pub fn copyTreeFallbackAt(io: std.Io, allocator: std.mem.Allocator, src_parent: std.Io.Dir, src_name: []const u8, dst_parent: std.Io.Dir, dst_name: []const u8) !void {
    var src_dir = src_parent.openDir(io, src_name, .{ .iterate = true, .follow_symlinks = false }) catch return error.FileNotFound;
    defer src_dir.close(io);

    dst_parent.createDir(io, dst_name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    var dst_dir = dst_parent.openDir(io, dst_name, .{ .follow_symlinks = false }) catch return error.FileNotFound;
    defer dst_dir.close(io);

    var walker = src_dir.walk(allocator) catch return error.OutOfMemory;
    defer walker.deinit();

    // Per-entry clone is best-effort: a single failure must not abort
    // the walk (so callers still get most of the tree), but the first
    // failure is captured and returned so a half-cloned keg can't be
    // mistaken for a complete one.
    var first_err: ?anyerror = null;
    while (walker.next(io) catch return error.AccessDenied) |entry| {
        switch (entry.kind) {
            .directory => {
                dst_dir.createDirPath(io, entry.path) catch |err| captureFirst(&first_err, err);
            },
            .file => {
                if (std.Io.Dir.path.dirname(entry.path)) |parent| {
                    dst_dir.createDirPath(io, parent) catch |err| captureFirst(&first_err, err);
                }
                std.Io.Dir.copyFile(entry.dir, entry.basename, dst_dir, entry.path, io, .{}) catch |err|
                    captureFirst(&first_err, err);
            },
            .sym_link => {
                var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const n = std.Io.Dir.readLink(entry.dir, io, entry.basename, &link_buf) catch |err| {
                    captureFirst(&first_err, err);
                    continue;
                };
                dst_dir.symLink(io, link_buf[0..n], entry.path, .{}) catch |err|
                    captureFirst(&first_err, err);
            },
            else => {},
        }
    }

    if (first_err) |e| return e;
}

fn captureFirst(slot: *?anyerror, err: anyerror) void {
    if (slot.* == null) slot.* = err;
}

test "cloneTreeAt writes into the opened directory, not through a link planted after the open" {
    const io = std.Options.debug_io;
    const root = "/tmp/malt_clone_at";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/src/a");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/in/dir");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/out");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/src/a/f", .data = "x" });

    var dst = try std.Io.Dir.cwd().openDir(io, root ++ "/in/dir", .{});
    defer dst.close(io);
    try std.Io.Dir.cwd().rename(root ++ "/in/dir", std.Io.Dir.cwd(), root ++ "/in/moved", io);
    try std.Io.Dir.cwd().symLink(io, root ++ "/out", root ++ "/in/dir", .{});

    try cloneTreeAt(io, std.testing.allocator, std.Io.Dir.cwd(), root ++ "/src", dst, "copy");

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, root ++ "/out/copy", .{}));
    try std.Io.Dir.cwd().access(io, root ++ "/in/moved/copy/a/f", .{});
}

test "copyTreeFallbackAt writes into the opened directory, not through a link planted after the open" {
    const io = std.Options.debug_io;
    const root = "/tmp/malt_copy_at";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/src/a");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/in/dir");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/out");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = root ++ "/src/a/f", .data = "x" });

    var dst = try std.Io.Dir.cwd().openDir(io, root ++ "/in/dir", .{});
    defer dst.close(io);
    try std.Io.Dir.cwd().rename(root ++ "/in/dir", std.Io.Dir.cwd(), root ++ "/in/moved", io);
    try std.Io.Dir.cwd().symLink(io, root ++ "/out", root ++ "/in/dir", .{});

    try copyTreeFallbackAt(io, std.testing.allocator, std.Io.Dir.cwd(), root ++ "/src", dst, "copy");

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, root ++ "/out/copy", .{}));
    try std.Io.Dir.cwd().access(io, root ++ "/in/moved/copy/a/f", .{});
}

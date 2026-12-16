const std = @import("std");
const testing = std.testing;

const schema = @import("../db/schema.zig");
const sqlite = @import("../db/sqlite.zig");

pub const LinkError = error{ ConflictFound, LinkFailed, UnlinkFailed, OutOfMemory };

pub const Conflict = struct {
    link_path: []const u8,
    existing_keg: []const u8,
    /// False when the slot holds a stray file or directory rather than a
    /// keg's symlink: no package owns it, so only the user can clear it.
    owned_by_keg: bool = true,
    /// An ancestor of the slot clashes, not the slot itself. Linking would
    /// write inside the other keg, so no override may cover it.
    structural: bool = false,
    /// The link points into this prefix's own Cellar. Only such a link may
    /// change hands; a user's or a cask's link never does. Off by default so
    /// a conflict that skips the check cannot be taken over.
    in_cellar: bool = false,
};

pub const Linker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.Database,
    prefix: []const u8,

    /// Keg subdirectories whose contents get symlinked into the prefix,
    /// recursing into nested subdirs (lib/pkgconfig, share/man, …).
    /// `bin`/`sbin` lead so the bin-isolated variant is a tail slice
    /// (`[2..]`). The install path also reads this to decide whether an
    /// extracted archive produced anything linkable at all. `link` and
    /// `checkConflicts` both slice this one list, so they cannot drift.
    pub const linkable_dirs = [_][]const u8{ "bin", "sbin", "lib", "include", "share", "etc" };

    pub fn init(io: std.Io, allocator: std.mem.Allocator, db: *sqlite.Database, prefix: []const u8) Linker {
        return .{ .allocator = allocator, .io = io, .db = db, .prefix = prefix };
    }

    /// Check for symlink conflicts before linking. When `bin_isolated`
    /// is true, the probe skips `bin`/`sbin` to mirror the link-side
    /// policy — otherwise a dep installed under isolation would falsely
    /// trigger a conflict against a keg whose bins were never linked.
    pub fn checkConflicts(self: *Linker, keg_path: []const u8, bin_isolated: bool) ![]Conflict {
        try requireAbsolute(keg_path);
        // Same slice `link` uses: bin-isolated drops the leading bin/sbin.
        const dirs_to_check: []const []const u8 = if (bin_isolated) linkable_dirs[2..] else &linkable_dirs;
        var conflicts: std.ArrayList(Conflict) = .empty;

        for (dirs_to_check) |subdir| {
            // Collect nested leaves first (share/man/man1/*, lib/pkgconfig/*),
            // then probe each — keep this in step with linkSubdir's walk.
            var leaves: std.ArrayList([]u8) = .empty;
            defer {
                for (leaves.items) |p| self.allocator.free(p);
                leaves.deinit(self.allocator);
            }
            self.collectLeafPaths(keg_path, subdir, &leaves);
            if (leaves.items.len == 0) continue;

            var prefix_dir_buf: [512]u8 = undefined;
            const prefix_subdir = std.mem.print(&prefix_dir_buf, "{s}/{s}", .{ self.prefix, subdir }) catch continue;

            var prefix_dir = std.Io.Dir.openDirAbsolute(self.io, prefix_subdir, .{}) catch continue;
            defer prefix_dir.close(self.io);

            for (leaves.items) |rel| {
                // File-vs-directory clash (ancestor is a non-dir, or the leaf
                // slot is a dir): invisible to readLink, but linking would
                // fail — flag it so the pre-check isn't falsely clean.
                if (self.structuralConflict(prefix_dir, rel)) |clash| {
                    var lp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const link_path = std.mem.print(&lp_buf, "{s}/{s}/{s}", .{ self.prefix, subdir, clash }) catch continue;
                    // Name the owning keg when the clashing node is a keg
                    // symlink; otherwise report the bare structural clash.
                    var owner_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const owner: ?[]const u8 = if (prefix_dir.readLink(self.io, clash, &owner_buf)) |n|
                        (extractKegFromPath(owner_buf[0..n]) orelse owner_buf[0..n])
                    else |_|
                        null;
                    conflicts.append(self.allocator, .{
                        .link_path = self.allocator.dupe(u8, link_path) catch continue,
                        .existing_keg = self.allocator.dupe(u8, owner orelse "existing directory") catch continue,
                        .owned_by_keg = owner != null,
                        .structural = true,
                    }) catch continue;
                    continue;
                }

                // Check if a symlink already exists at the target location.
                // 1 KiB fits every path malt produces under its prefix — the
                // previous `max_path_bytes` (~4 KiB) was stack-wasteful when
                // scanning kegs with many files. `rel` is the full nested
                // path relative to the linkable dir.
                var link_target_buf: [1024]u8 = undefined;
                const existing_keg: []const u8, const owned_by_keg, const in_cellar = blk: {
                    const n = prefix_dir.readLink(self.io, rel, &link_target_buf) catch |err| switch (err) {
                        error.FileNotFound => continue, // slot is free
                        // Anything else (a regular file, an unreadable entry)
                        // is occupied by something we cannot verify; `link`
                        // would replace it, so refuse here.
                        else => break :blk .{ "existing file", false, false },
                    };
                    const target = link_target_buf[0..n];
                    if (isUnderKeg(target, keg_path)) continue; // our own link
                    // Targets look like: /opt/malt/Cellar/<name>/<ver>/bin/<file>.
                    const root = std.mem.trimEnd(u8, self.prefix, "/");
                    // Skip repeated slashes: a "/opt/malt/" prefix yields "//Cellar".
                    const rest = if (std.mem.startsWith(u8, target, root)) target[root.len..] else "";
                    const ours = rest.len > 0 and rest[0] == '/' and
                        std.mem.startsWith(u8, std.mem.trimStart(u8, rest, "/"), "Cellar/") and
                        std.mem.find(u8, rest, "/../") == null; // a climb leaves the Cellar
                    break :blk .{ extractKegFromPath(target) orelse target, true, ours };
                };

                var link_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const link_path = std.mem.print(&link_path_buf, "{s}/{s}/{s}", .{ self.prefix, subdir, rel }) catch continue;
                conflicts.append(self.allocator, .{
                    .link_path = self.allocator.dupe(u8, link_path) catch continue,
                    .existing_keg = self.allocator.dupe(u8, existing_keg) catch continue,
                    .owned_by_keg = owned_by_keg,
                    .in_cellar = in_cellar,
                }) catch continue;
            }
        }

        return conflicts.toOwnedSlice(self.allocator) catch return &.{};
    }

    /// Collect the relative paths of every leaf (file or symlink) under
    /// `keg_path/subdir`, recursing into nested dirs. Read-only BFS: the
    /// caller mutates the prefix afterward. Shared by `link` and
    /// `checkConflicts` so both act on the same leaf set and cannot drift.
    /// Caller owns and frees the returned paths.
    fn collectLeafPaths(self: *Linker, keg_path: []const u8, subdir: []const u8, out: *std.ArrayList([]u8)) void {
        var base_buf: [512]u8 = undefined;
        const base = std.mem.print(&base_buf, "{s}/{s}", .{ keg_path, subdir }) catch return;

        // BFS: `pending` holds dir paths relative to `base`; "" is the root.
        var pending: std.ArrayList([]u8) = .empty;
        defer {
            for (pending.items) |p| self.allocator.free(p);
            pending.deinit(self.allocator);
        }
        pending.append(self.allocator, self.allocator.dupe(u8, "") catch return) catch return;

        var i: usize = 0;
        while (i < pending.items.len) : (i += 1) {
            const rel = pending.items[i];
            // Path buffers are sized to the OS path max: a leaf read from the
            // filesystem is a real path (≤ PATH_MAX), so composing it here
            // never truncates — no real leaf is silently dropped.
            var lvl_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const lvl_path = if (rel.len == 0)
                base
            else
                std.mem.print(&lvl_buf, "{s}/{s}", .{ base, rel }) catch continue;

            var lvl = std.Io.Dir.openDirAbsolute(self.io, lvl_path, .{ .iterate = true }) catch continue;
            defer lvl.close(self.io);
            var it = lvl.iterate();
            while (it.next(self.io) catch null) |entry| {
                var child_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const child = if (rel.len == 0)
                    std.mem.print(&child_buf, "{s}", .{entry.name}) catch continue
                else
                    std.mem.print(&child_buf, "{s}/{s}", .{ rel, entry.name }) catch continue;
                const dup = self.allocator.dupe(u8, child) catch continue;
                if (entry.kind == .directory) {
                    pending.append(self.allocator, dup) catch self.allocator.free(dup);
                } else {
                    out.append(self.allocator, dup) catch self.allocator.free(dup);
                }
            }
        }
    }

    /// Detect a file-vs-directory clash the symlink probe can't see: an
    /// ancestor of `rel` already exists as a non-directory (so `rel`'s nested
    /// parent can't be created), or `rel` itself is an existing directory (so
    /// the leaf slot is taken). `prefix_dir` is opened at `<prefix>/<subdir>`.
    /// Returns the offending prefix-relative component, or null when clear.
    fn structuralConflict(self: *Linker, prefix_dir: std.Io.Dir, rel: []const u8) ?[]const u8 {
        var pos: usize = 0;
        while (pos < rel.len) {
            const slash = std.mem.findScalarPos(u8, rel, pos, '/');
            const partial = rel[0 .. slash orelse rel.len]; // cumulative path so far
            const is_last = slash == null;
            const st = prefix_dir.statFile(self.io, partial, .{ .follow_symlinks = false }) catch
                return null; // component absent → nothing below can clash
            if (is_last) {
                if (st.kind == .directory) return partial; // leaf slot is a dir
            } else if (st.kind != .directory) {
                return partial; // an ancestor is a file/symlink
            }
            pos = (slash orelse rel.len) + 1;
        }
        return null;
    }

    /// The keg walk uses absolute-only opens, which abort on a relative path;
    /// a damaged record must fail the call instead of the process.
    fn requireAbsolute(keg_path: []const u8) LinkError!void {
        if (!std.Io.Dir.path.isAbsolute(keg_path)) return LinkError.LinkFailed;
    }

    /// True when `target` lies inside `keg_path`. A bare prefix match is not
    /// enough: `Cellar/foo/1.0_1` continues `Cellar/foo/1.0` byte-for-byte.
    pub fn isUnderKeg(target: []const u8, keg_path: []const u8) bool {
        return target.len > keg_path.len and
            std.mem.startsWith(u8, target, keg_path) and
            target[keg_path.len] == '/';
    }

    /// Extract "Cellar/<name>/<ver>" from a full path like "/opt/malt/Cellar/foo/1.0/bin/foo"
    fn extractKegFromPath(path: []const u8) ?[]const u8 {
        const cellar_marker = "Cellar/";
        const idx = std.mem.find(u8, path, cellar_marker) orelse return null;
        const after = path[idx + cellar_marker.len ..];
        // Find the slash between <name> and <ver>, then the slash after <ver>.
        const first_slash = std.mem.findScalar(u8, after, '/') orelse return after;
        const rest = after[first_slash + 1 ..];
        const second_slash = std.mem.findScalar(u8, rest, '/') orelse return after;
        return path[idx .. idx + cellar_marker.len + first_slash + 1 + second_slash];
    }

    /// Create symlinks for all files in a keg, recording in DB.
    /// When `bin_isolated` is true, the keg's `bin`/`sbin` contents are
    /// deliberately left unlinked — `opt/<name>` and dependents'
    /// `LC_LOAD_DYLIB` paths continue to resolve via `lib`, so compiled
    /// formulae are unaffected; only the global PATH entries disappear.
    pub fn link(self: *Linker, keg_path: []const u8, name: []const u8, keg_id: i64, bin_isolated: bool) !void {
        _ = name;
        try requireAbsolute(keg_path);
        // bin-isolated drops the leading `bin`/`sbin`; full keeps them.
        const dirs_to_link: []const []const u8 = if (bin_isolated) linkable_dirs[2..] else &linkable_dirs;

        // One statement and one transaction per keg, not per leaf: in
        // autocommit every row cost its own WAL commit and fsync.
        var insert = try self.db.prepare(
            "INSERT OR REPLACE INTO links (keg_id, link_path, target) VALUES (?1, ?2, ?3);",
        );
        defer insert.finalize();

        // `rollback` and `upgrade` link inside their own transaction, and
        // SQLite has no nested BEGIN.
        const own_txn = !self.db.inTransaction();
        if (own_txn) try self.db.beginTransaction();
        // Rows are a ledger of symlinks already on disk, so a partial run keeps
        // what it wrote; rolling back would strand those symlinks untracked.
        errdefer if (own_txn) {
            self.db.commit() catch self.db.rollback();
        };

        for (dirs_to_link) |subdir| {
            // linkSubdir swallows per-leaf filesystem hiccups but propagates a
            // DB write failure; surface it so install can roll the keg back
            // rather than leave it silently half-linked.
            try self.linkSubdir(keg_path, subdir, keg_id, &insert);
        }

        if (own_txn) try self.db.commit();
    }

    fn linkSubdir(self: *Linker, keg_path: []const u8, subdir: []const u8, keg_id: i64, insert: *sqlite.Statement) !void {
        // Mirror the keg's tree as real dirs under the prefix and symlink
        // each leaf — the same traversal `checkConflicts` uses, so a nested
        // conflict the pre-check flags is exactly what link would create.
        // Whole-dir symlinking would break when two kegs share a nested dir
        // (share/man/man1, lib/pkgconfig, share/locale). Empty keg dirs
        // yield no leaf, so there is nothing to link.
        var leaves: std.ArrayList([]u8) = .empty;
        defer {
            for (leaves.items) |p| self.allocator.free(p);
            leaves.deinit(self.allocator);
        }
        self.collectLeafPaths(keg_path, subdir, &leaves);
        if (leaves.items.len == 0) return;

        // Ensure the top-level prefix dir exists; nested parents are created
        // per-leaf below.
        var parent_buf: [512]u8 = undefined;
        const parent = std.mem.print(&parent_buf, "{s}/{s}", .{ self.prefix, subdir }) catch return;
        std.Io.Dir.createDirAbsolute(self.io, parent, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return,
        };

        var parent_dir = std.Io.Dir.openDirAbsolute(self.io, parent, .{}) catch return;
        defer parent_dir.close(self.io);

        // Leaves arrive clustered by directory, so caching the last parent
        // skips nearly every createDirPath. A miss just costs the usual call.
        var last_parent: ?[]const u8 = null;

        for (leaves.items) |rel| {
            // `rel` is relative and may nest (e.g. "pkgconfig/foo.pc").
            // Create the leaf's prefix-side parent before linking.
            const rel_parent = std.Io.Dir.path.dirname(rel);
            if (rel_parent) |rp| {
                if (last_parent == null or !std.mem.eql(u8, last_parent.?, rp)) {
                    // A link in place of a parent would carry the leaf out of the prefix.
                    if (self.structuralConflict(parent_dir, rel) != null) continue;
                    parent_dir.createDirPath(self.io, rp) catch continue;
                    last_parent = rp;
                }
            }

            // Path buffers sized to the OS path max so a real keg leaf never
            // truncates (see collectLeafPaths).
            var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const target = std.mem.print(&target_buf, "{s}/{s}/{s}", .{ keg_path, subdir, rel }) catch continue;

            // An empty slot needs one syscall, not the three temp+rename cost.
            // Only an occupied slot needs atomic replacement; `replaceLink`
            // still gives it that, so the link is never momentarily absent.
            parent_dir.symLink(self.io, target, rel, .{}) catch |e| switch (e) {
                error.PathAlreadyExists => self.replaceLink(parent_dir, target, rel) catch continue,
                else => continue,
            };

            // Build the full link path for DB recording
            var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const link_path = std.mem.print(&link_buf, "{s}/{s}/{s}", .{ self.prefix, subdir, rel }) catch continue;

            // Record the link. On DB failure, back out the symlink we just
            // made — a DB-less symlink is an orphan `unlink` can't find — and
            // propagate so the caller (install) rolls the keg back instead of
            // reporting a half-linked keg as success.
            recordLink(insert, keg_id, link_path, target) catch |e| {
                parent_dir.deleteFile(self.io, rel) catch {};
                return e;
            };
        }
    }

    /// Replace an occupied leaf slot without ever emptying it: symlink at a
    /// temp name in the same directory, then rename over the old entry.
    fn replaceLink(self: *Linker, dir: std.Io.Dir, target: []const u8, rel: []const u8) !void {
        var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tmp = if (std.Io.Dir.path.dirname(rel)) |rp|
            try std.mem.print(&tmp_buf, "{s}/.malt_tmp_{s}", .{ rp, std.Io.Dir.path.basename(rel) })
        else
            try std.mem.print(&tmp_buf, ".malt_tmp_{s}", .{rel});

        // Stale tmp from a prior aborted link; symLink would otherwise EEXIST.
        dir.deleteFile(self.io, tmp) catch {};
        try dir.symLink(self.io, target, tmp, .{});
        dir.rename(tmp, dir, rel, self.io) catch {
            // Rename failed — fall back to direct replacement (non-atomic).
            dir.deleteFile(self.io, tmp) catch {};
            dir.deleteFile(self.io, rel) catch {};
            try dir.symLink(self.io, target, rel, .{});
        };
    }

    /// Bind and run one row on the statement `link` prepared for this keg.
    fn recordLink(stmt: *sqlite.Statement, keg_id: i64, link_path: []const u8, target: []const u8) !void {
        try stmt.reset();
        try stmt.bindInt(1, keg_id);
        try stmt.bindText(2, link_path);
        try stmt.bindText(3, target);
        _ = stmt.step() catch |e| {
            // `link` commits on the way out, and SQLite can refuse a COMMIT
            // while a statement is still active. Reset only re-reports `e`.
            stmt.reset() catch {};
            return e;
        };
    }

    /// Put back a keg-only keg's links after an upgrade or rollback.
    /// A keg-only keg owns no public links by default, so this links only a
    /// keg that held some (`held`, a hand `mt link`). If another keg holds
    /// one of its slots it links nothing: a full relink would take them back
    /// from a successor that took them over. True when it skipped for that
    /// reason, so the caller can tell the user.
    pub fn linkHeld(self: *Linker, keg_path: []const u8, name: []const u8, keg_id: i64, bin_isolated: bool, held: bool) !bool {
        if (!held) return false;
        const found = try self.checkConflicts(keg_path, bin_isolated);
        defer {
            for (found) |c| {
                self.allocator.free(c.link_path);
                self.allocator.free(c.existing_keg);
            }
            if (found.len > 0) self.allocator.free(found);
        }
        if (found.len > 0) {
            // Drop the stale rows of the slots that were not put back.
            self.unlink(keg_id) catch {};
            return true;
        }
        try self.link(keg_path, name, keg_id, bin_isolated);
        return false;
    }

    /// `link` for a regular keg, `linkHeld` for a keg-only one.
    pub fn relink(self: *Linker, keg_path: []const u8, name: []const u8, keg_id: i64, bin_isolated: bool, keg_only: bool, held: bool) !bool {
        if (keg_only) return self.linkHeld(keg_path, name, keg_id, bin_isolated, held);
        try self.link(keg_path, name, keg_id, bin_isolated);
        return false;
    }

    /// Create `opt/{name} -> Cellar/{name}/{version}` symlink.
    ///
    /// Dependents' relocated `LC_LOAD_DYLIB` entries point into
    /// `<prefix>/opt/<dep>/lib/...`; a missing link there surfaces as a
    /// dyld load failure at *runtime*, far from this call. Errors
    /// propagate so the caller can surface them at install time.
    pub fn linkOpt(self: *Linker, name: []const u8, version: []const u8) !void {
        var opt_parent_buf: [512]u8 = undefined;
        const opt_parent = try std.mem.print(&opt_parent_buf, "{s}/opt", .{self.prefix});
        std.Io.Dir.createDirAbsolute(self.io, opt_parent, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };

        var opt_dir = try std.Io.Dir.openDirAbsolute(self.io, opt_parent, .{});
        defer opt_dir.close(self.io);

        var cellar_buf: [512]u8 = undefined;
        const cellar_path = try std.mem.print(&cellar_buf, "{s}/Cellar/{s}/{s}", .{ self.prefix, name, version });

        // Stale opt link from a prior version; symLink would otherwise EEXIST.
        // Best-effort: a directory at opt/<name> isn't removable here, and
        // the symLink below surfaces the real obstruction as PathAlreadyExists.
        opt_dir.deleteFile(self.io, name) catch {};

        try opt_dir.symLink(self.io, cellar_path, name, .{});
    }

    /// Remove all symlinks for a keg (from DB).
    pub fn unlink(self: *Linker, keg_id: i64) sqlite.SqliteError!void {
        var stmt = try self.db.prepare("SELECT link_path FROM links WHERE keg_id = ?1;");
        defer stmt.finalize();
        try stmt.bindInt(1, keg_id);

        while (try stmt.step()) {
            const link_path = stmt.columnText(0) orelse continue;
            const path_slice = std.mem.sliceTo(link_path, 0);
            // malt only ever puts links here: a real file is the user's.
            var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.Io.Dir.cwd().readLink(self.io, path_slice, &link_buf)) |_| {} else |e| if (e == error.NotLink) continue;
            // Symlink may already be gone from the filesystem; DB row is the source of truth we're flushing.
            std.Io.Dir.cwd().deleteFile(self.io, path_slice) catch {};
            // Prune the nested dirs `link` created (share/man/man1, …) so
            // they don't linger once emptied.
            self.pruneEmptyParents(path_slice);
        }

        var del_stmt = try self.db.prepare("DELETE FROM links WHERE keg_id = ?1;");
        defer del_stmt.finalize();
        try del_stmt.bindInt(1, keg_id);
        _ = try del_stmt.step();
    }

    /// Remove now-empty ancestor dirs of `link_path`, climbing until the
    /// first non-empty dir or the prefix root. `deleteDirAbsolute` only
    /// succeeds on an empty dir, so a dir another keg still links into
    /// survives; the prefix itself is never touched.
    fn pruneEmptyParents(self: *Linker, link_path: []const u8) void {
        var dir = std.Io.Dir.path.dirname(link_path) orelse return;
        while (dir.len > self.prefix.len and std.mem.startsWith(u8, dir, self.prefix)) {
            std.Io.Dir.deleteDirAbsolute(self.io, dir) catch return;
            dir = std.Io.Dir.path.dirname(dir) orelse return;
        }
    }
};

/// A broken symlink is one whose target genuinely does not exist. Any other
/// `statFile` failure (AccessDenied, …) means "can't tell", so the link is
/// left intact.
pub fn isDanglingLinkError(err: anyerror) bool {
    return err == error.FileNotFound;
}

/// Deepest nesting `forEachBrokenLink` descends. Prefix trees are shallow
/// (`share/locale/<lang>/LC_MESSAGES` is about the worst case); the cap only
/// bounds stack use if something pathological shows up.
const max_link_depth: u8 = 16;

/// Visit every *dangling* symlink under the prefix's linkable dirs, recursing
/// into nested directories the way `link` creates them. Keyed off
/// `linkable_dirs`, so what the sweep inspects cannot drift from what the
/// linker writes. The direct links in `opt/` are added on purpose: linkOpt
/// makes them. `visit` receives the open containing dir, that dir's
/// prefix-relative path, and the entry name, so `<subdir>/<name>` is the full
/// path while `dir.deleteFile(name)` still resolves.
pub fn forEachBrokenLink(
    io: std.Io,
    prefix: []const u8,
    context: anytype,
    comptime visit: fn (@TypeOf(context), dir: std.Io.Dir, subdir: []const u8, name: []const u8) void,
) void {
    for (Linker.linkable_dirs) |subdir| {
        walkLinkDir(io, prefix, subdir, 0, context, visit);
    }
    // linkOpt makes these, not link(). Start at the depth cap so only direct
    // links are visited: a real dir in `opt/` is not ours to walk.
    walkLinkDir(io, prefix, "opt", max_link_depth - 1, context, visit);
}

fn walkLinkDir(
    io: std.Io,
    prefix: []const u8,
    rel: []const u8,
    depth: u8,
    context: anytype,
    comptime visit: fn (@TypeOf(context), dir: std.Io.Dir, subdir: []const u8, name: []const u8) void,
) void {
    if (depth >= max_link_depth) return;

    var dir_buf: [512]u8 = undefined;
    const dir_path = std.mem.print(&dir_buf, "{s}/{s}", .{ prefix, rel }) catch return;
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        // A symlinked directory reports as `.sym_link`, so descending here
        // never leaves the prefix or loops.
        if (entry.kind == .directory) {
            var child_buf: [512]u8 = undefined;
            const child = std.mem.print(&child_buf, "{s}/{s}", .{ rel, entry.name }) catch continue;
            walkLinkDir(io, prefix, child, depth + 1, context, visit);
            continue;
        }
        if (entry.kind != .sym_link) continue;
        _ = dir.statFile(io, entry.name, .{}) catch |err| {
            if (isDanglingLinkError(err)) visit(context, dir, rel, entry.name);
            continue;
        };
    }
}

test "the broken-link sweep covers every dir the linker writes into" {
    // The sweep used to keep its own copy of this list, which silently lost
    // `etc`. Deriving it here is what stops that happening again.
    const swept: []const []const u8 = &Linker.linkable_dirs;
    var has_etc = false;
    for (swept) |d| {
        if (std.mem.eql(u8, d, "etc")) has_etc = true;
    }
    try testing.expect(has_etc);
    try testing.expectEqual(@as(usize, 6), swept.len);
}

test "the broken-link sweep reports a dangling opt link, not a live one or a nested one" {
    const io = std.Options.debug_io;
    var base_buf: [128]u8 = undefined;
    const base = try std.mem.print(&base_buf, "/tmp/mt_linker_optsweep_{d}", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var live_buf: [160]u8 = undefined;
    const live_target = try std.mem.print(&live_buf, "{s}/real", .{base});
    try std.Io.Dir.cwd().createDirPath(io, live_target);
    var opt_buf: [160]u8 = undefined;
    const opt = try std.mem.print(&opt_buf, "{s}/opt", .{base});
    try std.Io.Dir.cwd().createDirPath(io, opt);

    var link_buf: [160]u8 = undefined;
    try std.Io.Dir.symLinkAbsolute(io, "/malt-test-target-that-does-not-exist", try std.mem.print(&link_buf, "{s}/gone", .{opt}), .{});
    try std.Io.Dir.symLinkAbsolute(io, live_target, try std.mem.print(&link_buf, "{s}/live", .{opt}), .{});

    const Seen = struct {
        gone: u32 = 0,
        other: u32 = 0,
        fn visit(self: *@This(), _: std.Io.Dir, subdir: []const u8, name: []const u8) void {
            if (std.mem.eql(u8, subdir, "opt") and std.mem.eql(u8, name, "gone")) {
                self.gone += 1;
            } else self.other += 1;
        }
    };
    // A dangling link inside a real dir under `opt/` is not ours to remove.
    var nested_buf: [160]u8 = undefined;
    const nested = try std.mem.print(&nested_buf, "{s}/stray", .{opt});
    try std.Io.Dir.cwd().createDirPath(io, nested);
    try std.Io.Dir.symLinkAbsolute(io, "/malt-test-target-that-does-not-exist", try std.mem.print(&link_buf, "{s}/dead", .{nested}), .{});

    var seen: Seen = .{};
    forEachBrokenLink(io, base, &seen, Seen.visit);
    try testing.expectEqual(@as(u32, 1), seen.gone);
    try testing.expectEqual(@as(u32, 0), seen.other);
}

test "isUnderKeg: only a '/' after the keg path counts as inside it" {
    const keg = "/opt/malt/Cellar/foo/1.0";
    try testing.expect(Linker.isUnderKeg("/opt/malt/Cellar/foo/1.0/bin/x", keg));
    try testing.expect(!Linker.isUnderKeg("/opt/malt/Cellar/foo/1.0_1/bin/x", keg));
    try testing.expect(!Linker.isUnderKeg("/opt/malt/Cellar/foo/1.0.1/bin/x", keg));
    try testing.expect(!Linker.isUnderKeg("/opt/malt/Cellar/foo/1.0", keg));
    try testing.expect(!Linker.isUnderKeg("/opt/malt/Cellar/foo/1.", keg));
    try testing.expect(!Linker.isUnderKeg("/opt/malt/Cellar/bar/1.0/bin/x", keg));
}

test "isDanglingLinkError: only a missing target counts" {
    try testing.expect(isDanglingLinkError(error.FileNotFound));
    try testing.expect(!isDanglingLinkError(error.AccessDenied));
    try testing.expect(!isDanglingLinkError(error.SymLinkLoop));
}

/// Read-only link status for a keg: true iff any symlink is recorded for
/// it in `links`. Counterpart to `link`/`unlink`; `mt list --json
/// --linked` uses it to report whether a keg is active in the prefix.
/// Any DB error reads as "not linked" rather than failing the row.
pub fn isKegLinked(db: *sqlite.Database, keg_id: i64) bool {
    var stmt = db.prepare("SELECT EXISTS(SELECT 1 FROM links WHERE keg_id = ?1);") catch return false;
    defer stmt.finalize();
    stmt.bindInt(1, keg_id) catch return false;
    if (stmt.step() catch false) return stmt.columnInt(0) != 0;
    return false;
}

test "isKegLinked reflects whether the keg has link rows" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try db.exec(
        \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
        \\VALUES (1, 'linked-keg', 'linked-keg', '1.0', 'aa', '/c/linked-keg/1.0'),
        \\       (2, 'bare-keg',   'bare-keg',   '2.0', 'bb', '/c/bare-keg/2.0');
    );
    // Only keg 1 has a recorded symlink.
    try db.exec(
        \\INSERT INTO links (keg_id, link_path, target)
        \\VALUES (1, '/opt/malt/bin/linked-keg', '/c/linked-keg/1.0/bin/linked-keg');
    );

    try testing.expect(isKegLinked(&db, 1));
    try testing.expect(!isKegLinked(&db, 2));
    // A keg id that doesn't exist is simply "not linked".
    try testing.expect(!isKegLinked(&db, 999));
}

test "conflict-check dir set is derived from linkable_dirs for both isolation modes" {
    // Locks checkConflicts and link onto the one canonical list: the
    // non-isolated set is the whole list, the isolated set is the bin/sbin
    // tail. A one-sided edit to linkable_dirs must break this, not drift.
    const full: []const []const u8 = &Linker.linkable_dirs;
    const isolated: []const []const u8 = Linker.linkable_dirs[2..];

    const expected_full = [_][]const u8{ "bin", "sbin", "lib", "include", "share", "etc" };
    const expected_isolated = [_][]const u8{ "lib", "include", "share", "etc" };

    try testing.expectEqual(expected_full.len, full.len);
    for (full, expected_full) |got, want| try testing.expectEqualStrings(want, got);

    try testing.expectEqual(expected_isolated.len, isolated.len);
    for (isolated, expected_isolated) |got, want| try testing.expectEqualStrings(want, got);
}

test "link and checkConflicts refuse a relative keg path instead of aborting" {
    // Restore paths relink from DB rows after unlinking the old links, so a
    // damaged row must surface as an error they can report.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var linker = Linker.init(std.Options.debug_io, testing.allocator, &db, "/tmp/malt-linker-rel");
    try testing.expectError(LinkError.LinkFailed, linker.link("Cellar/relkeg/1.0", "relkeg", 1, false));
    try testing.expectError(LinkError.LinkFailed, linker.checkConflicts("Cellar/relkeg/1.0", false));
}

test "unlink leaves a real file at a recorded path, removes links, and drops every row" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
        \\VALUES (1, 'k', 'k', '1.0', 'aa', '/c/k/1.0');
    );
    const io = std.Options.debug_io;
    const prefix = "/tmp/malt_unlink_real_file";
    std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    try std.Io.Dir.cwd().createDirPath(io, prefix ++ "/bin");
    try std.Io.Dir.cwd().createDirPath(io, prefix ++ "/share/man/man1");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = prefix ++ "/bin/mine", .data = "user data" });
    try std.Io.Dir.symLinkAbsolute(io, "/c/k/1.0/bin/gone", prefix ++ "/bin/dangling", .{});
    try std.Io.Dir.symLinkAbsolute(io, "/usr/bin/true", prefix ++ "/bin/live", .{});
    // A recorded path with nothing on disk: its emptied parents still go.
    try db.exec(
        \\INSERT INTO links (keg_id, link_path, target) VALUES
        \\ (1, '/tmp/malt_unlink_real_file/bin/mine', '/c/k/1.0/bin/mine'),
        \\ (1, '/tmp/malt_unlink_real_file/bin/dangling', '/c/k/1.0/bin/gone'),
        \\ (1, '/tmp/malt_unlink_real_file/bin/live', '/usr/bin/true'),
        \\ (1, '/tmp/malt_unlink_real_file/share/man/man1/k.1', '/c/k/1.0/share/man/man1/k.1');
    );

    var linker = Linker.init(io, testing.allocator, &db, prefix);
    try linker.unlink(1);

    var buf: [64]u8 = undefined;
    const n = try std.Io.Dir.cwd().readFile(io, prefix ++ "/bin/mine", &buf);
    try testing.expectEqualStrings("user data", n);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, prefix ++ "/bin/live", .{}));
    var lbuf: [64]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, prefix ++ "/bin/dangling", &lbuf));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, prefix ++ "/share", .{}));
    try testing.expect(!isKegLinked(&db, 1));
}

fn writeTestFile(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn rowCount(db: *sqlite.Database, keg_id: i64) !i64 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM links WHERE keg_id = ?1;");
    defer stmt.finalize();
    try stmt.bindInt(1, keg_id);
    _ = try stmt.step();
    return stmt.columnInt(0);
}

test "link skips a leaf whose parent is a link, and keeps the file behind it" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
        \\VALUES (1, 'k', 'k', '1.0', 'aa', '/c/k/1.0');
    );
    const io = std.Options.debug_io;
    const root = "/tmp/malt_link_parent_is_link";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try writeTestFile(io, root ++ "/Cellar/k/1.0/share/man/man1/k.1", "keg");
    try writeTestFile(io, root ++ "/Cellar/k/1.0/share/doc/k/README", "keg");
    try writeTestFile(io, root ++ "/outside/man1/k.1", "user data");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/pfx/share");
    try std.Io.Dir.symLinkAbsolute(io, root ++ "/outside", root ++ "/pfx/share/man", .{});

    var linker = Linker.init(io, testing.allocator, &db, root ++ "/pfx");
    try linker.link(root ++ "/Cellar/k/1.0", "k", 1, false);

    var buf: [64]u8 = undefined;
    const kept = try std.Io.Dir.cwd().readFile(io, root ++ "/outside/man1/k.1", &buf);
    try testing.expectEqualStrings("user data", kept);
    // The unaffected leaf still links, and only it is recorded.
    var lbuf: [256]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(io, root ++ "/pfx/share/doc/k/README", &lbuf);
    try testing.expectEqualStrings(root ++ "/Cellar/k/1.0/share/doc/k/README", lbuf[0..n]);
    try testing.expectEqual(@as(i64, 1), try rowCount(&db, 1));
}

test "link still nests leaves, also in a directory two kegs share" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
        \\VALUES (1, 'a', 'a', '1.0', 'aa', '/c/a/1.0'), (2, 'b', 'b', '1.0', 'bb', '/c/b/1.0');
    );
    const io = std.Options.debug_io;
    const root = "/tmp/malt_link_nested_shared";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try writeTestFile(io, root ++ "/Cellar/a/1.0/share/man/man1/a.1", "a");
    try writeTestFile(io, root ++ "/Cellar/a/1.0/lib/pkgconfig/a.pc", "a");
    try writeTestFile(io, root ++ "/Cellar/b/1.0/share/man/man1/b.1", "b");
    try writeTestFile(io, root ++ "/Cellar/b/1.0/lib/pkgconfig/b.pc", "b");
    try std.Io.Dir.cwd().createDirPath(io, root ++ "/pfx");

    var linker = Linker.init(io, testing.allocator, &db, root ++ "/pfx");
    try linker.link(root ++ "/Cellar/a/1.0", "a", 1, false);
    try linker.link(root ++ "/Cellar/b/1.0", "b", 2, false);

    inline for (.{ "/share/man/man1/a.1", "/share/man/man1/b.1", "/lib/pkgconfig/a.pc", "/lib/pkgconfig/b.pc" }) |rel| {
        var lbuf: [256]u8 = undefined;
        _ = try std.Io.Dir.readLinkAbsolute(io, root ++ "/pfx" ++ rel, &lbuf);
    }
    try testing.expectEqual(@as(i64, 2), try rowCount(&db, 1));
    try testing.expectEqual(@as(i64, 2), try rowCount(&db, 2));
}

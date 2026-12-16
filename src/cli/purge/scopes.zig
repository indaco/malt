//! malt — per-scope runners driven by the purge orchestrator.  Each
//! `runX` is an independent bounded context that owns its own database
//! handle, allocator plumbing, and dry-run branching.  Output flows
//! through a `Reporter`: header → items → footer.  The orchestrator
//! collects the `TierResult` returned here into a summary table.

const std = @import("std");
const AppCtx = @import("../../app_ctx.zig").AppCtx;
const schema = @import("../../db/schema.zig");
const sqlite = @import("../../db/sqlite.zig");
const output = @import("../../ui/output.zig");
const store_mod = @import("../../core/store.zig");
const deps_mod = @import("../../core/deps.zig");
const linker_mod = @import("../../core/linker.zig");
const cellar_mod = @import("../../core/cellar.zig");
const formula_mod = @import("../../core/formula.zig");
const cask_mod = @import("../../core/cask.zig");
const relocated_store = @import("../../core/relocated_store.zig");
const tap_cache = @import("../../core/tap_cache.zig");
const outdated_mod = @import("../outdated.zig");
const snap_mod = @import("../outdated/snapshot.zig");
const services_mod = @import("../services.zig");
const supervisor_mod = @import("../../core/services/supervisor.zig");
const symlink = @import("../../fs/symlink.zig");
const store_path = @import("../../fs/store_path.zig");
const util = @import("util.zig");
const schema_report = @import("../schema_report.zig");
const report = @import("report.zig");

const TierResult = util.TierResult;

// ── Tier: --store-orphans (was `gc`) ────────────────────────────────────────

pub fn runStoreOrphans(ctx: *const AppCtx, allocator: std.mem.Allocator, prefix: []const u8, dry_run: bool) !TierResult {
    var result: TierResult = .{};
    var rep = report.Reporter.init("store-orphans", dry_run);
    rep.fmt = .short_hash;

    const io = ctx.io;
    var db = switch (util.openDbTri(io, prefix, dry_run)) {
        .absent => {
            rep.empty("no database — nothing to inspect");
            return result;
        },
        .unreadable => |e| {
            output.err("store-orphans: cannot open database ({s})", .{@errorName(e)});
            result.status = .err;
            result.error_kind = "db_unreadable";
            return result;
        },
        .opened => |db_val| db_val,
    };
    defer db.close();
    schema.initSchema(&db) catch |e| {
        if (reportSchemaTooNew("store-orphans", &db, e, prefix, &result)) return result;
        output.err("store-orphans: cannot init schema ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "schema_init";
        return result;
    };

    var store = store_mod.Store.init(io, allocator, &db, prefix);
    var orphans_list = store.orphans() catch {
        output.err("store-orphans: failed to enumerate orphans", .{});
        result.status = .err;
        result.error_kind = "enumerate_orphans";
        return result;
    };
    defer {
        for (orphans_list.items) |item| allocator.free(item);
        orphans_list.deinit(allocator);
    }

    if (orphans_list.items.len == 0) {
        rep.empty("no orphaned store entries");
        return result;
    }

    rep.header(orphans_list.items.len, "entry", "entries");

    // Stat the entry before remove() so we can credit freed bytes — the
    // path disappears as soon as `store.remove` returns.
    for (orphans_list.items) |sha| {
        var path_buf: [store_path.entry_buf_len]u8 = undefined;
        // A row whose key is not a store key is skipped, not fatal: the run
        // still reaps its neighbours, and doctor --fix sweeps the disk side.
        const entry_path = store_path.entry(&path_buf, prefix, sha) catch continue;
        const sz = util.pathSize(io, allocator, entry_path);

        rep.item(sha);
        if (!dry_run) {
            store.remove(sha) catch continue;
        }
        result.removed += 1;
        result.bytes += sz;
    }
    rep.done(orphans_list.items.len);
    return result;
}

// ── Tier: --unused-deps (was `autoremove`) ──────────────────────────────────

/// unlink() cannot see `opt/<name>` (no `links` row). Remove it when it dangles
/// or points into the keg just removed; keep it when another keg can own it.
fn removeOptLink(io: std.Io, prefix: []const u8, name: []const u8, keg_path: []const u8) void {
    var buf: [512]u8 = undefined;
    const path = std.mem.print(&buf, "{s}/opt/{s}", .{ prefix, name }) catch return;
    const cwd = std.Io.Dir.cwd();
    _ = cwd.statFile(io, path, .{}) catch |e| {
        if (linker_mod.isDanglingLinkError(e)) cwd.deleteFile(io, path) catch {};
        return;
    };
    // A failed Cellar removal leaves the keg dir, so the link still resolves.
    var target_buf: [512]u8 = undefined;
    const n = cwd.readLink(io, path, &target_buf) catch return;
    if (keg_path.len > 0 and std.mem.eql(u8, target_buf[0..n], keg_path)) cwd.deleteFile(io, path) catch {};
}

pub fn runUnusedDeps(ctx: *const AppCtx, allocator: std.mem.Allocator, prefix: []const u8, cache_dir: []const u8, dry_run: bool) !TierResult {
    var result: TierResult = .{};
    var rep = report.Reporter.init("unused-deps", dry_run);

    var db = switch (util.openDbTri(ctx.io, prefix, dry_run)) {
        .absent => {
            rep.empty("no database — nothing to inspect");
            return result;
        },
        .unreadable => |e| {
            output.err("unused-deps: cannot open database ({s})", .{@errorName(e)});
            result.status = .err;
            result.error_kind = "db_unreadable";
            return result;
        },
        .opened => |db_val| db_val,
    };
    defer db.close();
    schema.initSchema(&db) catch |e| {
        if (reportSchemaTooNew("unused-deps", &db, e, prefix, &result)) return result;
        output.err("unused-deps: cannot init schema ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "schema_init";
        return result;
    };

    const orphans = deps_mod.findOrphans(allocator, &db) catch {
        output.err("unused-deps: failed to find orphans", .{});
        result.status = .err;
        result.error_kind = "find_orphans";
        return result;
    };
    defer {
        for (orphans) |o| allocator.free(o);
        allocator.free(orphans);
    }

    if (orphans.len == 0) {
        rep.empty("no orphaned dependencies");
        return result;
    }

    const io = ctx.io;

    // Defense-in-depth: never reap a dep that a still-installed keg's
    // Mach-O actually links. Its `dependencies` edge may have been lost
    // (e.g. an upgrade that predated edge re-recording), so the DB calls
    // it an orphan while the binary still needs it — the binary wins.
    var removable: std.ArrayList([]const u8) = .empty;
    defer removable.deinit(allocator);
    for (orphans) |name| {
        var pkg_buf: [512]u8 = undefined;
        const pkg_path = std.mem.print(&pkg_buf, "{s}/Cellar/{s}", .{ prefix, name }) catch "";
        if (orphanStillLinked(io, allocator, &db, name)) {
            rep.note("keeping {s} — still linked by an installed package", .{name});
        } else if (pkg_path.len == 0 or symlink.isSymlinkOrUnreadable(io, pkg_path)) {
            // The teardown below refuses to delete through a link but would
            // still drop the row, so the run would report a removal that
            // never happened. Screen it out while the count is still honest.
            rep.note("keeping {s} - its Cellar entry is a symlink", .{name});
        } else {
            removable.append(allocator, name) catch {};
        }
    }

    if (removable.items.len == 0) return result;

    rep.header(removable.items.len, "package", "packages");

    if (dry_run) {
        for (removable.items) |name| {
            rep.item(name);
            if (kegHasService(&db, name)) rep.note("would retire the service registration for {s}", .{name});
        }
        rep.done(removable.items.len);
        result.removed = @intCast(removable.items.len);
        return result;
    }

    var linker = linker_mod.Linker.init(io, allocator, &db, prefix);
    var reaped = false;

    // Per-orphan removal is best-effort across all steps: a partially-linked
    // or partially-materialized keg must still be cleanable. Callers rely on
    // the DB `DELETE` as the authoritative removal signal; filesystem
    // side-effects converge on subsequent runs.
    for (removable.items) |name| {
        var stmt = db.prepare("SELECT id, cellar_path FROM kegs WHERE name = ?1;") catch continue;
        defer stmt.finalize();
        stmt.bindText(1, name) catch continue;

        if (stmt.step() catch false) {
            const keg_id = stmt.columnInt(0);
            const cellar_ptr = stmt.columnText(1);

            // The on-disk dir is named by pkg_version (`<version>_<revision>`),
            // so derive the leaf from cellar_path — raw `version` would miss a
            // revisioned keg's dir and leave it orphaned.
            const pkg_version = if (cellar_ptr) |c| std.Io.Dir.path.basename(std.mem.sliceTo(c, 0)) else "";

            // Credit cellar bytes before unlink: removing the keg deletes
            // the directory we'd otherwise stat.
            if (pkg_version.len > 0) {
                var path_buf: [512]u8 = undefined;
                const cellar_path = std.mem.print(&path_buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, pkg_version }) catch "";
                if (cellar_path.len > 0) result.bytes += util.pathSize(io, allocator, cellar_path);
            }

            // Before the files go, same order as `uninstall`: a row left
            // behind keeps advertising a service whose binary is gone.
            // Booting out a loaded job can take seconds, so say so first.
            // This and the kegs DELETE below are two writes without a
            // transaction: a crash between them leaves the keg listed with
            // no registration, which `mt reinstall` restores. The reverse
            // order would leave a loaded job nothing can reach.
            if (kegHasService(&db, name)) {
                services_mod.announceStop(io, allocator, &db, name);
                const retired = supervisor_mod.retireKegServices(.{ .allocator = allocator, .io = io, .db = &db }, name);
                if (retired > 0)
                    rep.note("retired the service registration for {s}", .{name})
                else
                    rep.note("{s}: its service is still loaded; run 'mt services stop {s}' then 'launchctl bootout' if it persists", .{ name, name });
            }

            linker.unlink(keg_id) catch {};
            if (pkg_version.len > 0) {
                cellar_mod.remove(io, prefix, name, pkg_version) catch {};
            }
            {
                var parent_buf: [512]u8 = undefined;
                const parent_path = std.mem.print(&parent_buf, "{s}/Cellar/{s}", .{ prefix, name }) catch "";
                // Parent dir may be non-empty (sibling versions still installed).
                if (parent_path.len > 0) std.Io.Dir.deleteDirAbsolute(io, parent_path) catch {};
            }
            var keg_buf: [512]u8 = undefined;
            const keg_path = if (pkg_version.len > 0)
                std.mem.print(&keg_buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, pkg_version }) catch ""
            else
                "";
            removeOptLink(io, prefix, name, keg_path);
            var del = db.prepare("DELETE FROM kegs WHERE id = ?1;") catch continue;
            defer del.finalize();
            del.bindInt(1, keg_id) catch continue;
            // The row delete is what makes the removal real; reporting it
            // before knowing the outcome once left `mt list` advertising a
            // keg whose files were already gone.
            _ = del.step() catch {
                rep.note("could not remove {s} from the database; its files are gone - 'mt doctor' reports the mismatch", .{name});
                continue;
            };
            reaped = true;
            rep.item(name);
            result.removed += 1;
        }
    }
    // Once, against the DB rather than a list of names: two keg rows can
    // share a name, and dropping the name would take the surviving
    // version's audit with it.
    if (reaped) outdated_mod.pruneSnapshot(io, allocator, &db, cache_dir);

    rep.done(removable.items.len);
    return result;
}

/// Keyed on the keg only, like `install/service.zig`'s twin: a label can
/// spell a formula name, and only the keg column says who owns the row.
fn kegHasService(db: *sqlite.Database, name: []const u8) bool {
    var stmt = db.prepare("SELECT 1 FROM services WHERE keg_name = ?;") catch return false;
    defer stmt.finalize();
    stmt.bindText(1, name) catch return false;
    return stmt.step() catch false;
}

/// True iff some installed keg other than `name` carries a Mach-O hard
/// link into `opt/<name>/`. The orphan scan trusts the `dependencies`
/// table; this read-only fallback trusts the binaries, so a dropped edge
/// can't get a still-linked dependency deleted. Best-effort: any DB or
/// I/O failure reads as "not linked" so cleanup keeps working.
///
/// ponytail: O(orphans × installed-kegs) with first-match short-circuit.
/// Only runs when orphans exist (rare) so it's fine; if cleanup ever gets
/// slow on huge prefixes, hoist to a single pass collecting the linked
/// opt-name set once.
fn orphanStillLinked(io: std.Io, allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) bool {
    var needle_buf: [256]u8 = undefined;
    const needle = std.mem.print(&needle_buf, "/opt/{s}/", .{name}) catch return false;

    var stmt = db.prepare("SELECT cellar_path FROM kegs WHERE name != ?1;") catch return false;
    defer stmt.finalize();
    stmt.bindText(1, name) catch return false;
    while (stmt.step() catch false) {
        const cp = stmt.columnText(0) orelse continue;
        if (cellar_mod.cellarLinksPath(io, allocator, std.mem.sliceTo(cp, 0), needle)) return true;
    }
    return false;
}

// ── Tier: --cache[=DAYS] (was `cleanup --prune=`) ───────────────────────────

pub fn runCache(ctx: *const AppCtx, allocator: std.mem.Allocator, cache_dir: []const u8, prefix: []const u8, max_age_days: i64, dry_run: bool, locked: bool) !TierResult {
    var result: TierResult = .{};

    var rep = report.Reporter.init("cache", dry_run);
    rep.note("pruning entries older than {d} {s} under {s}", .{
        max_age_days,
        report.pluralize(@intCast(max_age_days), "day", "days"),
        cache_dir,
    });
    pruneCacheRecursive(ctx.io, cache_dir, max_age_days, dry_run, &result, &rep);

    // Relocated kegs left by a past relocation-logic bump are pure cache and
    // DB-independent, so the cache sweep is their reclaim path. Each version
    // tree counts as one reclaimed item.
    const reaped = relocated_store.reapStaleVersions(ctx.io, allocator, prefix, !dry_run);
    if (reaped.removed > 0) {
        var lbl: [96]u8 = undefined;
        const label = std.mem.print(&lbl, "store-relocated: {d} stale version {s}", .{
            reaped.removed,
            report.pluralize(reaped.removed, "tree", "trees"),
        }) catch "store-relocated: stale version trees";
        rep.item(label);
        result.removed += reaped.removed;
        result.bytes += reaped.bytes;
    }

    // A store-less snapshot is only dead while no install can add its store
    // entry, so the sweep needs the lock. A dry run counts only the orphans
    // that are store-less now.
    if (!locked) rep.note("skipping orphaned snapshots: malt.lock was not taken", .{});
    const orphans: relocated_store.Reaped = if (locked)
        relocated_store.reapOrphans(ctx.io, allocator, prefix, !dry_run)
    else
        .{};
    if (orphans.removed > 0) {
        var lbl: [96]u8 = undefined;
        const label = std.mem.print(&lbl, "store-relocated: {d} orphaned {s}", .{
            orphans.removed,
            report.pluralize(orphans.removed, "snapshot", "snapshots"),
        }) catch "store-relocated: orphaned snapshots";
        rep.item(label);
        result.removed += orphans.removed;
        result.bytes += orphans.bytes;
    }

    rep.done(rep.seen);
    return result;
}

fn pruneCacheRecursive(io: std.Io, cache_dir: []const u8, max_age_days: i64, dry_run: bool, result: *TierResult, rep: *report.Reporter) void {
    var dir = std.Io.Dir.openDirAbsolute(io, cache_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const now = std.Io.Clock.real.now(io).toSeconds();

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            var sub_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const sub_path = std.mem.print(&sub_buf, "{s}/{s}", .{ cache_dir, entry.name }) catch continue;
            pruneCacheRecursive(io, sub_path, max_age_days, dry_run, result, rep);
            continue;
        }
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        const mtime_secs: i64 = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_s));
        if (tap_cache.olderThan(now, mtime_secs, max_age_days)) {
            if (!dry_run) dir.deleteFile(io, entry.name) catch continue;
            // Full path so users (and the smoke tests) can see WHERE the
            // file lived; the leaf alone hides path-of-cleanup hot spots.
            var label_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const label = std.mem.print(&label_buf, "{s}/{s}", .{ cache_dir, entry.name }) catch entry.name;
            rep.item(label);
            result.bytes += stat.size;
            result.removed += 1;
        }
    }
}

// ── Tier: --downloads (was `cleanup -s`) ────────────────────────────────────

// ── Tier: --broken-symlinks ────────────────────────────────────────────────

/// Unlink prefix symlinks whose target is gone. `doctor` names `mt cleanup` as
/// the repair for these, so the sweep has to live here and not only behind
/// `doctor --fix`.
pub fn runBrokenSymlinks(ctx: *const AppCtx, prefix: []const u8, dry_run: bool) !TierResult {
    var result: TierResult = .{};
    var rep = report.Reporter.init("broken-symlinks", dry_run);

    // Two-pass so the header count is accurate before any item prints,
    // matching the other scopes. The walk is the same both times.
    const Counter = struct {
        n: usize = 0,
        fn visit(self: *@This(), _: std.Io.Dir, _: []const u8, _: []const u8) void {
            self.n += 1;
        }
    };
    var counter = Counter{};
    linker_mod.forEachBrokenLink(ctx.io, prefix, &counter, Counter.visit);

    if (counter.n == 0) {
        rep.empty("no broken symlinks");
        return result;
    }
    rep.header(counter.n, "broken symlink", "broken symlinks");

    const Sweep = struct {
        io: std.Io,
        rep: *report.Reporter,
        dry_run: bool,
        removed: u32 = 0,
        fn visit(self: *@This(), dir: std.Io.Dir, subdir: []const u8, name: []const u8) void {
            // A link we cannot unlink was not removed, so don't count it.
            if (!self.dry_run) dir.deleteFile(self.io, name) catch return;
            var buf: [512]u8 = undefined;
            self.rep.item(std.mem.print(&buf, "{s}/{s}", .{ subdir, name }) catch name);
            self.removed += 1;
        }
    };
    var sweep = Sweep{ .io = ctx.io, .rep = &rep, .dry_run = dry_run };
    linker_mod.forEachBrokenLink(ctx.io, prefix, &sweep, Sweep.visit);

    result.removed = sweep.removed;
    rep.done(counter.n);
    return result;
}

pub fn runDownloads(ctx: *const AppCtx, cache_dir: []const u8, dry_run: bool) !TierResult {
    var result: TierResult = .{};
    const io = ctx.io;

    var rep = report.Reporter.init("downloads", dry_run);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const downloads_path = std.mem.print(&path_buf, "{s}/downloads", .{cache_dir}) catch return result;
    // A step can plant a link here; what it leads to is not ours to empty.
    if (cask_mod.isLink(io, downloads_path)) {
        output.warn("downloads: {s} is a link; skipped", .{downloads_path});
        rep.empty("nothing to remove");
        return result;
    }

    var dir = std.Io.Dir.openDirAbsolute(io, downloads_path, .{ .iterate = true }) catch {
        rep.empty("nothing to remove (downloads dir not present)");
        return result;
    };
    defer dir.close(io);

    // Two-pass: count first so the header reads accurately, then remove.
    // Cheap because the directory is already cached after the open above.
    var entries_seen: usize = 0;
    var ent_iter = dir.iterate();
    while (ent_iter.next(io) catch null) |entry| {
        if (entry.kind == .directory) continue;
        entries_seen += 1;
    }

    if (entries_seen == 0) {
        rep.empty("nothing to remove");
        return result;
    }

    rep.header(entries_seen, "file", "files");

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind == .directory) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        if (!dry_run) dir.deleteFile(io, entry.name) catch continue;
        rep.item(entry.name);
        result.bytes += stat.size;
        result.removed += 1;
    }
    rep.done(entries_seen);
    return result;
}

// ── Tier: --stale-casks ─────────────────────────────────────────────────────

fn lookupFailed(result: *TierResult, e: anyerror) TierResult {
    output.err("stale-casks: cannot read the casks table ({s})", .{@errorName(e)});
    result.status = .err;
    result.error_kind = "db_step";
    return result.*;
}

pub fn runStaleCasks(ctx: *const AppCtx, allocator: std.mem.Allocator, prefix: []const u8, cache_dir: []const u8, dry_run: bool) !TierResult {
    var result: TierResult = .{};
    const io = ctx.io;

    var rep = report.Reporter.init("stale-casks", dry_run);

    var db = switch (util.openDbTri(io, prefix, dry_run)) {
        .absent => {
            rep.empty("no database — nothing to inspect");
            return result;
        },
        .unreadable => |e| {
            output.err("stale-casks: cannot open database ({s})", .{@errorName(e)});
            result.status = .err;
            result.error_kind = "db_unreadable";
            return result;
        },
        .opened => |db_val| db_val,
    };
    defer db.close();
    schema.initSchema(&db) catch |e| {
        if (reportSchemaTooNew("stale-casks", &db, e, prefix, &result)) return result;
        output.err("stale-casks: cannot init schema ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "schema_init";
        return result;
    };

    // Caskroom directories are bare tokens, so they match exactly. A
    // persistent prepare failure (schema drift, lock held) would otherwise
    // empty the candidate set silently.
    var lookup = db.prepare("SELECT token FROM casks WHERE token = ?1 LIMIT 1;") catch |e| {
        output.err("stale-casks: cannot prepare cask lookup ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "db_prepare";
        return result;
    };
    defer lookup.finalize();

    // Cache files are named `<token>-<version><ext>`, so a stem belongs to a
    // cask when it is the token or the token followed by a literal `-`.
    // Matching from the token side is what keeps dashed tokens honest.
    var cache_lookup = db.prepare(
        "SELECT 1 FROM casks WHERE ?1 = token OR substr(?1, 1, length(token) + 1) = token || '-' LIMIT 1;",
    ) catch |e| {
        output.err("stale-casks: cannot prepare cask lookup ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "db_prepare";
        return result;
    };
    defer cache_lookup.finalize();

    // Collect candidates first so we can emit a single header line with
    // an accurate count before printing the per-item bullets.
    const Candidate = struct {
        kind: enum { cache_file, caskroom_dir },
        name: []u8, // owned
        size: u64,
    };
    var candidates: std.ArrayList(Candidate) = .empty;
    defer {
        for (candidates.items) |c| allocator.free(c.name);
        candidates.deinit(allocator);
    }

    // Cask download cache
    var cask_cache_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cask_cache_path = std.mem.print(&cask_cache_buf, "{s}/Cask", .{cache_dir}) catch return result;
    if (cask_mod.isLink(io, cask_cache_path)) {
        output.warn("stale-casks: {s} is a link; skipped", .{cask_cache_path});
    } else if (std.Io.Dir.openDirAbsolute(io, cask_cache_path, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);

        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            const name = entry.name;
            const stem = blk: {
                for (cask_mod.cache_extensions ++ cask_mod.sidecar_extensions) |ext| {
                    if (std.mem.endsWith(u8, name, ext)) {
                        break :blk name[0 .. name.len - ext.len];
                    }
                }
                break :blk name;
            };

            const stem_z = allocator.dupeSentinel(u8, stem, 0) catch continue;
            defer allocator.free(stem_z);

            cache_lookup.reset() catch {};
            cache_lookup.bindText(1, stem_z) catch |e| {
                output.warn("stale-casks: skipping {s}: bind failed ({s})", .{ stem, @errorName(e) });
                continue;
            };
            // Read as "not installed", a failed step would sweep every artefact.
            if (cache_lookup.step() catch |e| return lookupFailed(&result, e)) continue; // still installed

            const stat = dir.statFile(io, entry.name, .{}) catch continue;
            const dup = allocator.dupe(u8, entry.name) catch continue;
            candidates.append(allocator, .{ .kind = .cache_file, .name = dup, .size = stat.size }) catch {
                allocator.free(dup);
                continue;
            };
        }
    } else |_| {}

    // Caskroom orphans
    var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const caskroom_path = std.mem.print(&caskroom_buf, "{s}/Caskroom", .{prefix}) catch return result;
    if (cask_mod.isLink(io, caskroom_path)) {
        output.warn("stale-casks: {s} is a link; skipped", .{caskroom_path});
    } else if (std.Io.Dir.openDirAbsolute(io, caskroom_path, .{ .iterate = true })) |dir_const| {
        var caskroom = dir_const;
        defer caskroom.close(io);

        var cr_iter = caskroom.iterate();
        while (cr_iter.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;

            const token_z = allocator.dupeSentinel(u8, entry.name, 0) catch continue;
            defer allocator.free(token_z);

            lookup.reset() catch {};
            lookup.bindText(1, token_z) catch |e| {
                output.warn("stale-casks: skipping {s}: bind failed ({s})", .{ entry.name, @errorName(e) });
                continue;
            };
            if (lookup.step() catch |e| return lookupFailed(&result, e)) continue;

            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const full = std.mem.print(&path_buf, "{s}/Caskroom/{s}", .{ prefix, entry.name }) catch continue;
            const sz = util.pathSize(io, allocator, full);
            const dup = allocator.dupe(u8, entry.name) catch continue;
            candidates.append(allocator, .{ .kind = .caskroom_dir, .name = dup, .size = sz }) catch {
                allocator.free(dup);
                continue;
            };
        }
    } else |_| {}

    if (candidates.items.len == 0) {
        rep.empty("nothing to remove");
        return result;
    }

    rep.header(candidates.items.len, "entry", "entries");

    for (candidates.items) |c| {
        switch (c.kind) {
            .cache_file => {
                if (!dry_run) {
                    var dir = std.Io.Dir.openDirAbsolute(io, cask_cache_path, .{}) catch continue;
                    defer dir.close(io);
                    dir.deleteFile(io, c.name) catch continue;
                }
                rep.item(c.name);
            },
            .caskroom_dir => {
                if (!dry_run) {
                    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const full = std.mem.print(&path_buf, "{s}/Caskroom/{s}", .{ prefix, c.name }) catch continue;
                    std.Io.Dir.cwd().deleteTree(io, full) catch continue;
                }
                rep.item(c.name);
            },
        }
        result.removed += 1;
        result.bytes += c.size;
    }
    rep.done(candidates.items.len);
    return result;
}

// ── Tier: --old-versions ────────────────────────────────────────────────────

// Single shape for both `old-versions` passes. `kind` distinguishes
// keg dirs in `Cellar/<formula>/<version>` from cask history rows in
// `cask_versions` — they share the same report row but route through
// different sweep paths.
const OldVersionCandidate = struct {
    kind: enum { cellar, cask },
    name: []u8, // owned: formula name (cellar) or cask token
    version: []u8, // owned
    size: u64,
};

pub fn runOldVersions(ctx: *const AppCtx, allocator: std.mem.Allocator, prefix: []const u8, cache_dir: []const u8, dry_run: bool) !TierResult {
    var result: TierResult = .{};
    const io = ctx.io;

    var rep = report.Reporter.init("old-versions", dry_run);

    var candidates: std.ArrayList(OldVersionCandidate) = .empty;
    defer {
        for (candidates.items) |c| {
            allocator.free(c.name);
            allocator.free(c.version);
        }
        candidates.deinit(allocator);
    }

    try collectCellarOldVersions(io, allocator, prefix, &candidates, dry_run);
    collectCaskOldVersions(io, allocator, prefix, cache_dir, &candidates, &result, dry_run);

    if (candidates.items.len == 0) {
        // A refusal already printed its reason; "nothing" would contradict it.
        if (result.status == .ok) rep.empty("nothing to remove");
        return result;
    }

    rep.header(candidates.items.len, "version", "versions");

    // Reopen the DB only when the cask pass actually found rows — the
    // cellar-only case stays DB-free, matching the pre-T-038 shape.
    var db_opt: ?sqlite.Database = blk: {
        for (candidates.items) |c| {
            if (c.kind == .cask) break :blk reopenDbForRowDeletes(io, prefix, &result, dry_run);
        }
        break :blk null;
    };
    defer if (db_opt) |*db| db.close();

    var label_buf: [256]u8 = undefined;
    for (candidates.items) |c| {
        const label = std.mem.print(&label_buf, "{s}/{s}", .{ c.name, c.version }) catch c.name;
        switch (c.kind) {
            .cellar => {
                if (!dry_run) {
                    var path_buf: [512]u8 = undefined;
                    const full = std.mem.print(&path_buf, "{s}/Cellar/{s}/{s}", .{ prefix, c.name, c.version }) catch continue;
                    std.Io.Dir.cwd().deleteTree(io, full) catch continue;
                }
                rep.item(label);
                result.bytes += c.size;
                result.removed += 1;
            },
            .cask => {
                if (!dry_run) {
                    if (!sweepCaskOldVersion(io, prefix, cache_dir, c.name, c.version)) continue;
                    if (db_opt) |*db| deleteCaskVersionRow(db, c.name, c.version);
                }
                rep.item(label);
                result.bytes += c.size;
                result.removed += 1;
            },
        }
    }
    rep.done(candidates.items.len);
    return result;
}

// Live cellar versions per formula, sourced from `kegs`. mtime is no
// proxy for "linked": link state lives in the DB, so a stale dir whose
// mtime got bumped (touch, backup restore, in-place rebuild) must not
// shadow the keg the DB actually links. A formula can carry more than
// one keg row (versioned/keg-only), hence a set of versions per name.
const CellarLiveVersions = struct {
    map: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty,

    fn deinit(self: *CellarLiveVersions, allocator: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            var vset = e.value_ptr.*;
            var vit = vset.keyIterator();
            while (vit.next()) |k| allocator.free(k.*);
            vset.deinit(allocator);
            allocator.free(e.key_ptr.*);
        }
        self.map.deinit(allocator);
    }

    fn add(self: *CellarLiveVersions, allocator: std.mem.Allocator, name: []const u8, version: []const u8) !void {
        const gop = try self.map.getOrPut(allocator, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try allocator.dupe(u8, name);
            gop.value_ptr.* = .empty;
        }
        const vgop = try gop.value_ptr.getOrPut(allocator, version);
        if (!vgop.found_existing) vgop.key_ptr.* = try allocator.dupe(u8, version);
    }

    fn contains(self: *const CellarLiveVersions, name: []const u8, version: []const u8) bool {
        const vset = self.map.getPtr(name) orelse return false;
        return vset.contains(version);
    }
};

// Best-effort load of `kegs` (name, version) into `live`. Returns false
// when the DB is absent/unreadable so the caller can fall back to the
// mtime heuristic; a single pass avoids one prepared statement per
// formula dir.
fn collectLiveCellarVersions(io: std.Io, allocator: std.mem.Allocator, prefix: []const u8, live: *CellarLiveVersions, dry_run: bool) bool {
    var db = switch (util.openDbTri(io, prefix, dry_run)) {
        .absent => return false,
        .unreadable => |e| {
            output.warn("old-versions: cannot read kegs for cellar link check, falling back to mtime ({s})", .{@errorName(e)});
            return false;
        },
        .opened => |db_val| db_val,
    };
    defer db.close();
    schema.initSchema(&db) catch |e| {
        output.warn("old-versions: cannot read kegs for cellar link check, falling back to mtime ({s})", .{@errorName(e)});
        return false;
    };

    var stmt = db.prepare("SELECT name, version, revision FROM kegs;") catch return false;
    defer stmt.finalize();
    while (stmt.step() catch false) {
        const name_ptr = stmt.columnText(0) orelse continue;
        const version_ptr = stmt.columnText(1) orelse continue;
        // Cellar dirs are named by pkg_version (`<version>_<revision>` when
        // revision > 0), not raw version — key the live set on that so a
        // revisioned linked keg matches its on-disk dir.
        var ver_buf: [256]u8 = undefined;
        const dir_name = formula_mod.pkgVersion(&ver_buf, std.mem.sliceTo(version_ptr, 0), stmt.columnInt(2)) catch continue;
        live.add(allocator, std.mem.sliceTo(name_ptr, 0), dir_name) catch return false;
    }
    return true;
}

fn collectCellarOldVersions(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    candidates: *std.ArrayList(OldVersionCandidate),
    dry_run: bool,
) !void {
    var cellar_buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&cellar_buf, "{s}/Cellar", .{prefix}) catch return;

    var cellar_dir = std.Io.Dir.openDirAbsolute(io, cellar_path, .{ .iterate = true }) catch return;
    defer cellar_dir.close(io);

    var live: CellarLiveVersions = .{};
    defer live.deinit(allocator);
    const have_db = collectLiveCellarVersions(io, allocator, prefix, &live, dry_run);

    var iter = cellar_dir.iterate();
    while (iter.next(io) catch null) |formula_entry| {
        if (formula_entry.kind != .directory) continue;

        var formula_dir = cellar_dir.openDir(io, formula_entry.name, .{ .iterate = true }) catch continue;
        defer formula_dir.close(io);

        const Version = struct { name: []u8, mtime: i128 };
        var versions: std.ArrayList(Version) = .empty;
        defer {
            for (versions.items) |v| allocator.free(v.name);
            versions.deinit(allocator);
        }

        var ver_iter = formula_dir.iterate();
        while (ver_iter.next(io) catch null) |ver_entry| {
            if (ver_entry.kind != .directory) continue;
            const stat = formula_dir.statFile(io, ver_entry.name, .{}) catch continue;
            const dup = allocator.dupe(u8, ver_entry.name) catch continue;
            versions.append(allocator, .{ .name = dup, .mtime = stat.mtime.nanoseconds }) catch {
                allocator.free(dup);
                continue;
            };
        }

        if (versions.items.len <= 1) continue;

        // Prefer the DB: keep every on-disk dir whose version a keg row
        // links, sweep the rest. Only trust this once the linked keg is
        // actually present on disk — a DB/disk mismatch must not delete
        // the last surviving copy, so fall back to mtime there too.
        const live_on_disk = have_db and blk: {
            for (versions.items) |v| if (live.contains(formula_entry.name, v.name)) break :blk true;
            break :blk false;
        };

        // Fallback only: newest mtime wins — semver sort would be more
        // correct but brittle across upstream version strings.
        var newest_idx: usize = 0;
        if (!live_on_disk) {
            for (versions.items, 0..) |v, idx| {
                if (v.mtime > versions.items[newest_idx].mtime) newest_idx = idx;
            }
        }

        for (versions.items, 0..) |v, idx| {
            const keep = if (live_on_disk)
                live.contains(formula_entry.name, v.name)
            else
                idx == newest_idx;
            if (keep) continue;

            var path_buf: [512]u8 = undefined;
            const full = std.mem.print(&path_buf, "{s}/Cellar/{s}/{s}", .{ prefix, formula_entry.name, v.name }) catch continue;
            const sz = util.pathSize(io, allocator, full);

            const fdup = allocator.dupe(u8, formula_entry.name) catch continue;
            const vdup = allocator.dupe(u8, v.name) catch {
                allocator.free(fdup);
                continue;
            };
            candidates.append(allocator, .{ .kind = .cellar, .name = fdup, .version = vdup, .size = sz }) catch {
                allocator.free(fdup);
                allocator.free(vdup);
                continue;
            };
        }
    }
}

// Walk `cask_versions` for rows whose version isn't the currently-
// installed cask. Best-effort: an absent DB (fresh prefix, no install
// yet) is a clean skip, not a fault.
fn collectCaskOldVersions(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    cache_dir: []const u8,
    candidates: *std.ArrayList(OldVersionCandidate),
    result: *TierResult,
    dry_run: bool,
) void {
    var db = switch (util.openDbTri(io, prefix, dry_run)) {
        .absent => return,
        .unreadable => |e| {
            output.err("old-versions: cannot open database for cask history ({s})", .{@errorName(e)});
            result.status = .err;
            result.error_kind = "db_unreadable";
            return;
        },
        .opened => |db_val| db_val,
    };
    defer db.close();
    schema.initSchema(&db) catch |e| {
        if (reportSchemaTooNew("old-versions", &db, e, prefix, result)) return;
        output.err("old-versions: cannot init schema for cask history ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "schema_init";
        return;
    };

    // INNER JOIN drops tokens that have history rows but no current
    // install (uninstall already wiped that case); != selects every
    // history row whose version no longer matches the live one.
    var stmt = db.prepare(
        \\SELECT cv.token, cv.version
        \\FROM cask_versions cv
        \\JOIN casks c ON c.token = cv.token
        \\WHERE cv.version != c.version;
    ) catch |e| {
        output.err("old-versions: cannot prepare cask history query ({s})", .{@errorName(e)});
        result.status = .err;
        result.error_kind = "db_prepare";
        return;
    };
    defer stmt.finalize();

    while (stmt.step() catch false) {
        const token_ptr = stmt.columnText(0) orelse continue;
        const version_ptr = stmt.columnText(1) orelse continue;
        const token = std.mem.sliceTo(token_ptr, 0);
        const version = std.mem.sliceTo(version_ptr, 0);

        // Size the on-disk footprint: Caskroom dir + every per-version
        // cache file we'd remove. Computed up front so the report's
        // freed-bytes counter is accurate even on dry-run.
        const sz = caskVersionFootprint(io, allocator, prefix, cache_dir, token, version);

        const tdup = allocator.dupe(u8, token) catch continue;
        const vdup = allocator.dupe(u8, version) catch {
            allocator.free(tdup);
            continue;
        };
        candidates.append(allocator, .{ .kind = .cask, .name = tdup, .version = vdup, .size = sz }) catch {
            allocator.free(tdup);
            allocator.free(vdup);
            continue;
        };
    }
}

/// Gives a DB from a newer malt the upgrade hint instead of a generic
/// schema failure. Returns false for every other error.
fn reportSchemaTooNew(label: []const u8, db: *sqlite.Database, e: schema.MigrateError, prefix: []const u8, result: *TierResult) bool {
    if (e != error.SchemaTooNew) return false;
    var buf: [512]u8 = undefined;
    output.err("{s}: {s}", .{ label, schema_report.initFailureMessage(&buf, e, schema.currentVersion(db) catch 0, prefix) });
    result.status = .err;
    result.error_kind = util.schema_too_new_kind;
    return true;
}

fn reopenDbForRowDeletes(io: std.Io, prefix: []const u8, result: *TierResult, dry_run: bool) ?sqlite.Database {
    return switch (util.openDbTri(io, prefix, dry_run)) {
        .absent => null,
        .unreadable => |e| blk: {
            output.err("old-versions: cannot reopen database for history rows ({s})", .{@errorName(e)});
            result.status = .err;
            result.error_kind = "db_unreadable";
            break :blk null;
        },
        .opened => |db_val| db_val,
    };
}

fn caskVersionFootprint(io: std.Io, allocator: std.mem.Allocator, prefix: []const u8, cache_dir: []const u8, token: []const u8, version: []const u8) u64 {
    var total: u64 = 0;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.mem.print(&path_buf, "{s}/Caskroom/{s}/{s}", .{ prefix, token, version })) |caskroom_path| {
        total += util.pathSize(io, allocator, caskroom_path);
    } else |_| {}

    for (cask_mod.cache_extensions ++ cask_mod.sidecar_extensions) |ext| {
        const cache_path = std.mem.print(&path_buf, "{s}/Cask/{s}-{s}{s}", .{ cache_dir, token, version, ext }) catch continue;
        if (std.Io.Dir.cwd().statFile(io, cache_path, .{})) |st| {
            total += st.size;
        } else |_| {}
    }
    return total;
}

// Try the filesystem-side removal first; the history row delete is
// only safe after we've actually cleared disk. Returns true when both
// the Caskroom dir and every per-version cache file are gone (either
// removed here or already absent). A live file we cannot remove (e.g.
// read-only mount) gates the row so a future writable run can finish.
fn sweepCaskOldVersion(io: std.Io, prefix: []const u8, cache_dir: []const u8, token: []const u8, version: []const u8) bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // A linked token directory leads out of the prefix: what it holds is not ours to remove.
    if (!cask_mod.tokenDirIsLink(io, prefix, token)) {
        if (std.mem.print(&path_buf, "{s}/Caskroom/{s}/{s}", .{ prefix, token, version })) |caskroom_path| {
            if (std.Io.Dir.accessAbsolute(io, caskroom_path, .{})) |_| {
                std.Io.Dir.cwd().deleteTree(io, caskroom_path) catch return false;
            } else |_| {}
        } else |_| {}
    }

    return cask_mod.deletePerVersionCacheFile(io, cache_dir, token, version, null);
}

fn deleteCaskVersionRow(db: *sqlite.Database, token: []const u8, version: []const u8) void {
    var stmt = db.prepare("DELETE FROM cask_versions WHERE token = ?1 AND version = ?2;") catch return;
    defer stmt.finalize();
    stmt.bindText(1, token) catch return;
    stmt.bindText(2, version) catch return;
    _ = stmt.step() catch {};
}

// ── inline unit tests ──────────────────────────────────────────────────────

const testing = std.testing;
const atomic = @import("../../fs/atomic.zig");
const fs_test_io = std.Options.debug_io;

/// A scratch cache dir. Kept out of the prefix so no fixture spells the
/// prefix's cache layout (`no_prefix_cache_in_cli_test`).
fn uniqueCacheDir(allocator: std.mem.Allocator) ![:0]u8 {
    var rand_bytes: [8]u8 = undefined;
    fs_test_io.random(&rand_bytes);
    return allocator.printSentinel("/tmp/malt_snapcache_{x}", .{std.mem.bytesToValue(u64, &rand_bytes)}, 0);
}

/// A scratch prefix holding `names` as orphan dependency kegs plus
/// `keepers` as directly-installed ones, each with a Cellar dir. Only the
/// orphans are reapable: `findOrphans` skips `install_reason = 'direct'`.
/// Caller frees the path and deletes the tree.
fn seedOrphanPrefix(
    allocator: std.mem.Allocator,
    comptime tag: []const u8,
    names: []const []const u8,
    keepers: []const []const u8,
) ![]const u8 {
    const prefix = try uniqueCellarPrefix(allocator, tag);
    errdefer allocator.free(prefix);
    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);

    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    try sql.appendSlice(allocator, "INSERT INTO kegs(name,full_name,version,revision,store_sha256,cellar_path,install_reason) VALUES");
    var first = true;
    for ([_][]const []const u8{ names, keepers }, [_][]const u8{ "dependency", "direct" }) |group, reason| {
        for (group) |name| {
            const keg = try allocator.print("{s}/Cellar/{s}/1.0", .{ prefix, name });
            defer allocator.free(keg);
            const lib = try allocator.print("{s}/lib", .{keg});
            defer allocator.free(lib);
            try std.Io.Dir.cwd().createDirPath(fs_test_io, lib);
            const row = try allocator.print(
                "{s}('{s}','{s}','1.0',0,'sha','{s}','{s}')",
                .{ if (first) "" else ",", name, name, keg, reason },
            );
            defer allocator.free(row);
            try sql.appendSlice(allocator, row);
            first = false;
        }
    }
    try sql.append(allocator, ';');
    const stmt = try allocator.dupeSentinel(u8, sql.items, 0);
    defer allocator.free(stmt);

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    try schema.initSchema(&db);
    try db.exec(stmt);
    return prefix;
}

var scratch_seq: std.atomic.Value(u32) = .init(0);

/// Scratch tree under a process- and call-unique base: overlapping test
/// runs share /tmp and would otherwise delete each other's fixtures.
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
        std.Io.Dir.cwd().deleteTree(fs_test_io, base) catch {};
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
        std.Io.Dir.cwd().deleteTree(fs_test_io, self.base) catch {};
        self.arena.deinit();
    }
};

test "runStaleCasks surfaces db prepare failure when the casks table shape is wrong" {
    // Pre-existing `casks` table with the wrong shape: `initSchema`'s
    // CREATE IF NOT EXISTS is a no-op, the lookup statement cannot
    // prepare, and the silent `catch continue` would have emptied the
    // candidate set and reported a clean no-op. Pin the loud signal.
    const allocator = testing.allocator;

    var s = try Scratch.init("runStaleCasks_prepare_err");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, prefix);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try db.exec("CREATE TABLE casks (id INTEGER);");
    }
    {
        const f = try std.Io.Dir.createFileAbsolute(fs_test_io, s.p("/cache/Cask/ghost.dmg"), .{ .truncate = true });
        defer f.close(fs_test_io);
        try f.writeStreamingAll(fs_test_io, "x");
    }

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(allocator);
    output.beginStderrCapture(allocator, &stderr_buf);
    defer output.endStderrCapture();

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runStaleCasks(&ctx, allocator, prefix, s.p("/cache"), true);

    try testing.expectEqual(util.ScopeStatus.err, result.status);
    try testing.expectEqualStrings("db_prepare", result.error_kind orelse "");
    try testing.expect(std.mem.find(u8, stderr_buf.items, "stale-casks") != null);
}

test "runStaleCasks self-heals a schema-less db rather than reporting it as a fault" {
    // A bare DB file with no schema must not surface as a `db_prepare`
    // fault — the function self-heals via `schema.initSchema`, matching
    // its sibling scopes (`runStoreOrphans`, `runUnusedDeps`).
    const allocator = testing.allocator;

    var s = try Scratch.init("runStaleCasks_self_heal");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, prefix);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        db.close();
    }

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(allocator);
    output.beginStderrCapture(allocator, &stderr_buf);
    defer output.endStderrCapture();

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runStaleCasks(&ctx, allocator, prefix, s.p("/cache"), true);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expect(result.error_kind == null);
    try testing.expectEqual(@as(u32, 0), result.removed);
}

test "runStaleCasks keeps every cached artefact shape of an installed cask" {
    // Artefacts are cached as `<token>-<version><ext>`, so a scope that only
    // strips the extension asks the DB for `flux-2.0` and deletes the running
    // version's download. Legacy bare `<token><ext>` files must keep working.
    const allocator = testing.allocator;

    var s = try Scratch.init("runStaleCasks_keep_installed");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "flux", "2.0");
    }

    const kept = [_][]const u8{
        "/cache/Cask/flux-2.0.dmg",
        "/cache/Cask/flux-2.0.tar.gz",
        "/cache/Cask/flux-2.0.tar.xz",
        "/cache/Cask/flux-2.0.fonts",
        "/cache/Cask/flux-1.0.zip", // history: --old-versions' job, not this scope's
        "/cache/Cask/flux.dmg",
    };
    for (kept) |rel| try touchFile(fs_test_io, s.p(rel));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runStaleCasks(&ctx, allocator, s.base, s.p("/cache"), false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expectEqual(@as(u32, 0), result.removed);
    for (kept) |rel| try std.Io.Dir.accessAbsolute(fs_test_io, s.p(rel), .{});
}

test "runStaleCasks removes a per-version artefact whose token is no longer installed" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runStaleCasks_drop_orphan");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
    }

    try touchFile(fs_test_io, s.p("/cache/Cask/ghost-1.0.dmg"));
    try touchFile(fs_test_io, s.p("/cache/Cask/ghost.tar.gz"));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runStaleCasks(&ctx, allocator, s.base, s.p("/cache"), false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expectEqual(@as(u32, 2), result.removed);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/ghost-1.0.dmg"), .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/ghost.tar.gz"), .{}),
    );
}

test "runStaleCasks matches a cache stem on the token boundary, not a bare prefix" {
    // Tokens and versions both carry dashes, so the rule is "token, then a
    // literal `-`" — and where that is still ambiguous, the file is kept.
    const allocator = testing.allocator;

    var s = try Scratch.init("runStaleCasks_boundary");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "flux", "2.0");
    }

    const kept = [_][]const u8{ "/cache/Cask/flux-2.0.dmg", "/cache/Cask/flux-2-1.0.dmg" };
    const gone = [_][]const u8{ "/cache/Cask/fluxbox-1.0.dmg", "/cache/Cask/flux2-1.0.dmg" };
    for (kept ++ gone) |rel| try touchFile(fs_test_io, s.p(rel));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runStaleCasks(&ctx, allocator, s.base, s.p("/cache"), false);

    try testing.expectEqual(@as(u32, gone.len), result.removed);
    for (kept) |rel| try std.Io.Dir.accessAbsolute(fs_test_io, s.p(rel), .{});
    for (gone) |rel| try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p(rel), .{}),
    );
}

test "runStaleCasks keeps a dash-prefixed sibling's artefact on its own token" {
    // `git-lfs` is installed, `git` is not. The sibling must be kept by its
    // own row, and `git`'s leftover artefact must not ride along on it.
    const allocator = testing.allocator;

    var s = try Scratch.init("runStaleCasks_sibling");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "git-lfs", "2.0");
    }

    try touchFile(fs_test_io, s.p("/cache/Cask/git-lfs-2.0.dmg"));
    try touchFile(fs_test_io, s.p("/cache/Cask/git-2.39.0.dmg"));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runStaleCasks(&ctx, allocator, s.base, s.p("/cache"), false);

    try testing.expectEqual(@as(u32, 1), result.removed);
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/git-lfs-2.0.dmg"), .{});
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/git-2.39.0.dmg"), .{}),
    );
}

test "runCache reclaims relocated kegs orphaned by a past logic-version bump" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runCache_reloc_reap");
    defer s.deinit();
    const prefix = s.base;

    const cache_dir = s.p("/cache");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);

    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    // A version segment that is clearly not the current one → stale.
    const stale_root = s.p("/store-relocated/v999999");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/store-relocated/v999999/" ++ sha));
    // The live version segment must survive the sweep while its bottle is
    // in the store.
    const current = try allocator.print("{s}/store-relocated/v{d}/{s}", .{
        prefix, relocated_store.RELOC_LOGIC_VERSION, sha,
    });
    defer allocator.free(current);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, current);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/store/" ++ sha));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runCache(&ctx, allocator, cache_dir, prefix, 30, false, true);

    try testing.expectEqual(@as(u32, 1), result.removed);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, stale_root, .{}));
    try std.Io.Dir.accessAbsolute(fs_test_io, current, .{});
}

test "runCache reclaims unversioned and store-less relocated snapshots" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runCache_reloc_orphans");
    defer s.deinit();
    const prefix = s.base;

    const cache_dir = s.p("/cache");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);

    const legacy_sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const orphan_sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const live_sha = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    const legacy = s.p("/store-relocated/" ++ legacy_sha);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, legacy);
    const v = relocated_store.RELOC_LOGIC_VERSION;
    const orphan = try allocator.print("{s}/store-relocated/v{d}/{s}", .{ prefix, v, orphan_sha });
    defer allocator.free(orphan);
    const live = try allocator.print("{s}/store-relocated/v{d}/{s}", .{ prefix, v, live_sha });
    defer allocator.free(live);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, orphan);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, live);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/store/" ++ live_sha));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };

    const dry = try runCache(&ctx, allocator, cache_dir, prefix, 30, true, true);
    try testing.expectEqual(@as(u32, 2), dry.removed);
    try std.Io.Dir.accessAbsolute(fs_test_io, legacy, .{});
    try std.Io.Dir.accessAbsolute(fs_test_io, orphan, .{});

    const result = try runCache(&ctx, allocator, cache_dir, prefix, 30, false, true);
    try testing.expectEqual(@as(u32, 2), result.removed);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, legacy, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, orphan, .{}));
    try std.Io.Dir.accessAbsolute(fs_test_io, live, .{});
}

// ── runOldVersions cask history sweep ──────────────────────────────────────
//
// T-038 extends the Cellar-only walker so cask per-version artefacts
// (`cache/Cask/<token>-<version>.<ext>`, `Caskroom/<token>/<version>/`)
// and the matching `cask_versions` rows get the same "non-current wins,
// older versions go" treatment. Pinning the contract here so a future
// refactor cannot silently drop the cask branch.

fn seedCaskVersionRow(
    db: *sqlite.Database,
    token: []const u8,
    version: []const u8,
    artifact_type: []const u8,
) !void {
    var stmt = try db.prepare(
        \\INSERT INTO cask_versions (token, version, url, sha256, artifact_type, cache_path)
        \\VALUES (?1, ?2, ?3, ?4, ?5, ?6);
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    try stmt.bindText(3, "https://example.invalid/dummy");
    try stmt.bindNull(4);
    try stmt.bindText(5, artifact_type);
    try stmt.bindNull(6);
    _ = try stmt.step();
}

fn seedCurrentCask(db: *sqlite.Database, token: []const u8, version: []const u8) !void {
    var stmt = try db.prepare(
        \\INSERT INTO casks (token, name, version, url, sha256, app_path, auto_updates)
        \\VALUES (?1, ?1, ?2, 'https://example.invalid/dummy', NULL, NULL, 0);
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    _ = try stmt.step();
}

fn touchFile(io: std.Io, path: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const f = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, "x");
}

fn rowCount(db: *sqlite.Database, token: []const u8) !i64 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM cask_versions WHERE token = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, token);
    _ = try stmt.step();
    return stmt.columnInt(0);
}

test "runOldVersions sweeps non-current cask per-version cache + caskroom + history" {
    // Two history rows for `flux`: one current (v2), one stale (v1).
    // After a live run the stale cache file and Caskroom version dir
    // must be gone, the stale history row deleted, and counters must
    // reflect at least the cask removal.
    const allocator = testing.allocator;

    var s = try Scratch.init("runOldVersions_cask_sweep");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, prefix);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "flux", "2.0");
        try seedCaskVersionRow(&db, "flux", "2.0", "dmg");
        try seedCaskVersionRow(&db, "flux", "1.0", "dmg");
    }

    try touchFile(fs_test_io, s.p("/cache/Cask/flux-2.0.dmg"));
    try touchFile(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"));
    try touchFile(fs_test_io, s.p("/Caskroom/flux/2.0/.metadata"));
    try touchFile(fs_test_io, s.p("/Caskroom/flux/1.0/.metadata"));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runOldVersions(&ctx, allocator, prefix, s.p("/cache"), false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expect(result.removed >= 1);

    // Current artefacts survive.
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/flux-2.0.dmg"), .{});
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/Caskroom/flux/2.0"), .{});

    // Stale artefacts gone.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"), .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p("/Caskroom/flux/1.0"), .{}),
    );

    // History row deleted; current row preserved.
    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try testing.expectEqual(@as(i64, 1), try rowCount(&db, "flux"));
    }
}

test "runOldVersions removes nothing through a Caskroom token directory that is a link" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runOldVersions_token_link");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Caskroom"));
    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "flux", "2.0");
        try seedCaskVersionRow(&db, "flux", "2.0", "dmg");
        try seedCaskVersionRow(&db, "flux", "1.0", "dmg");
    }
    try touchFile(fs_test_io, s.p("/outside/1.0/.metadata"));
    try std.Io.Dir.symLinkAbsolute(fs_test_io, s.p("/outside"), s.p("/Caskroom/flux"), .{});

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runOldVersions(&ctx, allocator, s.base, s.p("/cache"), false);

    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/outside/1.0/.metadata"), .{});
}

test "runDownloads leaves a downloads directory that is a link" {
    var s = try Scratch.init("runDownloads_link");
    defer s.deinit();
    try touchFile(fs_test_io, s.p("/outside/keep"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache"));
    try std.Io.Dir.symLinkAbsolute(fs_test_io, s.p("/outside"), s.p("/cache/downloads"), .{});

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runDownloads(&ctx, s.p("/cache"), false);
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/outside/keep"), .{});
}

test "runStaleCasks leaves a Cask cache directory and a Caskroom that are links" {
    const allocator = testing.allocator;
    var s = try Scratch.init("runStaleCasks_link");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache"));
    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
    }
    try touchFile(fs_test_io, s.p("/outside/old-1.0.zip"));
    try touchFile(fs_test_io, s.p("/home/Documents/t"));
    try std.Io.Dir.symLinkAbsolute(fs_test_io, s.p("/outside"), s.p("/cache/Cask"), .{});
    try std.Io.Dir.symLinkAbsolute(fs_test_io, s.p("/home"), s.p("/Caskroom"), .{});

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runStaleCasks(&ctx, allocator, s.base, s.p("/cache"), false);
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/outside/old-1.0.zip"), .{});
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/home/Documents/t"), .{});
}

test "runDownloads still empties a downloads directory under a cache that is a link" {
    var s = try Scratch.init("runDownloads_cache_link");
    defer s.deinit();
    try touchFile(fs_test_io, s.p("/real/downloads/f.part"));
    try std.Io.Dir.symLinkAbsolute(fs_test_io, s.p("/real"), s.p("/cache"), .{});

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runDownloads(&ctx, s.p("/cache"), false);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, s.p("/real/downloads/f.part"), .{}));
}

test "runOldVersions --dry-run reports cask candidates without touching disk or db" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runOldVersions_cask_dry_run");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, prefix);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "flux", "2.0");
        try seedCaskVersionRow(&db, "flux", "2.0", "dmg");
        try seedCaskVersionRow(&db, "flux", "1.0", "dmg");
    }

    try touchFile(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"));
    try touchFile(fs_test_io, s.p("/Caskroom/flux/1.0/.metadata"));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runOldVersions(&ctx, allocator, prefix, s.p("/cache"), true);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expect(result.removed >= 1);

    // Dry-run preserves everything.
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"), .{});
    try std.Io.Dir.accessAbsolute(fs_test_io, s.p("/Caskroom/flux/1.0"), .{});

    var db = try sqlite.Database.open(s.p("/db/malt.db"));
    defer db.close();
    try testing.expectEqual(@as(i64, 2), try rowCount(&db, "flux"));
}

test "runOldVersions on already-swept cask state is a clean no-op" {
    // After a successful live run the second invocation must report
    // zero removals — no missing-row warnings, no errored status. Pins
    // the idempotence acceptance criterion.
    const allocator = testing.allocator;

    var s = try Scratch.init("runOldVersions_cask_noop");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, prefix);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try seedCurrentCask(&db, "flux", "2.0");
        try seedCaskVersionRow(&db, "flux", "2.0", "dmg");
        try seedCaskVersionRow(&db, "flux", "1.0", "dmg");
    }
    try touchFile(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"));
    try touchFile(fs_test_io, s.p("/Caskroom/flux/1.0/.metadata"));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runOldVersions(&ctx, allocator, prefix, s.p("/cache"), false);
    const second = try runOldVersions(&ctx, allocator, prefix, s.p("/cache"), false);

    try testing.expectEqual(util.ScopeStatus.ok, second.status);
    try testing.expectEqual(@as(u32, 0), second.removed);
}

test "runOldVersions ignores pin status when sweeping old cask versions" {
    // Pinned cask: current row stays in `casks`. Pin must not bleed
    // into the history sweep — old versions are still eligible for
    // removal, matching the Cellar-side policy.
    const allocator = testing.allocator;

    var s = try Scratch.init("runOldVersions_cask_pinned");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, prefix);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/cache/Cask"));

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        // Insert with auto_updates=1 to simulate a held cask; the cask
        // schema does not carry a `pinned` column itself, so the proxy
        // here is "user-flagged-as-managed" via auto_updates.
        var stmt = try db.prepare(
            \\INSERT INTO casks (token, name, version, url, sha256, app_path, auto_updates)
            \\VALUES ('flux', 'flux', '2.0', 'https://example.invalid/dummy', NULL, NULL, 1);
        );
        defer stmt.finalize();
        _ = try stmt.step();
        try seedCaskVersionRow(&db, "flux", "2.0", "dmg");
        try seedCaskVersionRow(&db, "flux", "1.0", "dmg");
    }
    try touchFile(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"));
    try touchFile(fs_test_io, s.p("/Caskroom/flux/1.0/.metadata"));

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runOldVersions(&ctx, allocator, prefix, s.p("/cache"), false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expect(result.removed >= 1);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, s.p("/cache/Cask/flux-1.0.dmg"), .{}),
    );
}

// Per-run unique cellar fixture root; mirrors the per-PID/random tmp
// pattern used elsewhere so concurrent test processes never share a path.
fn uniqueCellarPrefix(allocator: std.mem.Allocator, comptime tag: []const u8) ![]const u8 {
    var rand_bytes: [8]u8 = undefined;
    fs_test_io.random(&rand_bytes);
    const prefix = try allocator.print(
        "/tmp/malt_runOldVersions_cellar_" ++ tag ++ "_{x}",
        .{std.mem.bytesToValue(u64, &rand_bytes)},
    );
    std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};
    return prefix;
}

/// Never reached: the cellar-only fixtures plant no cask artefact.
const unused_cache_dir = "/nonexistent/malt_purge_scopes_cache";

fn joinZ(allocator: std.mem.Allocator, base: []const u8, rest: []const u8) ![:0]u8 {
    return allocator.printSentinel("{s}{s}", .{ base, rest }, 0);
}

fn setMtimeSeconds(path: []const u8, secs: i96) !void {
    try std.Io.Dir.cwd().setTimestamps(fs_test_io, path, .{
        .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds(secs * std.time.ns_per_s) },
    });
}

test "runOldVersions keeps the DB-linked cellar keg even when a stale sibling has a newer mtime" {
    // Cellar/foo/{1,2} with bin/foo -> v2 and a kegs row pinning v2 as
    // live, but v1's mtime is forced newer. The mtime heuristic would
    // keep v1 and delete the linked v2; the DB cross-check must keep v2.
    const allocator = testing.allocator;

    const prefix = try uniqueCellarPrefix(allocator, "keep_linked");
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);
    const v1_dir = try joinZ(allocator, prefix, "/Cellar/foo/1");
    defer allocator.free(v1_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, v1_dir);
    const v2_bin = try joinZ(allocator, prefix, "/Cellar/foo/2/bin");
    defer allocator.free(v2_bin);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, v2_bin);

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,store_sha256,cellar_path) " ++
                "VALUES('foo','foo','2','sha','{s}/Cellar/foo/2');",
            .{prefix},
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    // Force v1's mtime above v2's so the old heuristic would pick v1.
    const v2_dir = try joinZ(allocator, prefix, "/Cellar/foo/2");
    defer allocator.free(v2_dir);
    try setMtimeSeconds(v2_dir, 1_000);
    try setMtimeSeconds(v1_dir, 2_000_000_000);

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runOldVersions(&ctx, allocator, prefix, unused_cache_dir, false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try std.Io.Dir.accessAbsolute(fs_test_io, v2_dir, .{}); // linked v2 survives
    try testing.expectError( // stale v1 swept
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(fs_test_io, v1_dir, .{}),
    );
}

test "runOldVersions keeps every live version of a multi-keg formula" {
    // Versioned/keg-only formulae carry more than one keg row. Both
    // linked versions must survive; only the unlinked one is swept.
    const allocator = testing.allocator;

    const prefix = try uniqueCellarPrefix(allocator, "multi_keg");
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);
    for ([_][]const u8{ "/Cellar/openssl/1", "/Cellar/openssl/2", "/Cellar/openssl/3" }) |rel| {
        const d = try joinZ(allocator, prefix, rel);
        defer allocator.free(d);
        try std.Io.Dir.cwd().createDirPath(fs_test_io, d);
    }

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,store_sha256,cellar_path) VALUES" ++
                "('openssl','openssl','2','s2','{s}/Cellar/openssl/2')," ++
                "('openssl','openssl','3','s3','{s}/Cellar/openssl/3');",
            .{ prefix, prefix },
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runOldVersions(&ctx, allocator, prefix, unused_cache_dir, false);

    const v2 = try joinZ(allocator, prefix, "/Cellar/openssl/2");
    defer allocator.free(v2);
    const v3 = try joinZ(allocator, prefix, "/Cellar/openssl/3");
    defer allocator.free(v3);
    const v1 = try joinZ(allocator, prefix, "/Cellar/openssl/1");
    defer allocator.free(v1);
    try std.Io.Dir.accessAbsolute(fs_test_io, v2, .{});
    try std.Io.Dir.accessAbsolute(fs_test_io, v3, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, v1, .{}));
}

test "runOldVersions keeps a revisioned linked keg whose dir name carries the revision suffix" {
    // kegs row version=1.2.3 revision=1 lives on disk as Cellar/foo/1.2.3_1.
    // A stale 1.0 sibling with a newer mtime must not evict it — the live
    // set must key on pkg_version, not the raw version column.
    const allocator = testing.allocator;

    const prefix = try uniqueCellarPrefix(allocator, "revisioned");
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);
    const stale_dir = try joinZ(allocator, prefix, "/Cellar/foo/1.0");
    defer allocator.free(stale_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, stale_dir);
    const live_dir = try joinZ(allocator, prefix, "/Cellar/foo/1.2.3_1");
    defer allocator.free(live_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, live_dir);

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,revision,store_sha256,cellar_path) " ++
                "VALUES('foo','foo','1.2.3',1,'sha','{s}/Cellar/foo/1.2.3_1');",
            .{prefix},
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    try setMtimeSeconds(live_dir, 1_000);
    try setMtimeSeconds(stale_dir, 2_000_000_000); // stale looks newer

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runOldVersions(&ctx, allocator, prefix, unused_cache_dir, false);

    try std.Io.Dir.accessAbsolute(fs_test_io, live_dir, .{}); // revisioned live keg survives
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, stale_dir, .{}));
}

test "runOldVersions falls back to newest mtime when the live keg is absent on disk" {
    // DB available but no on-disk dir matches a live version (mismatch /
    // corrupted state). The fix must not wipe both dirs; it keeps the
    // newest by mtime, preserving the pre-fix safety net.
    const allocator = testing.allocator;

    const prefix = try uniqueCellarPrefix(allocator, "db_disk_mismatch");
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);
    const v1_dir = try joinZ(allocator, prefix, "/Cellar/foo/1");
    defer allocator.free(v1_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, v1_dir);
    const v2_dir = try joinZ(allocator, prefix, "/Cellar/foo/2");
    defer allocator.free(v2_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, v2_dir);

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try schema.initSchema(&db);
        // Live version 9 has no dir on disk.
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,store_sha256,cellar_path) " ++
                "VALUES('foo','foo','9','sha','{s}/Cellar/foo/9');",
            .{prefix},
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    try setMtimeSeconds(v1_dir, 1_000);
    try setMtimeSeconds(v2_dir, 2_000); // v2 newest

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runOldVersions(&ctx, allocator, prefix, unused_cache_dir, false);

    try std.Io.Dir.accessAbsolute(fs_test_io, v2_dir, .{}); // newest kept
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, v1_dir, .{}));
}

// Build a minimal Mach-O carrying one LC_LOAD_DYLIB that names `dylib`,
// and write it at `path`. Lets the linkage-guard test stand in for a
// relocated bottle binary without shipping a real one.
fn writeFakeDylibLinker(io: std.Io, path: []const u8, dylib: [:0]const u8) !void {
    const macho = std.macho;
    const lc_size = @sizeOf(macho.dylib_command);
    const name_offset: u32 = @intCast(lc_size);
    const cmdsize: u32 = @intCast(lc_size + dylib.len + 1);
    const cmdsize_aligned: u32 = (cmdsize + 7) & ~@as(u32, 7);
    const header_size = @sizeOf(macho.mach_header_64);
    const total_len = header_size + cmdsize_aligned;

    const buf = try testing.allocator.alloc(u8, total_len);
    defer testing.allocator.free(buf);
    @memset(buf, 0);

    const header = std.mem.bytesAsValue(macho.mach_header_64, buf[0..header_size]);
    header.* = .{ .magic = macho.MH_MAGIC_64, .ncmds = 1, .sizeofcmds = cmdsize_aligned };
    const dy = std.mem.bytesAsValue(macho.dylib_command, buf[header_size..][0..lc_size]);
    dy.* = .{
        .cmd = .LOAD_DYLIB,
        .cmdsize = cmdsize_aligned,
        .dylib = .{ .name = name_offset, .timestamp = 0, .current_version = 0, .compatibility_version = 0 },
    };
    @memcpy(buf[header_size + lc_size ..][0..dylib.len], dylib);

    const f = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, buf);
}

test "runUnusedDeps keeps an orphan whose Cellar entry is a symlink" {
    // The teardown refuses to delete through the link, so reaping the row
    // anyway would report a removal that never happened and leave the DB
    // disagreeing with the disk.
    const allocator = testing.allocator;

    var s = try Scratch.init("unuseddeps_pkglink");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar"));

    // The orphan's package dir points outside the prefix.
    const victim = s.p("/victim");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/victim/6.9"));
    const canary = s.p("/victim/6.9/SENTINEL");
    (try std.Io.Dir.cwd().createFile(fs_test_io, canary, .{})).close(fs_test_io);
    try std.Io.Dir.symLinkAbsolute(fs_test_io, victim, s.p("/Cellar/oniguruma"), .{ .is_directory = true });

    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs (name, full_name, version, store_sha256, cellar_path, install_reason) " ++
                "VALUES ('oniguruma', 'oniguruma', '6.9', 'sha-onig', '{s}/Cellar/oniguruma/6.9', 'dependency');",
            .{prefix},
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(allocator);
    output.beginStderrCapture(allocator, &stderr_buf);
    defer output.endStderrCapture();

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    // No snapshot in it; the prune is a no-op the scope still must survive.
    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);

    const result = try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    // Not counted as removed, row kept, and nothing crossed the link.
    try testing.expectEqual(@as(u32, 0), result.removed);
    try std.Io.Dir.accessAbsolute(fs_test_io, canary, .{});

    var db = try sqlite.Database.open(s.p("/db/malt.db"));
    defer db.close();
    var stmt = try db.prepare("SELECT COUNT(*) FROM kegs WHERE name = 'oniguruma';");
    defer stmt.finalize();
    try testing.expect(stmt.step() catch false);
    try testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
}

test "runUnusedDeps keeps a dependency a still-installed keg's Mach-O links despite a missing edge" {
    const allocator = testing.allocator;

    var s = try Scratch.init("unuseddeps_linkguard");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/db"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar/jq/1.0/bin"));

    // jq (direct) + oniguruma (dependency) installed, but NO dependency
    // edge — the corrupted-table state a pre-fix upgrade left behind.
    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs (name, full_name, version, store_sha256, cellar_path, install_reason) " ++
                "VALUES ('jq', 'jq', '1.0', 'sha-jq', '{s}/Cellar/jq/1.0', 'direct'), " ++
                "('oniguruma', 'oniguruma', '6.9', 'sha-onig', '{s}/Cellar/oniguruma/6.9', 'dependency');",
            .{ prefix, prefix },
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    // jq's binary hard-links opt/oniguruma — the linkage the DB table lost.
    try writeFakeDylibLinker(fs_test_io, s.p("/Cellar/jq/1.0/bin/jq"), "/opt/oniguruma/lib/libonig.5.dylib");

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(allocator);
    output.beginStderrCapture(allocator, &stderr_buf);
    defer output.endStderrCapture();

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    // No snapshot in it; the prune is a no-op the scope still must survive.
    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);

    const result = try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    // Nothing reaped: the only orphan is still linked by jq's binary.
    try testing.expectEqual(@as(u32, 0), result.removed);

    var db = try sqlite.Database.open(s.p("/db/malt.db"));
    defer db.close();
    var stmt = try db.prepare("SELECT COUNT(*) FROM kegs WHERE name = 'oniguruma';");
    defer stmt.finalize();
    _ = try stmt.step();
    try testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
}

test "runUnusedDeps drops the reaped orphan from the outdated snapshot" {
    // The TUI's Outdated tab parses the snapshot raw on first paint, so a
    // keg reaped here still shows there (and in the tab's count badge)
    // until the background audit lands. Uninstall reconciles for the same
    // reason; `mt outdated` itself filters through the DB and never did.
    const allocator = testing.allocator;

    const prefix = try seedOrphanPrefix(allocator, "unuseddeps_snapshot", &.{"staleboy"}, &.{"keepme"});
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    // The snapshot lives under the cache dir, which the reconcile resolves
    // from the environment.
    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, cache_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);
    const snap_path = try snap_mod.snapshotPath(allocator, cache_dir);
    defer allocator.free(snap_path);
    try atomic.atomicWriteFile(fs_test_io, snap_path,
        \\{"version":2,"generated_at_ms":1700000000000,"formulas":[{"name":"staleboy","installed":"1.0","latest":"2.0"},{"name":"keepme","installed":"1.0","latest":"2.0"}],"casks":[]}
    );

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false);
    try testing.expectEqual(@as(u32, 1), result.removed);

    const raw = try std.Io.Dir.cwd().readFileAlloc(fs_test_io, snap_path, allocator, .unlimited);
    defer allocator.free(raw);
    try testing.expect(std.mem.find(u8, raw, "staleboy") == null);
    // Every other keg's audit survives; a deleted file would re-audit all.
    try testing.expect(std.mem.find(u8, raw, "keepme") != null);
}

test "runUnusedDeps keeps the audit of a surviving version when one name has two keg rows" {
    // The schema allows one name at two versions. Reaping the orphaned row
    // by name would take the still-installed version's audit entry with it,
    // and `mt outdated`'s DB filter can only drop entries, never restore one.
    const allocator = testing.allocator;

    const prefix = try seedOrphanPrefix(allocator, "unuseddeps_two_rows", &.{"foo"}, &.{});
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    // A second, directly-installed row for the same name.
    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    const keg2 = try joinZ(allocator, prefix, "/Cellar/foo/2.0/lib");
    defer allocator.free(keg2);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, keg2);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,revision,store_sha256,cellar_path,install_reason) " ++
                "VALUES('foo','foo','2.0',0,'sha2','{s}/Cellar/foo/2.0','direct');",
            .{prefix},
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, cache_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);
    const snap_path = try snap_mod.snapshotPath(allocator, cache_dir);
    defer allocator.free(snap_path);
    try atomic.atomicWriteFile(fs_test_io, snap_path,
        \\{"version":2,"generated_at_ms":1700000000000,"formulas":[{"name":"foo","installed":"2.0","latest":"3.0"}],"casks":[]}
    );

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    _ = try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false);

    const raw = try std.Io.Dir.cwd().readFileAlloc(fs_test_io, snap_path, allocator, .unlimited);
    defer allocator.free(raw);
    try testing.expect(std.mem.find(u8, raw, "\"foo\"") != null);
    // The lease is not renewed: a reap must not extend a stale audit's TTL.
    try testing.expect(std.mem.find(u8, raw, "1700000000000") != null);
}

test "runUnusedDeps reconciles every orphan in the batch and tolerates no snapshot" {
    // The reconcile is a read-modify-write inside the per-orphan loop, so
    // the second orphan must not resurrect the first. A prefix that never
    // ran an audit has no file to reconcile and must still reap.
    const allocator = testing.allocator;
    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const names: []const []const u8 = &.{ "one", "two" };

    {
        // No snapshot on disk at all: the reconcile has nothing to read.
        const prefix = try seedOrphanPrefix(allocator, "unuseddeps_snap_absent", names, &.{});
        defer allocator.free(prefix);
        defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};
        const cache_dir = try uniqueCacheDir(allocator);
        defer allocator.free(cache_dir);
        defer std.Io.Dir.cwd().deleteTree(fs_test_io, cache_dir) catch {};

        try testing.expectEqual(@as(u32, 2), (try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false)).removed);
    }

    const prefix = try seedOrphanPrefix(allocator, "unuseddeps_snap_batch", names, &.{"keepme"});
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};
    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, cache_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);
    const snap_path = try snap_mod.snapshotPath(allocator, cache_dir);
    defer allocator.free(snap_path);
    try atomic.atomicWriteFile(fs_test_io, snap_path,
        \\{"version":2,"generated_at_ms":1700000000000,"formulas":[{"name":"one","installed":"1.0","latest":"2.0"},{"name":"two","installed":"1.0","latest":"2.0"},{"name":"keepme","installed":"1.0","latest":"2.0"}],"casks":[]}
    );

    try testing.expectEqual(@as(u32, 2), (try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false)).removed);
    const raw = try std.Io.Dir.cwd().readFileAlloc(fs_test_io, snap_path, allocator, .unlimited);
    defer allocator.free(raw);
    try testing.expect(std.mem.find(u8, raw, "\"one\"") == null);
    try testing.expect(std.mem.find(u8, raw, "\"two\"") == null);
    try testing.expect(std.mem.find(u8, raw, "keepme") != null);
}

test "runUnusedDeps reaps a batch mixing orphans with and without a service" {
    // Uninstall stops and unregisters a keg's service before tearing down
    // its files; autoremove reaches the same kegs by another door, and a
    // row left behind keeps `services list` and `backup` advertising a
    // service whose binary is gone. A keg that never registered one must
    // still be reaped in the same pass, and a still-installed keg's
    // registration must survive even when its label spells the reaped
    // keg's name.
    const allocator = testing.allocator;

    const prefix = try uniqueCellarPrefix(allocator, "unuseddeps_mixed");
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);
    inline for (.{ "/Cellar/withsvc/1.0/bin", "/Cellar/plainlib/1.0/lib", "/Cellar/keeper/1.0/bin" }) |sub| {
        const dir = try joinZ(allocator, prefix, sub);
        defer allocator.free(dir);
        try std.Io.Dir.cwd().createDirPath(fs_test_io, dir);
    }
    const svc_dir = try joinZ(allocator, prefix, "/var/malt/services/com.malt.withsvc");
    defer allocator.free(svc_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, svc_dir);
    // The keeper's label is spelled exactly like the orphan's keg name, the
    // one shape that makes a label-keyed lookup retire the wrong service.
    const keep_dir = try joinZ(allocator, prefix, "/var/malt/services/withsvc");
    defer allocator.free(keep_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, keep_dir);

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,revision,store_sha256,cellar_path,install_reason) " ++
                "VALUES('withsvc','withsvc','1.0',0,'sha','{s}/Cellar/withsvc/1.0','dependency')," ++
                "('plainlib','plainlib','1.0',0,'sha','{s}/Cellar/plainlib/1.0','dependency')," ++
                "('keeper','keeper','1.0',0,'sha','{s}/Cellar/keeper/1.0','direct');" ++
                "INSERT INTO services(name,keg_name,plist_path,auto_start,last_status) " ++
                "VALUES('com.malt.withsvc','withsvc','{s}/var/malt/services/com.malt.withsvc/service.plist',1,'registered')," ++
                "('withsvc','keeper','{s}/var/malt/services/withsvc/service.plist',1,'registered');",
            .{ prefix, prefix, prefix, prefix, prefix },
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    const prefix_z = try allocator.dupeSentinel(u8, prefix, 0);
    defer allocator.free(prefix_z);
    const prev = try atomic.overridePrefixEnv(prefix_z);
    defer atomic.restorePrefixEnv(prev);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const ctx = AppCtx{ .io = threaded.io(), .environ = .empty };
    // No snapshot in it; the prune is a no-op the scope still must survive.
    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);

    const result = try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false);

    try testing.expectEqual(@as(u32, 2), result.removed);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    // Keg-scoped on both sides: a label match would also hit, which
    // here is the reaped keg's own name.
    try testing.expect(!kegHasService(&db, "withsvc"));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, svc_dir, .{}));
    // The still-installed keg keeps its registration and its plist.
    try testing.expect(kegHasService(&db, "keeper"));
    try std.Io.Dir.accessAbsolute(fs_test_io, keep_dir, .{});
    inline for (.{ "/Cellar/withsvc/1.0", "/Cellar/plainlib/1.0" }) |sub| {
        const dir = try joinZ(allocator, prefix, sub);
        defer allocator.free(dir);
        try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, dir, .{}));
    }
}

test "runUnusedDeps removes a revisioned orphan's Cellar dir named with the _<revision> suffix" {
    // Orphan dependency keg at version 0.22 revision 1 lives on disk as
    // Cellar/gettext/0.22_1. Autoremove must hit that dir, not the
    // suffix-less raw-version path, or it orphans the keg on disk.
    const allocator = testing.allocator;

    const prefix = try uniqueCellarPrefix(allocator, "unuseddeps_revision");
    defer allocator.free(prefix);
    defer std.Io.Dir.cwd().deleteTree(fs_test_io, prefix) catch {};

    const db_dir = try joinZ(allocator, prefix, "/db");
    defer allocator.free(db_dir);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, db_dir);
    const keg_lib = try joinZ(allocator, prefix, "/Cellar/gettext/0.22_1/lib");
    defer allocator.free(keg_lib);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, keg_lib);

    const db_path = try joinZ(allocator, prefix, "/db/malt.db");
    defer allocator.free(db_path);
    {
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try schema.initSchema(&db);
        const insert = try allocator.printSentinel(
            "INSERT INTO kegs(name,full_name,version,revision,store_sha256,cellar_path,install_reason) " ++
                "VALUES('gettext','gettext','0.22',1,'sha','{s}/Cellar/gettext/0.22_1','dependency');",
            .{prefix},
            0,
        );
        defer allocator.free(insert);
        try db.exec(insert);
    }

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    // No snapshot in it; the prune is a no-op the scope still must survive.
    const cache_dir = try uniqueCacheDir(allocator);
    defer allocator.free(cache_dir);

    const result = try runUnusedDeps(&ctx, allocator, prefix, cache_dir, false);

    try testing.expectEqual(util.ScopeStatus.ok, result.status);
    try testing.expectEqual(@as(u32, 1), result.removed);
    const ver_dir = try joinZ(allocator, prefix, "/Cellar/gettext/0.22_1");
    defer allocator.free(ver_dir);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(fs_test_io, ver_dir, .{}));
}

test "caskVersionFootprint counts a cached artefact whose path exceeds 512 bytes" {
    const io = std.Options.debug_io;
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_footprint_long_{d}", .{std.c.getpid()});
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const seg = &@as([200]u8, @splat('d'));
    const cask_dir = try a.print("{s}/{s}/{s}/{s}/Cask", .{ root, seg, seg, seg });
    defer a.free(cask_dir);
    try std.Io.Dir.cwd().createDirPath(io, cask_dir);
    const art = try a.print("{s}/tok-1.0.dmg", .{cask_dir});
    defer a.free(art);
    try std.testing.expect(art.len > 512);
    const f = try std.Io.Dir.createFileAbsolute(io, art, .{});
    try f.writeStreamingAll(io, "12345");
    f.close(io);

    const cache = cask_dir[0 .. cask_dir.len - "/Cask".len];
    try std.testing.expectEqual(@as(u64, 5), caskVersionFootprint(io, a, root, cache, "tok", "1.0"));
}

test "cache prune and downloads sweep reach files under a cache dir past 512 bytes" {
    const io = fs_test_io;
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_sweep_long_{d}", .{std.c.getpid()});
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const seg = &@as([200]u8, @splat('d'));
    const cache = try a.print("{s}/{s}/{s}/{s}", .{ root, seg, seg, seg });
    defer a.free(cache);
    try std.testing.expect(cache.len + "/downloads/stale.bin".len > 512);
    const nested = try a.print("{s}/sub", .{cache});
    defer a.free(nested);
    const downloads = try a.print("{s}/downloads", .{cache});
    defer a.free(downloads);
    try std.Io.Dir.cwd().createDirPath(io, nested);
    try std.Io.Dir.cwd().createDirPath(io, downloads);
    const old = try a.print("{s}/old.tmp", .{nested});
    defer a.free(old);
    const stale = try a.print("{s}/stale.bin", .{downloads});
    defer a.free(stale);
    for ([_][]const u8{ old, stale }) |p| (try std.Io.Dir.createFileAbsolute(io, p, .{})).close(io);

    const ctx = AppCtx{ .io = io, .environ = .empty };
    const swept = try runDownloads(&ctx, cache, false);
    try std.testing.expectEqual(@as(u32, 1), swept.removed);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, stale, .{}));

    var result: TierResult = .{};
    var rep = report.Reporter.init("cache", false);
    // A negative window ages every file, so no back-dating is needed.
    pruneCacheRecursive(io, cache, -1, false, &result, &rep);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, old, .{}));
}

test "removeOptLink drops a link into the removed keg and keeps one into another keg" {
    const io = std.Options.debug_io;
    var base_buf: [128]u8 = undefined;
    const base = try std.mem.print(&base_buf, "/tmp/mt_scopes_optlink_{d}", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var a_buf: [160]u8 = undefined;
    var b_buf: [160]u8 = undefined;
    const keg = try std.mem.print(&a_buf, "{s}/Cellar/depx/1.0", .{base});
    const other = try std.mem.print(&b_buf, "{s}/Cellar/depx/2.0", .{base});
    try std.Io.Dir.cwd().createDirPath(io, keg);
    try std.Io.Dir.cwd().createDirPath(io, other);
    var opt_buf: [160]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(io, try std.mem.print(&opt_buf, "{s}/opt", .{base}));
    const link = try std.mem.print(&opt_buf, "{s}/opt/depx", .{base});

    // Removal failed: the keg dir survives, so the link still resolves.
    try std.Io.Dir.symLinkAbsolute(io, keg, link, .{});
    removeOptLink(io, base, "depx", keg);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().readLink(io, link, &a_buf));

    try std.Io.Dir.symLinkAbsolute(io, other, link, .{});
    removeOptLink(io, base, "depx", keg);
    const n = try std.Io.Dir.cwd().readLink(io, link, &a_buf);
    try testing.expectEqualStrings(other, a_buf[0..n]);
}

test "runCache without the lock keeps a store-less relocated snapshot" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runCache_reloc_unlocked");
    defer s.deinit();
    const prefix = s.base;

    const cache_dir = s.p("/cache");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);

    // A concurrent install may be about to add the store entry.
    const sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const orphan = try allocator.print("{s}/store-relocated/v{d}/{s}", .{
        prefix, relocated_store.RELOC_LOGIC_VERSION, sha,
    });
    defer allocator.free(orphan);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, orphan);

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    output.beginStderrCapture(allocator, &buf);
    defer output.endStderrCapture();

    const result = try runCache(&ctx, allocator, cache_dir, prefix, 30, false, false);

    try testing.expectEqual(@as(u32, 0), result.removed);
    try std.Io.Dir.accessAbsolute(fs_test_io, orphan, .{});
    // The user is told why the sweep did not run.
    try testing.expect(std.mem.find(u8, buf.items, "malt.lock was not taken") != null);
}

test "runCache lists orphaned snapshots as one line and prints no false 'more' hint" {
    const allocator = testing.allocator;

    var s = try Scratch.init("runCache_reloc_more_hint");
    defer s.deinit();
    const prefix = s.base;

    const cache_dir = s.p("/cache");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, cache_dir);

    // More orphans than the item cap, and no cache files at all.
    var i: usize = 0;
    while (i < report.default_item_cap + 2) : (i += 1) {
        var sha: [64]u8 = undefined;
        @memset(&sha, 'a');
        sha[0] = "0123456789abcdef"[i];
        const dir = try allocator.print("{s}/store-relocated/v{d}/{s}", .{
            prefix, relocated_store.RELOC_LOGIC_VERSION, sha,
        });
        defer allocator.free(dir);
        try std.Io.Dir.cwd().createDirPath(fs_test_io, dir);
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    output.beginStderrCapture(allocator, &buf);
    defer output.endStderrCapture();

    const ctx = AppCtx{ .io = fs_test_io, .environ = .empty };
    const result = try runCache(&ctx, allocator, cache_dir, prefix, 30, false, true);

    try testing.expectEqual(@as(u32, report.default_item_cap + 2), result.removed);
    try testing.expect(std.mem.find(u8, buf.items, "orphaned snapshots") != null);
    // One line was printed, so nothing was clipped.
    try testing.expect(std.mem.find(u8, buf.items, "more (use --verbose") == null);
}

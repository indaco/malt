//! malt — install command.
//! 9-step atomic install protocol for formulas, casks, and tap formulas.
//!
//! Thin orchestrator: `execute` parses argv, `installAll` is the non-argv
//! seam, and the rest is per-step `pub fn` + private helpers shared across
//! `install/*` siblings. The install/* submodules are reachable via
//! `lib.zig` (`install_args`, `install_download`, etc.) for tests; in-
//! process production callers reach this file only for `execute`,
//! `installAll`, and the cellar/link helpers below.

const std = @import("std");

const AppCtx = @import("../app_ctx.zig").AppCtx;
const cask_mod = @import("../core/cask.zig");
const artefact_cache = @import("../core/artefact_cache.zig");
const cellar_mod = @import("../core/cellar.zig");
const deps_mod = @import("../core/deps.zig");
const forge = @import("../core/forge.zig");
const formula_mod = @import("../core/formula.zig");
const linker_mod = @import("../core/linker.zig");
const signals = @import("../core/signals.zig");
const tap_mod = @import("../core/tap.zig");
const store_mod = @import("../core/store.zig");
const tap_slug = @import("../tap_slug.zig");
const glob = @import("../glob.zig");
const lock_mod = @import("../db/lock.zig");
const lock_report = @import("lock_report.zig");
const schema = @import("../db/schema.zig");
const schema_report = @import("schema_report.zig");
const sqlite = @import("../db/sqlite.zig");
const atomic = @import("../fs/atomic.zig");
const symlink = @import("../fs/symlink.zig");
const path_component = @import("../fs/path_component.zig");
const api_mod = @import("../net/api.zig");
const client_mod = @import("../net/client.zig");
const pool_mod = @import("../net/client_pool.zig");
const ghcr_mod = @import("../net/ghcr.zig");
const output = @import("../ui/output.zig");
const progress_mod = @import("../ui/progress.zig");
const help = @import("help.zig");
const args_mod = @import("install/args.zig");
const max_prefix_sane_len = args_mod.max_prefix_sane_len;
const checkPrefixSane = args_mod.checkPrefixSane;
const isTapFormula = args_mod.isTapFormula;
const isLocalFormulaPath = args_mod.isLocalFormulaPath;
const isSelfInstall = args_mod.isSelfInstall;
const download_mod = @import("install/download.zig");
const DownloadJob = download_mod.DownloadJob;
const collectFormulaJobs = download_mod.collectFormulaJobs;
const findFailedDep = download_mod.findFailedDep;
const dropTopLevelJobs = download_mod.dropTopLevelJobs;
const assignDownloadLineIndices = download_mod.assignDownloadLineIndices;
const MaterializeResult = download_mod.MaterializeResult;
const InstallPool = download_mod.InstallPool;
const installPoolWorker = download_mod.installPoolWorker;
const progressBridge = download_mod.progressBridge;
const ghcr_url_mod = @import("install/ghcr_url.zig");
const parseGhcrUrl = ghcr_url_mod.parseGhcrUrl;
const local_mod = @import("install/local.zig");
const installTapFormula = local_mod.installTapFormula;
const installTapCask = local_mod.installTapCask;
const installTapFormulaOnly = local_mod.installTapFormulaOnly;
const installLocalFormula = local_mod.installLocalFormula;
const post_install_mod = @import("install/post_install.zig");
const drive = post_install_mod.drive;
const rb_parse_mod = @import("install/rb_parse.zig");
const record_mod = @import("install/record.zig");
const InstallError = record_mod.InstallError;
/// Re-exported so `main`'s dispatch handler can exit quietly on an
/// already-printed install/upgrade failure (see `isReportedInstallError`).
pub const isReportedInstallError = record_mod.isReportedInstallError;
const recordKeg = record_mod.recordKeg;
const deleteKeg = record_mod.deleteKeg;
const ensureDirs = record_mod.ensureDirs;
const localErrorIsAnnounced = record_mod.localErrorIsAnnounced;
const sink_mod = @import("install/sink.zig");
const service_mod = @import("install/service.zig");
const OutputSink = sink_mod.OutputSink;

// Internal aliases for names the orchestrator body uses. Names not in
// this block are reached via their submodule (`args_mod.X`, etc.) or
// only consumed by tests through `lib.install_<sub>.X`.
/// Wipe `<prefix>/Cellar/<name>/<version>` so a `--force` reinstall can
/// re-materialize on top of it. No-op when the dir is missing or the
/// path overflows the buffer; failures are best-effort because the
/// follow-up materialize step surfaces real errors with full context.
/// A name or version that is not a single path component is refused the
/// same way — the delete is unconditional, so it must stay in the Cellar.
pub fn pruneCellarForReinstall(ctx: *const AppCtx, prefix: []const u8, name: []const u8, version: []const u8) void {
    if (!path_component.isPathComponent(name) or !path_component.isPathComponent(version)) return;

    var pkg_buf: [512]u8 = undefined;
    const pkg_path = std.mem.print(&pkg_buf, "{s}/Cellar/{s}", .{ prefix, name }) catch return;
    // Best-effort and silent: the materialize step that follows refuses the
    // same link loudly, so the install still fails visibly.
    if (symlink.isSymlinkOrUnreadable(ctx.io, pkg_path)) return;

    var cellar_buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&cellar_buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, version }) catch return;
    std.Io.Dir.cwd().deleteTree(ctx.io, cellar_path) catch {};
}

/// Unlink the on-disk symlinks AND drop the `links` rows for every
/// `kegs` row of `name` whose `cellar_path` differs from
/// `keep_cellar_path` — i.e. the prior install at an other
/// version/revision. The `kegs` row + its `dependencies` rows stay
/// in place so the subsequent `recordKeg` INSERT OR REPLACE sees the
/// stale row's `pinned` flag through COALESCE-MAX. The row drop
/// itself is handled by `dropStaleKegRows` after `linkAndRecord`
/// commits the new row.
///
/// Pre-link companion to `unlinkSameVersionKegLinks`: between the
/// two, every same-name prior install's symlinks are cleared before
/// `linker.checkConflicts` runs, so a `--force` reinstall does not
/// trip on its own predecessor.
///
/// Best-effort: per-row errors are swallowed; the next `doctor`
/// pass surfaces anything we could not reach.
pub fn unlinkStaleKegLinks(
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    name: []const u8,
    keep_cellar_path: []const u8,
) void {
    var stmt = db.prepare("SELECT id FROM kegs WHERE name = ?1 AND cellar_path != ?2;") catch return;
    defer stmt.finalize();
    stmt.bindText(1, name) catch return;
    stmt.bindText(2, keep_cellar_path) catch return;

    while (stmt.step() catch false) {
        const id = stmt.columnInt(0);
        linker.unlink(id) catch {};
    }
}

/// True when `stale` is another version dir in the same `Cellar/<name>/` as
/// the malt-built `keep` path, so deleting it cannot reach outside the keg.
fn isSiblingKegDir(stale: []const u8, keep: []const u8) bool {
    const keep_dir = std.Io.Dir.path.dirname(keep) orelse return false;
    const stale_dir = std.Io.Dir.path.dirname(stale) orelse return false;
    const leaf = std.Io.Dir.path.basename(stale);
    if (!std.Io.Dir.path.isAbsolute(keep_dir) or !std.mem.eql(u8, stale_dir, keep_dir)) return false;
    return leaf.len > 0 and !std.mem.eql(u8, leaf, ".") and !std.mem.eql(u8, leaf, "..");
}

/// Drop the DB rows + on-disk dirs for every `kegs` row of `name`
/// whose `cellar_path` differs from `keep_cellar_path`. Pairs with
/// `unlinkStaleKegLinks` (which clears the symlinks before
/// `linkAndRecord`) so this post-link step only has to handle the
/// row + dependencies + cellar dir teardown.
///
/// Pin preservation: callers must run this AFTER `recordKeg`'s
/// INSERT OR REPLACE has executed, so the COALESCE-MAX subquery
/// inside that INSERT still sees the stale row's `pinned` flag and
/// can inherit it. Running this before `recordKeg` would leave the
/// new row with `pinned=0` for users who pinned the prior revision.
///
/// Best-effort: per-row errors are swallowed; the next `doctor`
/// pass surfaces anything we could not reach.
pub fn dropStaleKegRows(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    name: []const u8,
    keep_cellar_path: []const u8,
) void {
    const StaleRow = struct { id: i64, path: []u8 };
    var stale: std.ArrayList(StaleRow) = .empty;
    defer {
        for (stale.items) |s| allocator.free(s.path);
        stale.deinit(allocator);
    }

    {
        var stmt = db.prepare("SELECT id, cellar_path FROM kegs WHERE name = ?1 AND cellar_path != ?2;") catch return;
        defer stmt.finalize();
        stmt.bindText(1, name) catch return;
        stmt.bindText(2, keep_cellar_path) catch return;

        while (stmt.step() catch false) {
            const id = stmt.columnInt(0);
            const path_raw = stmt.columnText(1) orelse continue;
            const path = std.mem.sliceTo(path_raw, 0);
            const dup = allocator.dupe(u8, path) catch continue;
            stale.append(allocator, .{ .id = id, .path = dup }) catch {
                allocator.free(dup);
                continue;
            };
        }
    }

    for (stale.items) |s| {
        deleteDependencyRows(db, s.id);
        deleteKegRowOnly(db, s.id);
        // A damaged or hand-edited path can point anywhere; the row alone is
        // safe to drop, the delete only for a sibling version of the kept keg.
        if (isSiblingKegDir(s.path, keep_cellar_path)) std.Io.Dir.cwd().deleteTree(ctx.io, s.path) catch {};
    }
}

/// Unlink the on-disk symlinks AND drop the `links` rows for any
/// `kegs` row whose `(name, cellar_path)` matches the keg we are
/// about to re-install (i.e. same version / revision as the new
/// resolved keg). The `kegs` row itself is left in place so the
/// subsequent `recordKeg` INSERT OR REPLACE can inherit the user
/// pin via COALESCE-MAX on `pinned`.
///
/// This closes the `--force` linker-conflict path: without the
/// pre-link unlink, `linker.checkConflicts` sees the prior install's
/// symlinks under `<prefix>/{bin,lib,...}` (still pointing at the
/// freshly re-materialized cellar_path) and aborts with
/// `Use --force to overwrite, or uninstall the conflicting package
/// first.` — even though the user already passed `--force`.
///
/// Best-effort: per-row errors are swallowed; the next `doctor`
/// pass surfaces anything we could not reach.
pub fn unlinkSameVersionKegLinks(
    linker: *linker_mod.Linker,
    db: *sqlite.Database,
    name: []const u8,
    keep_cellar_path: []const u8,
) void {
    var stmt = db.prepare("SELECT id FROM kegs WHERE name = ?1 AND cellar_path = ?2 LIMIT 1;") catch return;
    defer stmt.finalize();
    stmt.bindText(1, name) catch return;
    stmt.bindText(2, keep_cellar_path) catch return;
    if (!(stmt.step() catch false)) return;
    const keg_id = stmt.columnInt(0);
    linker.unlink(keg_id) catch {};
}

/// Remove a keg whose DB record failed - unless a surviving row still
/// points at it: a same-version `--force` pruned the old dir before
/// materialising, so this dir is now the only copy that row has.
pub fn dropUnrecordedKeg(io: std.Io, db: *sqlite.Database, prefix: []const u8, name: []const u8, version: []const u8, keg_path: []const u8) void {
    var stmt = db.prepare("SELECT 1 FROM kegs WHERE cellar_path = ?1 LIMIT 1;") catch return;
    defer stmt.finalize();
    stmt.bindText(1, keg_path) catch return;
    if (stmt.step() catch true) return;
    cellar_mod.remove(io, prefix, name, version) catch {};
}

/// Put back the links the `--force` pre-link sweep cleared, so a failed
/// reinstall leaves the prior install working.
pub fn relinkKegs(db: *sqlite.Database, linker: *linker_mod.Linker, name: []const u8) void {
    var stmt = db.prepare("SELECT id, cellar_path, bin_isolated FROM kegs WHERE name = ?1;") catch return;
    defer stmt.finalize();
    stmt.bindText(1, name) catch return;
    while (stmt.step() catch false) {
        const path = stmt.columnText(1) orelse continue;
        linker.link(std.mem.sliceTo(path, 0), name, stmt.columnInt(0), stmt.columnBool(2)) catch {};
    }
}

fn deleteDependencyRows(db: *sqlite.Database, keg_id: i64) void {
    var stmt = db.prepare("DELETE FROM dependencies WHERE keg_id = ?1;") catch return;
    defer stmt.finalize();
    stmt.bindInt(1, keg_id) catch return;
    _ = stmt.step() catch {};
}

fn deleteKegRowOnly(db: *sqlite.Database, keg_id: i64) void {
    var stmt = db.prepare("DELETE FROM kegs WHERE id = ?1;") catch return;
    defer stmt.finalize();
    stmt.bindInt(1, keg_id) catch return;
    _ = stmt.step() catch {};
}

/// Wipe every `<prefix>/Cellar/<name>/*` entry except `keep_version`.
/// Safety net for orphan dirs that have no `kegs` row pointing at
/// them — legacy installs, crashed runs, manual `mkdir`. The DB-
/// driven cleanup in `unlinkStaleKegLinks` + `dropStaleKegRows`
/// covers the common "force-reinstall across a revision bump" case;
/// this one catches the residue. Best-effort otherwise: per-entry
/// errors are swallowed because the materialize step still covers
/// real failures.
///
/// Names are collected before any deletion: POSIX leaves readdir
/// behavior undefined while entries are being unlinked, and APFS
/// readdir is buffered so a partial-page refresh can drop entries.
pub fn pruneOtherCellarVersionsForReinstall(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    name: []const u8,
    keep_version: []const u8,
) void {
    // Only `name` is caller-supplied; the entry names come from readdir and
    // are single components by construction.
    if (!path_component.isPathComponent(name)) return;

    var pkg_buf: [512]u8 = undefined;
    const pkg_path = std.mem.print(&pkg_buf, "{s}/Cellar/{s}", .{ prefix, name }) catch return;

    // Before the open: an iterate handle through a symlinked package dir is
    // already inside whatever the link points at.
    if (symlink.isSymlinkOrUnreadable(ctx.io, pkg_path)) return;

    var pkg_dir = std.Io.Dir.openDirAbsolute(ctx.io, pkg_path, .{ .iterate = true }) catch return;
    defer pkg_dir.close(ctx.io);

    var stale: std.ArrayList([]u8) = .empty;
    defer {
        for (stale.items) |s| allocator.free(s);
        stale.deinit(allocator);
    }

    var it = pkg_dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, keep_version)) continue;
        const dup = allocator.dupe(u8, entry.name) catch continue;
        stale.append(allocator, dup) catch {
            allocator.free(dup);
            continue;
        };
    }

    for (stale.items) |version_name| {
        var version_buf: [512]u8 = undefined;
        const version_path = std.mem.print(
            &version_buf,
            "{s}/{s}",
            .{ pkg_path, version_name },
        ) catch continue;
        std.Io.Dir.cwd().deleteTree(ctx.io, version_path) catch {};
    }
}

/// Is a keg version present under `<prefix>/Cellar/<name>`? An empty package
/// dir, left by a failed install, is not an install.
fn kegPresent(ctx: *const AppCtx, prefix: []const u8, name: []const u8) bool {
    // The gate runs before the pipeline validates anything, so a dot-entry
    // like `.` or `..` would otherwise resolve to a directory that always
    // exists and report a bogus "already installed".
    if (name.len == 0 or name[0] == '.') return false;
    api_mod.validateName(name) catch return false;
    var buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&buf, "{s}/Cellar/{s}", .{ prefix, name }) catch return false;
    // `accessAbsolute` follows the link, so a symlinked package dir would
    // report a keg malt never materialized and skip the install silently.
    // Answering "absent" lets the pipeline run and refuse with a message.
    if (symlink.isSymlinkOrUnreadable(ctx.io, cellar_path)) return false;
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, cellar_path, .{ .iterate = true }) catch return false;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch return false) |entry| {
        if (entry.kind != .file) return true;
    }
    return false;
}

/// Open `<prefix>/db/malt.db` only when it is already there. `Database.open`
/// carries `SQLITE_OPEN_CREATE`, and the fast path must not bring the DB
/// into existence just by probing it.
fn openExistingDb(ctx: *const AppCtx, prefix: []const u8) ?sqlite.Database {
    var buf: [512]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "{s}/db/malt.db", .{prefix}, 0) catch return null;
    std.Io.Dir.accessAbsolute(ctx.io, path, .{}) catch return null;
    return sqlite.Database.open(path) catch null;
}

/// Presence probe for a `--cask` name. The `casks` row is the marker rather
/// than `Caskroom/<token>`: `recordCaskroom` is best-effort, so the
/// directory can be absent under a genuinely installed cask. Rollback still
/// relies on it for a pkg.
fn caskPresent(ctx: *const AppCtx, prefix: []const u8, token: []const u8) bool {
    var db = openExistingDb(ctx, prefix) orelse return false;
    defer db.close();
    // A fast-path gate only: the slow path refuses the unreadable table.
    return cask_mod.isInstalled(&db, token) catch false;
}

/// Presence probe for the `owner/repo/leaf` form, which resolves to either
/// a keg or a cask. The row's `tap` must match in both cases - without
/// that, `owner/repo/jq` would claim the homebrew/core `jq` as its own.
fn tapPackagePresent(ctx: *const AppCtx, prefix: []const u8, name: []const u8) bool {
    const parts = args_mod.parseTapName(name) orelse return false;

    // Must key the probe the same way the install path records the row.
    var slug_raw_buf: [tap_slug.max_slug_len]u8 = undefined;
    const slug_raw = std.mem.print(&slug_raw_buf, "{s}/{s}", .{ parts.user, parts.repo }) catch return false;
    var slug_buf: [tap_slug.max_slug_len]u8 = undefined;
    const slug = tap_slug.canonicalTapSlug(&slug_buf, slug_raw) orelse return false;

    var db = openExistingDb(ctx, prefix) orelse return false;
    defer db.close();

    // Cask by row alone; its Caskroom dir is best-effort. Keg by row plus
    // the Cellar entry, same as the plain-formula probe.
    if (local_mod.tapCaskRecorded(&db, parts.formula, slug)) return true;
    return kegPresent(ctx, prefix, parts.formula) and
        local_mod.tapKegRecorded(&db, parts.formula, slug);
}

/// Route one package name to the probe that matches how it would install.
/// Mirrors the slow path's dispatch order (tap form wins over `--cask`) so
/// the gate can never answer for a different install kind than the one the
/// pipeline would take. `--download-only` never reaches here: it vetoes the
/// gate outright, because warming a cache is work an installed package does
/// not excuse.
fn alreadyInstalled(ctx: *const AppCtx, prefix: []const u8, pkg: []const u8, flags: args_mod.InstallFlags) bool {
    if (isTapFormula(pkg)) return tapPackagePresent(ctx, prefix, pkg);
    if (flags.force_cask) return caskPresent(ctx, prefix, pkg);
    return kegPresent(ctx, prefix, pkg);
}

/// Read-only DB probe used by the fast-path gate. Returns true iff any
/// named pkg currently has `install_reason='dependency'` — i.e. the user
/// is asking for a keg that was only ever pulled in as a dependency, so
/// the install pipeline must promote it. Quiet on errors: a missing DB
/// is the empty case, not a failure to surface.
fn anyNamedNeedsPromotion(ctx: *const AppCtx, prefix: []const u8, packages: []const []const u8) bool {
    var db = openExistingDb(ctx, prefix) orelse return false;
    defer db.close();

    var stmt = db.prepare(
        "SELECT 1 FROM kegs WHERE name=?1 AND install_reason='dependency' LIMIT 1;",
    ) catch return false;
    defer stmt.finalize();

    for (packages) |pkg| {
        // Tap kegs are only ever recorded as direct, so a tap-form arg has
        // nothing to promote; reducing it to the leaf would match a core
        // keg of the same name instead.
        if (isTapFormula(pkg)) continue;
        stmt.reset() catch return false;
        stmt.bindText(1, pkg) catch return false;
        if (stmt.step() catch false) return true;
    }
    return false;
}

const PromoteOutcome = enum {
    /// Nothing to promote, or the promotion failed before the row changed.
    none,
    /// Was a bin-isolated dependency: bin/sbin links restored.
    relinked,
    /// Was a plain dependency: only the reason changed.
    marked,
};

/// Promote one named keg if it is currently recorded as a dependency: set
/// `install_reason='direct'`, and for an isolated dep also re-link bin/sbin
/// and clear `bin_isolated`. FS work happens before the DB update so a
/// link failure leaves the row's prior `bin_isolated=1` intact — coherent
/// with the (still absent) bin/sbin links and recoverable on retry.
fn promoteNamedDepIfAny(
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    name: []const u8,
) PromoteOutcome {
    var sel = db.prepare(
        "SELECT id, cellar_path, store_sha256, tap, bin_isolated FROM kegs WHERE name=?1 AND install_reason='dependency' LIMIT 1;",
    ) catch return .none;
    defer sel.finalize();
    sel.bindText(1, name) catch return .none;
    const ok = sel.step() catch false;
    if (!ok) return .none;
    const keg_id = sel.columnInt(0);
    const cellar_ptr = sel.columnText(1) orelse return .none;
    const cellar = std.mem.sliceTo(cellar_ptr, 0);
    const store_sha256 = if (sel.columnText(2)) |s| std.mem.sliceTo(s, 0) else "";
    const tap: ?[]const u8 = if (sel.columnText(3)) |t| std.mem.sliceTo(t, 0) else null;
    const isolated = sel.columnInt(4) != 0;

    if (isolated) {
        linker.link(cellar, name, keg_id, false) catch return .none;
        // opt link already present on a promoted dep; best-effort refresh. The
        // dir is named by pkg_version (`<version>_<revision>`), so derive the
        // leaf from cellar_path — raw `version` would dangle for a revisioned dep.
        linker.linkOpt(name, std.Io.Dir.path.basename(cellar)) catch {};
    }

    var upd = db.prepare(
        "UPDATE kegs SET install_reason='direct', bin_isolated=0 WHERE id=?1;",
    ) catch return .none;
    defer upd.finalize();
    upd.bindInt(1, keg_id) catch return .none;
    _ = upd.step() catch return .none;

    // Keep the receipt in step with the row; best-effort like every other
    // receipt write. The version slot is the cellar dir leaf (pkg_version).
    cellar_mod.writeInstallReceiptFull(linker.io, cellar, name, std.Io.Dir.path.basename(cellar), store_sha256, tap, true);

    return if (isolated) .relinked else .marked;
}

pub const InstallAllOpts = struct {
    /// Treat every package as a cask; equivalent to `--cask`.
    cask: bool = false,
    /// Caller already owns `malt.lock` on a separate fd. BSD `flock` is
    /// per-fd, so re-entering `execute` from the same process would
    /// otherwise EAGAIN-loop against its own hold and 30 s-timeout with
    /// the misleading "another mt process is running" error.
    skip_lock: bool = false,
    /// Equivalent to `--isolate-deps` on the argv form. Mirrored on the
    /// opts struct so the bundle runner can opt in without spelling
    /// the flag out.
    isolate_deps: bool = false,
    /// Where per-keg human output goes. Defaults to the terminal sink
    /// (behaviour identical to `mt install`); the bundle runner passes a
    /// capture sink so its `Report` is the only channel.
    sink: OutputSink = sink_mod.terminal,
    /// Tap whose formula declared these packages as dependencies. Lets an
    /// unqualified sibling resolve inside that tap after core misses.
    dep_tap: ?[]const u8 = null,
    /// Of `packages`, the ones the parent marked `:recommended`. Their absence
    /// is survivable, so a source-build refusal on one is a warning.
    recommended: []const []const u8 = &.{},
    /// Print the caveats of the named packages. Off by default: the callers
    /// that use `installAll` install dependencies, which are not the user's
    /// request, or have their own report (the bundle runner).
    show_caveats: bool = false,
};

/// Non-argv primitive used by `core/bundle/runner.zig` via its injected
/// `Dispatcher`. Argv parsing stays in `execute`; this seam is what lets
/// core/bundle share orchestration without importing `cli/*`.
///
/// `allocator` must be an arena: dep-job per-string fields are not freed
/// individually (only top-level jobs are scrubbed by `dropTopLevelJobs`).
pub fn installAll(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    packages: []const []const u8,
    opts: InstallAllOpts,
) !void {
    // Build the typed flags directly — the bundle callers pass validated
    // package names, so there is nothing to re-scan or refuse in `parse`.
    return runInstall(ctx, allocator, packages, installFlagsFromOpts(opts), execOptsFromAll(opts));
}

fn execOptsFromAll(opts: InstallAllOpts) ExecuteOpts {
    return .{
        .skip_lock = opts.skip_lock,
        .sink = opts.sink,
        .dep_tap = opts.dep_tap,
        .recommended = opts.recommended,
        .show_caveats = opts.show_caveats,
    };
}

/// Map the non-argv `InstallAllOpts` onto the typed flags the argv path
/// would have parsed from `--cask` / `--isolate-deps`. Keeps the bundle
/// entry a struct construction instead of an argv round-trip.
fn installFlagsFromOpts(opts: InstallAllOpts) args_mod.InstallFlags {
    return .{ .force_cask = opts.cask, .isolate_deps = opts.isolate_deps };
}

/// Internal options that don't have an argv form. Kept private so the
/// non-argv flags (currently just lock ownership) stay an in-process
/// contract instead of leaking into the user-visible flag surface.
const ExecuteOpts = struct {
    skip_lock: bool = false,
    /// Where per-keg human output goes. Terminal for the argv path; the
    /// bundle runner threads a silent sink in via `installAll`.
    sink: OutputSink = sink_mod.terminal,
    /// See `InstallAllOpts.dep_tap`. Never set on the argv path: a name the
    /// user typed is theirs to qualify.
    dep_tap: ?[]const u8 = null,
    /// See `InstallAllOpts.recommended`. Empty on the argv path: a package the
    /// user asked for by name is never skipped on their behalf.
    recommended: []const []const u8 = &.{},
    /// See `InstallAllOpts.show_caveats`. On here, off there: the argv path
    /// names the packages itself.
    show_caveats: bool = true,
};

/// A recommended dep malt cannot build is a warning, not a failure - refusing
/// would make the parent uninstallable over a dependency it works without.
/// Scoped to the source-build refusal: every other error still fails.
fn skippableRecommended(recommended: []const []const u8, pkg_name: []const u8, e: anyerror) bool {
    if (e != InstallError.BuildFromSourceUnsupported) return false;
    for (recommended) |name| {
        if (std.mem.eql(u8, name, pkg_name)) return true;
    }
    return false;
}

/// `allocator` must be an arena (see `installAll`).
pub fn execute(ctx: *const AppCtx, allocator: std.mem.Allocator, args: []const []const u8) !void {
    return executeWithOpts(ctx, allocator, args, .{});
}

/// Map a leaf refusal to its verbatim, caller-owned sink line + return code.
/// The rules live in `install/args.zig`; the words live here (the
/// `checkPrefixSane` precedent). Shared so the argv path and the struct-first
/// path emit byte-identical refusals. Always returns an error.
fn reportInstallRefusal(sink: OutputSink, refusal: args_mod.Refusal) anyerror {
    switch (refusal.err) {
        .local_requires_path => sink.err("--local requires a path to a .rb file", .{}),
        .local_with_cask => sink.err("--local cannot be combined with --cask (a .rb file is never a cask)", .{}),
        .local_with_formula => sink.err("--local already selects formula mode; drop --formula", .{}),
        .local_with_system_ruby => sink.err("--local does not run post_install; --use-system-ruby has no effect and is refused", .{}),
        .download_only_with_only_deps => sink.err("--download-only cannot be combined with --only-deps", .{}),
        .no_packages => sink.err("No package names specified", .{}),
        .self_install => sink.err("Refusing to install malt itself ('{s}'). Use 'mt version update' to upgrade.", .{refusal.arg}),
        .ambiguous_system_ruby_scope => sink.err(
            "--use-system-ruby needs a scope when multiple packages are installed; use --use-system-ruby={s}[,<name>...]",
            .{refusal.arg},
        ),
        .unknown_flag => sink.err("Unknown flag: {s}", .{refusal.arg}),
        .empty_name => sink.err("Empty package name", .{}),
    }
    return switch (refusal.err) {
        .no_packages => InstallError.NoPackages,
        .ambiguous_system_ruby_scope => InstallError.AmbiguousSystemRubyScope,
        // `error.Aborted` per the main.zig contract — avoids a raw stack trace.
        .local_requires_path,
        .local_with_cask,
        .local_with_formula,
        .local_with_system_ruby,
        .download_only_with_only_deps,
        .self_install,
        .unknown_flag,
        .empty_name,
        => error.Aborted,
    };
}

fn executeWithOpts(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    exec_opts: ExecuteOpts,
) !void {
    if (help.showIfRequested(ctx, args, "install")) return;

    // Single emission seam for this run; default forwards to `ui/output`.
    const sink = exec_opts.sink;

    // Parse + validate argv in the leaf: the rules live there, the words
    // stay caller-owned (the `checkPrefixSane` precedent). Each refusal maps
    // to its verbatim sink line + return code below. A scoped arena backs the
    // parsed package/scope slices; it stays alive across `runInstall` and is
    // reclaimed here even when the caller's allocator isn't itself an arena.
    var parse_arena = std.heap.ArenaAllocator.init(allocator);
    defer parse_arena.deinit();
    const parsed = switch (try args_mod.parse(parse_arena.allocator(), args)) {
        .ok => |p| p,
        .invalid => |v| return reportInstallRefusal(sink, v),
    };

    // Global side effects the UI-agnostic leaf can't apply: `--quiet` / `--json`
    // are surfaced by `parse` and applied once here.
    if (parsed.quiet) output.setQuiet(true);
    if (parsed.json) output.setMode(.json);

    var run_ctx = ctx.*;
    run_ctx.allow_unpinned = parsed.flags.allow_unpinned;
    return runInstall(&run_ctx, allocator, parsed.packages, parsed.flags, exec_opts);
}

/// Struct-first install core shared by the argv path (`executeWithOpts`)
/// and the bundle path (`installAll`). Both hand it resolved packages +
/// typed flags; the only remaining orchestrator-owned flag fold is the
/// global `--dry-run` (consumed by main.zig), OR-ed in here.
fn runInstall(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    packages: []const []const u8,
    flags_in: args_mod.InstallFlags,
    exec_opts: ExecuteOpts,
) !void {
    const sink = exec_opts.sink;

    // Install-contract guard shared with the argv path (which ran it inside
    // `parse`). On the struct-first path it is the only place a self-install
    // or an empty list is refused, keeping both entry points symmetric.
    if (args_mod.checkInstallable(packages)) |refusal| return reportInstallRefusal(sink, refusal);

    // Resolve the dual-source dry-run once, for both entry points: the
    // per-command `--dry-run` flag OR the global `--dry-run` main.zig consumed.
    var flags = flags_in;
    flags.dry_run = flags.dry_run or output.isDryRun();

    // Initialize infrastructure
    const prefix = atomic.maltPrefixOrAbort();

    // Absurdly long prefixes overflow install_name_tool's load-command slots.
    checkPrefixSane(prefix) catch |err| switch (err) {
        error.PrefixAbsurd => {
            sink.err(
                "MALT_PREFIX '{s}' is {d} bytes, beyond the {d}-byte sanity cap.",
                .{ prefix, prefix.len, max_prefix_sane_len },
            );
            sink.err("Set MALT_PREFIX to a reasonable path and retry.", .{});
            return InstallError.PrefixAbsurd;
        },
    };

    // Idempotent fast path — skip DB / lock / HTTP setup when every named
    // arg is already installed. Flags that change semantics
    // (--force / --local / --dry-run / --only-deps) route to the regular
    // flow, as do `.rb`-path args: a local formula can change on disk with
    // no version bump, so it must be re-read. All-or-nothing on multi-arg
    // keeps the gate state-free.
    const fastpath_eligible = flags.fastpathEligible();
    if (fastpath_eligible) fast: {
        for (packages) |pkg| {
            if (isLocalFormulaPath(pkg)) break :fast;
            if (!alreadyInstalled(ctx, prefix, pkg, flags)) break :fast;
        }
        // Promotion target — a named pkg currently recorded as a
        // dependency — needs `install_reason` cleared and, if isolated,
        // bin/sbin symlinks materialised. That work opens the DB and the
        // lock, so it lives in the slow path; here we just gate the
        // early return.
        if (anyNamedNeedsPromotion(ctx, prefix, packages)) break :fast;
        for (packages) |pkg| {
            sink.info("{s} is already installed", .{pkg});
            // Fast-path skips the protocol; positive signal so consumers
            // can tell idempotent success from "command never ran".
            output.emitNdjsonEvent(.already_installed, pkg, null);
        }
        return;
    }

    // Ensure required directories exist (Step 0); a preview makes none.
    if (!flags.dry_run) ensureDirs(ctx, prefix) catch return error.Aborted;

    // Acquire lock (Step 1) — skipped when the caller already owns it.
    // Taken before the open, so a preview never copies what a concurrent
    // run is mid-way through changing.
    // BSD `flock` is per-fd, so a re-entry from the same process (e.g.
    // upgrade -> installAll for missing transitive deps) would
    // EAGAIN-loop against its own hold and time out as fake contention.
    var lk: ?lock_mod.LockFile = null;
    if (!exec_opts.skip_lock) {
        var lock_path_buf: [512]u8 = undefined;
        const lock_path = std.mem.print(&lock_path_buf, "{s}/db/malt.lock", .{prefix}) catch
            return InstallError.LockError;
        lk = lock_mod.LockFile.acquire(ctx.io, lock_path, 30000) catch |e| switch (e) {
            // A real run made db/ above; only a preview of a fresh prefix
            // lacks it, and there is nothing there to serialise against.
            error.DirMissing => if (flags.dry_run) null else return InstallError.LockError,
            // Emit via the sink so bundle mode stays quiet, with the same
            // per-error diagnostic the other commands surface.
            else => {
                var msg_buf: [512]u8 = undefined;
                sink.err("{s}", .{lock_report.acquireFailureMessage(&msg_buf, e, prefix)});
                return InstallError.LockError;
            },
        };
        // Keyed like install_complete below, so the pair never opens alone.
        if (lk != null) output.emitNdjsonEvent(.lock_acquired, "", null);
    }
    defer if (lk) |*l| l.release(ctx.io);
    // LIFO: install_complete must precede release in the deferred chain,
    // and the outer holder owns the matching pair when we skipped here.
    defer if (lk != null and output.isNdjson()) output.emitNdjsonEvent(.install_complete, "", null);

    // Open database
    var db_path_buf: [512]u8 = undefined;
    const db_path = std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0) catch
        return InstallError.DatabaseError;
    var db = schema_report.openPreviewableCreating(ctx.io, db_path, flags.dry_run) catch {
        sink.err("Failed to open database at {s}", .{db_path});
        return InstallError.DatabaseError;
    };
    defer db.close();

    // Initialize schema
    schema.initSchema(&db) catch |e| {
        var msg_buf: [512]u8 = undefined;
        sink.err("{s}", .{schema_report.initFailureMessage(&msg_buf, e, schema.currentVersion(&db) catch 0, prefix)});
        return InstallError.DatabaseError;
    };

    // Main-thread HTTP client; workers borrow from `http_pool` instead.
    var http = client_mod.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    http.offline = ctx.offline;

    // 4-slot worker pool — same budget as the materialize pool; enough to
    // saturate cold installs while reusing TLS contexts.
    var http_pool = pool_mod.HttpClientPool.init(ctx.io, ctx.environ, allocator, 4) catch {
        sink.err("Failed to initialise HTTP client pool", .{});
        return InstallError.DownloadFailed;
    };
    defer http_pool.deinit();
    http_pool.setOfflineAll(ctx.offline);

    // Same resolution as `mt update`: with MALT_CACHE set, a bare
    // `{prefix}/cache` is a second metadata cache that update never wipes.
    const cache_dir = atomic.maltCacheDir(allocator) catch {
        sink.err("Failed to resolve cache directory", .{});
        return InstallError.DownloadFailed;
    };
    defer allocator.free(cache_dir);
    var api = api_mod.BrewApi.init(ctx.io, allocator, &http, cache_dir);
    api.base_url = ctx.mirrors.api_base;
    api.offline = ctx.offline;

    // Set up GHCR client
    var ghcr = ghcr_mod.GhcrClient.init(ctx.io, allocator, &http);
    ghcr.base_url = ctx.mirrors.bottle_base;
    defer ghcr.deinit();

    // Set up store + linker
    var store = store_mod.Store.init(ctx.io, allocator, &db, prefix);
    var linker = linker_mod.Linker.init(ctx.io, allocator, &db, prefix);

    // Promote any named pkg currently recorded as a dependency.
    // Done before resolution so the subsequent flow sees the post-
    // promotion state ("direct + present") and `collectFormulaJobs`
    // correctly short-circuits without re-downloading the keg.
    if (flags.promotesNamed()) for (packages) |pkg_name| {
        switch (promoteNamedDepIfAny(&db, &linker, pkg_name)) {
            .none => {},
            .relinked => sink.success("{s} promoted to direct: bin/sbin links restored", .{pkg_name}),
            .marked => sink.success("{s} promoted to direct", .{pkg_name}),
        }
    };

    // One parsed-formula cache for the whole run; single free site.
    var formula_cache = deps_mod.FormulaCache.init(allocator);
    defer formula_cache.deinit();

    // ── Collect all download jobs across all packages ────────────────
    var all_jobs: std.ArrayList(DownloadJob) = .empty;
    defer all_jobs.deinit(allocator);

    // Shared across resolution + link so a dispatch-time miss
    // surfaces the same PartialFailure the bottle phase already does.
    var failed_count: usize = 0;
    // One dead forge costs one retry budget for all the hints of a run.
    var tripped: tap_mod.TrippedHosts = .{};

    // Check for Ctrl-C before resolution phase
    if (signals.isInterrupted()) {
        sink.warn("Interrupted before resolution.", .{});
        return;
    }

    for (packages) |pkg_name| {
        // Check for Ctrl-C between packages during resolution
        if (signals.isInterrupted()) {
            sink.warn("Interrupted during resolution.", .{});
            // Surface counted misses so a Ctrl-C after some packages
            // already failed dispatch still exits non-zero.
            if (failed_count > 0) return InstallError.PartialFailure;
            return;
        }

        // Path wins over tap-form when `.rb` is present — a typo like
        // `user/repo/foo.rb` hits local-file error, not a GitHub 404.
        if (flags.local_only or isLocalFormulaPath(pkg_name)) {
            installLocalFormula(ctx, allocator, pkg_name, &db, &linker, prefix, flags.dry_run, flags.force, sink) catch |e| {
                if (e == InstallError.UserInterrupted) {
                    if (failed_count > 0) return InstallError.PartialFailure;
                    return;
                }
                // Skip the generic summary when the inner error line already
                // told the user what went wrong.
                if (!localErrorIsAnnounced(e)) {
                    sink.err("Failed to install {s}: {s}", .{ pkg_name, @errorName(e) });
                }
                failed_count += 1;
            };
            continue;
        }

        // Handle tap formulas separately (they don't use GHCR)
        if (isTapFormula(pkg_name)) {
            // A tap may ship a formula and a cask under one name; the flags
            // pick a side instead of the formula-then-cask lookup.
            (if (flags.force_cask)
                installTapCask(ctx, allocator, pkg_name, &db, &linker, prefix, flags.dry_run, flags.force, flags.download_only, null, sink)
            else if (flags.force_formula)
                installTapFormulaOnly(ctx, allocator, pkg_name, &db, &linker, prefix, flags.dry_run, flags.force, flags.download_only, sink)
            else
                installTapFormula(ctx, allocator, pkg_name, &db, &linker, prefix, flags.dry_run, flags.force, flags.download_only, sink)) catch |e| {
                // The user stopped the install, and it said so. Return as the
                // loop-top check does: the --force prune after the loop
                // would delete the keg of a queued formula.
                if (e == InstallError.UserInterrupted) {
                    if (failed_count > 0) return InstallError.PartialFailure;
                    return;
                }
                // A source-build refusal already printed an actionable line
                // plus the `brew install` hint, so don't bury it under a
                // generic summary that just repeats the error enum name.
                // (installTapFormula's error set is wider than InstallError,
                // so this checks the one value rather than localErrorIsAnnounced.)
                if (skippableRecommended(exec_opts.recommended, pkg_name, e)) {
                    sink.warn("{s} is recommended, not required — continuing without it.", .{pkg_name});
                } else {
                    // These refusals already printed their own line.
                    if (e != InstallError.BuildFromSourceUnsupported and e != InstallError.UnpinnedChecksum and e != InstallError.LinkFailed) {
                        sink.err("Failed to install {s}: {s}", .{ pkg_name, @errorName(e) });
                    }
                    failed_count += 1;
                }
            };
            continue;
        }

        // Try formula
        if (!flags.force_cask) {
            const formula_json = api.fetchFormula(pkg_name) catch |fetch_err| {
                switch (classifyFormulaFetchMiss(fetch_err)) {
                    .out_of_memory => {
                        sink.err("Failed to install {s}: {s}", .{ pkg_name, @errorName(fetch_err) });
                        failed_count += 1;
                        continue;
                    },
                    // Offline misses route straight to a typed "snapshot
                    // didn't have it" line instead of falling through to a
                    // cask probe that would also miss with the same noise.
                    .offline => {
                        sink.err("offline mode: formula '{s}' not cached", .{pkg_name});
                        failed_count += 1;
                        continue;
                    },
                    .try_cask => {},
                }
                if (flags.force_formula) {
                    if (mapApiFetchError(fetch_err) != null) {
                        sink.err("Cannot reach Homebrew API for formula '{s}'", .{pkg_name});
                    } else {
                        sink.err("Formula '{s}' not found", .{pkg_name});
                    }
                    failed_count += 1;
                    if (fetch_err == error.NotFound)
                        hintRegisteredTaps(ctx, allocator, &db, &http, &tripped, pkg_name, flags, exec_opts);
                    continue;
                }
                // Try cask
                installCask(ctx, allocator, pkg_name, &db, &api, flags, sink) catch |e| {
                    if (e == InstallError.UserInterrupted) {
                        if (failed_count > 0) return InstallError.PartialFailure;
                        return;
                    }
                    // Last resort: a tap formula's sibling dep, which is
                    // unqualified in the `.rb` and lives in neither core nor
                    // the cask index.
                    sibling: {
                        var slug_buf: [256]u8 = undefined;
                        const slug = args_mod.tapSiblingSlug(&slug_buf, exec_opts.dep_tap orelse "", pkg_name) orelse
                            break :sibling;
                        installTapFormula(ctx, allocator, slug, &db, &linker, prefix, flags.dry_run, flags.force, flags.download_only, sink) catch |tap_err| {
                            if (tap_err == InstallError.UserInterrupted) {
                                if (failed_count > 0) return InstallError.PartialFailure;
                                return;
                            }
                            if (skippableRecommended(exec_opts.recommended, pkg_name, tap_err)) {
                                sink.warn("{s} is recommended, not required — continuing without it.", .{pkg_name});
                                continue;
                            }
                            // The sibling is where it was actually found, so its
                            // error is the useful one; the cask miss above is
                            // just how we got here.
                            if (tap_err != InstallError.BuildFromSourceUnsupported and tap_err != InstallError.LinkFailed) {
                                sink.err("Failed to install {s}: {s}", .{ slug, @errorName(tap_err) });
                            }
                            failed_count += 1;
                            continue;
                        };
                        continue;
                    }
                    if (e == api_mod.ApiError.OfflineRequired) {
                        sink.err("offline mode: '{s}' not cached as formula or cask", .{pkg_name});
                    } else {
                        sink.err("Failed to install {s}: {s}", .{ pkg_name, @errorName(e) });
                    }
                    failed_count += 1;
                    if (fetch_err == error.NotFound and e == InstallError.CaskNotFound and caskMissing(&api, pkg_name))
                        hintRegisteredTaps(ctx, allocator, &db, &http, &tripped, pkg_name, flags, exec_opts);
                };
                continue;
            };

            // Skip the cask read+parse when no cask is cached — single stat.
            if (!flags.force_formula and api.cachedExists(pkg_name, .cask)) {
                if (api.fetchCask(pkg_name)) |cask_json| {
                    allocator.free(cask_json);
                    sink.info("{s} exists as both a formula and a cask. Installing formula. Use --cask to install the cask instead.", .{pkg_name});
                } else |_| {}
            }

            // Collect jobs for this formula + its deps
            collectFormulaJobs(.{
                .io = ctx.io,
                .allocator = allocator,
                .api = &api,
                .http_pool = &http_pool,
                .db = &db,
                .store = &store,
                .cache = &formula_cache,
                .worker_backing = std.heap.smp_allocator,
                .sink = sink,
                .download_only = flags.download_only,
                .only_deps = flags.only_deps,
            }, pkg_name, formula_json, flags.force, &all_jobs) catch |e| {
                // The dependency line already named the cause.
                if (e != InstallError.DependencyFailed) {
                    sink.err("Failed to resolve {s}: {s}", .{ pkg_name, @errorName(e) });
                }
                failed_count += 1;
                continue;
            };
            output.emitNdjsonEvent(.resolved, pkg_name, null);
        } else {
            installCask(ctx, allocator, pkg_name, &db, &api, flags, sink) catch |e| {
                if (e == InstallError.UserInterrupted) {
                    if (failed_count > 0) return InstallError.PartialFailure;
                    return;
                }
                sink.err("Failed to install {s}: {s}", .{ pkg_name, @errorName(e) });
                failed_count += 1;
                if (e == InstallError.CaskNotFound and caskMissing(&api, pkg_name))
                    hintRegisteredTaps(ctx, allocator, &db, &http, &tripped, pkg_name, flags, exec_opts);
            };
        }
    }

    // top-level skipped; deps still recorded for GC. Surviving jobs keep
    // `is_dep=true`, so `linkAndRecord` writes `install_reason='dependency'`
    // and `mt purge --unused-deps` reclaims them once nothing direct retains them.
    if (flags.only_deps) dropTopLevelJobs(allocator, &all_jobs);

    if (all_jobs.items.len == 0) {
        // Resolution-only failures never reach the link loop's trailing
        // PartialFailure; surface it here so the exit code matches the
        // printed error. Clean empty runs (cask-only happy path) keep 0.
        if (failed_count > 0) return InstallError.PartialFailure;
        return;
    }

    if (flags.dry_run) {
        sink.info("Dry run: would install {d} package(s):", .{all_jobs.items.len});
        for (all_jobs.items) |job| {
            const tag: []const u8 = if (job.is_dep) " (dependency)" else "";
            sink.info("  {s} {s}{s}", .{ job.name, job.version_str, tag });
            // No transition outcome to report on a plan-only run.
            output.emitNdjsonEvent(.would_install, job.name, null);
        }
        // Mixed runs (one cached + one 404) print a partial plan; mirror
        // the empty-list gate so the exit code still reflects the miss.
        if (failed_count > 0) return InstallError.PartialFailure;
        return;
    }

    // ── Parallel download + materialize phase ────────────────────────
    // One bounded pool drives `installKegFromBottle` per keg, overlapping
    // download I/O with codesign CPU inside each worker rather than
    // staging them across two pools.

    // Compute max label width for aligned progress bars
    var max_name_len: u8 = 0;
    for (all_jobs.items) |job| {
        const len: u8 = @intCast(@min(job.name.len, 255));
        if (len > max_name_len) max_name_len = len;
    }
    for (all_jobs.items) |*job| {
        job.label_width = max_name_len;
    }

    var to_download: u32 = 0;
    for (all_jobs.items) |*job| {
        if (store.exists(job.sha256)) {
            job.store_sha256 = job.sha256;
            job.succeeded = true;
        } else {
            to_download += 1;
        }
    }

    // Results live across the pool join + the serial link phase below.
    const mats = allocator.alloc(MaterializeResult, all_jobs.items.len) catch
        return InstallError.CellarFailed;
    defer allocator.free(mats);
    for (mats) |*m| m.* = .{ .ok = false, .err = null };

    // `--download-only`: emit per-job `download_started` from the main
    // thread before the pool spawns so consumers see a deterministic
    // pre-fetch line. Paired with `download_complete` after the join.
    if (flags.download_only and output.isNdjson()) {
        for (all_jobs.items) |job| {
            output.emitNdjsonEvent(.download_started, job.name, null);
        }
    }

    // `--force` pre-materialize: clonefile refuses to overwrite a populated
    // keg dir, so wipe the resolved-version dir up front. Destructive DB +
    // symlink cleanup is deferred to the serial link phase so a materialize
    // crash leaves the user's prior keg + row intact for the revision-bump
    // case. Pin survives because `recordKeg` inherits via COALESCE-MAX on
    // `pinned` by name.
    if (flags.pruneForReinstall()) {
        for (all_jobs.items) |job| {
            pruneCellarForReinstall(ctx, prefix, job.name, job.version_str);
        }
    }

    {
        if (to_download > 0) {
            if (to_download == 1) {
                sink.info("Downloading 1 bottle...", .{});
            } else {
                sink.info("Downloading {d} bottles...", .{to_download});
            }

            // Fold every repo into one multi-scope `/token` round-trip; workers
            // hit the cache instead of racing. Bookkeeping OOM must propagate —
            // only the token fetch itself is best-effort.
            var repo_set: std.StringHashMapUnmanaged(void) = .empty;
            defer repo_set.deinit(allocator);
            for (all_jobs.items) |*job| {
                if (job.succeeded) continue;
                const ref = parseGhcrUrl(job.bottle_url) orelse continue;
                try repo_set.put(allocator, ref.repo, {});
            }
            if (repo_set.count() > 0) {
                var repos: std.ArrayList([]const u8) = .empty;
                defer repos.deinit(allocator);
                try repos.ensureTotalCapacity(allocator, repo_set.count());
                var it = repo_set.keyIterator();
                while (it.next()) |k| try repos.append(allocator, k.*);
                const pre_http = http_pool.acquire();
                defer http_pool.release(pre_http);
                // Best-effort cache warm — any failure (OOM or network) is
                // absorbed so workers fall back to per-repo fetchToken calls.
                ghcr.prefetchTokens(pre_http, repos.items) catch {};
            }
        }

        // Multi-progress + bars only exist when at least one job downloads.
        // Warm-only installs skip terminal setup entirely; their pool
        // workers materialise without a progress callback. A non-terminal
        // sink (bundle) skips bars too — the global progress mode is
        // set-once and can't be quieted mid-run.
        var multi: ?progress_mod.MultiProgress = if (sink.show_progress and to_download > 0)
            progress_mod.MultiProgress.init(assignDownloadLineIndices(all_jobs.items))
        else
            null;
        // Anchor the DECSET pair to scope exit so an early return between
        // here and the worker join doesn't leave the terminal in DECRESET.
        defer if (multi) |*m| m.finish();

        var bars: []progress_mod.ProgressBar = &.{};
        defer if (bars.len > 0) allocator.free(bars);

        if (multi) |*m| {
            if (allocator.alloc(progress_mod.ProgressBar, m.total_lines)) |s| {
                bars = s;
            } else |_| {}
            var bar_idx: usize = 0;
            for (all_jobs.items) |*job| {
                if (job.succeeded) continue;
                job.multi = m;
                if (bar_idx < bars.len) {
                    bars[bar_idx] = progress_mod.ProgressBar.init(job.name, 0);
                    bars[bar_idx].label_width = max_name_len;
                    bars[bar_idx].line_index = job.line_index;
                    bars[bar_idx].multi = m;
                    job.bar = &bars[bar_idx];
                    // Draw the initial frame now so this line is not blank
                    // while the worker is waiting to be scheduled.
                    bars[bar_idx].update(0);
                    bar_idx += 1;
                }
            }
            // Hand the group its bars so the first worker to observe a resize
            // repaints every row at the new width. `bars` may be shorter than
            // the slice if alloc partially failed; pass the populated prefix.
            m.bars = bars[0..bar_idx];
        }

        // 4-worker cap — overlap download I/O with codesign CPU inside each
        // worker. Unbounded spawn regressed warm ffmpeg via page-cache +
        // codesign contention.
        const max_workers: usize = 4;
        const worker_count = @min(max_workers, all_jobs.items.len);

        var pool_ctx: InstallPool = .{
            .ctx = ctx,
            .next_idx = std.atomic.Value(usize).init(0),
            .jobs = all_jobs.items,
            .prefix = prefix,
            .ghcr = &ghcr,
            .http_pool = &http_pool,
            .store = &store,
            .cache = &formula_cache,
            .results = mats,
            .worker_backing = std.heap.smp_allocator,
            .download_only = flags.download_only,
            .sink = sink,
        };

        const pool_threads = allocator.alloc(std.Thread, worker_count) catch
            return InstallError.CellarFailed;
        defer allocator.free(pool_threads);

        var spawned: usize = 0;
        for (0..worker_count) |_| {
            if (std.Thread.spawn(.{}, installPoolWorker, .{&pool_ctx})) |t| {
                pool_threads[spawned] = t;
                spawned += 1;
            } else |_| {
                // Fall back to inline execution if spawn fails. The pool
                // loop will pick up remaining jobs on this thread.
                installPoolWorker(&pool_ctx);
            }
        }
        for (pool_threads[0..spawned]) |t| t.join();
    }

    // Emit from the main thread so ndjson order is deterministic
    // regardless of worker interleaving. Cross-keg invariant: every
    // succeeded job's `downloaded/extracted/stored` triple lands
    // before any `materialized` event — `.materialized` fires from
    // the serial link phase below so it stays interleaved with the
    // per-keg `linked/recorded` pair the consumers already expect.
    if (output.isNdjson()) {
        for (all_jobs.items) |job| {
            if (!job.succeeded) continue;
            output.emitNdjsonEvent(.downloaded, job.name, "ok");
            output.emitNdjsonEvent(.extracted, job.name, "ok");
            output.emitNdjsonEvent(.stored, job.name, "ok");
        }
    }

    // --download-only stops here. Skip the serial link phase and surface
    // each warmed bottle's `<prefix>/store/<sha>` path so a follow-up
    // real install can consume the bytes.
    if (flags.download_only) {
        // This branch returns before the shared interrupt check below, so it
        // owns its own: without it a Ctrl-C reads as a wall of download
        // failures. Polled once - the flag drives every job in the loop.
        const interrupted = signals.isInterrupted();
        if (interrupted) sink.warn("Interrupted. Cleaning up...", .{});
        for (all_jobs.items) |job| {
            if (!job.succeeded) {
                output.emitNdjsonEvent(.download_complete, job.name, "failed");
                // A cancelled job is not a download failure; the interruption
                // is already reported once, above.
                if (!interrupted) sink.err("Download failed for {s}", .{job.name});
                failed_count += 1;
                continue;
            }
            output.emitNdjsonEvent(.download_complete, job.name, "ok");
            sink.success("{s} {s} downloaded to {s}/store/{s}", .{
                job.name,
                job.version_str,
                prefix,
                job.store_sha256,
            });
        }
        // Symmetric with the link-phase trailer: surface a non-zero exit
        // when any bottle failed to download or any dispatch-time miss
        // was already counted upstream.
        if (failed_count > 0) return InstallError.PartialFailure;
        return;
    }

    // Check for Ctrl-C between the pool and the serial link phase
    if (signals.isInterrupted()) {
        sink.warn("Interrupted. Cleaning up...", .{});
        // Pool already joined; pull its `!job.succeeded` results into
        // failed_count before bailing so the exit code reflects any
        // bottle that failed to download alongside earlier dispatch misses.
        for (all_jobs.items) |job| {
            if (!job.succeeded) failed_count += 1;
        }
        if (failed_count > 0) return InstallError.PartialFailure;
        return;
    }

    // ── Serial link + record phase ──────────────────────────────────
    // linker + SQLite writes cannot be parallelised. Post-install hooks are
    // deliberately NOT run here — see the deferred phase below. Wording is
    // asserted by scripts/regressions/post-install-steps-live-artefacts.sh.
    var failed_kegs = std.StringHashMap(void).init(allocator);
    defer failed_kegs.deinit();

    // Jobs that linked cleanly, in link order. Their post-install work runs
    // only once the whole transaction is linked — see the deferred phase.
    var linked_jobs: std.ArrayList(usize) = .empty;
    defer linked_jobs.deinit(allocator);

    for (all_jobs.items, 0..) |*job, i| {
        if (signals.isInterrupted()) {
            sink.warn("Interrupted. Stopping install.", .{});
            break;
        }

        // OOM on failed-keg bookkeeping must not be swallowed: the subsequent
        // findFailedDep check relies on this map, and a silent drop would
        // let dependents install on top of a broken graph.
        if (!job.succeeded) {
            sink.err("Download failed for {s}, skipping", .{job.name});
            try failed_kegs.put(job.name, {});
            failed_count += 1;
            continue;
        }

        if (!mats[i].ok) {
            const err = mats[i].err orelse cellar_mod.CellarError.CloneFailed;
            var msg_buf: [256]u8 = undefined;
            const msg = formatMaterializeFailure(&msg_buf, job.name, err);
            sink.err("{s}", .{msg});
            output.emitNdjsonEvent(.materialized, job.name, "failed");
            try failed_kegs.put(job.name, {});
            failed_count += 1;
            continue;
        }
        output.emitNdjsonEvent(.materialized, job.name, "ok");

        // Failed-dep → skip: installing on a broken graph yields a dyld-unresolvable
        // keg. Remove the already-materialised keg so orphans don't linger.
        if (findFailedDep(&formula_cache, &failed_kegs, job.name, job.formula_json)) |failed_dep| {
            sink.warn(
                "Skipping {s}: dependency {s} failed to install",
                .{ job.name, failed_dep },
            );
            // orphan keg cleanup; user already sees the skip warning above.
            cellar_mod.remove(ctx.io, prefix, job.name, job.version_str) catch {};
            try failed_kegs.put(job.name, {});
            failed_count += 1;
            continue;
        }

        // `--force` pre-link: clear every same-name prior install's
        // symlinks so `linker.checkConflicts` sees a clean state in
        // `linkAndRecord` below. Rows + dependencies + dirs stay so
        // `recordKeg`'s COALESCE-MAX subquery can still inherit the
        // user pin from the prior row.
        if (flags.force) {
            unlinkSameVersionKegLinks(&linker, &db, job.name, mats[i].kegPath());
            unlinkStaleKegLinks(&db, &linker, job.name, mats[i].kegPath());
        }

        linkAndRecord(ctx.io, ctx.environ, allocator, job, mats[i].kegPath(), &db, &linker, prefix, &formula_cache, flags, sink) catch {
            // The underlying error was already logged with a tag by
            // linkAndRecord — just record that this job failed so its
            // dependents in the rest of the loop get skipped above.
            try failed_kegs.put(job.name, {});
            failed_count += 1;
            continue;
        };

        // Claim the store bytes for the keg row just written.
        store.claim(job.store_sha256) catch |e| {
            sink.warn("store claim failed for {s}: {s}", .{ job.name, @errorName(e) });
        };

        // `--force` post-link: now that `recordKeg` has inserted the
        // new row (and inherited any pin via COALESCE-MAX), it is
        // safe to drop the prior other-version rows + their dirs.
        // Disk safety net catches any cellar dir without a row.
        if (flags.force) {
            dropStaleKegRows(ctx, allocator, &db, job.name, mats[i].kegPath());
            pruneOtherCellarVersionsForReinstall(ctx, allocator, prefix, job.name, job.version_str);
        }

        // Post-install work is deferred, not run here: a hook may execute a
        // binary out of its own keg, and that binary links against its
        // dependencies through `<prefix>/opt/...`. Dependency resolution walks
        // the graph breadth-first, which is not a topological order, so a
        // dependency can still be unlinked at this point and dyld kills the
        // child.
        linked_jobs.append(allocator, i) catch {
            // Deliberately not `failed_kegs`: the keg is linked, recorded and
            // usable, so dependents must not be skipped. Only its follow-up
            // work is lost, and the exit code says so.
            sink.err("Out of memory scheduling post_install for {s}", .{job.name});
            failed_count += 1;
        };
    }

    // ── Deferred post-install phase ─────────────────────────────────
    // Safe here for the reason given at `linked_jobs` above: everything the
    // transaction installs is linked. Wording is asserted by
    // scripts/regressions/post-install-steps-live-artefacts.sh.
    //
    // Deliberately not gated on the interrupt flag. `signals.isInterrupted()`
    // latches for the rest of the process, so checking it here would abandon
    // the hooks of every keg linked *before* the Ctrl-C too — and a keg that is
    // linked and recorded but never provisioned is not something a later
    // `mt install` retries, since that takes the already-installed path.
    for (linked_jobs.items) |idx| {
        const job = all_jobs.items[idx];
        if (job.wants_post_install) {
            drive(ctx, allocator, job.name, job.version_str, job.formula_json, prefix, flags.system_ruby, &formula_cache, sink);
        }
        // ca-certificates' macOS post_install can't run natively, so the
        // shipped Mozilla bundle is linked into etc/<name>/cert.pem here.
        // After the keg's own hook, never before: the helper stands down when a
        // bundle is already present, so running it first would shadow one the
        // hook meant to write.
        post_install_mod.provisionShippedCaBundle(ctx.io, prefix, job.name);
    }

    // Last, so the notes are not buried under hook output.
    printLinkedCaveats(allocator, prefix, all_jobs.items, linked_jobs.items, &formula_cache, exec_opts.show_caveats, sink);

    if (failed_count > 0) {
        const pkg_word: []const u8 = if (failed_count == 1) "package" else "packages";
        sink.err(
            "{d} {s} failed to install. See errors above.",
            .{ failed_count, pkg_word },
        );
        return InstallError.PartialFailure;
    }
}

/// One report for every install path, so the wording cannot drift.
pub fn reportConflicts(sink: OutputSink, conflicts: []const linker_mod.Conflict, name: []const u8, force: bool) void {
    sink.err("{s}: {d} symlink conflict(s) detected:", .{ name, conflicts.len });
    for (conflicts) |conflict| {
        sink.err("  {s} already linked by {s}", .{ conflict.link_path, conflict.existing_keg });
    }
    sink.err("{s}", .{conflictHint(conflicts, name, force)});
}

/// `--force` only sweeps links a keg of the same name left behind; another
/// package's links need an uninstall, and a stray file or directory in the
/// slot has to be removed by hand.
fn conflictHint(conflicts: []const linker_mod.Conflict, name: []const u8, force: bool) []const u8 {
    var other_keg = false;
    for (conflicts) |c| {
        if (!c.owned_by_keg) return "Remove the conflicting file or directory first.";
        if (!kegOwnedBy(c.existing_keg, name)) other_keg = true;
    }
    return if (other_keg or force) "Uninstall the conflicting package first." else "Use --force to overwrite.";
}

/// `existing_keg` is `Cellar/<name>/<ver>`; match the name segment only.
pub fn kegOwnedBy(existing_keg: []const u8, name: []const u8) bool {
    const marker = "Cellar/";
    if (!std.mem.startsWith(u8, existing_keg, marker)) return false;
    const rest = existing_keg[marker.len..];
    return rest.len > name.len and rest[name.len] == '/' and std.mem.startsWith(u8, rest, name);
}

test "conflictHint names the one action that actually clears the slot" {
    const same: linker_mod.Conflict = .{ .link_path = "/p/bin/a", .existing_keg = "Cellar/a/1.0" };
    const other: linker_mod.Conflict = .{ .link_path = "/p/bin/b", .existing_keg = "Cellar/ab/2.0" };
    const file: linker_mod.Conflict = .{ .link_path = "/p/bin/c", .existing_keg = "existing file", .owned_by_keg = false };
    try std.testing.expectEqualStrings("Use --force to overwrite.", conflictHint(&.{same}, "a", false));
    try std.testing.expectEqualStrings("Uninstall the conflicting package first.", conflictHint(&.{other}, "a", false));
    try std.testing.expectEqualStrings("Uninstall the conflicting package first.", conflictHint(&.{ same, other }, "a", false));
    try std.testing.expectEqualStrings("Remove the conflicting file or directory first.", conflictHint(&.{ same, other, file }, "a", false));
    // A forced run already tried to overwrite, so that hint would mislead.
    try std.testing.expectEqualStrings("Uninstall the conflicting package first.", conflictHint(&.{same}, "a", true));
    // Name compare is whole-segment: `a` must not claim `ab`'s keg.
    try std.testing.expect(!kegOwnedBy("Cellar/ab/2.0", "a"));
    try std.testing.expect(kegOwnedBy("Cellar/a/1.0", "a"));
}

/// Homebrew `link_overwrite?`: exact path, directory prefix, or a glob where
/// `*` spans `/`. `rel` is relative to the prefix.
fn matchesLinkOverwrite(patterns: []const []const u8, rel: []const u8) bool {
    for (patterns) |pat| {
        if (pat.len == 0) continue;
        if (std.mem.eql(u8, pat, rel)) return true;
        if (rel.len > pat.len and rel[pat.len] == '/' and std.mem.startsWith(u8, rel, pat)) return true;
        if (std.mem.findScalar(u8, pat, '*') != null and glob.match(pat, rel)) return true;
    }
    return false;
}

/// A slot may change hands only when another keg's own symlink holds it and
/// the formula lists it. A stray file, a foreign link or a clash higher up
/// the path stays the user's to clear.
fn mayTakeOver(c: linker_mod.Conflict, prefix: []const u8, name: []const u8, patterns: []const []const u8) bool {
    if (!c.owned_by_keg or c.structural) return false;
    if (!c.in_cellar or kegOwnedBy(c.existing_keg, name)) return false;
    if (c.link_path.len <= prefix.len + 1 or !std.mem.startsWith(u8, c.link_path, prefix) or c.link_path[prefix.len] != '/') return false;
    return matchesLinkOverwrite(patterns, c.link_path[prefix.len + 1 ..]);
}

/// A slot taken from another keg, as it stood before the link phase.
pub const TakenSlot = struct {
    link_path: []const u8,
    target: []const u8,
    /// Owner row, absent for a link malt never recorded.
    keg_id: ?i64,
};

/// Record the slots the link phase may replace. Caller frees with `freeTaken`.
pub fn snapshotTaken(
    io: std.Io,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    found: []const linker_mod.Conflict,
    prefix: []const u8,
    name: []const u8,
    patterns: []const []const u8,
) ![]TakenSlot {
    var out: std.ArrayList(TakenSlot) = .empty;
    errdefer {
        for (out.items) |t| {
            allocator.free(t.link_path);
            allocator.free(t.target);
        }
        out.deinit(allocator);
    }
    for (found) |c| {
        if (!mayTakeOver(c, prefix, name, patterns)) continue;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try std.Io.Dir.readLinkAbsolute(io, c.link_path, &buf);
        const keg_id = try slotOwner(db, c.link_path);
        const link_path = try allocator.dupe(u8, c.link_path);
        errdefer allocator.free(link_path);
        const target = try allocator.dupe(u8, buf[0..n]);
        errdefer allocator.free(target);
        try out.append(allocator, .{ .link_path = link_path, .target = target, .keg_id = keg_id });
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeTaken(allocator: std.mem.Allocator, taken: []const TakenSlot) void {
    for (taken) |t| {
        allocator.free(t.link_path);
        allocator.free(t.target);
    }
    allocator.free(taken);
}

/// Null only when no row exists; a DB failure must not read as "no row".
fn slotOwner(db: *sqlite.Database, link_path: []const u8) !?i64 {
    var stmt = try db.prepare("SELECT keg_id FROM links WHERE link_path = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, link_path);
    if (!try stmt.step()) return null;
    return stmt.columnInt(0);
}

/// Put back only the slots a failed link took. A slot someone else holds now
/// stays theirs, and an intact one is not touched.
fn restoreTaken(io: std.Io, db: *sqlite.Database, taken: []const TakenSlot, new_keg: []const u8) void {
    for (taken) |t| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const restorable = blk: {
            const n = std.Io.Dir.readLinkAbsolute(io, t.link_path, &buf) catch |err| break :blk err == error.FileNotFound;
            break :blk linker_mod.Linker.isUnderKeg(buf[0..n], new_keg);
        };
        if (!restorable) continue;
        std.Io.Dir.deleteFileAbsolute(io, t.link_path) catch {};
        // `unlink` prunes the directories it emptied.
        if (std.Io.Dir.path.dirname(t.link_path)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch continue;
        std.Io.Dir.symLinkAbsolute(io, t.target, t.link_path, .{}) catch continue;
        const id = t.keg_id orelse continue;
        var stmt = db.prepare("INSERT OR REPLACE INTO links (keg_id, link_path, target) VALUES (?1, ?2, ?3);") catch continue;
        defer stmt.finalize();
        stmt.bindInt(1, id) catch continue;
        stmt.bindText(2, t.link_path) catch continue;
        stmt.bindText(3, t.target) catch continue;
        _ = stmt.step() catch {};
    }
}

/// Conflicts the formula may not take over. Caller frees the slice.
fn blockingConflicts(
    allocator: std.mem.Allocator,
    conflicts: []const linker_mod.Conflict,
    prefix: []const u8,
    name: []const u8,
    patterns: []const []const u8,
) ![]linker_mod.Conflict {
    var out: std.ArrayList(linker_mod.Conflict) = .empty;
    errdefer out.deinit(allocator);
    for (conflicts) |c| {
        if (!mayTakeOver(c, prefix, name, patterns)) try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

test "matchesLinkOverwrite follows the Homebrew pattern rules" {
    const pats = [_][]const u8{ "bin/openssl", "include/openssl/*", "lib/libssl*", "share/man/man*/*ssl.gz", "lib/cmake" };
    try std.testing.expect(matchesLinkOverwrite(&pats, "bin/openssl"));
    try std.testing.expect(matchesLinkOverwrite(&pats, "include/openssl/ssl.h"));
    try std.testing.expect(matchesLinkOverwrite(&pats, "include/openssl/sub/x.h"));
    try std.testing.expect(matchesLinkOverwrite(&pats, "lib/libssl.3.dylib"));
    try std.testing.expect(matchesLinkOverwrite(&pats, "share/man/man1/openssl.gz"));
    try std.testing.expect(matchesLinkOverwrite(&pats, "lib/cmake/OpenSSL/OpenSSLConfig.cmake"));
    try std.testing.expect(!matchesLinkOverwrite(&pats, "lib/libcrypto.dylib"));
    try std.testing.expect(!matchesLinkOverwrite(&pats, "bin/openssl2"));
    try std.testing.expect(!matchesLinkOverwrite(&pats, "lib/cmakefoo"));
    try std.testing.expect(!matchesLinkOverwrite(&pats, "include/openssl"));
    try std.testing.expect(!matchesLinkOverwrite(&.{}, "bin/openssl"));
}

test "matchesLinkOverwrite globs backtrack, span `/` and anchor both ends" {
    try std.testing.expect(matchesLinkOverwrite(&.{"a*b*c"}, "aXbYbZc"));
    try std.testing.expect(matchesLinkOverwrite(&.{"lib/libssl*"}, "lib/libssl"));
    try std.testing.expect(matchesLinkOverwrite(&.{"*ssl.gz"}, "man/man1/openssl.gz"));
    try std.testing.expect(!matchesLinkOverwrite(&.{"a*b"}, "abX"));
    try std.testing.expect(!matchesLinkOverwrite(&.{"Xa*"}, "a"));
    try std.testing.expect(!matchesLinkOverwrite(&.{"a*c"}, "a"));
}

test "matchesLinkOverwrite ignores an empty pattern" {
    try std.testing.expect(!matchesLinkOverwrite(&.{""}, "bin/openssl"));
    try std.testing.expect(!matchesLinkOverwrite(&.{""}, ""));
}

test "blockingConflicts lets a listed slot change hands and keeps the rest" {
    const a = std.testing.allocator;
    const pats = [_][]const u8{"lib/libfoo*"};
    const listed: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo.dylib", .existing_keg = "Cellar/old/1.0", .in_cellar = true };
    const unlisted: linker_mod.Conflict = .{ .link_path = "/p/bin/foo", .existing_keg = "Cellar/old/1.0", .in_cellar = true };
    const stray: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo.a", .existing_keg = "existing file", .owned_by_keg = false };
    const own: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo.1.dylib", .existing_keg = "Cellar/new/0.9", .in_cellar = true };

    const left = try blockingConflicts(a, &.{ listed, unlisted, stray, own }, "/p", "new", &pats);
    defer a.free(left);
    // A same-name leftover stays blocked: `--force` owns that case.
    try std.testing.expectEqual(@as(usize, 3), left.len);
    try std.testing.expectEqualStrings("/p/bin/foo", left[0].link_path);
    try std.testing.expectEqualStrings("/p/lib/libfoo.a", left[1].link_path);
    try std.testing.expectEqualStrings("/p/lib/libfoo.1.dylib", left[2].link_path);

    // Nothing listed: every conflict stays, as before.
    const all = try blockingConflicts(a, &.{ listed, unlisted }, "/p", "new", &.{});
    defer a.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
}

test "mayTakeOver refuses a foreign link and a clash higher up the path" {
    const pats = [_][]const u8{"lib/libfoo*"};
    const foreign: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo.dylib", .existing_keg = "Cellar/x/1", .in_cellar = false };
    const ancestor: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo", .existing_keg = "Cellar/old/1.0", .in_cellar = true, .structural = true };
    const plain: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo.dylib", .existing_keg = "Cellar/old/1.0", .in_cellar = true };
    try std.testing.expect(!mayTakeOver(foreign, "/p", "new", &pats));
    try std.testing.expect(!mayTakeOver(ancestor, "/p", "new", &pats));
    try std.testing.expect(mayTakeOver(plain, "/p", "new", &pats));
}

test "mayTakeOver refuses a conflict that never said it is inside the Cellar" {
    const unset: linker_mod.Conflict = .{ .link_path = "/p/lib/libfoo.dylib", .existing_keg = "Cellar/old/1.0" };
    try std.testing.expect(!mayTakeOver(unset, "/p", "new", &.{"lib/libfoo*"}));
}

test "blockingConflicts refuses a slot outside the prefix" {
    const a = std.testing.allocator;
    const c: linker_mod.Conflict = .{ .link_path = "/elsewhere/lib/libfoo.dylib", .existing_keg = "Cellar/old/1.0", .in_cellar = true };
    const left = try blockingConflicts(a, &.{c}, "/p", "new", &.{"lib/libfoo*"});
    defer a.free(left);
    try std.testing.expectEqual(@as(usize, 1), left.len);
}

/// Link + record a materialised keg. Must run serially: linker conflict
/// checks read live symlink state and SQLite is single-writer.
///
/// The keg's `bin_isolated` is `flags.isolatesDep(job.is_dep)` so direct
/// kegs always land in PATH even under `--isolate-deps` — the contract is
/// "isolate transitive deps, never the named package."
pub fn linkAndRecord(
    io: std.Io,
    environ: std.process.Environ,
    allocator: std.mem.Allocator,
    job: *DownloadJob,
    keg_path: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    cache: *deps_mod.FormulaCache,
    flags: args_mod.InstallFlags,
    sink: OutputSink,
) !void {
    const reason: []const u8 = if (job.is_dep) "dependency" else "direct";
    const bin_isolated = flags.isolatesDep(job.is_dep);

    // Cache hit on the warm path; miss only happens for jobs whose JSON
    // never reached collectFormulaJobs (none today).
    const formula = cache.get(job.name) orelse blk: {
        break :blk cache.getOrParse(job.name, job.formula_json) catch |err| {
            sink.err("Failed to parse formula for {s}: {s}", .{ job.name, @errorName(err) });
            cellar_mod.remove(io, prefix, job.name, job.version_str) catch {};
            return InstallError.CellarFailed;
        };
    };

    // Check for symlink conflicts before linking. The probe must mirror
    // the link policy — otherwise an isolated dep would trigger a
    // spurious bin/sbin conflict against a keg whose bins were never
    // linked in the first place.
    var taken: []const TakenSlot = &.{};
    defer if (taken.len > 0) freeTaken(allocator, taken);
    var found: []const linker_mod.Conflict = &.{};
    defer {
        for (found) |c| {
            allocator.free(c.link_path);
            allocator.free(c.existing_keg);
        }
        if (found.len > 0) allocator.free(found);
    }
    if (!job.keg_only) {
        found = linker.checkConflicts(keg_path, bin_isolated) catch &.{};
        // `linker.link` replaces the slots we let through.
        const conflicts = blockingConflicts(allocator, found, prefix, job.name, formula.link_overwrite) catch found;
        defer if (conflicts.ptr != found.ptr) allocator.free(conflicts);
        if (conflicts.len == 0) {
            // Without the snapshot a failed link could not give the slots back.
            taken = snapshotTaken(io, allocator, db, found, prefix, job.name, formula.link_overwrite) catch |err| {
                sink.err("{s}: cannot record the links it would take over: {s}", .{ job.name, @errorName(err) });
                dropUnrecordedKeg(io, db, prefix, job.name, job.version_str, keg_path);
                if (flags.force) relinkKegs(db, linker, job.name);
                return InstallError.LinkFailed;
            };
        }
        if (conflicts.len > 0) {
            reportConflicts(sink, conflicts, job.name, flags.force);
            cellar_mod.remove(io, prefix, job.name, job.version_str) catch {};
            return InstallError.LinkFailed;
        }
    }

    // Link + record
    if (!job.keg_only) {
        const keg_id = recordKeg(db, formula, job.store_sha256, keg_path, reason, bin_isolated, .{}) catch |err| {
            sink.err("Failed to record {s} in database: {s}", .{ job.name, @errorName(err) });
            dropUnrecordedKeg(io, db, prefix, job.name, job.version_str, keg_path);
            if (flags.force) relinkKegs(db, linker, job.name);
            return InstallError.RecordFailed;
        };

        linker.link(keg_path, job.name, keg_id, bin_isolated) catch |err| {
            sink.err("Failed to link {s}: {s}", .{ job.name, @errorName(err) });
            output.emitNdjsonEvent(.linked, job.name, "failed");
            // Rollback: unlink what was partially created + remove DB record + cellar.
            linker.unlink(keg_id) catch {};
            deleteKeg(db, keg_id);
            cellar_mod.remove(io, prefix, job.name, job.version_str) catch {};
            restoreTaken(io, db, taken, keg_path);
            return InstallError.LinkFailed;
        };
        // `recorded` after both succeed — link rollback undoes the keg
        // row, so an early emit would lie if `linked:failed` follows.
        output.emitNdjsonEvent(.linked, job.name, "ok");
        output.emitNdjsonEvent(.recorded, job.name, "ok");
        linker.linkOpt(job.name, job.version_str) catch |e| {
            sink.warn("opt link for {s} failed: {s} — dependents may fail to load at runtime", .{ job.name, @errorName(e) });
        };
    } else {
        _ = recordKeg(db, formula, job.store_sha256, keg_path, reason, bin_isolated, .{}) catch |err| {
            sink.err("Failed to record {s} in database: {s}", .{ job.name, @errorName(err) });
            // Keg-only kegs were never publicly linked: nothing to relink.
            dropUnrecordedKeg(io, db, prefix, job.name, job.version_str, keg_path);
            return InstallError.RecordFailed;
        };
        // keg-only has no public link phase to roll back.
        output.emitNdjsonEvent(.recorded, job.name, "ok");
        linker.linkOpt(job.name, job.version_str) catch |e| {
            sink.warn("opt link for {s} failed: {s} — dependents may fail to load at runtime", .{ job.name, @errorName(e) });
        };
    }
    service_mod.register(io, environ, allocator, db, formula, prefix, sink);
    // Annotate keg-only packages inline so the single line reads as success,
    // not as a "not linking" warning paired with a separate ✓.
    const keg_only_suffix: []const u8 = if (job.keg_only) " (keg-only — dependency only)" else "";
    sink.success("{s} {s} installed{s}", .{ job.name, job.version_str, keg_only_suffix });
}

fn printLinkedCaveats(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    jobs: []const DownloadJob,
    linked: []const usize,
    cache: *deps_mod.FormulaCache,
    show_caveats: bool,
    sink: OutputSink,
) void {
    for (linked) |idx| {
        const job = jobs[idx];
        const f = cache.getOrParse(job.name, job.formula_json) catch continue;
        if (caveatsToShow(show_caveats, job.is_dep, f)) |text| {
            printCaveats(allocator, prefix, job.name, text, sink);
        }
    }
}

/// The caveats to print for a job, or null. Homebrew prints them for what the
/// user asked for, never for dependencies pulled in alongside. They follow
/// `--quiet` like every other install line, and `info` does the same.
fn caveatsToShow(show_caveats: bool, is_dep: bool, f: *const formula_mod.Formula) ?[]const u8 {
    if (!show_caveats or is_dep) return null;
    return f.caveats;
}

/// One sink line per text line, so each gets the same indent and scrub.
pub fn printCaveats(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8, text: []const u8, sink: OutputSink) void {
    const expanded = formula_mod.expandCaveats(allocator, text, prefix) catch return;
    defer allocator.free(expanded);
    printExpandedCaveats(name, expanded, sink);
}

/// `$APPDIR` is the folder the bundle landed in; a pkg cask has none, so it
/// reads as the system folder.
pub fn printCaskCaveats(allocator: std.mem.Allocator, prefix: []const u8, c: *const cask_mod.Cask, app_path: []const u8, sink: OutputSink) void {
    const text = c.caveats orelse return;
    const app_dir = std.Io.Dir.path.dirname(app_path) orelse "/Applications";
    const expanded = cask_mod.expandCaveats(allocator, text, prefix, app_dir) catch return;
    defer allocator.free(expanded);
    printExpandedCaveats(c.token, expanded, sink);
}

const skipped_unnamed_wrapper_fmt = "skipped a command wrapper for {s} (malt cannot run this form yet)";
const skipped_wrapper_fmt = "skipped command wrapper {s} for {s} (malt cannot run this form yet)";

/// The cask installs without the command link, so tell the user.
pub fn warnSkippedWrappers(allocator: std.mem.Allocator, c: *const cask_mod.Cask, sink: OutputSink) void {
    const names = cask_mod.skippedCommandWrappers(allocator, c.parsed.value.object) catch return;
    defer allocator.free(names);
    for (names) |name| {
        if (name.len == 0) sink.warn(skipped_unnamed_wrapper_fmt, .{c.token}) else sink.warn(skipped_wrapper_fmt, .{ name, c.token });
    }
}

const skipped_license_fmt = "{s} comes with a license agreement that malt did not show; the vendor's terms still apply";

/// The install accepts nothing for the user, so tell them the license exists.
pub fn warnSkippedLicense(installer: *const cask_mod.CaskInstaller, token: []const u8, sink: OutputSink) void {
    if (installer.license_skipped) sink.warn(skipped_license_fmt, .{token});
}

/// A pkg stays installed when a link fails after `installer` ran.
pub fn warnIncompleteLinks(installer: *const cask_mod.CaskInstaller, token: []const u8, version: []const u8, sink: OutputSink) void {
    if (installer.links_incomplete) sink.warn("{s} {s} is installed, but malt could not link all of its commands", .{ token, version });
}

/// A pkg put back with no record of its choices must not look like the original install.
pub fn warnMissingPkgSpec(installer: *const cask_mod.CaskInstaller, token: []const u8, version: []const u8, sink: OutputSink) void {
    if (installer.pkg_spec_missing) sink.warn("{s} {s} has no record of its installer choices or commands, so installer used its defaults and malt linked no commands", .{ token, version });
}

/// An empty install has a cause the user can read; any other error keeps its name.
pub fn reportCaskInstallFailure(allocator: std.mem.Allocator, c: *const cask_mod.Cask, e: anyerror, sink: OutputSink) void {
    switch (e) {
        error.NothingToPlace => {
            sink.err("cask {s} has nothing malt can install", .{c.token});
            warnSkippedWrappers(allocator, c, sink);
        },
        error.UserInterrupted => sink.warn("Interrupted.", .{}),
        error.NoSpace => sink.err("Not enough disk space to install cask {s}", .{c.token}),
        else => sink.err("Failed to install cask {s}: {s}", .{ c.token, @errorName(e) }),
    }
}

/// The reason an install error shows to the user; upgrade and rollback have no cask to name.
pub fn installErrorText(e: anyerror) []const u8 {
    return switch (e) {
        error.NothingToPlace => "nothing malt can install",
        error.NoSpace => "not enough disk space",
        else => @errorName(e),
    };
}

pub fn printExpandedCaveats(name: []const u8, expanded: []const u8, sink: OutputSink) void {
    sink.info("Caveats for {s}:", .{name});
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, expanded, "\n"), '\n');
    while (lines.next()) |line| sink.info("{s}", .{line});
}

/// Did the API answer "no such cask"? `CaskNotFound` alone also covers a cask
/// that is there but does not install.
fn caskMissing(api: *api_mod.BrewApi, token: []const u8) bool {
    return !(api.exists(token, .cask) catch return false);
}

/// Name the registered taps that ship `name`. This is only a hint: nothing
/// installs from a tap the user did not name. A failed probe prints nothing.
/// A tap formula's dependency miss, or output nobody reads, probes no host.
fn hintRegisteredTaps(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    http: *client_mod.HttpClient,
    tripped: *tap_mod.TrippedHosts,
    name: []const u8,
    flags: args_mod.InstallFlags,
    exec_opts: ExecuteOpts,
) void {
    const sink = exec_opts.sink;
    if (exec_opts.dep_tap != null or !sink.showsInfo()) return;
    const subtrees: []const forge.RawKind = if (flags.force_cask)
        tap_mod.kegRbSubtrees(.cask)
    else if (flags.force_formula)
        &.{ .formula, .formula_lower, .formula_root }
    else
        tap_mod.keg_rb_subtrees;
    const flag = if (flags.force_cask) "--cask " else if (flags.force_formula) "--formula " else "";

    const taps = tap_mod.list(allocator, db) catch return;
    defer {
        for (taps) |t| {
            allocator.free(t.name);
            allocator.free(t.url);
            if (t.commit_sha) |sha| allocator.free(sha);
            allocator.free(t.host);
        }
        allocator.free(taps);
    }
    for (taps) |t| {
        if (signals.isInterrupted()) return;
        const sha = t.commit_sha orelse continue;
        const urls = tap_mod.resolveTapBaseUrls(allocator, db, t.name) catch continue;
        defer urls.deinit(allocator);
        const raw_base = ctx.tap_hint_raw_base orelse urls.raw_base;
        var found = tap_mod.fetchRawFile(http, ctx.environ, urls.forge, raw_base, sha, name, subtrees, tripped) catch continue;
        switch (found) {
            .found => |*resp| {
                // A captive portal answers 200 too.
                const is_recipe = rb_parse_mod.parseRubyFormula(resp.body) != null;
                resp.deinit();
                if (is_recipe) sink.info("Found in a registered tap: mt install {s}{s}/{s}", .{ flag, t.name, name });
            },
            .not_found => {},
        }
    }
}

/// Only a miss may fall through to the cask probe; OOM or an offline gap ends
/// the package, or it would be reported as some other kind of failure.
const FormulaFetchMiss = enum { out_of_memory, offline, try_cask };

fn classifyFormulaFetchMiss(e: api_mod.ApiError) FormulaFetchMiss {
    return switch (e) {
        error.OutOfMemory => .out_of_memory,
        error.OfflineRequired => .offline,
        error.ApiUnreachable,
        error.NotFound,
        error.InvalidResponse,
        error.InvalidName,
        error.CacheError,
        => .try_cask,
    };
}

/// Classify a Homebrew-API fetch failure. Network-layer failures map
/// to `NetworkError` so the user-facing summary names the real cause
/// instead of the path-specific "not found" fallback. `null` means
/// the caller picks its own fallback (formula vs. cask). Exhaustive
/// so a new `ApiError` tag fails compilation here.
fn mapApiFetchError(e: api_mod.ApiError) ?InstallError {
    return switch (e) {
        error.ApiUnreachable => InstallError.NetworkError,
        error.NotFound,
        error.InvalidResponse,
        error.InvalidName,
        error.CacheError,
        error.OfflineRequired,
        error.OutOfMemory,
        => null,
    };
}

/// Classify a failed artifact-URL resolution. A walk that never completed
/// says nothing about the cask's format, so `.unknown` stays reserved for a
/// URL malt actually resolved and could not classify. `null` means the failure
/// is not a verdict on the URL, and the caller reports it itself. Exhaustive so
/// a new tag fails compilation here instead of defaulting to "network is down".
fn mapHeadResolveError(e: client_mod.HeadResolveError) ?InstallError {
    return switch (e) {
        // Both mean the artifact would be fetched in the clear.
        error.InsecureUrlScheme, error.TlsDowngradeRefused => InstallError.InsecureArchiveUrl,
        error.OfflineRequired,
        error.RequestFailed,
        error.InvalidUrl,
        error.HttpRedirectLocationMissing,
        error.HttpRedirectLocationInvalid,
        error.HttpRedirectLocationOversize,
        error.TooManyHttpRedirects,
        error.HeadTimeout,
        => InstallError.NetworkError,
        // Local exhaustion, not the peer: retrying the network cannot help.
        error.WatchdogSpawnFailed => InstallError.LocalResourceExhausted,
        // One is malt running out of memory, the other the user stopping.
        error.OutOfMemory, error.Canceled => null,
    };
}

/// Redirect-walk fallback for extensionless cask URLs.
/// HEAD first; when that yields nothing malt can classify, once more with
/// GET, because some download endpoints only redirect a GET to the file.
/// Either walk's own error reaches the caller, which reports it before
/// classifying: a HEAD the origin never answers is reported, not retried
/// as a GET, so an origin that stalls both verbs costs at most two head
/// budgets under the lock. Shared with upgrade so both verbs classify alike.
pub fn resolveCaskArtifactViaWalk(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    url: []const u8,
) client_mod.HeadResolveError!cask_mod.ArtifactType {
    var http = client_mod.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    http.offline = ctx.offline;

    var head = try http.headResolved(url);
    defer head.deinit();
    const via_head = cask_mod.resolveArtifactType(allocator, head.final_url, head.content_disposition);
    if (via_head != .unknown) return via_head;

    var get = try http.getResolved(url);
    defer get.deinit();
    return cask_mod.resolveArtifactType(allocator, get.final_url, get.content_disposition);
}

/// Gate the system-wide `sudo installer -pkg … -target /` escalation a PKG
/// cask needs. Shared by every verb that can reach it — install, upgrade,
/// rollback — so the confirmation is identical everywhere. `sudo` reads the
/// password from the controlling terminal, so off a TTY the spawn stalls and
/// then fails with a captured, post-mortem error; refuse up front with an
/// actionable message instead. On a TTY, require an explicit confirmation
/// before touching the whole system. Emits via the global `output` sink (the
/// caller may print its own warn first). Returns true only when the escalation
/// may proceed; on refusal the reason is already reported.
pub fn confirmPkgSudo(token: []const u8) bool {
    if (!output.stdinIsInteractive()) {
        output.err("{s} is a PKG cask: it needs an interactive terminal for the sudo password. Re-run in a terminal.", .{token});
        return false;
    }
    if (!output.confirmTyped("y", "This runs `sudo installer -target /` and installs system-wide. Continue? [y/N] ")) {
        output.warn("Skipped {s}: PKG install not confirmed.", .{token});
        return false;
    }
    return true;
}

/// "Already installed" guard. An unreadable table refuses: read as a miss,
/// the install would fetch and place over whatever the row describes.
fn caskRecorded(db: *sqlite.Database, token: []const u8, sink: OutputSink) error{Aborted}!bool {
    return cask_mod.isInstalled(db, token) catch |e| {
        sink.err("Could not read the package database for cask {s}: {s}", .{ token, cask_mod.lookupDetail(e, db) });
        return error.Aborted;
    };
}

/// Install a cask (DMG, ZIP, or PKG). Under `flags.download_only`, the
/// flow stops after `<prefix>/cache/Cask/<file>` is sha-verified — no
/// `/Applications` writes, no DB inserts.
fn installCask(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    token: []const u8,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    flags: args_mod.InstallFlags,
    sink: OutputSink,
) !void {
    // Callers that legitimately bypass the fast path would otherwise fetch
    // just to discover there is nothing to do. The post-parse check below
    // stays for a cask that ever renames its token.
    if (!flags.download_only and try caskRecorded(db, token, sink)) {
        sink.info("{s} is already installed", .{token});
        return;
    }

    const cask_json = api.fetchCask(token) catch |e| {
        // Propagate the typed OfflineRequired so the outer dispatch
        // surfaces the snapshot-miss message instead of "not found".
        if (e == api_mod.ApiError.OfflineRequired) return e;
        if (mapApiFetchError(e)) |mapped| {
            sink.err("Cannot reach Homebrew API for cask '{s}'", .{token});
            return mapped;
        }
        sink.err("Cask '{s}' not found", .{token});
        return InstallError.CaskNotFound;
    };
    defer allocator.free(cask_json);

    var cask = cask_mod.parseCask(allocator, cask_json) catch {
        sink.err("Failed to parse cask JSON for '{s}'", .{token});
        return InstallError.CaskNotFound;
    };
    defer cask.deinit();

    // `--download-only` deliberately ignores `isInstalled` so a user can
    // refresh the cached artefact ahead of an `mt upgrade` even when an
    // older revision is on disk. The real install path keeps the
    // "already installed" short-circuit.
    if (!flags.download_only and try caskRecorded(db, cask.token, sink)) {
        sink.info("{s} is already installed", .{cask.token});
        return;
    }

    // Before the HEAD resolve and the download: the artifact would not run
    // here, so nothing about it is worth fetching.
    if (!cask.os_supported) {
        const req = cask.os_requirement.?;
        sink.err("{s} requires macOS {s} {s}", .{ cask.token, req.op, req.version() });
        return InstallError.CaskNotFound;
    }
    if (!cask.pkg_choices_valid) {
        sink.err("{s} declares installer choices malt cannot apply", .{cask.token});
        return InstallError.CaskNotFound;
    }

    var artifact_type = cask.artifactType();

    // Extensionless URLs (e.g. download APIs that 302 to the real file):
    // walk the redirects - HEAD, then GET - to discover the final URL and
    // Content-Disposition.
    if (artifact_type == .unknown) {
        artifact_type = resolveCaskArtifactViaWalk(ctx, allocator, cask.url) catch |e| {
            // Names the machine, not the network: the peer was never reached.
            if (e == error.WatchdogSpawnFailed) {
                sink.err(
                    "Ran out of local threads or file descriptors while resolving '{s}' — close other processes or retry with fewer workers.",
                    .{cask.token},
                );
                return InstallError.LocalResourceExhausted;
            }
            if (mapHeadResolveError(e)) |classified| {
                // Report the walk's own error — "NetworkError" would say less
                // than the message already does.
                sink.err("Could not resolve the download URL for '{s}': {s} — URL: {s}", .{ cask.token, @errorName(e), cask.url });
                return classified;
            }
            // A cancelled walk is the user stopping: "could not resolve the
            // download URL" would blame the tap for a Ctrl-C.
            if (e == error.Canceled) {
                sink.warn("Interrupted.", .{});
                return;
            }
            return e;
        };
    }

    if (flags.dry_run) {
        sink.info("Dry run: would install cask {s} {s} ({s}) from {s}", .{
            cask.token,
            cask.version,
            @tagName(artifact_type),
            cask.url,
        });
        post_install_mod.reportFlightPlan(allocator, ctx.environ, &cask, sink);
        return;
    }

    if (artifact_type == .unknown) {
        sink.err("Unsupported cask format for '{s}' — URL: {s}", .{ cask.token, cask.url });
        sink.err("malt supports .dmg, .zip, .pkg, .tar.gz, and .tar.xz casks. Use: brew install --cask {s}", .{cask.token});
        return InstallError.CaskNotFound;
    }

    // PKG casks escalate to `sudo installer -target /`. Warn, then gate the
    // escalation on a live TTY + confirmation before any download. `--download-only`
    // never escalates, so it skips the gate.
    if (artifact_type == .pkg) {
        sink.warn("{s} is a PKG cask and requires sudo to install via macOS Installer.", .{cask.token});
        if (!flags.download_only and !confirmPkgSudo(cask.token)) return InstallError.CaskNotFound;
    }

    const prefix = atomic.maltPrefixOrAbort();
    const cache_dir = atomic.maltCacheDir(allocator) catch {
        sink.err("Failed to resolve cache directory", .{});
        return InstallError.DownloadFailed;
    };
    defer allocator.free(cache_dir);
    artefact_cache.adoptLegacy(ctx.io, prefix, cache_dir);

    var installer = cask_mod.CaskInstaller.init(ctx.io, ctx.environ, allocator, db, prefix, cache_dir);
    installer.artifact_type_override = artifact_type;
    installer.offline = ctx.offline;
    var flight = post_install_mod.Flight.init(allocator);
    defer flight.deinit();
    installer.flight = flight.sink();

    // Progress bar for cask download, rendered as a one-line group so it
    // disables autowrap and restores on exit. A non-terminal sink (bundle)
    // skips setup entirely — the global progress mode is set-once and
    // can't be quieted mid-run.
    var sp: ?progress_mod.SingleBar = if (sink.show_progress) progress_mod.SingleBar.init(cask.token, 0) else null;
    defer if (sp) |*s| s.finish();
    if (sp) |*s| {
        installer.progress = .{
            .context = @ptrCast(s.bind()),
            .func = &progressBridge,
        };
    }

    if (flags.download_only) {
        output.emitNdjsonEvent(.download_started, cask.token, null);
        // A failed download is not done: no `finish` on this path.
        const cache_path = installer.downloadOnly(&cask) catch |e| {
            output.emitNdjsonEvent(.download_complete, cask.token, "failed");
            sink.err("Failed to download cask {s}: {s}", .{ cask.token, @errorName(e) });
            return InstallError.CaskNotFound;
        };
        if (sp) |*s| s.bar.finish();
        defer allocator.free(cache_path);
        output.emitNdjsonEvent(.download_complete, cask.token, "ok");
        sink.success("{s} {s} downloaded to {s}", .{ cask.token, cask.version, cache_path });
        return;
    }

    sink.info("Installing cask {s} {s}...", .{ cask.token, cask.version });

    const installed = installer.install(&cask);
    if (sp) |*s| if (!std.meta.isError(installed)) s.bar.finish();
    if (installer.preflight_ran) _ = flight.route(cask.token, .preflight, sink);
    const app_path = installed catch |e| {
        // A bare "failed to install" gives the user nothing to act on.
        reportCaskInstallFailure(allocator, &cask, e, sink);
        if (e == error.AppThroughLink) post_install_mod.reportLinkedApp(&installer, false);
        if (installer.conflictPath()) |p| sink.err("{s} is not this cask's link; remove it first", .{p});
        return if (e == error.UserInterrupted) InstallError.UserInterrupted else InstallError.CaskNotFound;
    };

    // Core API casks have no third-party tap origin to record.
    cask_mod.recordInstall(db, &cask, app_path, null) catch {
        sink.warn("Failed to record cask {s} in database", .{cask.token});
    };
    defer allocator.free(app_path);

    // After the row: the cask is installed either way, and "already
    // installed" blocks a plain re-run, so say what does retry the steps.
    if (!flight.runPhase(&installer, cask.token, cask.version, cask.flight_steps.get(.postflight), .postflight, sink)) {
        flight.warnPostflightFailed(cask.token, "installed", sink);
    }

    sink.success("{s} {s} installed", .{ cask.token, cask.version });
    warnSkippedWrappers(allocator, &cask, sink);
    warnSkippedLicense(&installer, cask.token, sink);
    warnIncompleteLinks(&installer, cask.token, cask.version, sink);
    printCaskCaveats(allocator, prefix, &cask, app_path, sink);
}

// Format the user-facing materialize-failure line. Trivial cellar tags
// (where describeError == @errorName) drop the parenthetical so the
// message reads `Failed to materialize X: CloneFailed` instead of
// `Failed to materialize X: CloneFailed (CloneFailed)`.
pub fn formatMaterializeFailure(buf: []u8, name: []const u8, err: cellar_mod.CellarError) []const u8 {
    const tag = @errorName(err);
    const desc = cellar_mod.describeError(err);
    const result = if (std.mem.eql(u8, tag, desc))
        std.mem.print(buf, "Failed to materialize {s}: {s}", .{ name, tag })
    else
        std.mem.print(buf, "Failed to materialize {s}: {s} ({s})", .{ name, tag, desc });
    // Overflow only fires on pathologically long names; fall back to a
    // truncated form rather than swallowing the failure silently.
    return result catch "Failed to materialize <truncated>";
}

// ── inline unit tests ──────────────────────────────────────────────────────

const fs_test_io = std.Options.debug_io;

fn rmrf(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(fs_test_io, path) catch {};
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

test "installFlagsFromOpts matches what the --cask --isolate-deps argv path parsed" {
    // Byte-parity oracle for dropping the argv round-trip: the flags built
    // directly from InstallAllOpts must equal what parse() derived from the
    // synthesised `--cask --isolate-deps` argv, and set nothing else.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = switch (try args_mod.parse(arena.allocator(), &.{ "--cask", "--isolate-deps", "wget" })) {
        .ok => |p| p,
        .invalid => return error.TestUnexpectedResult,
    };
    const direct = installFlagsFromOpts(.{ .cask = true, .isolate_deps = true });
    try std.testing.expectEqual(parsed.flags.force_cask, direct.force_cask);
    try std.testing.expectEqual(parsed.flags.isolate_deps, direct.isolate_deps);
    try std.testing.expectEqual(parsed.flags.force, direct.force);
    try std.testing.expectEqual(parsed.flags.force_formula, direct.force_formula);
    try std.testing.expectEqual(parsed.flags.dry_run, direct.dry_run);
    try std.testing.expectEqual(parsed.flags.local_only, direct.local_only);
    try std.testing.expectEqual(parsed.flags.only_deps, direct.only_deps);
    try std.testing.expectEqual(parsed.flags.download_only, direct.download_only);
    try std.testing.expectEqual(parsed.flags.system_ruby.len, direct.system_ruby.len);
}

/// Seed `Cellar/zlib/1.3_1` (with `bin` and `lib`), a dependency receipt,
/// and a `dependency` keg row so the promote tests only differ in asserts.
fn seedDepKeg(s: *Scratch, io: std.Io, bin_isolated: bool) !sqlite.Database {
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/zlib/1.3_1/bin"));
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/zlib/1.3_1/lib"));
    cellar_mod.writeInstallReceiptFull(io, s.p("/Cellar/zlib/1.3_1"), "zlib", "1.3_1", "sha", null, false);
    try std.Io.Dir.cwd().createDirPath(io, s.p("/db"));

    var db = try sqlite.Database.open(s.p("/db/malt.db"));
    errdefer db.close();
    try schema.initSchema(&db);
    var ins_buf: [std.Io.Dir.max_path_bytes + 256]u8 = undefined;
    const insert = try std.mem.printSentinel(
        &ins_buf,
        "INSERT INTO kegs(name,full_name,version,revision,store_sha256,cellar_path,install_reason,bin_isolated) " ++
            "VALUES('zlib','zlib','1.3',1,'sha','{s}/Cellar/zlib/1.3_1','dependency',{d});",
        .{ s.base, @intFromBool(bin_isolated) },
        0,
    );
    try db.exec(insert);
    return db;
}

test "promoteNamedDepIfAny opt-links the revisioned dir, not the raw version" {
    // Isolated dep at version 1.3 revision 1 lives on disk as
    // Cellar/zlib/1.3_1. Promotion must point opt/zlib at that dir; a
    // raw-version opt link (Cellar/zlib/1.3) would dangle.
    const testing = std.testing;
    const allocator = testing.allocator;

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var s = try Scratch.init("promote_rev");
    defer s.deinit();
    const prefix = s.base;
    var db = try seedDepKeg(&s, io, true);
    defer db.close();

    var linker = linker_mod.Linker.init(io, allocator, &db, prefix);
    try testing.expectEqual(PromoteOutcome.relinked, promoteNamedDepIfAny(&db, &linker, "zlib"));

    // opt/zlib must resolve (accessAbsolute follows the symlink; a
    // dangling link would surface FileNotFound).
    const opt = s.p("/opt/zlib");
    try std.Io.Dir.accessAbsolute(io, opt, .{});

    // …and the row is promoted: direct + no longer bin-isolated.
    var row = try db.prepare("SELECT install_reason, bin_isolated FROM kegs WHERE name='zlib';");
    defer row.finalize();
    try testing.expect(try row.step());
    try testing.expectEqualStrings("direct", std.mem.sliceTo(row.columnText(0).?, 0));
    try testing.expectEqual(@as(i64, 0), row.columnInt(1));
}

test "promoteNamedDepIfAny rewrites the receipt as installed on request" {
    // The DB row flips to 'direct'; the keg's INSTALL_RECEIPT.json must
    // follow, or receipt readers keep seeing a dependency.
    const testing = std.testing;
    const allocator = testing.allocator;

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var s = try Scratch.init("promote_receipt");
    defer s.deinit();
    const prefix = s.base;
    var db = try seedDepKeg(&s, io, true);
    defer db.close();

    var linker = linker_mod.Linker.init(io, allocator, &db, prefix);
    try testing.expectEqual(PromoteOutcome.relinked, promoteNamedDepIfAny(&db, &linker, "zlib"));

    const receipt = try std.Io.Dir.cwd().readFileAlloc(io, s.p("/Cellar/zlib/1.3_1/INSTALL_RECEIPT.json"), allocator, .limited(4096));
    defer allocator.free(receipt);
    try testing.expect(std.mem.find(u8, receipt, "\"installed_on_request\": true") != null);
    try testing.expect(std.mem.find(u8, receipt, "\"installed_as_dependency\": false") != null);
    // The receipt's version slot is the cellar dir leaf, not the raw column.
    try testing.expect(std.mem.find(u8, receipt, "\"stable\": \"1.3_1\"") != null);
}

test "a non-isolated dependency named directly is marked on request" {
    // The user asked for it by name, so the row and receipt must say so.
    // Its bin links already exist, so promotion must not re-link.
    const testing = std.testing;
    const allocator = testing.allocator;

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var s = try Scratch.init("promote_plain_dep");
    defer s.deinit();
    const prefix = s.base;
    var db = try seedDepKeg(&s, io, false);
    defer db.close();

    var linker = linker_mod.Linker.init(io, allocator, &db, prefix);
    try testing.expectEqual(PromoteOutcome.marked, promoteNamedDepIfAny(&db, &linker, "zlib"));

    var row = try db.prepare("SELECT install_reason, bin_isolated, (SELECT count(*) FROM links) FROM kegs WHERE name='zlib';");
    defer row.finalize();
    try testing.expect(try row.step());
    try testing.expectEqualStrings("direct", std.mem.sliceTo(row.columnText(0).?, 0));
    try testing.expectEqual(@as(i64, 0), row.columnInt(1));
    try testing.expectEqual(@as(i64, 0), row.columnInt(2));

    const receipt = try std.Io.Dir.cwd().readFileAlloc(io, s.p("/Cellar/zlib/1.3_1/INSTALL_RECEIPT.json"), allocator, .limited(4096));
    defer allocator.free(receipt);
    try testing.expect(std.mem.find(u8, receipt, "\"installed_on_request\": true") != null);
}

test "the fast-path gate yields to a non-isolated dependency" {
    // Without this the install short-circuits as "already installed" and
    // the promotion above never runs.
    const testing = std.testing;
    const ctx = @import("../app_ctx.zig").debug_ctx;

    var s = try Scratch.init("promote_gate");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/db"));
    {
        var db = try sqlite.Database.open(s.p("/db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        try db.exec(
            \\INSERT INTO kegs(name,full_name,version,store_sha256,cellar_path,install_reason,bin_isolated)
            \\VALUES('dep','dep','1.0','sha','/c/dep/1.0','dependency',0),
            \\       ('top','top','1.0','sha','/c/top/1.0','direct',0);
        );
    }

    try testing.expect(anyNamedNeedsPromotion(&ctx, prefix, &.{"dep"}));
    try testing.expect(!anyNamedNeedsPromotion(&ctx, prefix, &.{"top"}));
}

test "a tap-form name never promotes the core dependency sharing its leaf" {
    // `someone/tap/dep` is a different package from core `dep`; neither
    // the gate nor the promotion may treat it as the user asking for `dep`.
    const testing = std.testing;
    const ctx = @import("../app_ctx.zig").debug_ctx;

    var s = try Scratch.init("promote_tap_form");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/db"));
    var db = try sqlite.Database.open(s.p("/db/malt.db"));
    defer db.close();
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO kegs(name,full_name,version,store_sha256,cellar_path,install_reason,bin_isolated)
        \\VALUES('dep','dep','1.0','sha','/c/dep/1.0','dependency',0);
    );

    try testing.expect(!anyNamedNeedsPromotion(&ctx, prefix, &.{"someone/tap/dep"}));

    var linker = linker_mod.Linker.init(ctx.io, testing.allocator, &db, prefix);
    try testing.expectEqual(PromoteOutcome.none, promoteNamedDepIfAny(&db, &linker, "someone/tap/dep"));
    var row = try db.prepare("SELECT install_reason FROM kegs WHERE name='dep';");
    defer row.finalize();
    try testing.expect(try row.step());
    try testing.expectEqualStrings("dependency", std.mem.sliceTo(row.columnText(0).?, 0));
}

test "mapApiFetchError surfaces ApiUnreachable as NetworkError" {
    // Pre-fix the bottle/cask paths collapsed any fetch failure to a
    // path-specific "not found" tag, so the dispatch summary said
    // FormulaNotFound or CaskNotFound when the cause was a flaky DNS.
    try std.testing.expectEqual(InstallError.NetworkError, mapApiFetchError(error.ApiUnreachable).?);
}

test "mapHeadResolveError reports a dead walk as a network failure, not a format one" {
    try std.testing.expectEqual(InstallError.NetworkError, mapHeadResolveError(error.RequestFailed).?);
    try std.testing.expectEqual(InstallError.NetworkError, mapHeadResolveError(error.OfflineRequired).?);
    try std.testing.expectEqual(InstallError.NetworkError, mapHeadResolveError(error.HttpRedirectLocationMissing).?);
    try std.testing.expectEqual(InstallError.NetworkError, mapHeadResolveError(error.HttpRedirectLocationInvalid).?);
    try std.testing.expectEqual(InstallError.NetworkError, mapHeadResolveError(error.HttpRedirectLocationOversize).?);
    try std.testing.expectEqual(InstallError.NetworkError, mapHeadResolveError(error.TooManyHttpRedirects).?);
}

test "mapHeadResolveError blames the machine, not the network, when it runs out of local resources" {
    // A walk that never reached the peer must not send the user off to debug
    // their connection - no amount of retrying the network frees a thread.
    try std.testing.expectEqual(
        InstallError.LocalResourceExhausted,
        mapHeadResolveError(error.WatchdogSpawnFailed).?,
    );
}

test "mapHeadResolveError keeps a cleartext artifact URL distinct from a network failure" {
    try std.testing.expectEqual(InstallError.InsecureArchiveUrl, mapHeadResolveError(error.InsecureUrlScheme).?);
    try std.testing.expectEqual(InstallError.InsecureArchiveUrl, mapHeadResolveError(error.TlsDowngradeRefused).?);
}

test "mapHeadResolveError does not diagnose the cask when malt or the user stopped the walk" {
    // Ctrl-C mid-classification used to be reported as "could not resolve the
    // download URL", blaming the tap for the user's own interruption.
    try std.testing.expect(mapHeadResolveError(error.Canceled) == null);
    try std.testing.expect(mapHeadResolveError(error.OutOfMemory) == null);
}

test "a formula fetch that ran out of memory ends the package instead of probing casks" {
    // Falling through would report "not found" or a cask error for a formula
    // that exists.
    try std.testing.expectEqual(FormulaFetchMiss.out_of_memory, classifyFormulaFetchMiss(error.OutOfMemory));
    try std.testing.expectEqual(FormulaFetchMiss.offline, classifyFormulaFetchMiss(error.OfflineRequired));
    for ([_]api_mod.ApiError{ error.NotFound, error.ApiUnreachable, error.InvalidResponse, error.InvalidName, error.CacheError }) |e| {
        try std.testing.expectEqual(FormulaFetchMiss.try_cask, classifyFormulaFetchMiss(e));
    }
}

test "mapApiFetchError leaves other ApiError variants for the path's own fallback" {
    try std.testing.expect(mapApiFetchError(error.NotFound) == null);
    try std.testing.expect(mapApiFetchError(error.OfflineRequired) == null);
    try std.testing.expect(mapApiFetchError(error.InvalidResponse) == null);
    try std.testing.expect(mapApiFetchError(error.InvalidName) == null);
    try std.testing.expect(mapApiFetchError(error.CacheError) == null);
}

test "formatMaterializeFailure: trivial tag drops the parenthetical" {
    var buf: [256]u8 = undefined;
    const msg = formatMaterializeFailure(&buf, "lld@21", cellar_mod.CellarError.CloneFailed);
    try std.testing.expectEqualStrings("Failed to materialize lld@21: CloneFailed", msg);
}

test "formatMaterializeFailure: action-hint tag keeps the parenthetical prose" {
    var buf: [256]u8 = undefined;
    const msg = formatMaterializeFailure(&buf, "pkg", cellar_mod.CellarError.InstallNameToolMissing);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Failed to materialize pkg: InstallNameToolMissing ("));
    try std.testing.expect(std.mem.endsWith(u8, msg, ")"));
    try std.testing.expect(std.mem.find(u8, msg, "install_name_tool not found on PATH") != null);
}

test "formatMaterializeFailure: a symlinked package dir names the cause and the remedy" {
    // Both install and upgrade render their cellar refusal through here, so
    // this is the line a user gets after the guard fires.
    var buf: [256]u8 = undefined;
    const msg = formatMaterializeFailure(&buf, "jq", cellar_mod.CellarError.UnsafeCellarLink);
    try std.testing.expect(std.mem.startsWith(u8, msg, "Failed to materialize jq: UnsafeCellarLink ("));
    try std.testing.expect(std.mem.find(u8, msg, "is a symlink") != null);
}

test "formatMaterializeFailure: a name that overflows the buffer still reports a failure" {
    var buf: [32]u8 = undefined;
    const msg = formatMaterializeFailure(&buf, &@as([64]u8, @splat('n')), cellar_mod.CellarError.CloneFailed);
    try std.testing.expectEqualStrings("Failed to materialize <truncated>", msg);
}

test "kegPresent returns true only when <prefix>/Cellar/<name> holds a version" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("kegpresent");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    try testing.expect(!kegPresent(&ctx, prefix, "ghost"));

    // A failed install can leave the package dir with no keg in it.
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/Cellar/ghost"));
    try testing.expect(!kegPresent(&ctx, prefix, "ghost"));
    // A Finder file such as .DS_Store is not a keg.
    (try std.Io.Dir.createFileAbsolute(ctx.io, s.p("/Cellar/ghost/.DS_Store"), .{})).close(ctx.io);
    try testing.expect(!kegPresent(&ctx, prefix, "ghost"));

    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/Cellar/ghost/1.0"));
    try testing.expect(kegPresent(&ctx, prefix, "ghost"));
    try testing.expect(!kegPresent(&ctx, prefix, "other"));

    // See `kegPresent` for why a link must read as absent.
    const victim = s.p("/victim");
    try std.Io.Dir.cwd().createDirPath(ctx.io, victim);
    try std.Io.Dir.symLinkAbsolute(ctx.io, victim, s.p("/Cellar/linked"), .{ .is_directory = true });
    try testing.expect(!kegPresent(&ctx, prefix, "linked"));
}

// `--download-only` must never mutate the installed cellar. The bottle
// path ran the `--force` prune ahead of its download-only early return,
// so `mt install --download-only --force <same-version>` deleteTree'd an
// installed keg and never re-materialized it. The prune is now gated on
// `InstallFlags.pruneForReinstall`, which vetoes the prune under
// download-only. (The prune loops all jobs, so a multi-dep target would
// wipe every dependency's cellar; one assertion on the primary keg
// suffices. The pure decision matrix is unit-tested in install/args.zig.)
test "install: --download-only suppresses the --force reinstall prune" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("dlonly_force");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    const keg = s.p("/Cellar/wget/1.21");
    try std.Io.Dir.cwd().createDirPath(ctx.io, keg);

    // download-only gate is false → prune skipped → keg survives.
    if ((args_mod.InstallFlags{ .force = true, .download_only = true }).pruneForReinstall())
        pruneCellarForReinstall(&ctx, prefix, "wget", "1.21");
    try std.Io.Dir.accessAbsolute(ctx.io, keg, .{});

    // plain --force gate is true → prune runs → keg gone.
    if ((args_mod.InstallFlags{ .force = true }).pruneForReinstall())
        pruneCellarForReinstall(&ctx, prefix, "wget", "1.21");
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(ctx.io, keg, .{}));
}

// `--force` that resolves to a new revision (e.g. 10.47 → 10.47_1)
// must not orphan the prior keg dir: doctor walks the whole Cellar
// tree and would flag the abandoned unpatched binaries forever.
test "pruneOtherCellarVersionsForReinstall removes sibling versions but keeps the named one" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_siblings");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    const old_keg = s.p("/Cellar/pcre2/10.47/bin");
    try std.Io.Dir.cwd().createDirPath(ctx.io, old_keg);

    const new_keg = s.p("/Cellar/pcre2/10.47_1/bin");
    try std.Io.Dir.cwd().createDirPath(ctx.io, new_keg);

    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "pcre2", "10.47_1");

    const old_root = s.p("/Cellar/pcre2/10.47");
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(ctx.io, old_root, .{}));

    const new_root = s.p("/Cellar/pcre2/10.47_1");
    try std.Io.Dir.accessAbsolute(ctx.io, new_root, .{});
}

test "pruneOtherCellarVersionsForReinstall is a no-op when only the kept version exists" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_siblings_solo");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    const keep_keg = s.p("/Cellar/libgit2/1.9.3/lib");
    try std.Io.Dir.cwd().createDirPath(ctx.io, keep_keg);

    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "libgit2", "1.9.3");

    const keep_root = s.p("/Cellar/libgit2/1.9.3");
    try std.Io.Dir.accessAbsolute(ctx.io, keep_root, .{});
}

test "pruneOtherCellarVersionsForReinstall is a no-op when the package dir does not exist" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_siblings_absent");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    // No `Cellar/ghost` ever created — sweep must not fault, panic, or leak.
    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "ghost", "1.0");
}

// A user holding several prior revisions (pinned at name level, repeated
// force-reinstalls across revisions) is the realistic shape behind the
// original report. All N-1 stale dirs must go in one sweep.
test "pruneOtherCellarVersionsForReinstall sweeps multiple stale siblings in one pass" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_siblings_many");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    const versions = [_][]const u8{ "10.46", "10.47", "10.47_1", "10.48" };
    for (versions) |v| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try std.mem.print(&buf, "{s}/Cellar/pcre2/{s}/bin", .{ prefix, v });
        try std.Io.Dir.cwd().createDirPath(ctx.io, dir);
    }

    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "pcre2", "10.48");

    for (versions) |v| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.mem.print(&buf, "{s}/Cellar/pcre2/{s}", .{ prefix, v });
        if (std.mem.eql(u8, v, "10.48")) {
            try std.Io.Dir.accessAbsolute(ctx.io, root, .{});
        } else {
            try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(ctx.io, root, .{}));
        }
    }
}

// Stray non-directory entries under `Cellar/<name>/` (e.g. a leftover
// `.DS_Store` or a user-created marker file) must be left alone. The
// sweep targets version dirs, not arbitrary cleanup.
test "pruneOtherCellarVersionsForReinstall ignores non-directory entries" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_siblings_files");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    const pkg_path = s.p("/Cellar/pcre2");
    try std.Io.Dir.cwd().createDirPath(ctx.io, pkg_path);

    const stray = s.p("/Cellar/pcre2/.DS_Store");
    {
        const f = try std.Io.Dir.cwd().createFile(ctx.io, stray, .{});
        defer f.close(ctx.io);
        try f.writeStreamingAll(ctx.io, "stray");
    }

    const keep_keg = s.p("/Cellar/pcre2/10.47_1/bin");
    try std.Io.Dir.cwd().createDirPath(ctx.io, keep_keg);

    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "pcre2", "10.47_1");

    try std.Io.Dir.accessAbsolute(ctx.io, stray, .{});
}

// Realistic call-site shape: `pruneCellarForReinstall` runs first and
// removes the keep_version dir, then the sweep runs against a state
// where keep_version no longer exists on disk. Sweep must still wipe
// the stale siblings without faulting on the missing target.
test "pruneOtherCellarVersionsForReinstall tolerates keep_version absent on disk" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_siblings_nokeep");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, prefix);

    const stale = s.p("/Cellar/pcre2/10.47/bin");
    try std.Io.Dir.cwd().createDirPath(ctx.io, stale);

    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "pcre2", "10.47_1");

    const stale_root = s.p("/Cellar/pcre2/10.47");
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(ctx.io, stale_root, .{}));
}

test "both prune helpers refuse a symlinked package dir" {
    const testing = std.testing;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_pkg_link");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/Cellar"));

    // Both helpers delete unconditionally, and the sweep additionally
    // iterates the dir - through a link that is the widest sink of the set.
    const victim = s.p("/victim");
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/victim/1.0"));
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/victim/2.0"));

    try std.Io.Dir.symLinkAbsolute(ctx.io, victim, s.p("/Cellar/probe"), .{ .is_directory = true });

    pruneCellarForReinstall(&ctx, prefix, "probe", "1.0");
    pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, "probe", "1.0");

    try std.Io.Dir.accessAbsolute(ctx.io, s.p("/victim/1.0"), .{});
    try std.Io.Dir.accessAbsolute(ctx.io, s.p("/victim/2.0"), .{});
    // The link itself is a user artifact, not the helpers' to clean up.
    try std.Io.Dir.accessAbsolute(ctx.io, s.p("/Cellar/probe"), .{});
}

test "skippableRecommended only downgrades the source-build refusal" {
    const rec = [_][]const u8{ "mongodb-database-tools", "mongosh" };
    // The one tolerable failure, for a dep the parent called recommended.
    try std.testing.expect(skippableRecommended(&rec, "mongodb-database-tools", InstallError.BuildFromSourceUnsupported));
    // Any other failure still fails the parent - a bad checksum or a dead
    // mirror is not something to install around.
    try std.testing.expect(!skippableRecommended(&rec, "mongodb-database-tools", InstallError.CaskNotFound));
    // A required dep is never skipped, whatever it failed with.
    try std.testing.expect(!skippableRecommended(&rec, "openssl@3", InstallError.BuildFromSourceUnsupported));
    // Empty list: the argv path, where nothing is skipped on the user's behalf.
    try std.testing.expect(!skippableRecommended(&.{}, "mongosh", InstallError.BuildFromSourceUnsupported));
}

test "the prune helpers refuse a name or version that leaves the Cellar" {
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var s = try Scratch.init("prune_escape");
    defer s.deinit();
    const prefix = s.p("/prefix");
    // The Cellar must exist or the kernel stops at the first missing
    // component and `..` never resolves — the escape would look benign.
    try std.Io.Dir.cwd().createDirPath(ctx.io, s.p("/prefix/Cellar"));

    // Sits at <prefix>/Cellar/../../victim — what an escaping name resolves to.
    const victim = s.p("/victim/keep");
    try std.Io.Dir.cwd().createDirPath(ctx.io, victim);

    const escaping = [_][]const u8{ "../../victim", "a/b", ".", "..", "a\x00b", "" };
    for (escaping) |bad| {
        pruneCellarForReinstall(&ctx, prefix, bad, "keep");
        pruneCellarForReinstall(&ctx, prefix, "foo", bad);
        pruneOtherCellarVersionsForReinstall(&ctx, testing.allocator, prefix, bad, "1.0");
    }

    try std.Io.Dir.accessAbsolute(ctx.io, victim, .{});
}

test "isSiblingKegDir accepts only another version dir beside the kept keg" {
    const keep = "/opt/malt/Cellar/foo/2.0";
    try std.testing.expect(isSiblingKegDir("/opt/malt/Cellar/foo/1.0", keep));
    try std.testing.expect(isSiblingKegDir("/opt/malt/Cellar/foo/1.0/", keep));
    // Escapes, another package, a nested path, or no absolute anchor: never.
    try std.testing.expect(!isSiblingKegDir("/opt/malt/Cellar/foo/..", keep));
    try std.testing.expect(!isSiblingKegDir("/opt/malt/Cellar/foo/.", keep));
    try std.testing.expect(!isSiblingKegDir("/opt/malt/Cellar/foo/1.0/../../bar/1.0", keep));
    try std.testing.expect(!isSiblingKegDir("/opt/malt/Cellar/bar/1.0", keep));
    try std.testing.expect(!isSiblingKegDir("/opt/malt/Cellar/foo/1.0/sub", keep));
    try std.testing.expect(!isSiblingKegDir("/Users/me/work", keep));
    try std.testing.expect(!isSiblingKegDir("Cellar/foo/1.0", keep));
    try std.testing.expect(!isSiblingKegDir("Cellar/foo/1.0", "Cellar/foo/2.0"));
}

fn parseCaveatFormula(arena: std.mem.Allocator, caveats_json: []const u8) !formula_mod.Formula {
    const json = try std.fmt.allocPrint(
        arena,
        "{{\"name\":\"alpha\",\"versions\":{{\"stable\":\"1.0\"}}{s}}}",
        .{caveats_json},
    );
    return formula_mod.parseFormula(arena, json);
}

test "caveatsToShow prints for a named package only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var with = try parseCaveatFormula(arena.allocator(), ",\"caveats\":\"do this\"");
    defer with.deinit();
    var without = try parseCaveatFormula(arena.allocator(), "");
    defer without.deinit();

    try std.testing.expectEqualStrings("do this", caveatsToShow(true, false, &with).?);
    // Homebrew shows caveats for the package the user asked for, not its deps.
    try std.testing.expect(caveatsToShow(true, true, &with) == null);
    // A re-entrant dependency install must stay quiet.
    try std.testing.expect(caveatsToShow(false, false, &with) == null);
    try std.testing.expect(caveatsToShow(true, false, &without) == null);
}

const LineCapture = struct {
    lines: std.ArrayList([]u8) = .empty,

    fn onInfo(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *LineCapture = @ptrCast(@alignCast(ctx.?));
        self.lines.append(std.testing.allocator, std.testing.allocator.dupe(u8, msg) catch return) catch {};
    }
    fn drop(_: ?*anyopaque, _: []const u8) void {}
    fn sink(self: *LineCapture) OutputSink {
        return .{ .ctx = self, .writeInfo = onInfo, .writeWarn = drop, .writeSuccess = drop, .writeErr = drop };
    }
    fn deinit(self: *LineCapture) void {
        for (self.lines.items) |l| std.testing.allocator.free(l);
        self.lines.deinit(std.testing.allocator);
    }
};

// Errors and warnings in arrival order, so a test sees the sequence.
const FailureCapture = struct {
    lines: std.ArrayList([]u8) = .empty,

    fn push(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *FailureCapture = @ptrCast(@alignCast(ctx.?));
        self.lines.append(std.testing.allocator, std.testing.allocator.dupe(u8, msg) catch return) catch {};
    }
    fn drop(_: ?*anyopaque, _: []const u8) void {}
    fn sink(self: *FailureCapture) OutputSink {
        return .{ .ctx = self, .writeInfo = drop, .writeWarn = push, .writeSuccess = drop, .writeErr = push };
    }
    fn deinit(self: *FailureCapture) void {
        for (self.lines.items) |l| std.testing.allocator.free(l);
        self.lines.deinit(std.testing.allocator);
    }
};

const gogs_wrapper_json =
    \\{"token":"gogs","version":"1","url":"https://e.test/x.zip","artifacts":[
    \\{"command_wrapper":["gogs",{"content":"body","args":["a"]}]}]}
;

test "reportCaskInstallFailure names the cause and the skipped wrapper for an empty install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json = gogs_wrapper_json;
    var c = try cask_mod.parseCask(arena.allocator(), json);
    defer c.deinit();
    var cap: FailureCapture = .{};
    defer cap.deinit();
    reportCaskInstallFailure(std.testing.allocator, &c, error.NothingToPlace, cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
    try std.testing.expectEqualStrings("cask gogs has nothing malt can install", cap.lines.items[0]);
    try expectSkippedLine("gogs", "gogs", cap.lines.items[1]);
}

test "reportCaskInstallFailure gives one line when an empty install has no wrapper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try cask_mod.parseCask(arena.allocator(), "{\"token\":\"bare\",\"version\":\"1\",\"url\":\"https://e.test/x.zip\"}");
    defer c.deinit();
    var cap: FailureCapture = .{};
    defer cap.deinit();
    reportCaskInstallFailure(std.testing.allocator, &c, error.NothingToPlace, cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expectEqualStrings("cask bare has nothing malt can install", cap.lines.items[0]);
}

test "installErrorText explains an empty install and keeps other names" {
    try std.testing.expectEqualStrings("nothing malt can install", installErrorText(error.NothingToPlace));
    try std.testing.expectEqualStrings("InstallFailed", installErrorText(error.InstallFailed));
    // A full disk must not read as a bare error name in an upgrade or a put-back.
    try std.testing.expectEqualStrings("not enough disk space", installErrorText(error.NoSpace));
}

test "reportCaskInstallFailure keeps the error name for other failures and skips the wrapper warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json = gogs_wrapper_json;
    var c = try cask_mod.parseCask(arena.allocator(), json);
    defer c.deinit();
    var cap: FailureCapture = .{};
    defer cap.deinit();
    reportCaskInstallFailure(std.testing.allocator, &c, error.Sha256Mismatch, cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expectEqualStrings("Failed to install cask gogs: Sha256Mismatch", cap.lines.items[0]);
}

test "reportCaskInstallFailure says a Ctrl-C stopped the install, not that it failed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try cask_mod.parseCask(arena.allocator(), gogs_wrapper_json);
    defer c.deinit();
    var cap: FailureCapture = .{};
    defer cap.deinit();
    reportCaskInstallFailure(std.testing.allocator, &c, error.UserInterrupted, cap.sink());
    // Same words as a Ctrl-C during the download URL walk.
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expectEqualStrings("Interrupted.", cap.lines.items[0]);
}

test "reportCaskInstallFailure says a full disk is a full disk, not an error name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try cask_mod.parseCask(arena.allocator(), gogs_wrapper_json);
    defer c.deinit();
    var cap: FailureCapture = .{};
    defer cap.deinit();
    reportCaskInstallFailure(std.testing.allocator, &c, error.NoSpace, cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expectEqualStrings("Not enough disk space to install cask gogs", cap.lines.items[0]);
}

const WarnCapture = struct {
    lines: std.ArrayList([]u8) = .empty,

    fn onWarn(ctx: ?*anyopaque, msg: []const u8) void {
        const self: *WarnCapture = @ptrCast(@alignCast(ctx.?));
        self.lines.append(std.testing.allocator, std.testing.allocator.dupe(u8, msg) catch return) catch {};
    }
    fn drop(_: ?*anyopaque, _: []const u8) void {}
    fn sink(self: *WarnCapture) OutputSink {
        return .{ .ctx = self, .writeInfo = drop, .writeWarn = onWarn, .writeSuccess = drop, .writeErr = drop };
    }
    fn deinit(self: *WarnCapture) void {
        for (self.lines.items) |l| std.testing.allocator.free(l);
        self.lines.deinit(std.testing.allocator);
    }
};

fn expectSkippedLine(name: []const u8, token: []const u8, got: []const u8) !void {
    const want = try std.fmt.allocPrint(std.testing.allocator, skipped_wrapper_fmt, .{ name, token });
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, got);
}

test "warnSkippedWrappers names each skipped wrapper and the cask, and ignores a runnable one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"token":"android-ndk","version":"1","url":"https://e.test/x.zip","artifacts":[
        \\{"command_wrapper":["ok",{"executable":"bin/ok"}]},
        \\{"command_wrapper":["ndk-build",{"executable":"$HOMEBREW_PREFIX/share/ndk/ndk-build"}]},
        \\{"command_wrapper":["gogs",{"content":"script body","args":["a"]}]}]}
    ;
    var c = try cask_mod.parseCask(arena.allocator(), json);
    defer c.deinit();

    var cap: WarnCapture = .{};
    defer cap.deinit();
    warnSkippedWrappers(std.testing.allocator, &c, cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
    try expectSkippedLine("ndk-build", "android-ndk", cap.lines.items[0]);
    try expectSkippedLine("gogs", "android-ndk", cap.lines.items[1]);
}

test "warnSkippedWrappers warns without a name when the name is unsafe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"token":"t","version":"1","url":"https://e.test/x.zip","artifacts":[
        \\{"command_wrapper":["a/b",{"content":"a","args":["a"]}]}]}
    ;
    var c = try cask_mod.parseCask(arena.allocator(), json);
    defer c.deinit();
    var cap: WarnCapture = .{};
    defer cap.deinit();
    warnSkippedWrappers(std.testing.allocator, &c, cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    const want = try std.fmt.allocPrint(std.testing.allocator, skipped_unnamed_wrapper_fmt, .{"t"});
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, cap.lines.items[0]);
}

test "warnSkippedWrappers is silent without wrappers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try cask_mod.parseCask(arena.allocator(), "{\"token\":\"x\",\"version\":\"1\",\"url\":\"https://e.test/x.pkg\"}");
    defer c.deinit();
    var cap: WarnCapture = .{};
    defer cap.deinit();
    warnSkippedWrappers(std.testing.allocator, &c, cap.sink());
    try std.testing.expectEqual(@as(usize, 0), cap.lines.items.len);
}

test "warnSkippedLicense speaks only when an install passed over a license" {
    var installer: cask_mod.CaskInstaller = .init(std.testing.io, .empty, std.testing.allocator, undefined, "/p", "/c");
    var cap: WarnCapture = .{};
    defer cap.deinit();
    warnSkippedLicense(&installer, "vault", cap.sink());
    try std.testing.expectEqual(@as(usize, 0), cap.lines.items.len);
    installer.license_skipped = true;
    warnSkippedLicense(&installer, "vault", cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, cap.lines.items[0], "vault comes with a license agreement"));
}

test "warnIncompleteLinks names the cask and version only when a link was left out" {
    var installer: cask_mod.CaskInstaller = .init(std.testing.io, .empty, std.testing.allocator, undefined, "/p", "/c");
    var cap: WarnCapture = .{};
    defer cap.deinit();
    warnIncompleteLinks(&installer, "sdk", "1.2", cap.sink());
    try std.testing.expectEqual(@as(usize, 0), cap.lines.items.len);
    installer.links_incomplete = true;
    warnIncompleteLinks(&installer, "sdk", "1.2", cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expectEqualStrings("sdk 1.2 is installed, but malt could not link all of its commands", cap.lines.items[0]);
}

test "warnMissingPkgSpec names the cask and version only when the pkg record is missing" {
    var installer: cask_mod.CaskInstaller = .init(std.testing.io, .empty, std.testing.allocator, undefined, "/p", "/c");
    var cap: WarnCapture = .{};
    defer cap.deinit();
    warnMissingPkgSpec(&installer, "sdk", "1.2", cap.sink());
    try std.testing.expectEqual(@as(usize, 0), cap.lines.items.len);
    installer.pkg_spec_missing = true;
    warnMissingPkgSpec(&installer, "sdk", "1.2", cap.sink());
    try std.testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try std.testing.expectEqualStrings(
        "sdk 1.2 has no record of its installer choices or commands, so installer used its defaults and malt linked no commands",
        cap.lines.items[0],
    );
}

test "printCaveats writes a header then one expanded line per text line" {
    var cap: LineCapture = .{};
    defer cap.deinit();
    printCaveats(std.testing.allocator, "/opt/malt", "alpha", "first $HOMEBREW_PREFIX/x\n\nthird", cap.sink());

    try std.testing.expectEqual(@as(usize, 4), cap.lines.items.len);
    try std.testing.expectEqualStrings("Caveats for alpha:", cap.lines.items[0]);
    try std.testing.expectEqualStrings("first /opt/malt/x", cap.lines.items[1]);
    try std.testing.expectEqualStrings("", cap.lines.items[2]);
    try std.testing.expectEqualStrings("third", cap.lines.items[3]);
}

test "printCaskCaveats expands the app dir from the placed bundle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json = "{\"token\":\"x\",\"version\":\"1\",\"url\":\"https://e.test/x.dmg\",\"caveats\":\"open $APPDIR/X.app\"}";
    var c = try cask_mod.parseCask(arena.allocator(), json);
    defer c.deinit();

    var cap: LineCapture = .{};
    defer cap.deinit();
    printCaskCaveats(std.testing.allocator, "/opt/malt", &c, "/Users/u/Applications/X.app", cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
    try std.testing.expectEqualStrings("open /Users/u/Applications/X.app", cap.lines.items[1]);
}

test "printCaskCaveats falls back to /Applications without a bundle path and prints nothing without caveats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var with = try cask_mod.parseCask(arena.allocator(), "{\"token\":\"x\",\"version\":\"1\",\"url\":\"https://e.test/x.pkg\",\"caveats\":\"at $APPDIR\"}");
    defer with.deinit();
    var without = try cask_mod.parseCask(arena.allocator(), "{\"token\":\"x\",\"version\":\"1\",\"url\":\"https://e.test/x.pkg\"}");
    defer without.deinit();

    var cap: LineCapture = .{};
    defer cap.deinit();
    printCaskCaveats(std.testing.allocator, "/opt/malt", &with, "", cap.sink());
    try std.testing.expectEqualStrings("at /Applications", cap.lines.items[1]);

    printCaskCaveats(std.testing.allocator, "/opt/malt", &without, "", cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
}

test "printCaveats ignores a trailing newline" {
    var cap: LineCapture = .{};
    defer cap.deinit();
    printCaveats(std.testing.allocator, "/opt/malt", "alpha", "only\n", cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
}

fn caveatJob(name: []const u8, is_dep: bool, json: []const u8) DownloadJob {
    return .{
        .name = name,
        .version_str = "1.0",
        .sha256 = "",
        .bottle_url = "",
        .is_dep = is_dep,
        .keg_only = false,
        .wants_post_install = false,
        .formula_json = json,
        .cellar_type = "",
        .label_width = 0,
        .line_index = 0,
        .multi = null,
        .bar = null,
        .store_sha256 = "",
        .succeeded = true,
    };
}

test "printLinkedCaveats prints for the named package only and honours the switch" {
    const with = "{\"name\":\"a\",\"versions\":{\"stable\":\"1\"},\"caveats\":\"note a\"}";
    const dep = "{\"name\":\"b\",\"versions\":{\"stable\":\"1\"},\"caveats\":\"note b\"}";
    const jobs = [_]DownloadJob{ caveatJob("a", false, with), caveatJob("b", true, dep) };

    var cache = deps_mod.FormulaCache.init(std.testing.allocator);
    defer cache.deinit();
    var cap: LineCapture = .{};
    defer cap.deinit();

    printLinkedCaveats(std.testing.allocator, "/p", &jobs, &.{ 0, 1 }, &cache, true, cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
    try std.testing.expectEqualStrings("Caveats for a:", cap.lines.items[0]);
    try std.testing.expectEqualStrings("note a", cap.lines.items[1]);

    // A job that never linked has nothing to say.
    printLinkedCaveats(std.testing.allocator, "/p", &jobs, &.{1}, &cache, true, cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);

    printLinkedCaveats(std.testing.allocator, "/p", &jobs, &.{0}, &cache, false, cap.sink());
    try std.testing.expectEqual(@as(usize, 2), cap.lines.items.len);
}

test "the argv path shows caveats by default" {
    try std.testing.expect((ExecuteOpts{}).show_caveats);
}

test "installAll keeps caveats off unless asked and forwards the switch" {
    // A caller that forgets the flag must not print a dependency's notes.
    try std.testing.expect(!execOptsFromAll(.{}).show_caveats);
    try std.testing.expect(execOptsFromAll(.{ .show_caveats = true }).show_caveats);
}

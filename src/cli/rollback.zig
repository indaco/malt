//! malt — rollback command
//! Revert a formula to its previous version using existing store entries.

const std = @import("std");
const AppCtx = @import("../app_ctx.zig").AppCtx;
const sqlite = @import("../db/sqlite.zig");
const schema = @import("../db/schema.zig");
const schema_report = @import("schema_report.zig");
const lock_mod = @import("../db/lock.zig");
const lock_report = @import("lock_report.zig");
const cellar = @import("../core/cellar.zig");
const cask_mod = @import("../core/cask.zig");
const artefact_cache = @import("../core/artefact_cache.zig");
const linker_mod = @import("../core/linker.zig");
const store_mod = @import("../core/store.zig");
const atomic = @import("../fs/atomic.zig");
const cellar_tag = @import("../fs/cellar_tag.zig");
const store_path = @import("../fs/store_path.zig");
const color = @import("../ui/color.zig");
const output = @import("../ui/output.zig");
const help = @import("help.zig");
const install_mod = @import("install.zig");
const formula_mod = @import("../core/formula.zig");
const snap_mod = @import("outdated/snapshot.zig");
const outdated_mod = @import("outdated.zig");
const api_mod = @import("../net/api.zig");
const install_args_mod = @import("install/args.zig");
const install_local = @import("install/local.zig");
const post_install_mod = @import("install/post_install.zig");
const install_sink_mod = @import("install/sink.zig");

/// `error.Aborted` is returned on every user-facing failure. The caller has
/// already emitted a message via `output.err`; main.zig catches it and exits
/// non-zero without printing a stack trace. A Ctrl-C returns
/// `error.UserInterrupted` instead (exit 130).
const ParsedArgs = struct {
    name: ?[]const u8 = null,
    dry_run: bool = false,
    list_mode: bool = false,
    to_version: ?[]const u8 = null,
    force_cask: bool = false,
    force_formula: bool = false,
    allow_unpinned: bool = false,
};

/// Parse rollback argv. The first non-flag positional is the package name;
/// flags (`--list`, `--dry-run`, `--to <ver>` / `--to=<ver>`, and the kind
/// selectors `--cask`/`--casks`, `--formula`/`--formulae`) can appear in
/// any order. Returns `error.Aborted` for unknown flags or a missing value
/// after `--to` so the dispatcher surfaces the same exit code as other
/// usage errors.
fn parseArgs(args: []const []const u8) error{Aborted}!ParsedArgs {
    var p: ParsedArgs = .{ .dry_run = output.isDryRun() };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--dry-run")) {
            p.dry_run = true;
        } else if (std.mem.eql(u8, a, "--list")) {
            p.list_mode = true;
        } else if (std.mem.eql(u8, a, "--to")) {
            if (i + 1 >= args.len) {
                output.err("--to requires a version argument", .{});
                return error.Aborted;
            }
            i += 1;
            p.to_version = args[i];
        } else if (std.mem.startsWith(u8, a, "--to=")) {
            p.to_version = a["--to=".len..];
        } else if (std.mem.eql(u8, a, "--cask") or std.mem.eql(u8, a, "--casks")) {
            p.force_cask = true;
        } else if (std.mem.eql(u8, a, "--formula") or std.mem.eql(u8, a, "--formulae")) {
            p.force_formula = true;
        } else if (std.mem.eql(u8, a, "--allow-unpinned")) {
            p.allow_unpinned = true;
        } else if (a.len > 0 and a[0] == '-') {
            output.err("Unknown flag: {s}", .{a});
            return error.Aborted;
        } else if (p.name == null) {
            p.name = a;
        }
    }
    return p;
}

pub fn execute(ctx: *const AppCtx, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (help.showIfRequested(ctx, args, "rollback")) return;

    const parsed = try parseArgs(args);
    // Brew's check and wording, ahead of the usage check like its parser.
    if (parsed.force_cask and parsed.force_formula) {
        output.err("Options --formula and --cask are mutually exclusive", .{});
        return error.Aborted;
    }
    const name = parsed.name orelse {
        output.err("Usage: mt rollback <package> [--cask | --formula] [--list] [--to <version>]", .{});
        return error.Aborted;
    };
    const dry_run = parsed.dry_run;

    const prefix = atomic.maltPrefixOrAbort();

    var db_path_buf: [512]u8 = undefined;
    const db_path = std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0) catch return error.Aborted;
    var db = schema_report.openPreviewable(ctx.io, db_path, dry_run) catch {
        output.err("Failed to open database", .{});
        return error.Aborted;
    };
    defer db.close();
    schema.initSchema(&db) catch |e| return schema_report.abortInitFailure(&db, e, prefix);

    // Find current installed version. Read through a short-lived statement:
    // one left open would pin this connection's read snapshot across the
    // lock wait, so the re-check below could never see a concurrent commit.
    var current_ver_buf: [128]u8 = undefined;
    var current_cellar_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const current_row = if (parsed.force_cask) null else readCurrentKeg(&db, name, &current_ver_buf, &current_cellar_buf) catch |e| return abortRowRead(&db, name, e);
    const current = current_row orelse {
        // Cask path: not a keg, but the same token may name an
        // installed cask. The cask listing and reinstall flow live
        // alongside the keg flow so the user-facing `--list` / `--to`
        // / default behaviours are consistent across package types.
        if (!parsed.force_formula) {
            const is_cask = cask_mod.isInstalled(&db, name) catch |e| {
                output.err("Could not read the package database for cask {s}: {s}", .{ name, cask_mod.lookupDetail(e, &db) });
                return error.Aborted;
            };
            if (is_cask) {
                return dispatchCask(ctx, allocator, &db, name, parsed);
            }
        }
        const as_kind: []const u8 = if (parsed.force_cask) " as a cask" else if (parsed.force_formula) " as a formula" else "";
        output.err("{s} is not installed{s}", .{ name, as_kind });
        return error.Aborted;
    };
    // Advisory only: an unreadable casks table must not block the formula.
    if (!parsed.force_formula and (cask_mod.isInstalled(&db, name) catch false)) help.warnTreatedAsFormula(name);

    // pkg_version is what the on-disk Cellar / store dir is named after,
    // so the store-scan below must compare against this — not the bare
    // upstream `version` — to correctly skip a current revision-bumped
    // keg (e.g. version="1.9.2", revision=2 → label "1.9.2_2").
    var current_pkgver_buf: [128]u8 = undefined;
    const current_pkg_version = formula_mod.pkgVersion(&current_pkgver_buf, current.version, current.revision) catch current.version;

    // `--to <current>` is an idempotent no-op: the user is asking to
    // land on the version they're already on, so do nothing rather than
    // surface "not in the store" against a listing that omits the
    // current entry by design.
    if (parsed.to_version) |req| {
        if (std.mem.eql(u8, req, current_pkg_version) or std.mem.eql(u8, req, current.version)) {
            output.info("{s} is already at {s}", .{ name, current.version });
            return;
        }
    }

    var entries = collectEntries(ctx.io, allocator, prefix, name, current_pkg_version) catch |e| switch (e) {
        CollectError.StoreUnreadable => {
            output.err("Cannot read store directory", .{});
            return error.Aborted;
        },
        CollectError.OutOfMemory => return error.Aborted,
    };
    defer freeEntries(allocator, &entries);

    if (parsed.list_mode) {
        return printListing(allocator, name, entries.items);
    }

    if (entries.items.len == 0) {
        output.err("No previous version found for {s} in the store", .{name});
        output.info("The store only contains the current version ({s})", .{current.version});
        return error.Aborted;
    }

    const target_idx = selectTargetIndex(entries.items, parsed.to_version) catch {
        // --to NotFound — refuse and print the listing so the user can pick.
        output.err("{s} {s} is not in the store", .{ name, parsed.to_version orelse "" });
        try printListing(allocator, name, entries.items);
        return error.Aborted;
    };
    const target = entries.items[target_idx];

    output.info("Rolling back {s}: {s} -> {s}", .{ name, current.version, target.pkg_version });

    if (dry_run) {
        output.info("Dry run: would rollback {s} from {s} to {s}", .{ name, current.version, target.pkg_version });
        return;
    }

    // Acquire lock
    var lock_buf: [512]u8 = undefined;
    const lock_path = std.mem.print(&lock_buf, "{s}/db/malt.lock", .{prefix}) catch return error.Aborted;
    var lk = lock_mod.LockFile.acquire(ctx.io, lock_path, 30000) catch |e| switch (e) {
        // The DB is already open here, so db/ exists — DirMissing can't occur.
        error.DirMissing => return error.Aborted,
        // Every other failure gets an accurate, actionable diagnostic
        // (permissions, contention, …) instead of a blanket message.
        else => {
            lock_report.reportAcquireFailure(e, prefix);
            return error.Aborted;
        },
    };
    defer lk.release(ctx.io);

    // Everything above was read without the lock. A writer that landed in
    // the meantime has moved the row, the Cellar dir or the store; nothing
    // on disk has been touched yet, so refusing is free.
    if (!(kegRowStillCurrent(&db, name, current) catch |e| return abortRowRead(&db, name, e))) {
        output.err("{s} changed while waiting for the lock - re-run mt rollback", .{name});
        return error.Aborted;
    }

    // No parsed formula here, and the DB rows describe the version being
    // rolled away from — so read the target's own shipped formula source.
    var ph_buf: [512]u8 = undefined;
    const placeholder = storeKegPlaceholder(
        ctx.io,
        allocator,
        &ph_buf,
        prefix,
        target.sha256,
        name,
        target.pkg_version,
    );

    // Materialize before touching the current install: store entries are
    // on-disk input, so a corrupt one must not cost the user a working
    // version. Nothing is destroyed yet, so failure needs no restore.
    var tag_buf: [cellar_tag.buf_len]u8 = undefined;
    const keg = cellar.materializeWithCellar(
        ctx.io,
        allocator,
        prefix,
        target.sha256,
        name,
        target.pkg_version,
        storedCellarTag(ctx.io, prefix, target.sha256, &tag_buf),
        if (placeholder) |p| .{ .old = p.token, .new = p.value } else null,
        current.on_request,
    ) catch {
        output.err("Failed to materialize {s} {s} from store", .{ name, target.pkg_version });
        return error.Aborted;
    };
    defer allocator.free(keg.path);

    var linker = linker_mod.Linker.init(ctx.io, allocator, &db, prefix);
    const keg_only = storeKegOnly(ctx.io, allocator, prefix, target.sha256, name, target.pkg_version);
    const undo: Undo = .{
        .io = ctx.io,
        .db = &db,
        .linker = &linker,
        .prefix = prefix,
        .name = name,
        .keg_id = current.id,
        // So a failed swap can rebuild the current version's symlinks: the
        // filesystem half of the swap isn't covered by the DB transaction.
        .cellar_path = current.cellar_path,
        .bin_isolated = current.bin_isolated,
        .abandoned_pkg_version = target.pkg_version,
        .keg_only = keg_only,
    };

    // The target already sits under Cellar/ with no row pointing at it, so
    // a refused transaction must take it back down.
    db.beginTransaction() catch |txn_err| {
        output.err("Could not begin DB transaction for {s}: {s} ({s})", .{ name, @errorName(txn_err), db.errMsg() });
        cellar.remove(ctx.io, prefix, name, target.pkg_version) catch {};
        return error.Aborted;
    };

    swapKeg(&db, &linker, current.id, name, target, keg.path, current.bin_isolated, keg_only) catch {
        undo.run();
        output.err("Failed to record rollback of {s} in the database", .{name});
        return error.Aborted;
    };

    db.commit() catch {
        undo.run();
        output.err("Failed to commit rollback of {s}", .{name});
        return error.Aborted;
    };

    // Only now is the previous version expendable. pkg_version-aware so a
    // revision-bumped current keg dir (e.g. "1.9.2_2") doesn't linger.
    removeCurrentCellarDir(ctx.io, prefix, name, current.version, current.revision) catch {
        output.warn("Could not remove cellar entry for {s} {s}", .{ name, current_pkg_version });
    };

    // opt/ is a plain symlink, so it stays outside the transaction.
    linker.linkOpt(name, target.pkg_version) catch {
        output.warn("Could not create opt link for {s}", .{name});
    };

    // A rolled-back keg was current when the snapshot was warmed, so a
    // fresh file would keep hiding it from `mt outdated` and the TUI.
    reconcileOutdatedSnapshot(ctx.io, allocator, &db, .formulas, name, target.pkg_version);

    output.info("{s} rolled back to {s}", .{ name, target.pkg_version });
}

/// Record the rolled-back package in `{cache}/outdated.json` from what the
/// fresh API cache says is current; with nothing to say, drop the file so
/// the next reader re-audits. A MALT_CACHE the readers would refuse is
/// skipped, not fatal — the rollback has already committed.
fn reconcileOutdatedSnapshot(io: std.Io, allocator: std.mem.Allocator, db: *sqlite.Database, table: snap_mod.Table, name: []const u8, installed: []const u8) void {
    const cache_dir = atomic.maltCacheDirChecked(allocator) catch return;
    defer allocator.free(cache_dir);
    const kind: api_mod.BrewApi.Kind = switch (table) {
        .formulas => .formula,
        .casks => .cask,
    };
    // The audit resolves a tap package against its tap HEAD, never the core
    // API, so a same-named core document must not stand in for it.
    const latest = if (coreSourced(db, table, name)) outdated_mod.cachedLatest(io, allocator, cache_dir, kind, name) else null;
    defer if (latest) |l| allocator.free(l);
    snap_mod.reconcileEntry(io, allocator, cache_dir, table, name, .{ .moved = .{ .installed = installed, .latest = latest } });
}

/// Whether the installed row comes from the core API. Any doubt answers
/// "no": a dropped snapshot costs a re-audit, a wrong entry lies.
fn coreSourced(db: *sqlite.Database, table: snap_mod.Table, name: []const u8) bool {
    const sql = switch (table) {
        .formulas => "SELECT tap FROM kegs WHERE name = ?1 LIMIT 1;",
        .casks => "SELECT tap FROM casks WHERE token = ?1 LIMIT 1;",
    };
    var stmt = db.prepare(sql) catch return false;
    defer stmt.finalize();
    stmt.bindText(1, name) catch return false;
    if (!(stmt.step() catch false)) return false;
    const tap = stmt.columnText(0) orelse return true;
    return install_args_mod.isCoreTap(std.mem.sliceTo(tap, 0));
}

/// Point the keg at `target` inside the caller's transaction. `unlink`
/// deletes `links` rows, so all three steps have to share one transaction
/// or a mid-flight failure strands them.
fn swapKeg(
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    keg_id: i64,
    name: []const u8,
    target: Entry,
    keg_path: []const u8,
    bin_isolated: bool,
    keg_only: bool,
) !void {
    const held = linker_mod.isKegLinked(db, keg_id);
    try linker.unlink(keg_id);
    try retargetKegRow(db, keg_id, target.pkg_version, target.sha256, keg_path);
    if (try linker.relink(keg_path, name, keg_id, bin_isolated, keg_only, held)) {
        output.warn("{s}: another keg holds some of its links, so none were restored - run: mt link --overwrite {s}", .{ name, name });
    }
}

/// Everything needed to put the machine back the way it was when a swap
/// fails. One shape for both failure sites, so the recovery every rollback
/// depends on is exercised wherever it runs.
const Undo = struct {
    io: std.Io,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    name: []const u8,
    keg_id: i64,
    cellar_path: []const u8,
    bin_isolated: bool,
    abandoned_pkg_version: []const u8,
    keg_only: bool,

    fn run(self: Undo) void {
        // Drop whatever links the swap managed to write before rolling the
        // DB back: the filesystem isn't transactional, so the rows would
        // come back without the symlinks they describe going away.
        self.linker.unlink(self.keg_id) catch {};
        self.db.rollback();
        if (self.cellar_path.len > 0) {
            const held = linker_mod.isKegLinked(self.db, self.keg_id);
            if (self.linker.relink(self.cellar_path, self.name, self.keg_id, self.bin_isolated, self.keg_only, held)) |skipped| {
                if (skipped) output.warn("{s}: another keg holds some of its links, so none were restored - run: mt link --overwrite {s}", .{ self.name, self.name });
            } else |_| {
                output.err("CRITICAL: could not restore symlinks for {s} - run: mt link {s}", .{ self.name, self.name });
            }
        }
        cellar.remove(self.io, self.prefix, self.name, self.abandoned_pkg_version) catch {};
    }
};

/// Handle the cask side of `mt rollback`. Mirrors the keg flow:
///   - `--list` prints retained versions (excluding current).
///   - `--to <ver>` and the default selection refuse with a clear
///     diagnostic until per-version artefact retention lands in the
///     install path; `--list` is fully wired in the meantime.
fn dispatchCask(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    token: []const u8,
    parsed: ParsedArgs,
) !void {
    const cur_ver_opt = currentCaskVersion(allocator, db, token);
    defer if (cur_ver_opt) |v| allocator.free(v);

    // `--to <current>` is a no-op only while its files exist: a failed
    // upgrade can leave the row current and the app gone.
    var restore_current = false;
    if (parsed.to_version) |req| {
        if (cur_ver_opt) |cv| {
            if (std.mem.eql(u8, req, cv)) {
                if (parsed.list_mode or !try currentFilesGone(ctx.io, allocator, db, token)) {
                    output.info("{s} is already at {s}", .{ token, cv });
                    return;
                }
                restore_current = true;
            }
        }
    }

    var entries = try collectCaskEntries(allocator, db, token, cur_ver_opt);
    defer freeEntries(allocator, &entries);

    if (parsed.list_mode) {
        return printListing(allocator, token, entries.items);
    }

    // No older version and the files are gone: restore the current one.
    if (parsed.to_version == null and entries.items.len == 0 and cur_ver_opt != null) {
        restore_current = try currentFilesGone(ctx.io, allocator, db, token);
    }

    if (entries.items.len == 0 and !restore_current) {
        output.err("No previous version found for {s}", .{token});
        if (cur_ver_opt) |cv| {
            output.info("the cask history only contains the current version ({s})", .{cv});
        }
        output.info("cask versions accumulate on future installs; upgrade {s} to populate history", .{token});
        return error.Aborted;
    }

    // Resolve the target version: `--to <ver>` or default (newest).
    const target_pkg_version = blk: {
        if (restore_current) break :blk cur_ver_opt.?;
        if (parsed.to_version) |req| {
            const idx = selectTargetIndex(entries.items, req) catch {
                notInCaskHistory(token, req);
                try printListing(allocator, token, entries.items);
                return error.Aborted;
            };
            break :blk entries.items[idx].pkg_version;
        }
        break :blk entries.items[0].pkg_version;
    };

    try requireUnpinnedConsent(allocator, db, token, target_pkg_version, parsed.allow_unpinned);

    const cur_ver_str = cur_ver_opt orelse "unknown";
    if (restore_current) {
        output.info("Restoring {s} {s}: it is recorded as installed, but its files are missing", .{ token, target_pkg_version });
    } else {
        output.info("Rolling back {s}: {s} -> {s}", .{ token, cur_ver_str, target_pkg_version });
    }

    if (parsed.dry_run) {
        output.info("Dry run: would reinstall {s} {s} from cask history", .{ token, target_pkg_version });
        return;
    }

    // A PKG-cask rollback re-runs `sudo installer -target /`. Gate it before the
    // lock + reinstall so a refusal off a TTY changes nothing on disk.
    const target_is_pkg = blk: {
        var row = (cask_mod.lookupCaskVersion(allocator, db, token, target_pkg_version) catch null) orelse break :blk false;
        defer row.deinit(allocator);
        break :blk cask_mod.artifactTypeFromTag(row.artifact_type) == .pkg;
    };
    if (target_is_pkg) {
        output.warn("{s} is a PKG cask and requires sudo to install via macOS Installer.", .{token});
        if (!install_mod.confirmPkgSudo(token)) return error.Aborted;
    }

    const prefix = atomic.maltPrefixOrAbort();

    // Serialize the uninstall+reinstall on the prefix lock, exactly like the
    // keg path — acquired only after the read-only early returns so --list and
    // --dry-run stay lock-free.
    var lock_buf: [512]u8 = undefined;
    const lock_path = std.mem.print(&lock_buf, "{s}/db/malt.lock", .{prefix}) catch return error.Aborted;
    var lk = lock_mod.LockFile.acquire(ctx.io, lock_path, 30000) catch |e| switch (e) {
        // The DB is already open here, so db/ exists — DirMissing can't occur.
        error.DirMissing => return error.Aborted,
        // Every other failure gets an accurate, actionable diagnostic
        // (permissions, contention, …) instead of a blanket message.
        else => {
            lock_report.reportAcquireFailure(e, prefix);
            return error.Aborted;
        },
    };
    defer lk.release(ctx.io);

    // The decision was made before the wait; an upgrade that landed since
    // would be overwritten by the old version.
    const unchanged = if (cur_ver_opt) |cur|
        (if (restore_current) try restoreStillNeeded(ctx.io, allocator, db, token, target_pkg_version) else caskRowAt(allocator, db, token, cur))
    else
        true;
    if (!unchanged) {
        output.err("{s} changed while waiting for the lock - re-run mt rollback", .{token});
        return error.Aborted;
    }

    const cache_dir = atomic.maltCacheDir(allocator) catch {
        output.err("Failed to resolve cache directory", .{});
        return error.Aborted;
    };
    defer allocator.free(cache_dir);
    artefact_cache.adoptLegacy(ctx.io, prefix, cache_dir);
    var installer = cask_mod.CaskInstaller.init(ctx.io, ctx.environ, allocator, db, prefix, cache_dir);
    installer.offline = ctx.offline;
    // The outgoing version is uninstalled by the swap, so its stored
    // uninstall steps run around it; the target version's own steps are not
    // on record, so nothing runs for it.
    var flight = post_install_mod.Flight.init(allocator);
    defer flight.deinit();
    installer.flight = flight.sink();
    // Nothing leaves on a restore, and a postflight step could undo it.
    var stored = if (restore_current) null else post_install_mod.storedFlight(db, allocator, token, install_sink_mod.terminal);
    defer if (stored) |*s| s.deinit();
    if (stored) |*s| if (cur_ver_opt) |cur| {
        if (!flight.runPhase(&installer, token, cur, s.get(.uninstall_preflight), .uninstall_preflight, install_sink_mod.terminal)) return error.Aborted;
        flight.runUninstallMode(&installer, token, cur, s, install_sink_mod.terminal);
    };
    installer.reinstallFromHistory(token, target_pkg_version) catch |e| switch (e) {
        // The version is back and recorded; only its links are missing.
        error.LinksIncomplete => output.warn("{s} {s} is in place, but its command-line links could not be created", .{ token, target_pkg_version }),
        // The current version stays; only the rollback stopped. Exit 130,
        // the same as uninstall, restore, purge and bundle.
        error.UserInterrupted => {
            output.warn("Interrupted.", .{});
            return error.UserInterrupted;
        },
        else => {
            output.err("failed to reinstall {s} {s} ({s})", .{ token, target_pkg_version, install_mod.installErrorText(e) });
            if (installer.conflictPath()) |p| output.err("{s} is not this cask's link; remove it first", .{p});
            return error.Aborted;
        },
    };
    if (stored) |*s| if (cur_ver_opt) |cur| {
        _ = flight.runPhase(&installer, token, cur, s.get(.uninstall_postflight), .uninstall_postflight, install_sink_mod.terminal);
    };
    // See the keg path: the downgraded cask is not in the snapshot to prune.
    reconcileOutdatedSnapshot(ctx.io, allocator, db, .casks, token, target_pkg_version);
    output.info("{s} {s} {s}", .{ token, if (restore_current) "restored to" else "rolled back to", target_pkg_version });
    install_mod.warnSkippedLicense(&installer, token, install_sink_mod.terminal);
    install_mod.warnMissingPkgSpec(&installer, token, target_pkg_version, install_sink_mod.terminal);
}

/// True while the row still names `version` and its files are still gone.
pub fn restoreStillNeeded(io: std.Io, allocator: std.mem.Allocator, db: *sqlite.Database, token: []const u8, version: []const u8) error{Aborted}!bool {
    if (!caskRowAt(allocator, db, token, version)) return false;
    return currentFilesGone(io, allocator, db, token);
}

/// True while the row still names `version`.
pub fn caskRowAt(allocator: std.mem.Allocator, db: *sqlite.Database, token: []const u8, version: []const u8) bool {
    const now = currentCaskVersion(allocator, db, token) orelse return false;
    defer allocator.free(now);
    return std.mem.eql(u8, now, version);
}

/// A tap cask with no digest installs whatever the server sends, so rolling
/// back to it needs the same consent as installing it. An API cask never
/// needed it, and the put-back of a failed upgrade does not come through here.
fn requireUnpinnedConsent(allocator: std.mem.Allocator, db: *sqlite.Database, token: []const u8, version: []const u8, allowed: bool) error{Aborted}!void {
    // A read error must not open the gate.
    const row = (cask_mod.lookupInstalledChecked(db, token) catch |e| {
        output.err("cannot read {s}: {s}", .{ token, cask_mod.lookupDetail(e, db) });
        return error.Aborted;
    }) orelse return;
    if (row.tap() == null) return;
    var hist = (cask_mod.lookupCaskVersion(allocator, db, token, version) catch {
        output.err("cannot read the history of {s}: {s}", .{ token, db.errMsg() });
        return error.Aborted;
    }) orelse return;
    defer hist.deinit(allocator);
    if (cask_mod.artifactIntegrity(hist.sha256) != .transport_only) return;
    // Root would run an installer that only TLS protects; install refuses it too.
    if (cask_mod.artifactTypeFromTag(hist.artifact_type) == .pkg) {
        output.err("{s} {s} is a pkg with no sha256; malt does not run it as root", .{ token, version });
        return error.Aborted;
    }
    if (!allowed) {
        output.err("{s} {s} declares sha256 :no_check; pass --allow-unpinned to roll it back unverified", .{ token, version });
        return error.Aborted;
    }
    install_local.warnUnverified(token);
}

fn notInCaskHistory(token: []const u8, version: []const u8) void {
    output.err("{s} {s} is not in the cask history", .{ token, version });
}

test "requireUnpinnedConsent refuses when the cask row cannot be read" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    // No schema: the read fails, and a read error must not open the gate.
    try testing.expectError(error.Aborted, requireUnpinnedConsent(testing.allocator, &db, "box", "1.0", true));
    try db.exec("CREATE TABLE casks (token TEXT, version TEXT, app_path TEXT, tap TEXT);");
    try db.exec("INSERT INTO casks(token,version,tap) VALUES('box','2.0','u/r');");
    // The history table is missing: the second read fails the same way.
    try testing.expectError(error.Aborted, requireUnpinnedConsent(testing.allocator, &db, "box", "1.0", true));
}

/// True when the installed version's files are gone. An unreadable path is
/// an error, not "present": that would be the same false success.
fn currentFilesGone(io: std.Io, allocator: std.mem.Allocator, db: *sqlite.Database, token: []const u8) error{Aborted}!bool {
    // Other commands report an unreadable row.
    const row = (cask_mod.lookupInstalledChecked(db, token) catch return false) orelse return false;
    var hist = cask_mod.lookupCaskVersion(allocator, db, token, row.version()) catch null;
    defer if (hist) |*h| h.deinit(allocator);
    // A row with no usable history (an old backfill) still records a pkg's cached installer.
    const is_pkg = if (hist) |h| cask_mod.artifactTypeFromTag(h.artifact_type) == .pkg else if (row.appPath()) |p| std.mem.endsWith(u8, p, ".pkg") else false;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const prefix = atomic.maltPrefixOrAbort();
    const probe = cask_mod.placedProbePath(&row, prefix, token, is_pkg, &buf) orelse return false;
    var gone = cask_mod.pathGone(io, probe) catch |e| {
        output.err("cannot check {s}: {s}", .{ probe, @errorName(e) });
        return error.Aborted;
    };
    // A failed copy or delete can leave an empty app directory. A pkg's probe
    // dir holds only malt's own link records, never the payload.
    if (!gone and !is_pkg) gone = cask_mod.goneOrEmptyDir(io, probe);
    if (gone and hist == null) {
        notInCaskHistory(token, row.version());
        return error.Aborted;
    }
    return gone;
}

/// Read the currently-installed cask version for `token` so the rollback
/// listing can exclude it the same way the keg listing excludes the
/// current keg. Returns null when the cask is absent or unreadable.
/// Caller owns the returned slice and must `allocator.free` it.
pub fn currentCaskVersion(allocator: std.mem.Allocator, db: *sqlite.Database, token: []const u8) ?[]u8 {
    var stmt = db.prepare("SELECT version FROM casks WHERE token = ?1 LIMIT 1;") catch return null;
    defer stmt.finalize();
    stmt.bindText(1, token) catch return null;
    if (!(stmt.step() catch false)) return null;
    const ver_ptr = stmt.columnText(0) orelse return null;
    return allocator.dupe(u8, std.mem.sliceTo(ver_ptr, 0)) catch null;
}

/// Collect rollback candidates for a cask from the `cask_versions`
/// history table. `skip_version`, when non-null, drops the row matching
/// it (typically the currently-installed version). Result sorted
/// newest-first by `installed_at`. Caller owns the inner slices + list
/// and releases via `freeEntries`.
pub fn collectCaskEntries(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    token: []const u8,
    skip_version: ?[]const u8,
) CollectError!std.ArrayList(Entry) {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer freeEntries(allocator, &entries);

    var stmt = db.prepare(
        \\SELECT version, sha256, strftime('%s', installed_at) AS ts
        \\FROM cask_versions WHERE token = ?1
        \\ORDER BY installed_at DESC;
    ) catch return CollectError.StoreUnreadable;
    defer stmt.finalize();
    stmt.bindText(1, token) catch return CollectError.StoreUnreadable;

    while (stmt.step() catch false) {
        const ver_ptr = stmt.columnText(0) orelse continue;
        const ver_slice = std.mem.sliceTo(ver_ptr, 0);
        if (skip_version) |skip| {
            if (std.mem.eql(u8, ver_slice, skip)) continue;
        }

        // sha256 is nullable on the casks side; surface "" so the printer
        // doesn't emit a trailing parenthetical that looks like a bug.
        const sha_slice: []const u8 = if (stmt.columnText(1)) |s| std.mem.sliceTo(s, 0) else "";
        // strftime('%s', ...) returns text; parse → seconds → ns to fit
        // the keg-side Entry's `mtime_ns` field.
        const ts_secs: i128 = if (stmt.columnText(2)) |t| std.fmt.parseInt(i128, std.mem.sliceTo(t, 0), 10) catch 0 else 0;

        const ver_dup = allocator.dupe(u8, ver_slice) catch return CollectError.OutOfMemory;
        errdefer allocator.free(ver_dup);
        const sha_dup = allocator.dupe(u8, sha_slice) catch return CollectError.OutOfMemory;
        errdefer allocator.free(sha_dup);
        try entries.append(allocator, .{
            .sha256 = sha_dup,
            .pkg_version = ver_dup,
            .mtime_ns = ts_secs * std.time.ns_per_s,
        });
    }
    return entries;
}

/// Wipe the on-disk Cellar dir for a keg currently at `version`/`revision`.
/// The dir is named after the pkg_version label (e.g. "1.9.2_2"), so the
/// suffix has to be reconstructed here — handing `cellar.remove` the bare
/// upstream `version` would orphan a revision-bumped keg.
pub fn removeCurrentCellarDir(
    io: std.Io,
    prefix: []const u8,
    name: []const u8,
    version: []const u8,
    revision: i64,
) cellar.CellarError!void {
    var pkgver_buf: [128]u8 = undefined;
    const pkg_version = formula_mod.pkgVersion(&pkgver_buf, version, revision) catch version;
    return cellar.remove(io, prefix, name, pkg_version);
}

/// The keg row rollback swaps away from, copied out of its statement so the
/// connection holds no read snapshot while it waits for the lock.
const CurrentKeg = struct {
    id: i64,
    version: []const u8,
    revision: i64,
    cellar_path: []const u8,
    bin_isolated: bool,
    on_request: bool,

    fn eql(a: CurrentKeg, b: CurrentKeg) bool {
        return a.id == b.id and a.revision == b.revision and
            a.bin_isolated == b.bin_isolated and a.on_request == b.on_request and
            std.mem.eql(u8, a.version, b.version) and std.mem.eql(u8, a.cellar_path, b.cellar_path);
    }
};

/// Newest keg row for `name`, or null when none is installed.
fn readCurrentKeg(db: *sqlite.Database, name: []const u8, ver_buf: []u8, cellar_buf: []u8) !?CurrentKeg {
    var stmt = try db.prepare(
        "SELECT id, version, revision, store_sha256, cellar_path, bin_isolated, install_reason FROM kegs WHERE name = ?1 ORDER BY installed_at DESC LIMIT 1;",
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    if (!(try stmt.step())) return null;

    const ver = if (stmt.columnText(1)) |v| std.mem.sliceTo(v, 0) else "unknown";
    const cellar_path = if (stmt.columnText(4)) |c| std.mem.sliceTo(c, 0) else "";
    return .{
        .id = stmt.columnInt(0),
        .version = try std.mem.print(ver_buf, "{s}", .{ver}),
        .revision = stmt.columnInt(2),
        .cellar_path = try std.mem.print(cellar_buf, "{s}", .{cellar_path}),
        .bin_isolated = stmt.columnInt(5) != 0,
        // The row keeps its reason across the swap, so the receipt must too.
        .on_request = if (stmt.columnText(6)) |r| !std.mem.eql(u8, std.mem.sliceTo(r, 0), "dependency") else true,
    };
}

/// A row that cannot be read is not a row that changed: say what failed so
/// the user is not sent to re-run into the same error.
fn abortRowRead(db: *sqlite.Database, name: []const u8, e: anyerror) error{Aborted} {
    switch (e) {
        // A copy buffer overflowed; SQLite has nothing to add.
        error.NoSpaceLeft => output.err("{s}: version is too long to roll back", .{name}),
        else => output.err("Could not read the keg row for {s}: {s} ({s})", .{ name, @errorName(e), db.errMsg() }),
    }
    return error.Aborted;
}

/// True while `name`'s newest keg row still reads as `seen`. Any concurrent
/// install, upgrade, migrate or link moves at least one of those columns,
/// so one read is enough to catch a writer that beat us to the lock.
pub fn kegRowStillCurrent(db: *sqlite.Database, name: []const u8, seen: CurrentKeg) !bool {
    var ver_buf: [128]u8 = undefined;
    var cellar_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const now = (try readCurrentKeg(db, name, &ver_buf, &cellar_buf)) orelse return false;
    return now.eql(seen);
}

/// Returns the `pinned` flag of the keg row identified by `keg_id`, or
/// false if the row is missing or the read fails. Pub for tests; used
/// inside `execute` to snapshot the hold across a DELETE/INSERT swap.
pub fn capturePinnedById(db: *sqlite.Database, keg_id: i64) bool {
    var stmt = db.prepare("SELECT pinned FROM kegs WHERE id = ?1 LIMIT 1;") catch return false;
    defer stmt.finalize();
    stmt.bindInt(1, keg_id) catch return false;
    if (!(stmt.step() catch false)) return false;
    return stmt.columnBool(0);
}

/// Point the keg row identified by `keg_id` at `pkg_version` (the on-disk
/// label, e.g. "1.9.2_2"), splitting the label back into version + revision
/// so the row reflects the rolled-back keg's true revision instead of
/// silently writing 0. Updating in place rather than swapping the row keeps
/// its id, so the `links` and `dependencies` rows hanging off it - and every
/// column that records user intent - survive without being re-derived.
/// The tap commit is dropped: the store entry has none of its own, and a
/// stale one would let the next upgrade call this keg current.
/// Caller owns the surrounding transaction.
pub fn retargetKegRow(
    db: *sqlite.Database,
    keg_id: i64,
    pkg_version: []const u8,
    store_sha256: []const u8,
    cellar_path: []const u8,
) !void {
    const parsed = formula_mod.parsePkgVersion(pkg_version);

    var up = try db.prepare(
        \\UPDATE kegs
        \\SET version = ?1, revision = ?2, store_sha256 = ?3, cellar_path = ?4,
        \\    installed_at = datetime('now'), tap_commit_sha = NULL
        \\WHERE id = ?5;
    );
    defer up.finalize();
    try up.bindText(1, parsed.version);
    try up.bindInt(2, parsed.revision);
    try up.bindText(3, store_sha256);
    try up.bindText(4, cellar_path);
    try up.bindInt(5, keg_id);
    _ = try up.step();
}

/// A single rolled-back-to candidate discovered in the malt store.
/// Slices are allocator-owned; `freeEntries` releases them.
pub const Entry = struct {
    sha256: []const u8,
    pkg_version: []const u8,
    mtime_ns: i128,
};

pub const CollectError = error{StoreUnreadable} || std.mem.Allocator.Error;

/// Scan `<prefix>/store/<sha>/<name>/<pkg_version>/` and collect every
/// rollback candidate for `name`. `skip_pkg_version`, when non-null,
/// drops the entry whose pkg_version matches it (typically the currently
/// installed version). Returned list is sorted newest-first by mtime.
/// Caller owns the inner slices and the list; release via `freeEntries`.
pub fn collectEntries(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    name: []const u8,
    skip_pkg_version: ?[]const u8,
) CollectError!std.ArrayList(Entry) {
    var store_buf: [512]u8 = undefined;
    const store_dir_path = std.mem.print(&store_buf, "{s}/store", .{prefix}) catch
        return CollectError.StoreUnreadable;

    var store_dir = std.Io.Dir.openDirAbsolute(io, store_dir_path, .{ .iterate = true }) catch
        return CollectError.StoreUnreadable;
    defer store_dir.close(io);

    var entries: std.ArrayList(Entry) = .empty;
    errdefer freeEntries(allocator, &entries);

    var iter = store_dir.iterate();
    while (iter.next(io) catch null) |sha_entry| {
        if (sha_entry.kind != .directory) continue;

        // Each <sha> may carry a <sha>/<name>/<pkg_version>/ pair; skip when the
        // package isn't represented here.
        var name_buf: [512]u8 = undefined;
        const name_path = std.mem.print(&name_buf, "{s}/{s}/{s}", .{ store_dir_path, sha_entry.name, name }) catch continue;

        var name_dir = std.Io.Dir.openDirAbsolute(io, name_path, .{ .iterate = true }) catch continue;
        defer name_dir.close(io);

        var ver_iter = name_dir.iterate();
        while (ver_iter.next(io) catch null) |ver_entry| {
            if (ver_entry.kind != .directory) continue;
            if (skip_pkg_version) |skip| {
                if (std.mem.eql(u8, ver_entry.name, skip)) continue;
            }

            const stat = name_dir.statFile(io, ver_entry.name, .{}) catch continue;
            const sha_dup = allocator.dupe(u8, sha_entry.name) catch return CollectError.OutOfMemory;
            errdefer allocator.free(sha_dup);
            const ver_dup = allocator.dupe(u8, ver_entry.name) catch return CollectError.OutOfMemory;
            errdefer allocator.free(ver_dup);
            try entries.append(allocator, .{
                .sha256 = sha_dup,
                .pkg_version = ver_dup,
                .mtime_ns = stat.mtime.nanoseconds,
            });
        }
    }

    std.mem.sort(Entry, entries.items, {}, struct {
        fn cmp(_: void, a: Entry, b: Entry) bool {
            return a.mtime_ns > b.mtime_ns;
        }
    }.cmp);
    return entries;
}

/// Flush `entries` to stdout in the format selected by `output.isJson()`.
/// Routes through `output.writeStdoutAll` so test captures see the bytes.
fn printListing(
    allocator: std.mem.Allocator,
    name: []const u8,
    entries: []const Entry,
) !void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    if (output.isJson()) {
        try writeListJson(&aw.writer, name, entries);
    } else {
        try writeListHuman(&aw.writer, name, entries, color.isColorEnabledFor(.stdout));
    }
    output.writeStdoutAll(aw.written());
}

/// Release every owned slice in `entries.items`, then deinit the list itself.
pub fn freeEntries(allocator: std.mem.Allocator, entries: *std.ArrayList(Entry)) void {
    for (entries.items) |e| {
        allocator.free(e.sha256);
        allocator.free(e.pkg_version);
    }
    entries.deinit(allocator);
}

pub const SelectError = error{NotFound};

/// Pick the rollback target. With `requested_version == null` returns the
/// newest entry (index 0 of a list pre-sorted newest-first). With a
/// requested version, returns the first entry whose `pkg_version`
/// matches exactly. `NotFound` covers both the empty-list-default case
/// and a requested version that is absent from the store.
pub fn selectTargetIndex(entries: []const Entry, requested_version: ?[]const u8) SelectError!usize {
    if (requested_version) |v| {
        for (entries, 0..) |e, i| {
            if (std.mem.eql(u8, e.pkg_version, v)) return i;
        }
        return SelectError.NotFound;
    }
    if (entries.len == 0) return SelectError.NotFound;
    return 0;
}

/// `--list` human format: header + one bulleted row per entry, matching
/// the `mt list --versions` shape. Caller supplies entries already sorted
/// newest-first. With `colorize=false` the output stays plain ASCII (no
/// ANSI) so test golden checks are stable.
pub fn writeListHuman(
    w: *std.Io.Writer,
    name: []const u8,
    entries: []const Entry,
    colorize: bool,
) !void {
    try w.writeAll("Available rollback versions for ");
    if (colorize) try w.writeAll(color.Style.bold.code());
    try w.writeAll(name);
    if (colorize) try w.writeAll(color.Style.reset.code());
    if (entries.len == 0) {
        try w.writeAll(": none\n");
        return;
    }
    try w.writeAll(" (newest first):\n");

    var scratch: [32]u8 = undefined;
    for (entries) |e| {
        // Bullet prefix mirrors `mt list`'s row marker for visual parity.
        if (colorize) try w.writeAll(color.SemanticStyle.info.code());
        try w.writeAll("  ▸ ");
        if (colorize) try w.writeAll(color.Style.reset.code());

        try w.writeAll(e.pkg_version);

        if (colorize) try w.writeAll(color.SemanticStyle.detail.code());
        try w.writeAll(" (");
        try w.writeAll(e.sha256);
        try w.writeAll(")  ");
        const iso = try formatIso8601(&scratch, e.mtime_ns);
        try w.writeAll(iso);
        if (colorize) try w.writeAll(color.Style.reset.code());
        try w.writeAll("\n");
    }
}

/// Render `mtime_ns` (unix nanoseconds) as `YYYY-MM-DDTHH:MM:SSZ` into `buf`.
/// Negative values clamp to the epoch so a missing/bogus mtime renders as
/// `1970-01-01T00:00:00Z` instead of corrupting the listing.
fn formatIso8601(buf: []u8, mtime_ns: i128) ![]const u8 {
    const secs: i64 = @intCast(@max(@divTrunc(mtime_ns, std.time.ns_per_s), 0));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs) };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_of_month: u16 = @as(u16, month_day.day_index) + 1;
    return std.mem.print(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z",
        .{
            year_day.year,
            month_day.month.numeric(),
            day_of_month,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
        },
    );
}

/// `--list` JSON shape: `{"name":"<pkg>","entries":[{"sha256":..,"version":..,"mtime":..},...]}`.
/// `mtime` is unix seconds (integer) so consumers don't have to parse ns precision.
pub fn writeListJson(w: *std.Io.Writer, name: []const u8, entries: []const Entry) !void {
    try w.writeAll("{\"name\":");
    try output.jsonStr(w, name);
    try w.writeAll(",\"entries\":");
    try writeEntriesJsonArray(w, entries);
    try w.writeAll("}\n");
}

/// Just the `[{sha256,version,mtime}, ...]` array. Shared so `mt info`
/// can splice the rollback-list shape into its installed-package JSON
/// without rewriting the encoder — one source of truth for downstream
/// consumers that already parse `mt rollback --list --json`.
pub fn writeEntriesJsonArray(w: *std.Io.Writer, entries: []const Entry) !void {
    try w.writeAll("[");
    for (entries, 0..) |e, i| {
        if (i != 0) try w.writeAll(",");
        try w.writeAll("{\"sha256\":");
        try output.jsonStr(w, e.sha256);
        try w.writeAll(",\"version\":");
        try output.jsonStr(w, e.pkg_version);
        const secs: i64 = @intCast(@divTrunc(e.mtime_ns, std.time.ns_per_s));
        var buf: [32]u8 = undefined;
        const s = try std.mem.print(&buf, ",\"mtime\":{d}", .{secs});
        try w.writeAll(s);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

const testing = std.testing;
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

// --- parseArgs ----------------------------------------------------------

test "parseArgs accepts a bare package name" {
    const p = try parseArgs(&.{"wget"});
    try testing.expect(p.name != null);
    try testing.expectEqualStrings("wget", p.name.?);
    try testing.expect(!p.list_mode);
    try testing.expect(p.to_version == null);
}

test "parseArgs recognises --list anywhere in argv" {
    const p_pre = try parseArgs(&.{ "--list", "wget" });
    try testing.expect(p_pre.list_mode);
    try testing.expectEqualStrings("wget", p_pre.name.?);

    const p_post = try parseArgs(&.{ "wget", "--list" });
    try testing.expect(p_post.list_mode);
    try testing.expectEqualStrings("wget", p_post.name.?);
}

test "parseArgs reads --to <version> as a separated pair" {
    const p = try parseArgs(&.{ "--to", "1.23", "wget" });
    try testing.expect(p.to_version != null);
    try testing.expectEqualStrings("1.23", p.to_version.?);
    try testing.expectEqualStrings("wget", p.name.?);
}

test "parseArgs reads --to=<version> as a joined pair" {
    const p = try parseArgs(&.{ "--to=1.23", "wget" });
    try testing.expectEqualStrings("1.23", p.to_version.?);
    try testing.expectEqualStrings("wget", p.name.?);
}

test "parseArgs rejects --to without a value" {
    try testing.expectError(error.Aborted, parseArgs(&.{ "wget", "--to" }));
}

test "parseArgs rejects unknown flags" {
    try testing.expectError(error.Aborted, parseArgs(&.{ "wget", "--nope" }));
}

test "parseArgs picks the first non-flag arg as the package name" {
    // Belt-and-braces guard for the "--to <ver> <pkg>" shape: the version
    // value must not be reused as the package name on the next loop pass.
    const p = try parseArgs(&.{ "--to", "1.23", "wget", "extra" });
    try testing.expectEqualStrings("1.23", p.to_version.?);
    try testing.expectEqualStrings("wget", p.name.?);
}

test "parseArgs picks up --dry-run regardless of position" {
    const p = try parseArgs(&.{ "--dry-run", "wget" });
    try testing.expect(p.dry_run);
}

test "parseArgs reads both spellings of each kind flag" {
    const bare = try parseArgs(&.{"wget"});
    try testing.expect(!bare.force_cask and !bare.force_formula);

    inline for (.{ "--cask", "--casks" }) |flag| {
        const p = try parseArgs(&.{ "wget", flag });
        try testing.expect(p.force_cask and !p.force_formula);
        try testing.expectEqualStrings("wget", p.name.?);
    }
    inline for (.{ "--formula", "--formulae" }) |flag| {
        const p = try parseArgs(&.{ flag, "wget" });
        try testing.expect(p.force_formula and !p.force_cask);
    }
}

// --- formatIso8601 -------------------------------------------------------

test "formatIso8601 renders the unix epoch as 1970-01-01T00:00:00Z" {
    var buf: [32]u8 = undefined;
    const s = try formatIso8601(&buf, 0);
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", s);
}

test "formatIso8601 clamps negative mtimes to the epoch" {
    // A pathological store entry with a pre-epoch mtime must not corrupt
    // the listing — the worst case is a noisy "1970-..." row.
    var buf: [32]u8 = undefined;
    const s = try formatIso8601(&buf, -1);
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", s);
}

test "formatIso8601 zero-pads single-digit fields" {
    var buf: [32]u8 = undefined;
    // 2009-02-13T23:31:30Z
    const s = try formatIso8601(&buf, 1_234_567_890 * @as(i128, std.time.ns_per_s));
    try testing.expectEqualStrings("2009-02-13T23:31:30Z", s);
}

// --- writeListJson ------------------------------------------------------

test "writeListJson emits the documented shape" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    const ns_per_s: i128 = std.time.ns_per_s;
    const entries = [_]Entry{
        .{ .sha256 = "aaa", .pkg_version = "1.24", .mtime_ns = 1_700_000_000 * ns_per_s },
        .{ .sha256 = "bbb", .pkg_version = "1.23", .mtime_ns = 1_699_000_000 * ns_per_s },
    };

    try writeListJson(&aw.writer, "wget", &entries);
    try testing.expectEqualStrings(
        "{\"name\":\"wget\",\"entries\":[" ++
            "{\"sha256\":\"aaa\",\"version\":\"1.24\",\"mtime\":1700000000}," ++
            "{\"sha256\":\"bbb\",\"version\":\"1.23\",\"mtime\":1699000000}" ++
            "]}\n",
        aw.written(),
    );
}

test "writeListJson with no entries emits an empty array" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeListJson(&aw.writer, "wget", &.{});
    try testing.expectEqualStrings("{\"name\":\"wget\",\"entries\":[]}\n", aw.written());
}

test "writeEntriesJsonArray emits a bare array compatible with rollback-list entries[]" {
    // The array is the splice point: `mt info` reuses it inside its own
    // object so downstream consumers can parse one shape across both
    // commands. Pinning the bytes here prevents drift between the
    // splice site and `writeListJson`'s consumers.
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    const ns_per_s: i128 = std.time.ns_per_s;
    const entries = [_]Entry{
        .{ .sha256 = "aaa", .pkg_version = "1.24", .mtime_ns = 1_700_000_000 * ns_per_s },
    };
    try writeEntriesJsonArray(&aw.writer, &entries);
    try testing.expectEqualStrings(
        "[{\"sha256\":\"aaa\",\"version\":\"1.24\",\"mtime\":1700000000}]",
        aw.written(),
    );
}

test "writeEntriesJsonArray emits [] when empty" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeEntriesJsonArray(&aw.writer, &.{});
    try testing.expectEqualStrings("[]", aw.written());
}

/// Resolve a store keg's placeholder from the formula source its bottle ships
/// at `.brew/<name>.rb`. Best-effort: null leaves the token in place, which
/// doctor's placeholder check then reports.
fn storeKegPlaceholder(
    io: std.Io,
    allocator: std.mem.Allocator,
    buf: []u8,
    prefix: []const u8,
    sha256: []const u8,
    name: []const u8,
    pkg_version: []const u8,
) ?formula_mod.Placeholder {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const keg_path = std.mem.print(
        &path_buf,
        "{s}/store/{s}/{s}/{s}",
        .{ prefix, sha256, name, pkg_version },
    ) catch return null;

    const src = formula_mod.readKegSource(io, allocator, keg_path, name) orelse return null;
    defer allocator.free(src);

    var dep_buf: [64][]const u8 = undefined;
    const deps = formula_mod.declaredDependencies(&dep_buf, src);
    return formula_mod.dependencyPlaceholder(buf, prefix, deps);
}

/// The cellar tag recorded beside the store entry when it was made. Empty
/// when the entry predates the file or the file is unusable: relocation
/// then guesses the build prefix and saves no snapshot.
pub fn storedCellarTag(io: std.Io, prefix: []const u8, sha256: []const u8, buf: *[cellar_tag.buf_len]u8) []const u8 {
    var entry_buf: [store_path.entry_buf_len]u8 = undefined;
    const entry = store_path.entry(&entry_buf, prefix, sha256) catch return "";
    return cellar_tag.read(io, entry, sha256, buf) orelse "";
}

/// Whether the target's own shipped formula source declares it keg-only.
/// Unreadable source reads as linked, the behaviour before this check.
fn storeKegOnly(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    sha256: []const u8,
    name: []const u8,
    pkg_version: []const u8,
) bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const keg_path = std.mem.print(
        &path_buf,
        "{s}/store/{s}/{s}/{s}",
        .{ prefix, sha256, name, pkg_version },
    ) catch return false;
    const src = formula_mod.readKegSource(io, allocator, keg_path, name) orelse return false;
    defer allocator.free(src);
    return formula_mod.declaresKegOnly(src);
}

/// Seed a `<prefix>/store/<sha>/<name>/<pkg_version>/INSTALL_RECEIPT.json`
/// tree. `delay_ms_after` lets the caller force monotonically increasing
/// mtimes across calls without depending on filesystem timer resolution
/// (HFS+/APFS round to seconds).
fn seedStoreEntry(
    io: std.Io,
    prefix: []const u8,
    sha: []const u8,
    name: []const u8,
    pkg_version: []const u8,
    delay_ms_after: u64,
) !void {
    var buf: [512]u8 = undefined;
    const dir = try std.mem.print(&buf, "{s}/store/{s}/{s}/{s}", .{ prefix, sha, name, pkg_version });
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var f_buf: [600]u8 = undefined;
    const file_path = try std.mem.print(&f_buf, "{s}/INSTALL_RECEIPT.json", .{dir});
    const f = try std.Io.Dir.createFileAbsolute(io, file_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, "{}");

    if (delay_ms_after > 0) {
        std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(delay_ms_after * std.time.ns_per_ms)), .awake) catch {};
    }
}

test "collectCaskEntries returns history rows sorted newest-first" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    // Order matters: even if rows are inserted out of order, the listing
    // must respect installed_at descending so the newest rollback target
    // shows first.
    try db.exec(
        \\INSERT INTO cask_versions (token, version, url, sha256, installed_at)
        \\VALUES ('flux-markdown', '1.30.0', 'https://x.invalid/a.dmg', 'aa', '2026-01-01T00:00:00'),
        \\       ('flux-markdown', '1.32.0', 'https://x.invalid/b.dmg', 'bb', '2026-03-01T00:00:00'),
        \\       ('flux-markdown', '1.31.0', 'https://x.invalid/c.dmg', 'cc', '2026-02-01T00:00:00');
    );

    var entries = try collectCaskEntries(testing.allocator, &db, "flux-markdown", null);
    defer freeEntries(testing.allocator, &entries);

    try testing.expectEqual(@as(usize, 3), entries.items.len);
    try testing.expectEqualStrings("1.32.0", entries.items[0].pkg_version);
    try testing.expectEqualStrings("1.31.0", entries.items[1].pkg_version);
    try testing.expectEqualStrings("1.30.0", entries.items[2].pkg_version);
}

test "collectCaskEntries drops the row matching skip_version" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try db.exec(
        \\INSERT INTO cask_versions (token, version, url, installed_at)
        \\VALUES ('flux-markdown', '1.30.0', 'u', '2026-01-01T00:00:00'),
        \\       ('flux-markdown', '1.32.0', 'u', '2026-03-01T00:00:00');
    );

    var entries = try collectCaskEntries(testing.allocator, &db, "flux-markdown", "1.32.0");
    defer freeEntries(testing.allocator, &entries);

    try testing.expectEqual(@as(usize, 1), entries.items.len);
    try testing.expectEqualStrings("1.30.0", entries.items[0].pkg_version);
}

test "collectCaskEntries returns an empty list when the token has no history" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    var entries = try collectCaskEntries(testing.allocator, &db, "missing-cask", null);
    defer freeEntries(testing.allocator, &entries);
    try testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "currentCaskVersion reads the installed cask version when present" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try db.exec(
        \\INSERT INTO casks (token, name, version, url)
        \\VALUES ('flux-markdown', 'flux-markdown', '1.32.427', 'https://x.invalid/f.dmg');
    );

    const v = currentCaskVersion(testing.allocator, &db, "flux-markdown") orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(v);
    try testing.expectEqualStrings("1.32.427", v);
}

test "currentCaskVersion returns null when the token is unknown" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try testing.expect(currentCaskVersion(testing.allocator, &db, "missing") == null);
}

test "collectEntries returns an empty list when the store has no matching package" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("rb_collect_none");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    // Seed only `jq` so a search for `wget` returns no rows.
    try seedStoreEntry(io, prefix, "sha_x", "jq", "1.7", 0);

    var entries = try collectEntries(io, testing.allocator, prefix, "wget", null);
    defer freeEntries(testing.allocator, &entries);
    try testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "collectEntries surfaces StoreUnreadable when {prefix}/store does not exist" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("rb_collect_missing");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    // Deliberately do NOT create `<prefix>/store`. The error must be the
    // typed StoreUnreadable so the dispatcher can map it to a specific
    // user-facing message — collapsing it to OutOfMemory would lie.
    try testing.expectError(
        CollectError.StoreUnreadable,
        collectEntries(io, testing.allocator, prefix, "wget", null),
    );
}

test "collectEntries does not leak when allocator runs out mid-collection" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("rb_collect_oom");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    try seedStoreEntry(io, prefix, "sha_a", "wget", "1.20", 0);
    try seedStoreEntry(io, prefix, "sha_b", "wget", "1.21", 0);

    // checkAllAllocationFailures injects an allocator-failure at every
    // possible allocation point; if any path leaks or double-frees the
    // testing allocator catches it.
    const wrap = struct {
        fn run(allocator: std.mem.Allocator, pfx: []const u8, igio: std.Io) !void {
            var entries = collectEntries(igio, allocator, pfx, "wget", null) catch |e| switch (e) {
                CollectError.OutOfMemory => return error.OutOfMemory,
                CollectError.StoreUnreadable => return,
            };
            defer freeEntries(allocator, &entries);
        }
    };
    try std.testing.checkAllAllocationFailures(testing.allocator, wrap.run, .{ prefix, io });
}

test "collectEntries returns store entries sorted newest-first by mtime" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("rb_collect");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    // Seed three versions with monotonically increasing mtimes. APFS rounds
    // mtimes to second precision on some FS configs, so a >=1.1s gap is
    // the cheapest reliable way to order them.
    try seedStoreEntry(io, prefix, "sha_old", "wget", "1.20", 1100);
    try seedStoreEntry(io, prefix, "sha_mid", "wget", "1.21", 1100);
    try seedStoreEntry(io, prefix, "sha_new", "wget", "1.22", 0);

    var entries = try collectEntries(io, testing.allocator, prefix, "wget", null);
    defer freeEntries(testing.allocator, &entries);

    try testing.expectEqual(@as(usize, 3), entries.items.len);
    try testing.expectEqualStrings("1.22", entries.items[0].pkg_version);
    try testing.expectEqualStrings("1.21", entries.items[1].pkg_version);
    try testing.expectEqualStrings("1.20", entries.items[2].pkg_version);
}

test "collectEntries skips the entry that matches skip_pkg_version" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("rb_collect_skip");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    try seedStoreEntry(io, prefix, "sha_a", "wget", "1.20", 1100);
    try seedStoreEntry(io, prefix, "sha_b", "wget", "1.21", 1100);
    try seedStoreEntry(io, prefix, "sha_c", "wget", "1.22", 0);

    var entries = try collectEntries(io, testing.allocator, prefix, "wget", "1.22");
    defer freeEntries(testing.allocator, &entries);

    try testing.expectEqual(@as(usize, 2), entries.items.len);
    try testing.expect(!std.mem.eql(u8, entries.items[0].pkg_version, "1.22"));
    try testing.expect(!std.mem.eql(u8, entries.items[1].pkg_version, "1.22"));
}

test "collectEntries ignores store entries that don't contain the named package" {
    const io = std.Options.debug_io;
    var s = try Scratch.init("rb_collect_other");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    // Two `wget` entries plus an unrelated `jq` entry that must be filtered out.
    try seedStoreEntry(io, prefix, "sha_a", "wget", "1.20", 1100);
    try seedStoreEntry(io, prefix, "sha_b", "jq", "1.7", 1100);
    try seedStoreEntry(io, prefix, "sha_c", "wget", "1.21", 0);

    var entries = try collectEntries(io, testing.allocator, prefix, "wget", null);
    defer freeEntries(testing.allocator, &entries);

    try testing.expectEqual(@as(usize, 2), entries.items.len);
}

test "selectTargetIndex returns 0 (newest) when no version is requested" {
    const entries = [_]Entry{
        .{ .sha256 = "aaa", .pkg_version = "1.24", .mtime_ns = 0 },
        .{ .sha256 = "bbb", .pkg_version = "1.23", .mtime_ns = 0 },
    };
    try testing.expectEqual(@as(usize, 0), try selectTargetIndex(&entries, null));
}

test "selectTargetIndex with a requested version returns the matching index" {
    const entries = [_]Entry{
        .{ .sha256 = "aaa", .pkg_version = "1.24", .mtime_ns = 0 },
        .{ .sha256 = "bbb", .pkg_version = "1.23", .mtime_ns = 0 },
        .{ .sha256 = "ccc", .pkg_version = "1.22", .mtime_ns = 0 },
    };
    try testing.expectEqual(@as(usize, 1), try selectTargetIndex(&entries, "1.23"));
    try testing.expectEqual(@as(usize, 2), try selectTargetIndex(&entries, "1.22"));
}

test "selectTargetIndex returns NotFound when no entry matches the requested version" {
    const entries = [_]Entry{
        .{ .sha256 = "aaa", .pkg_version = "1.24", .mtime_ns = 0 },
    };
    try testing.expectError(SelectError.NotFound, selectTargetIndex(&entries, "9.9.9"));
}

test "selectTargetIndex returns NotFound on an empty list with no version" {
    try testing.expectError(SelectError.NotFound, selectTargetIndex(&.{}, null));
}

test "writeListHuman prints a header and one row per entry with ISO timestamps" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    const ns_per_s: i128 = std.time.ns_per_s;
    const entries = [_]Entry{
        // 1_700_000_000 = 2023-11-14T22:13:20Z; 1_699_000_000 = 2023-11-03T08:26:40Z.
        .{ .sha256 = "aaa111", .pkg_version = "1.24", .mtime_ns = 1_700_000_000 * ns_per_s },
        .{ .sha256 = "bbb222", .pkg_version = "1.23", .mtime_ns = 1_699_000_000 * ns_per_s },
    };

    try writeListHuman(&aw.writer, "wget", &entries, false);

    const out = aw.written();
    try testing.expect(std.mem.find(u8, out, "wget") != null);
    try testing.expect(std.mem.find(u8, out, "aaa111") != null);
    try testing.expect(std.mem.find(u8, out, "1.24") != null);
    try testing.expect(std.mem.find(u8, out, "2023-11-14T22:13:20Z") != null);
    try testing.expect(std.mem.find(u8, out, "bbb222") != null);
    try testing.expect(std.mem.find(u8, out, "1.23") != null);
    try testing.expect(std.mem.find(u8, out, "2023-11-03T08:26:40Z") != null);
    // Each row carries the bullet prefix used by `mt list --versions`.
    try testing.expect(std.mem.find(u8, out, "  ▸ ") != null);

    // The newest row (aaa111) appears before the older row (bbb222) — caller is
    // expected to pass entries already sorted newest-first.
    const aaa_idx = std.mem.find(u8, out, "aaa111").?;
    const bbb_idx = std.mem.find(u8, out, "bbb222").?;
    try testing.expect(aaa_idx < bbb_idx);
}

test "writeListHuman with no entries still prints a header so users know the listing ran" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeListHuman(&aw.writer, "wget", &.{}, false);
    try testing.expect(std.mem.find(u8, aw.written(), "wget") != null);
}

test "writeListHuman with colorize=true wraps the package name in bold ANSI codes" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeListHuman(&aw.writer, "wget", &.{}, true);
    // Bold opens the package name; reset closes it. Both must appear.
    try testing.expect(std.mem.find(u8, aw.written(), color.Style.bold.code()) != null);
    try testing.expect(std.mem.find(u8, aw.written(), color.Style.reset.code()) != null);
}

test "writeListJson escapes embedded quotes in the package name" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeListJson(&aw.writer, "weird\"name", &.{});
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        std.mem.trimEnd(u8, aw.written(), "\n"),
        .{},
    );
    defer parsed.deinit();
    try testing.expectEqualStrings("weird\"name", parsed.value.object.get("name").?.string);
}

test "retargetKegRow splits pkg_version into version + revision" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    // Current keg at revision=2; rollback target is revision=0 of same upstream version.
    try db.exec(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path, pinned)
        \\VALUES ('libgit2', 'libgit2', '1.9.2', 2, 'sha-cur', '/c/libgit2/1.9.2_2', 1);
    );
    const keg_id = blk: {
        var s = try db.prepare("SELECT id FROM kegs WHERE name='libgit2';");
        defer s.finalize();
        _ = try s.step();
        break :blk s.columnInt(0);
    };

    try retargetKegRow(&db, keg_id, "1.9.2", "sha-old", "/c/libgit2/1.9.2");

    var stmt = try db.prepare("SELECT version, revision, store_sha256, cellar_path FROM kegs WHERE id = ?1;");
    defer stmt.finalize();
    try stmt.bindInt(1, keg_id);
    _ = try stmt.step();
    try testing.expectEqualStrings("1.9.2", std.mem.sliceTo(stmt.columnText(0).?, 0));
    try testing.expectEqual(@as(i64, 0), stmt.columnInt(1));
    try testing.expectEqualStrings("sha-old", std.mem.sliceTo(stmt.columnText(2).?, 0));
    try testing.expectEqualStrings("/c/libgit2/1.9.2", std.mem.sliceTo(stmt.columnText(3).?, 0));
}

test "retargetKegRow recovers a non-zero revision from pkg_version" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try db.exec(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path)
        \\VALUES ('python@3.14', 'python@3.14', '3.14.4', 1, 'sha-cur', '/c/python@3.14/3.14.4_1');
    );
    const keg_id = blk: {
        var s = try db.prepare("SELECT id FROM kegs WHERE name='python@3.14';");
        defer s.finalize();
        _ = try s.step();
        break :blk s.columnInt(0);
    };

    // Rolling back to an earlier revision-2 build.
    try retargetKegRow(&db, keg_id, "3.14.3_2", "sha-old", "/c/python@3.14/3.14.3_2");

    var stmt = try db.prepare("SELECT version, revision FROM kegs WHERE id = ?1;");
    defer stmt.finalize();
    try stmt.bindInt(1, keg_id);
    _ = try stmt.step();
    try testing.expectEqualStrings("3.14.3", std.mem.sliceTo(stmt.columnText(0).?, 0));
    try testing.expectEqual(@as(i64, 2), stmt.columnInt(1));

    // Still exactly one row for the package.
    var cnt = try db.prepare("SELECT COUNT(*) FROM kegs WHERE name='python@3.14';");
    defer cnt.finalize();
    _ = try cnt.step();
    try testing.expectEqual(@as(i64, 1), cnt.columnInt(0));
}

// The reason this updates in place instead of swapping the row: a DELETE
// cascades `dependencies`/`links` away and every user-intent column has to
// be re-bound by hand, which is how holds, bin isolation, install_reason and
// tap attribution each got silently dropped in turn.
test "retargetKegRow leaves user intent, tap and dependency edges untouched" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try db.exec(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path,
        \\                  install_reason, pinned, bin_isolated, tap)
        \\VALUES ('prowl', 'caarlos0/prowl', '1.2', 0, 'sha-cur', '/c/prowl/1.2',
        \\        'dependency', 1, 1, 'caarlos0/tap');
    );
    const keg_id = blk: {
        var s = try db.prepare("SELECT id FROM kegs WHERE name='prowl';");
        defer s.finalize();
        _ = try s.step();
        break :blk s.columnInt(0);
    };
    try db.exec("INSERT INTO dependencies (keg_id, dep_name, dep_type) VALUES (1, 'openssl@3', 'runtime');");
    try db.exec("INSERT INTO dependencies (keg_id, dep_name, dep_type) VALUES (1, 'cmake', 'build');");
    try db.exec("INSERT INTO links (keg_id, link_path, target) VALUES (1, '/opt/malt/bin/prowl', '/c/prowl/1.2/bin/prowl');");

    try retargetKegRow(&db, keg_id, "1.1", "sha-old", "/c/prowl/1.1");

    {
        var stmt = try db.prepare(
            "SELECT id, install_reason, pinned, bin_isolated, tap, full_name FROM kegs WHERE name='prowl';",
        );
        defer stmt.finalize();
        _ = try stmt.step();
        // Same row, so nothing hanging off the id needs re-pointing.
        try testing.expectEqual(keg_id, stmt.columnInt(0));
        try testing.expectEqualStrings("dependency", std.mem.sliceTo(stmt.columnText(1).?, 0));
        try testing.expect(stmt.columnBool(2));
        try testing.expect(stmt.columnBool(3));
        try testing.expectEqualStrings("caarlos0/tap", std.mem.sliceTo(stmt.columnText(4).?, 0));
        // Tap-qualified, so it must not collapse back to the bare name.
        try testing.expectEqualStrings("caarlos0/prowl", std.mem.sliceTo(stmt.columnText(5).?, 0));
    }
    {
        var stmt = try db.prepare("SELECT dep_name, dep_type FROM dependencies WHERE keg_id = ?1 ORDER BY dep_name;");
        defer stmt.finalize();
        try stmt.bindInt(1, keg_id);
        _ = try stmt.step();
        try testing.expectEqualStrings("cmake", std.mem.sliceTo(stmt.columnText(0).?, 0));
        // dep_type survives too, not flattened to 'runtime'.
        try testing.expectEqualStrings("build", std.mem.sliceTo(stmt.columnText(1).?, 0));
        _ = try stmt.step();
        try testing.expectEqualStrings("openssl@3", std.mem.sliceTo(stmt.columnText(0).?, 0));
    }
    {
        var stmt = try db.prepare("SELECT COUNT(*) FROM links WHERE keg_id = ?1;");
        defer stmt.finalize();
        try stmt.bindInt(1, keg_id);
        _ = try stmt.step();
        try testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
    }
}

// A core keg carries a NULL tap; writing "" would make it look tap-owned
// to install's tap-ownership probe.
test "retargetKegRow leaves a core keg's tap NULL" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try db.exec(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path)
        \\VALUES ('jq', 'jq', '1.7.1', 0, 'sha-cur', '/c/jq/1.7.1');
    );
    const keg_id = blk: {
        var s = try db.prepare("SELECT id FROM kegs WHERE name='jq';");
        defer s.finalize();
        _ = try s.step();
        break :blk s.columnInt(0);
    };

    try retargetKegRow(&db, keg_id, "1.7", "sha-old", "/c/jq/1.7");

    var stmt = try db.prepare("SELECT tap IS NULL FROM kegs WHERE id = ?1;");
    defer stmt.finalize();
    try stmt.bindInt(1, keg_id);
    _ = try stmt.step();
    try testing.expect(stmt.columnBool(0));
}

test "retargetKegRow forgets the tap commit so the next upgrade re-checks instead of trusting the upgraded-to sha" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    // The row still names the commit the upgrade fetched at; the store entry
    // being rolled back to carries no commit of its own.
    try db.exec(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path, tap, tap_commit_sha)
        \\VALUES ('b', 'acme/tap/b', '2.0', 0, 'sha-new', '/c/b/2.0', 'acme/tap', 'head-y');
    );
    const keg_id = blk: {
        var s = try db.prepare("SELECT id FROM kegs WHERE name='b';");
        defer s.finalize();
        _ = try s.step();
        break :blk s.columnInt(0);
    };

    try retargetKegRow(&db, keg_id, "1.0", "sha-old", "/c/b/1.0");

    var stmt = try db.prepare("SELECT tap_commit_sha IS NULL FROM kegs WHERE id = ?1;");
    defer stmt.finalize();
    try stmt.bindInt(1, keg_id);
    _ = try stmt.step();
    try testing.expect(stmt.columnBool(0));
}

test "swapKeg leaves a keg-only target unlinked so it cannot take slots back" {
    const io = std.Options.debug_io;
    inline for (.{ .{ true, false }, .{ false, true } }) |case| {
        var s = try Scratch.init("rollback_swap_keg_only");
        defer s.deinit();
        var db = try sqlite.Database.open(":memory:");
        defer db.close();
        try schema.initSchema(&db);
        try db.exec(
            \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
            \\VALUES (1, 'foo', 'foo', '2.0', 'sha-cur', '/nonexistent/Cellar/foo/2.0');
        );
        const keg = s.p("/Cellar/foo/1.0");
        try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/foo/1.0/bin"));
        (try std.Io.Dir.createFileAbsolute(io, s.p("/Cellar/foo/1.0/bin/foo"), .{})).close(io);
        var linker = linker_mod.Linker.init(io, testing.allocator, &db, s.base);
        const target: Entry = .{ .pkg_version = "1.0", .sha256 = "sha-old", .mtime_ns = 0 };

        try db.beginTransaction();
        try swapKeg(&db, &linker, 1, "foo", target, keg, false, case[0]);
        try db.commit();

        const linked = if (std.Io.Dir.accessAbsolute(io, s.p("/bin/foo"), .{})) |_| true else |_| false;
        try testing.expectEqual(case[1], linked);
    }
}

fn seedHeldKeg(s: *Scratch, db: *sqlite.Database, linker: *linker_mod.Linker) !void {
    try db.exec(
        \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
        \\VALUES (1, 'foo', 'foo', '2.0', 'sha-cur', '/x');
    );
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar/foo/2.0/bin"));
    (try std.Io.Dir.createFileAbsolute(fs_test_io, s.p("/Cellar/foo/2.0/bin/foo"), .{})).close(fs_test_io);
    try linker.link(s.p("/Cellar/foo/2.0"), "foo", 1, false);
}

test "swapKeg keeps the links of a keg-only formula the user linked by hand" {
    var s = try Scratch.init("rollback_swap_held");
    defer s.deinit();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var linker = linker_mod.Linker.init(fs_test_io, testing.allocator, &db, s.base);
    try seedHeldKeg(&s, &db, &linker);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar/foo/1.0/bin"));
    (try std.Io.Dir.createFileAbsolute(fs_test_io, s.p("/Cellar/foo/1.0/bin/foo"), .{})).close(fs_test_io);
    const target: Entry = .{ .pkg_version = "1.0", .sha256 = "sha-old", .mtime_ns = 0 };

    try db.beginTransaction();
    try swapKeg(&db, &linker, 1, "foo", target, s.p("/Cellar/foo/1.0"), false, true);
    try db.commit();

    var buf: [512]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(fs_test_io, s.p("/bin/foo"), &buf);
    try testing.expect(std.mem.find(u8, buf[0..n], "/Cellar/foo/1.0/") != null);
}

test "swapKeg leaves a user's file alone when a parent of its link is a link" {
    var s = try Scratch.init("rollback_parent_link");
    defer s.deinit();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path)
        \\VALUES (1, 'foo', 'foo', '2.0', 'sha-cur', '/nonexistent/Cellar/foo/2.0');
    );
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/pfx/share"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar/foo/1.0/bin"));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar/foo/1.0/share/man/man1"));
    (try std.Io.Dir.createFileAbsolute(fs_test_io, s.p("/Cellar/foo/1.0/bin/foo"), .{})).close(fs_test_io);
    (try std.Io.Dir.createFileAbsolute(fs_test_io, s.p("/Cellar/foo/1.0/share/man/man1/foo.1"), .{})).close(fs_test_io);
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/outside/man1"));
    try std.Io.Dir.cwd().writeFile(fs_test_io, .{ .sub_path = s.p("/outside/man1/foo.1"), .data = "user data" });
    try std.Io.Dir.symLinkAbsolute(fs_test_io, s.p("/outside"), s.p("/pfx/share/man"), .{});
    var linker = linker_mod.Linker.init(fs_test_io, testing.allocator, &db, s.p("/pfx"));
    const target: Entry = .{ .pkg_version = "1.0", .sha256 = "sha-old", .mtime_ns = 0 };

    try db.beginTransaction();
    try swapKeg(&db, &linker, 1, "foo", target, s.p("/Cellar/foo/1.0"), false, false);
    try db.commit();

    var buf: [64]u8 = undefined;
    const kept = try std.Io.Dir.cwd().readFile(fs_test_io, s.p("/outside/man1/foo.1"), &buf);
    try testing.expectEqualStrings("user data", kept);
    var lbuf: [512]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(fs_test_io, s.p("/pfx/bin/foo"), &lbuf);
}

test "Undo does not take a keg-only slot back from a successor" {
    var s = try Scratch.init("rollback_undo_clash");
    defer s.deinit();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var linker = linker_mod.Linker.init(fs_test_io, testing.allocator, &db, s.base);
    try seedHeldKeg(&s, &db, &linker);
    // A successor took `bin/foo` over before the rolled-back rows return.
    try linker.unlink(1);
    try db.exec("INSERT INTO kegs (id, name, full_name, version, store_sha256, cellar_path) VALUES (2, 'succ', 'succ', '1', 'sha-s', '/y');");
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/Cellar/succ/1/bin"));
    (try std.Io.Dir.createFileAbsolute(fs_test_io, s.p("/Cellar/succ/1/bin/foo"), .{})).close(fs_test_io);
    try linker.link(s.p("/Cellar/succ/1"), "succ", 2, false);
    try db.exec("INSERT INTO links (keg_id, link_path, target) VALUES (1, '/stale/lib/x', '/stale/t');");
    try db.beginTransaction();

    const undo: Undo = .{
        .io = fs_test_io,
        .db = &db,
        .linker = &linker,
        .prefix = s.base,
        .name = "foo",
        .keg_id = 1,
        .cellar_path = s.p("/Cellar/foo/2.0"),
        .bin_isolated = false,
        .abandoned_pkg_version = "1.0",
        .keg_only = true,
    };
    undo.run();

    var buf: [512]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(fs_test_io, s.p("/bin/foo"), &buf);
    try testing.expect(std.mem.find(u8, buf[0..n], "/Cellar/succ/") != null);
}

test "removeCurrentCellarDir wipes the revision-bumped on-disk dir" {
    const io = std.Options.debug_io;

    var s = try Scratch.init("rollback_cellar");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    // Cellar dirs are named after pkg_version, e.g. "1.9.2_2", not the
    // bare upstream "1.9.2" — passing the latter at rollback time orphans
    // the keg on disk.
    const name = "libgit2";
    const version = "1.9.2";
    const revision: i64 = 2;

    const keg_dir = s.p("/Cellar/libgit2/1.9.2_2");
    try std.Io.Dir.cwd().createDirPath(io, keg_dir);

    const sentinel = s.p("/Cellar/libgit2/1.9.2_2/INSTALL_RECEIPT.json");
    {
        const f = try std.Io.Dir.createFileAbsolute(io, sentinel, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "{}");
    }

    try removeCurrentCellarDir(io, prefix, name, version, revision);

    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, keg_dir, .{}));
}

test "removeCurrentCellarDir wipes a plain version dir when revision is zero" {
    const io = std.Options.debug_io;

    var s = try Scratch.init("rollback_cellar_norev");
    defer s.deinit();
    const prefix = s.base;
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    const name = "tree";
    const version = "2.2.1";

    const keg_dir = s.p("/Cellar/tree/2.2.1");
    try std.Io.Dir.cwd().createDirPath(io, keg_dir);

    try removeCurrentCellarDir(io, prefix, name, version, 0);

    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, keg_dir, .{}));
}

/// Source text of the function introduced by `marker`, up to its closing
/// brace, for tests that pin call ordering inside a body.
fn fnBody(src: []const u8, marker: []const u8) ![]const u8 {
    const start = std.mem.find(u8, src, marker) orelse return error.FnNotFound;
    var depth: usize = 0;
    var seen_open = false;
    var i: usize = start + marker.len;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '{' => {
                depth += 1;
                seen_open = true;
            },
            '}' => {
                depth -= 1;
                if (seen_open and depth == 0) return src[start..i];
            },
            else => {},
        }
    }
    return error.FnBodyUnterminated;
}

test "dispatchCask acquires malt.lock before the reinstall mutation" {
    // dispatchCask drives a real CaskInstaller against a live prefix, so it
    // can't be exercised in isolation. The invariant that matters — the
    // uninstall+reinstall must serialize on the prefix lock, like every other
    // mutating command — is pinned at the source level: `LockFile.acquire`
    // must precede `reinstallFromHistory` inside the function body.
    const body = try fnBody(@embedFile("rollback.zig"), "fn dispatchCask(");

    const acquire_pos = std.mem.find(u8, body, "LockFile.acquire") orelse
        return error.LockAcquireMissing;
    const mutate_pos = std.mem.find(u8, body, "reinstallFromHistory") orelse
        return error.ReinstallCallMissing;
    try testing.expect(acquire_pos < mutate_pos);

    // Acquire failures must surface accurate per-error diagnostics via the
    // shared reporter, not a blanket "another process" message.
    try testing.expect(std.mem.find(u8, body, "reportAcquireFailure") != null);
}

// --- kegRowStillCurrent ------------------------------------------------

fn seedKeg(db: *sqlite.Database, name: []const u8, version: []const u8, revision: i64) !i64 {
    var ins = try db.prepare(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path)
        \\VALUES (?1, ?1, ?2, ?3, 'sha', '/c');
    );
    defer ins.finalize();
    try ins.bindText(1, name);
    try ins.bindText(2, version);
    try ins.bindInt(3, revision);
    _ = try ins.step();

    var sel = try db.prepare("SELECT last_insert_rowid();");
    defer sel.finalize();
    _ = try sel.step();
    return sel.columnInt(0);
}

/// Seeds `tree` 2.1.0 and returns the row as rollback would capture it.
fn seedAndCapture(db: *sqlite.Database, ver_buf: []u8, cellar_buf: []u8) !CurrentKeg {
    try schema.initSchema(db);
    _ = try seedKeg(db, "tree", "2.1.0", 0);
    return (try readCurrentKeg(db, "tree", ver_buf, cellar_buf)).?;
}

test "kegRowStillCurrent is true while the captured row is untouched" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var vb: [128]u8 = undefined;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seen = try seedAndCapture(&db, &vb, &cb);

    try testing.expect(try kegRowStillCurrent(&db, "tree", seen));
}

test "kegRowStillCurrent is false once the row was replaced by a newer keg of the same name" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var vb: [128]u8 = undefined;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seen = try seedAndCapture(&db, &vb, &cb);

    // An upgrade inserts the new row and deletes the old one: the id moves.
    try db.exec("UPDATE kegs SET installed_at = '2000-01-01 00:00:00' WHERE name = 'tree';");
    _ = try seedKeg(&db, "tree", "2.2.0", 0);
    try db.exec("DELETE FROM kegs WHERE version = '2.1.0';");

    try testing.expect(!try kegRowStillCurrent(&db, "tree", seen));
}

test "kegRowStillCurrent is false once the version or revision moved in place" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var vb: [128]u8 = undefined;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seen = try seedAndCapture(&db, &vb, &cb);

    try db.exec("UPDATE kegs SET revision = 1 WHERE name = 'tree';");
    try testing.expect(!try kegRowStillCurrent(&db, "tree", seen));

    try db.exec("UPDATE kegs SET revision = 0, version = '2.2.0' WHERE name = 'tree';");
    try testing.expect(!try kegRowStillCurrent(&db, "tree", seen));
}

test "kegRowStillCurrent is false once link or a re-install rewrote the row in place" {
    // `mt link` and a re-install of a dependency leave id/version/revision
    // alone, yet the swap links the new keg and writes its receipt from the
    // captured isolation and reason.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var vb: [128]u8 = undefined;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seen = try seedAndCapture(&db, &vb, &cb);

    try db.exec("UPDATE kegs SET bin_isolated = 1 WHERE name = 'tree';");
    try testing.expect(!try kegRowStillCurrent(&db, "tree", seen));

    try db.exec("UPDATE kegs SET bin_isolated = 0, install_reason = 'dependency' WHERE name = 'tree';");
    try testing.expect(!try kegRowStillCurrent(&db, "tree", seen));
}

test "kegRowStillCurrent surfaces a failed re-read instead of calling it a change" {
    // "Changed, re-run" is wrong advice for an I/O or schema failure: the
    // re-run fails the same way. The caller must get the error to report.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var vb: [128]u8 = undefined;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seen = try seedAndCapture(&db, &vb, &cb);

    try db.exec("DROP TABLE kegs;");
    try testing.expectError(error.PrepareFailed, kegRowStillCurrent(&db, "tree", seen));
}

test "abortRowRead names an over-long version instead of quoting an idle SQLite" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    try testing.expectEqual(error.Aborted, abortRowRead(&db, "tree", error.NoSpaceLeft));
    try testing.expect(std.mem.find(u8, stderr_buf.items, "tree: version is too long to roll back") != null);
    try testing.expect(std.mem.find(u8, stderr_buf.items, "not an error") == null);
}

test "kegRowStillCurrent is false once the row is gone" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var vb: [128]u8 = undefined;
    var cb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seen = try seedAndCapture(&db, &vb, &cb);

    try db.exec("DELETE FROM kegs WHERE name = 'tree';");
    try testing.expect(!try kegRowStillCurrent(&db, "tree", seen));
}

test "execute re-validates the keg row between the lock and the first mutation" {
    // The race window (read before the lock, act after it) can't be driven
    // from a test, so the ordering is pinned at the source level: nothing
    // may keep a statement open across the lock wait, and the re-check must
    // sit between `LockFile.acquire` and `materializeWithCellar`.
    const body = try fnBody(@embedFile("rollback.zig"), "pub fn execute(");

    const acquire_pos = std.mem.find(u8, body, "LockFile.acquire") orelse
        return error.LockAcquireMissing;
    const materialize_pos = std.mem.find(u8, body, "materializeWithCellar(") orelse
        return error.MaterializeCallMissing;
    const recheck_pos = std.mem.find(u8, body, "kegRowStillCurrent(") orelse
        return error.RecheckMissing;
    try testing.expect(acquire_pos < recheck_pos and recheck_pos < materialize_pos);

    try testing.expect(std.mem.find(u8, body[0..acquire_pos], ".finalize()") == null);
}

test "rollback re-validates the keg row under the lock after a concurrent commit" {
    var s = try Scratch.init("rollback_recheck");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, s.base);
    const db_path = s.p("/malt.db");

    var a = try sqlite.Database.open(db_path);
    defer a.close();
    try schema.initSchema(&a);
    const id = try seedKeg(&a, "tree", "2.1.0", 0);

    // Connection A reads the row the way `execute` does before the lock.
    var ver_buf: [128]u8 = undefined;
    var cellar_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cur = (try readCurrentKeg(&a, "tree", &ver_buf, &cellar_buf)).?;
    try testing.expectEqual(id, cur.id);

    // Connection B is the upgrade that lands while A waits for the lock.
    var b = try sqlite.Database.open(db_path);
    defer b.close();
    try b.exec("UPDATE kegs SET version = '2.2.0' WHERE name = 'tree';");

    // A must see B's commit and still be allowed to open a write
    // transaction: a snapshot pinned by a still-open statement would fail
    // here with a busy error instead of reaching the re-check.
    try testing.expect(!try kegRowStillCurrent(&a, "tree", cur));
    try a.beginTransaction();
    a.rollback();
}

test "a read statement left open across a concurrent commit hides it from the re-check" {
    // Why the pre-lock read must finalize before the wait: WAL pins the
    // connection's snapshot for as long as any statement is active, so the
    // re-check would keep confirming stale values and the write transaction
    // would be refused.
    var s = try Scratch.init("rollback_snapshot");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, s.base);
    const db_path = s.p("/malt.db");

    var a = try sqlite.Database.open(db_path);
    defer a.close();
    try schema.initSchema(&a);
    _ = try seedKeg(&a, "tree", "2.1.0", 0);
    var ver_buf: [128]u8 = undefined;
    var cellar_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cur = (try readCurrentKeg(&a, "tree", &ver_buf, &cellar_buf)).?;

    var open_stmt = try a.prepare("SELECT id FROM kegs WHERE name = 'tree';");
    defer open_stmt.finalize();
    try testing.expect(try open_stmt.step());

    var b = try sqlite.Database.open(db_path);
    defer b.close();
    try b.exec("UPDATE kegs SET version = '2.2.0' WHERE name = 'tree';");

    try testing.expect(try kegRowStillCurrent(&a, "tree", cur));
    try testing.expectError(error.Busy, a.beginTransaction());
}

test "storedCellarTag reads the tag beside the entry" {
    var s = try Scratch.init("rb_tag_read");
    defer s.deinit();
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("12".*)));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/store/" ++ sha));
    try cellar_tag.write(fs_test_io, s.p("/store/" ++ sha), sha, "/opt/malt-brew/Cellar");
    var buf: [cellar_tag.buf_len]u8 = undefined;
    try testing.expectEqualStrings("/opt/malt-brew/Cellar", storedCellarTag(fs_test_io, s.base, sha, &buf));
}

test "storedCellarTag gives an empty tag for an entry made before the file existed" {
    var s = try Scratch.init("rb_tag_old");
    defer s.deinit();
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("34".*)));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/store/" ++ sha));
    var buf: [cellar_tag.buf_len]u8 = undefined;
    try testing.expectEqualStrings("", storedCellarTag(fs_test_io, s.base, sha, &buf));
}

test "storedCellarTag refuses a linked or malformed file" {
    var s = try Scratch.init("rb_tag_bad");
    defer s.deinit();
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("56".*)));
    try std.Io.Dir.cwd().createDirPath(fs_test_io, s.p("/store/" ++ sha));
    const real = try std.Io.Dir.cwd().createFile(fs_test_io, s.p("/real"), .{});
    try real.writeStreamingAll(fs_test_io, sha ++ " /good/Cellar\n");
    real.close(fs_test_io);
    try std.Io.Dir.cwd().symLink(fs_test_io, s.p("/real"), s.p("/store/" ++ sha ++ "/" ++ cellar_tag.file_name), .{});
    var buf: [cellar_tag.buf_len]u8 = undefined;
    try testing.expectEqualStrings("", storedCellarTag(fs_test_io, s.base, sha, &buf));
    try testing.expectEqualStrings("", storedCellarTag(fs_test_io, s.base, "not-a-sha", &buf));
}

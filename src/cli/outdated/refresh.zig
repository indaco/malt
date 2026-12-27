//! malt — outdated refresh pipeline
//!
//! Live-audit machinery for `mt outdated` and `mt update --check`:
//! a bounded thread pool fetches the upstream latest for each
//! installed keg, the orchestrator stitches the diff together, and
//! `refreshSnapshot` writes the cached `outdated.json` so subsequent
//! invocations stay instant.

const std = @import("std");

const AppCtx = @import("../../app_ctx.zig").AppCtx;
const cask_mod = @import("../../core/cask.zig");
const formula_mod = @import("../../core/formula.zig");
const tap_mod = @import("../../core/tap.zig");
const forge = @import("../../core/forge.zig");
const path_component = @import("../../fs/path_component.zig");
const sqlite = @import("../../db/sqlite.zig");
const api_mod = @import("../../net/api.zig");
const cask_variation = @import("../../net/cask_variation.zig");
const client_mod = @import("../../net/client.zig");
const pool_mod = @import("../../net/client_pool.zig");
const output = @import("../../ui/output.zig");
const install_args_mod = @import("../install/args.zig");
const install_rb_parse_mod = @import("../install/rb_parse.zig");
const rows_mod = @import("rows.zig");
const KegRow = rows_mod.KegRow;
const snap_mod = @import("snapshot.zig");
const OutdatedEntry = snap_mod.OutdatedEntry;

/// Default ceiling on concurrent API fetches. One round-trip per keg
/// dominates `mt outdated` on machines with many installed packages, so
/// we hand the work to a bounded pool the same way `cli/install` and
/// `cli/search` do.
pub const outdated_default_workers: usize = 8;

/// Env var that lets users tune the pool size (e.g. crank it on a fat
/// uplink, or lower it to one to reproduce serial behaviour).
pub const outdated_workers_env = "MALT_OUTDATED_WORKERS";

/// Parse the worker-count override env var. Anything non-positive or
/// non-numeric falls back to the default — matches the lenient style
/// the rest of the CLI uses for tuning knobs.
pub fn parseWorkersEnv(s: ?[]const u8) ?usize {
    const raw = s orelse return null;
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(usize, raw, 10) catch return null;
    if (n == 0) return null;
    return n;
}

/// Resolve the actual worker count for `jobs`. Capped at `jobs` so we
/// never spawn idle workers, and at the env override (or the default
/// ceiling) so we never starve the network.
pub fn outdatedWorkerCount(jobs: usize, env_override: ?usize) usize {
    const cap = env_override orelse outdated_default_workers;
    return @min(cap, jobs);
}

/// Below this we keep the single-client serial path — the pool's
/// thread-spawn + HTTP-pool init overhead is not worth it for a
/// handful of round-trips.
pub fn shouldUsePool(jobs: usize) bool {
    return jobs >= outdated_default_workers;
}

/// Recompute every outdated entry (formulas + casks) and overwrite the
/// snapshot at `{cache_dir}/outdated.json`. Best-effort: failures are
/// folded into the caller's `catch {}` so a snapshot write never blocks
/// the user-facing output that already succeeded. An audit that could
/// not verify a row is refused (`error.AuditIncomplete`): its entries
/// look like an all-clear but prove nothing.
pub fn refreshSnapshot(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    cache_dir: []const u8,
    workers_override: ?usize,
) !void {
    const formula_rows = try rows_mod.loadFormulaRows(allocator, db, .all);
    defer rows_mod.freeKegRows(allocator, formula_rows);
    const cask_rows = try rows_mod.loadCaskRows(allocator, db, .all);
    defer rows_mod.freeKegRows(allocator, cask_rows);

    const formulas = try collectOutdatedFormulas(ctx, allocator, db, api, cache_dir, formula_rows, workers_override);
    defer snap_mod.freeEntrySlice(allocator, formulas.entries);
    const casks = try collectOutdatedCasks(ctx, allocator, db, api, cache_dir, cask_rows, workers_override);
    defer snap_mod.freeEntrySlice(allocator, casks.entries);

    if (!formulas.complete or !casks.complete) return error.AuditIncomplete;
    try writeSnapshotEntries(ctx, allocator, cache_dir, formulas.entries, casks.entries);
}

/// Stamp `now` and write the snapshot from entries already in hand — the
/// single home for the outdated snapshot's timestamp policy and shape.
/// Callers must pass a *full and complete* keg-set audit (formulas + casks):
/// the write is unconditional, so a narrowed or unverified audit here would
/// persist a partial snapshot and make the Outdated view silently
/// under-report. `refresh_ok ⇒ full, complete audit` is the invariant every
/// caller upholds.
pub fn writeSnapshotEntries(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    formulas: []const OutdatedEntry,
    casks: []const OutdatedEntry,
) !void {
    try snap_mod.writeSnapshot(ctx.io, allocator, cache_dir, .{
        .generated_at_ms = std.Io.Clock.real.now(ctx.io).toMilliseconds(),
        .formulas = formulas,
        .casks = casks,
    });
}

/// Entries plus whether every row was checked: an unreachable row and a
/// proven-current row are both absent from `entries`.
pub const Audit = struct {
    entries: []OutdatedEntry,
    complete: bool,
};

/// Compute outdated formulas for `kegs`. Sort order follows `kegs` —
/// callers query the DB with `ORDER BY name`. Per-row API failures or
/// 404s drop silently from `entries` (matches the old serial behaviour)
/// but clear `complete`.
pub fn collectOutdatedFormulas(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    cache_dir: []const u8,
    kegs: []const KegRow,
    workers_override: ?usize,
) std.mem.Allocator.Error!Audit {
    return collectOutdated(ctx, allocator, db, api, cache_dir, kegs, workers_override, .formula);
}

/// Cask sibling of `collectOutdatedFormulas`. Same lifetime contract.
pub fn collectOutdatedCasks(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    cache_dir: []const u8,
    kegs: []const KegRow,
    workers_override: ?usize,
) std.mem.Allocator.Error!Audit {
    return collectOutdated(ctx, allocator, db, api, cache_dir, kegs, workers_override, .cask);
}

const Kind = enum { formula, cask };

/// One upstream version record parsed out of the cached version side-car.
/// `stable` is borrowed from the index bytes the map was built from, so
/// those bytes must outlive the map.
const VersionEntry = struct { stable: []const u8, revision: i64 };

/// Parse the `<name>\t<stable>\t<revision>` version side-car into a map
/// keyed by name. Keys and `stable` borrow from `index_bytes`. Malformed
/// lines (missing fields, empty name/version, non-integer revision) are
/// skipped — a corrupt line must never abort the whole audit.
fn buildVersionMap(
    allocator: std.mem.Allocator,
    index_bytes: []const u8,
) std.mem.Allocator.Error!std.StringHashMap(VersionEntry) {
    var map = std.StringHashMap(VersionEntry).init(allocator);
    errdefer map.deinit();

    var lines = std.mem.splitScalar(u8, index_bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const name = fields.next() orelse continue;
        const stable = fields.next() orelse continue;
        const rev_str = fields.next() orelse continue;
        if (name.len == 0 or stable.len == 0) continue;
        const revision = std.fmt.parseInt(i64, rev_str, 10) catch continue;
        try map.put(name, .{ .stable = stable, .revision = revision });
    }
    return map;
}

/// Core rows (no tap or the homebrew core tap) resolve from the bulk version
/// map; third-party-tap rows fall through to the per-HEAD `.rb` path; local
/// rows (`isLocalRow`) are skipped before either. Only the tap decides —
/// kind-independent.
fn isCorePathRow(row: KegRow) bool {
    return if (row.tap) |t| install_args_mod.isCoreTap(t) else true;
}

/// A `--local` keg has no upstream: it is out of the audit's scope, neither
/// current nor outdated, and must never reach the map or the fetch path.
fn isLocalRow(row: KegRow) bool {
    return if (row.tap) |t| install_args_mod.isLocalTap(t) else false;
}

// Outdated policy — the normative statement. malt treats the tap as the source
// of truth. A keg is "outdated" whenever its revision-qualified installed
// version is not byte-equal to the current upstream version — NOT when it is
// strictly older (casks have no revision, so theirs is bare). This never misses
// an upgrade (any difference surfaces); the trade-off is that the tap is
// followed in both directions, so if upstream moves backward (a yanked release)
// `outdated` lists it and `upgrade` follows the tap down. That downgrade is by
// design and no longer silent: `outdated` marks the row and `upgrade` warns
// before proceeding - reported, never blocked. Matching Homebrew's `PkgVersion`
// ordering instead would risk a divergent comparator silently skipping a real
// upgrade — a worse failure mode.
//
// The compare itself lives in one place, `core/formula.isCurrent`; every site
// here and in `cli/upgrade` calls it rather than restating the byte-compare.

/// What the audit could prove about one row. `proven_current` is the only
/// answer that lets a caller skip work, so it is mintable on exactly one
/// path — see `mapDisposition`. Anything unproven is `unknown`, which costs
/// a redundant upgrade attempt; the reverse would silently skip a real one.
pub const Disposition = union(enum) {
    proven_current,
    /// Caller owns `latest`; release with `freeDisposition`.
    needs_upgrade: []u8,
    unknown,
};

/// Release a disposition's owned payload. Safe on every variant.
pub fn freeDisposition(allocator: std.mem.Allocator, d: Disposition) void {
    switch (d) {
        .needs_upgrade => |latest| allocator.free(latest),
        .proven_current, .unknown => {},
    }
}

/// Release a slice of dispositions and their payloads.
pub fn freeDispositions(allocator: std.mem.Allocator, ds: []Disposition) void {
    for (ds) |d| freeDisposition(allocator, d);
    allocator.free(ds);
}

/// Per-keg fetch outcome. `current` never becomes `proven_current` (see
/// `Disposition`); the split from `unresolved` only exists so the audit can
/// tell a failed fetch from a row it did check.
const Upstream = union(enum) {
    /// Caller-owned latest version; the row is outdated.
    latest: []u8,
    current,
    unresolved,
};

/// Read a per-keg fetch result as a disposition. A fetch resolves the latest
/// version or it does not; it never proves a row current, so anything but
/// `latest` is `unknown` — the fetch path has no map to compare against.
fn fetchDisposition(upstream: Upstream) Disposition {
    return switch (upstream) {
        .latest => |l| .{ .needs_upgrade = l },
        .current, .unresolved => .unknown,
    };
}

/// The only minter of `proven_current`. Core-ness is checked here rather than
/// by the caller so no future call site can route a tap row into a version-truth
/// verdict; tap rows answer to sha-truth, which this map cannot see.
fn mapDisposition(
    allocator: std.mem.Allocator,
    map: *const std.StringHashMap(VersionEntry),
    row: KegRow,
) std.mem.Allocator.Error!Disposition {
    if (!isCorePathRow(row)) return .unknown;
    const entry = map.get(row.name) orelse return .unknown;

    var latest_buf: [256]u8 = undefined;
    // pkgVersion only fails on buffer overflow. Unproven maps to `unknown`:
    // reading it as current would skip a real upgrade.
    const latest = formula_mod.pkgVersion(&latest_buf, entry.stable, entry.revision) catch return .unknown;
    return switch (formula_mod.isCurrent(row.version, row.revision, latest)) {
        .unprovable => .unknown,
        .current => .proven_current,
        .differs => .{ .needs_upgrade = try allocator.dupe(u8, latest) },
    };
}

/// Warn that the bulk version map matched none of the installed core
/// packages — a likely upstream schema shift. Fail loud: the caller then
/// falls back to per-package fetches rather than reporting everything up
/// to date on an empty map.
fn warnVersionMapDegraded(kind: Kind, core_rows: usize) void {
    output.warn(
        "{s} version map matched none of {d} installed package(s); falling back to per-package checks",
        .{ @tagName(kind), core_rows },
    );
}

/// Per-keg network resolution (serial below the pool threshold, pooled
/// above) for the rows the map can't cover — tap casks, and every row
/// when the map is unusable. Fills `latest_versions` by index.
fn resolveViaFetch(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    cache_dir: []const u8,
    kegs: []const KegRow,
    workers_override: ?usize,
    kind: Kind,
    latest_versions: []Upstream,
) std.mem.Allocator.Error!void {
    if (!shouldUsePool(kegs.len)) {
        for (kegs, 0..) |row, i| {
            latest_versions[i] = try fetchLatest(allocator, head_cache, db, api, ctx.io, ctx.environ, kind, row);
        }
    } else {
        try runPool(ctx, allocator, head_cache, db, cache_dir, kegs, workers_override, kind, latest_versions);
    }
}

/// Dispositions resolved against the bulk version index *only* — no per-keg
/// HEAD fetch. A row the index cannot prove (a tap row, a miss, a down index)
/// stays `unknown` for the caller to resolve itself.
///
/// This is the upgrade audit's resolver, distinct from `collectDispositions`
/// on two counts that both matter: it never pays the per-keg fetch this
/// feature exists to remove, and — critically — it never warms a tap's cached
/// HEAD, which a later per-keg upgrade compares against to detect a sha-only
/// move. Resolving a tap row here would make that upgrade see no change.
pub fn collectIndexDispositionsFormulas(
    allocator: std.mem.Allocator,
    api: *api_mod.BrewApi,
    kegs: []const KegRow,
) std.mem.Allocator.Error![]Disposition {
    return collectIndexDispositions(allocator, api, kegs, .formula);
}

/// Cask sibling of `collectIndexDispositionsFormulas`. Same lifetime contract.
pub fn collectIndexDispositionsCasks(
    allocator: std.mem.Allocator,
    api: *api_mod.BrewApi,
    kegs: []const KegRow,
) std.mem.Allocator.Error![]Disposition {
    return collectIndexDispositions(allocator, api, kegs, .cask);
}

fn collectIndexDispositions(
    allocator: std.mem.Allocator,
    api: *api_mod.BrewApi,
    kegs: []const KegRow,
    kind: Kind,
) std.mem.Allocator.Error![]Disposition {
    const dispositions = try allocator.alloc(Disposition, kegs.len);
    @memset(dispositions, .unknown);
    errdefer freeDispositions(allocator, dispositions);
    if (kegs.len == 0) return dispositions;

    const api_kind: api_mod.BrewApi.Kind = switch (kind) {
        .formula => .formula,
        .cask => .cask,
    };
    // A missing or unreadable index leaves every row `unknown` — identical to
    // having no audit at all, which is the pre-feature behaviour.
    const bytes = api.fetchVersionsIndex(api_kind) catch return dispositions;
    defer allocator.free(bytes);
    var map = try buildVersionMap(allocator, bytes);
    defer map.deinit();

    // `mapDisposition` already returns `unknown` for a tap row or a miss, so
    // no core-ness check is needed here — it is the sole minter of
    // `proven_current` and guards itself.
    for (kegs, 0..) |row, i| {
        dispositions[i] = try mapDisposition(allocator, &map, row);
    }
    return dispositions;
}

/// The report is a projection of the dispositions — one resolution path, so
/// `mt outdated` and any auditing caller can never disagree about a row.
fn collectOutdated(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    cache_dir: []const u8,
    kegs: []const KegRow,
    workers_override: ?usize,
    kind: Kind,
) std.mem.Allocator.Error!Audit {
    var complete = true;
    const dispositions = try collectDispositions(ctx, allocator, db, api, cache_dir, kegs, workers_override, kind, &complete);
    defer freeDispositions(allocator, dispositions);
    return .{
        .entries = try assembleEntries(allocator, kegs, dispositions),
        .complete = complete,
    };
}

/// Resolve every keg to what the audit could prove about it, aligned 1:1 with
/// `kegs`. Callers own each `needs_upgrade` payload — release the slice with
/// `freeDispositions`. `complete` clears on a failed per-keg fetch; an index
/// miss is an answer.
fn collectDispositions(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    cache_dir: []const u8,
    kegs: []const KegRow,
    workers_override: ?usize,
    kind: Kind,
    complete: *bool,
) std.mem.Allocator.Error![]Disposition {
    if (kegs.len == 0) return allocator.alloc(Disposition, 0);

    // Per-row verdict slot. Rows start `unknown`: a row nothing resolves stays
    // unproven, which costs a redundant upgrade rather than skipping a real one.
    const dispositions = try allocator.alloc(Disposition, kegs.len);
    @memset(dispositions, .unknown);
    errdefer freeDispositions(allocator, dispositions);

    // `needs_fetch[i]` = resolve row `i` via the per-keg network path:
    // tap casks always; every row when the map is missing or degraded.
    const needs_fetch = try allocator.alloc(bool, kegs.len);
    defer allocator.free(needs_fetch);
    @memset(needs_fetch, false);

    // Map pass — the bulk version map. Only fetched when at least one row
    // can use it; a fetch error (offline/down/schema) degrades to per-keg.
    var has_core = false;
    for (kegs) |row| {
        if (isCorePathRow(row)) {
            has_core = true;
            break;
        }
    }

    const api_kind: api_mod.BrewApi.Kind = switch (kind) {
        .formula => .formula,
        .cask => .cask,
    };

    var have_map = false;
    var map: std.StringHashMap(VersionEntry) = undefined;
    var index_bytes: ?[]const u8 = null;
    if (has_core) {
        if (api.fetchVersionsIndex(api_kind)) |bytes| {
            index_bytes = bytes;
            map = try buildVersionMap(allocator, bytes);
            have_map = true;
        } else |_| {}
    }
    defer if (index_bytes) |b| allocator.free(b);
    defer if (have_map) map.deinit();

    if (have_map) {
        var core_rows: usize = 0;
        var matched: usize = 0;
        for (kegs, 0..) |row, i| {
            if (isLocalRow(row)) continue; // out of scope: stays `.unknown`
            if (!isCorePathRow(row)) {
                needs_fetch[i] = true; // tap cask → per-HEAD
                continue;
            }
            core_rows += 1;
            // Membership, not provability: an entry that fails to parse still
            // proves the map itself is healthy, so it must not trip the guard.
            if (map.contains(row.name)) matched += 1;
            dispositions[i] = try mapDisposition(allocator, &map, row);
            // A miss on a healthy map means "no upstream info" — unknown,
            // no per-keg refetch.
        }

        // Fail loud: core rows present but none matched → bad map.
        if (core_rows > 0 and matched == 0) {
            warnVersionMapDegraded(kind, core_rows);
            for (kegs, 0..) |row, i| {
                if (isCorePathRow(row)) needs_fetch[i] = true;
            }
        }
    } else {
        // No map → every row via per-keg, except local rows: they have no
        // upstream, so a fetch could only fail and taint `complete`.
        for (kegs, 0..) |row, i| needs_fetch[i] = !isLocalRow(row);
    }

    // One dedup cache shared by every per-keg row (tap-HEAD coalescing).
    var head_cache = TapHeadResolve.init(allocator, ctx.io);
    defer head_cache.deinit();

    // Fetch pass — gather the rows still needing a network resolve and run
    // them through the (sub-)serial-or-pool path, then scatter results.
    var n_fetch: usize = 0;
    for (needs_fetch) |f| {
        if (f) n_fetch += 1;
    }
    if (n_fetch > 0) {
        const sub_kegs = try allocator.alloc(KegRow, n_fetch);
        defer allocator.free(sub_kegs);
        const sub_idx = try allocator.alloc(usize, n_fetch);
        defer allocator.free(sub_idx);
        const sub_latest = try allocator.alloc(Upstream, n_fetch);
        defer allocator.free(sub_latest);
        @memset(sub_latest, .unresolved);
        errdefer for (sub_latest) |u| {
            if (u == .latest) allocator.free(u.latest);
        };

        var j: usize = 0;
        for (kegs, 0..) |row, i| {
            if (needs_fetch[i]) {
                sub_kegs[j] = row;
                sub_idx[j] = i;
                j += 1;
            }
        }

        try resolveViaFetch(ctx, allocator, &head_cache, db, api, cache_dir, sub_kegs, workers_override, kind, sub_latest);
        // Fetch rows are `unknown` until now (the map never wrote them), so
        // overwriting the slot cannot strand a payload.
        for (sub_idx, 0..) |orig, k| {
            if (sub_latest[k] == .unresolved) complete.* = false;
            dispositions[orig] = fetchDisposition(sub_latest[k]);
            sub_latest[k] = .unresolved; // ownership moved into the disposition
        }
    }

    return dispositions;
}

/// Collapse dispositions into the report's shape: only `needs_upgrade` is a
/// line. `proven_current` and `unknown` are both absent — the report cannot
/// tell them apart, which is exactly the distinction callers now can.
fn assembleEntries(
    allocator: std.mem.Allocator,
    kegs: []const KegRow,
    dispositions: []Disposition,
) std.mem.Allocator.Error![]OutdatedEntry {
    var out: std.ArrayList(OutdatedEntry) = try .initCapacity(allocator, kegs.len);
    errdefer {
        for (out.items) |e| {
            allocator.free(e.name);
            allocator.free(e.installed);
            allocator.free(e.latest);
        }
        out.deinit(allocator);
    }

    for (kegs, 0..) |row, i| {
        const latest = switch (dispositions[i]) {
            .needs_upgrade => |l| l,
            .proven_current, .unknown => continue,
        };
        // Hand ownership of `latest` over to the entry; clear the
        // slot so the caller's cleanup doesn't double-free it.
        dispositions[i] = .unknown;
        errdefer allocator.free(latest);

        const name_dup = try allocator.dupe(u8, row.name);
        errdefer allocator.free(name_dup);
        // Show the keg's revision-aware version so a `1.2_1 -> 1.2_2`
        // bump reads correctly; revision 0 stays the bare `1.2`.
        var installed_buf: [256]u8 = undefined;
        const installed_str = formula_mod.pkgVersion(&installed_buf, row.version, row.revision) catch row.version;
        const installed_dup = try allocator.dupe(u8, installed_str);

        try out.append(allocator, .{
            .name = name_dup,
            .installed = installed_dup,
            .latest = latest,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Fetch + parse the upstream latest version for `row` onto `alloc`.
/// Best-effort: network or parse failures collapse to null. Shared by
/// the serial and pool paths so the JSON-shape logic lives once.
/// `io` and `environ` are only consumed by the tap-cask branch (which
/// needs them for the per-tap HEAD resolve + raw `.rb` fetch); core-
/// API formula/cask lookups go through `api` which already wraps the
/// shared HTTP client.
fn upstreamLatest(
    alloc: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    io: std.Io,
    environ: std.process.Environ,
    kind: Kind,
    row: KegRow,
) ?[]u8 {
    return switch (kind) {
        .formula => blk: {
            // Pre-route third-party-tap formulae to the tap HEAD: the core API
            // 404s for them, same as tap casks, so the API path would silently
            // drop the row from the audit.
            if (row.tap) |tap_label| {
                if (!install_args_mod.isCoreTap(tap_label)) {
                    break :blk tapFormulaLatestVersion(alloc, head_cache, db, io, environ, tap_label, row.name, api.http, row.rb_side);
                }
            }
            const json = api.fetchFormula(row.name) catch break :blk null;
            defer alloc.free(json);
            break :blk parseFormulaLatest(alloc, json);
        },
        .cask => blk: {
            // Pre-route to the owning tap when set: the core API 404s
            // for third-party-tap casks, so the API path would silently
            // drop the row from the audit. Same shape as `upgradeCask`.
            if (row.tap) |tap_label| {
                if (!install_args_mod.isCoreTap(tap_label)) {
                    break :blk tapCaskLatestVersion(alloc, head_cache, db, io, environ, tap_label, row.name, api.http);
                }
            }
            const json = api.fetchCask(row.name) catch break :blk null;
            defer alloc.free(json);
            var cask = cask_mod.parseCask(alloc, json) catch break :blk null;
            defer cask.deinit();
            // Not installable here, so not outdated here either.
            if (!cask.os_supported) break :blk null;
            break :blk alloc.dupe(u8, cask.version) catch null;
        },
    };
}

/// In-process dedup cache for tap-HEAD resolves during one
/// `mt outdated` invocation. N installed casks from the same tap
/// share a single underlying conditional GET — without this, the
/// worker pool fired N parallel resolves and (in the rare case
/// upstream just moved) spent N rate-limit tokens for what the
/// next invocation would coalesce to one. Cross-process caching
/// still lives in the DB's `head_etag` column.
///
/// A single mutex serialises distinct-tap resolves too — the
/// alternative (per-tap mutex + condition variable) was rejected
/// as over-engineering for the typical 1–3 distinct taps an
/// `mt outdated` actually sees. The resolver is injected so tests
/// can drive dedup mechanics without an HTTP transport.
pub const TapHeadResolve = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// `null` value caches a known-failing resolve so sibling workers
    /// don't retry the same dead endpoint within one invocation.
    map: std.StringHashMap(?[]const u8),
    /// Same idea for the raw `.rb` host, which the HEAD cache cannot shield
    /// when the API and raw hosts differ: paid for once per run, not per keg.
    tripped: tap_mod.TrippedHosts = .{},

    /// Bundled userdata + fn pointer — mirrors `client.ProgressCallback`'s
    /// shape so call sites read uniformly across the codebase.
    pub const Resolver = struct {
        userdata: *anyopaque,
        resolve: *const fn (
            userdata: *anyopaque,
            alloc: std.mem.Allocator,
            tap_label: []const u8,
        ) ?[]const u8,
    };

    pub fn init(backing: std.mem.Allocator, io: std.Io) TapHeadResolve {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .io = io,
            .map = .init(backing),
        };
    }

    pub fn deinit(self: *TapHeadResolve) void {
        self.map.deinit();
        self.arena.deinit();
    }

    /// Lookup-or-resolve. The returned slice (when non-null) is borrowed
    /// from the cache's arena and stays valid for the cache's lifetime.
    /// Holds the mutex across the resolver by design: that's the
    /// invariant that turns N concurrent same-label calls into one.
    pub fn getOrResolve(
        self: *TapHeadResolve,
        tap_label: []const u8,
        resolver: Resolver,
    ) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.map.get(tap_label)) |maybe_sha| return maybe_sha;

        const a = self.arena.allocator();
        const sha = resolver.resolve(resolver.userdata, a, tap_label);
        // catch return sha: cache-insert OOM degrades to "no cache hit
        // next time" — sibling workers re-resolve but no correctness
        // issue. Returning null instead would hide a successful resolve.
        const key_owned = a.dupe(u8, tap_label) catch return sha;
        self.map.put(key_owned, sha) catch return sha;
        return sha;
    }
};

const fs_test_io = std.Options.debug_io;

var scratch_seq: std.atomic.Value(u32) = .init(0);

/// Stands in for std.testing.tmpDir, which builds under .zig-cache - a tree the
/// build system owns and rewrites underneath concurrent test runs. The pid and
/// sequence keep overlapping runs from deleting each other's fixtures.
const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,
    dir: std.Io.Dir,

    fn init(comptime tag: []const u8) !Scratch {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const raw = try arena.allocator().printSentinel(
            "/tmp/malt_" ++ tag ++ "_{d}_{d}",
            .{ std.c.getpid(), scratch_seq.fetchAdd(1, .monotonic) },
            0,
        );
        std.Io.Dir.cwd().deleteTree(fs_test_io, raw) catch {};
        try std.Io.Dir.cwd().createDirPath(fs_test_io, raw);
        // /tmp is a symlink to /private/tmp on macOS; resolve once so paths the
        // code under test reports compare equal to `base`.
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var d = try std.Io.Dir.cwd().openDir(fs_test_io, raw, .{});
        errdefer d.close(fs_test_io);
        const n = try std.Io.Dir.realPath(d, fs_test_io, &buf);
        const base = try arena.allocator().dupeSentinel(u8, buf[0..n], 0);
        return .{ .arena = arena, .base = base, .dir = d };
    }

    fn deinit(self: *Scratch) void {
        self.dir.close(fs_test_io);
        std.Io.Dir.cwd().deleteTree(fs_test_io, self.base) catch {};
        self.arena.deinit();
    }
};

test "TapHeadResolve: second call for same label returns cached value (no second resolve)" {
    var cache = TapHeadResolve.init(std.testing.allocator, std.Options.debug_io);
    defer cache.deinit();

    const Counter = struct {
        var count: usize = 0;
        fn resolve(_: *anyopaque, a: std.mem.Allocator, _: []const u8) ?[]const u8 {
            count += 1;
            return a.dupe(u8, "0123456789abcdef0123456789abcdef01234567") catch null;
        }
    };
    Counter.count = 0;
    var dummy: u8 = 0;

    const a1 = cache.getOrResolve("user/repo", .{ .userdata = &dummy, .resolve = Counter.resolve });
    const a2 = cache.getOrResolve("user/repo", .{ .userdata = &dummy, .resolve = Counter.resolve });
    try std.testing.expect(a1 != null);
    try std.testing.expect(a2 != null);
    try std.testing.expectEqualStrings(a1.?, a2.?);
    try std.testing.expectEqual(@as(usize, 1), Counter.count);
}

test "TapHeadResolve: distinct labels resolve independently (1 call each)" {
    var cache = TapHeadResolve.init(std.testing.allocator, std.Options.debug_io);
    defer cache.deinit();

    const Counter = struct {
        var count: usize = 0;
        fn resolve(_: *anyopaque, a: std.mem.Allocator, label: []const u8) ?[]const u8 {
            count += 1;
            return a.dupe(u8, label) catch null;
        }
    };
    Counter.count = 0;
    var dummy: u8 = 0;

    const r: TapHeadResolve.Resolver = .{ .userdata = &dummy, .resolve = Counter.resolve };
    _ = cache.getOrResolve("user/repo-a", r);
    _ = cache.getOrResolve("user/repo-b", r);
    _ = cache.getOrResolve("user/repo-a", r);
    _ = cache.getOrResolve("user/repo-b", r);
    try std.testing.expectEqual(@as(usize, 2), Counter.count);
}

test "TapHeadResolve: caches a null result so sibling workers don't retry a dead endpoint" {
    var cache = TapHeadResolve.init(std.testing.allocator, std.Options.debug_io);
    defer cache.deinit();

    const Counter = struct {
        var count: usize = 0;
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8) ?[]const u8 {
            count += 1;
            return null;
        }
    };
    Counter.count = 0;
    var dummy: u8 = 0;

    const r: TapHeadResolve.Resolver = .{ .userdata = &dummy, .resolve = Counter.resolve };
    _ = cache.getOrResolve("user/repo", r);
    _ = cache.getOrResolve("user/repo", r);
    _ = cache.getOrResolve("user/repo", r);
    try std.testing.expectEqual(@as(usize, 1), Counter.count);
}

const ConcurrentResolveCtx = struct {
    cache: *TapHeadResolve,
    label: []const u8,
    counter: *std.atomic.Value(usize),
    /// Barrier so all N threads reach the cache call simultaneously —
    /// otherwise the first thread might finish before the rest start
    /// and the test passes for the wrong reason (single-thread serial
    /// rather than locked dedup).
    barrier: *std.atomic.Value(usize),
    expected: usize,

    fn resolve(userdata: *anyopaque, a: std.mem.Allocator, _: []const u8) ?[]const u8 {
        // Unpack the userdata pointer the cache hands back per call.
        const self: *ConcurrentResolveCtx = @ptrCast(@alignCast(userdata));
        _ = self.counter.fetchAdd(1, .acq_rel);
        return a.dupe(u8, "0123456789abcdef0123456789abcdef01234567") catch null;
    }

    fn worker(self: *ConcurrentResolveCtx) void {
        _ = self.barrier.fetchAdd(1, .acq_rel);
        while (self.barrier.load(.acquire) < self.expected) {} // spin until everyone arrived
        _ = self.cache.getOrResolve(self.label, .{ .userdata = self, .resolve = ConcurrentResolveCtx.resolve });
    }
};

test "TapHeadResolve: concurrent same-label calls resolve exactly once" {
    var cache = TapHeadResolve.init(std.testing.allocator, std.Options.debug_io);
    defer cache.deinit();

    var counter = std.atomic.Value(usize).init(0);
    var barrier = std.atomic.Value(usize).init(0);
    const thread_count: usize = 8;
    var ctxs: [thread_count]ConcurrentResolveCtx = undefined;
    for (&ctxs) |*c| c.* = .{
        .cache = &cache,
        .label = "user/repo",
        .counter = &counter,
        .barrier = &barrier,
        .expected = thread_count,
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads, &ctxs) |*t, *c| {
        t.* = try std.Thread.spawn(.{}, ConcurrentResolveCtx.worker, .{c});
    }
    for (threads) |t| t.join();

    // The whole point of this fix: N concurrent same-label calls collapse to 1.
    try std.testing.expectEqual(@as(usize, 1), counter.load(.acquire));
}

/// Surface a tap HEAD-resolve failure during the outdated audit. Pre-
/// fix this collapsed silently to null and the cask got classified as
/// up-to-date — a real upgrade could sit unannounced for hours when
/// the only thing wrong was a transient rate limit. The wording mirrors
/// `describeResolveError` so the install/upgrade/outdated paths share
/// one user-actionable line.
fn warnTapHeadResolveFailed(tap_label: []const u8, err: tap_mod.TapError, forge_kind: forge.Forge, host: []const u8) void {
    var rerr_buf: [512]u8 = undefined;
    output.warn(
        "Could not resolve {s}'s HEAD: {s}",
        .{ tap_label, tap_mod.describeResolveError(&rerr_buf, err, forge_kind, host) },
    );
}

/// Companion to `warnTapHeadResolveFailed` for the raw `.rb` fetch /
/// parse leg. Same intent — never silently drop a cask from the audit.
fn warnTapCaskFetchFailed(tap_label: []const u8, token: []const u8, reason: []const u8) void {
    output.warn(
        "Could not check {s}/{s} for upgrades: {s}",
        .{ tap_label, token, reason },
    );
}

/// Production resolver: a conditional GET that sends the DB-cached etag
/// but never writes back; only mutating commands advance the pin.
/// Bound to the `*HeadResolverCtx` the cache passes back per call. The
/// arena `a` is the cache's arena, so returned slices live for the
/// cache's lifetime without an extra dupe at the call site.
const HeadResolverCtx = struct {
    io: std.Io,
    environ: std.process.Environ,
    db: *sqlite.Database,
    offline: bool,

    fn resolve(userdata: *anyopaque, a: std.mem.Allocator, tap_label: []const u8) ?[]const u8 {
        // Unpack the userdata pointer the cache hands back per call.
        const self: *HeadResolverCtx = @ptrCast(@alignCast(userdata));
        const urls = tap_mod.resolveTapBaseUrls(a, self.db, tap_label) catch return null;

        // catch null: a DB hiccup here just degrades to "no cached pin /
        // etag" — the resolve then runs unconditional (same as a cold
        // start), which is the right fallback.
        const cached_sha = tap_mod.getCommitSha(a, self.db, tap_label) catch null;
        const cached_etag = tap_mod.getHeadEtag(a, self.db, tap_label) catch null;

        var res = tap_mod.resolveHeadCommit(self.io, self.environ, a, self.offline, urls.forge, urls.api_head_url, cached_etag) catch |err| {
            warnTapHeadResolveFailed(tap_label, err, urls.forge, urls.host);
            return null;
        };
        defer res.deinit();

        const final_sha = if (res.not_modified)
            (cached_sha orelse {
                warnTapHeadResolveFailed(tap_label, tap_mod.TapError.ResolveFailed, urls.forge, urls.host);
                return null;
            })
        else
            (res.sha orelse {
                warnTapHeadResolveFailed(tap_label, tap_mod.TapError.MalformedJson, urls.forge, urls.host);
                return null;
            });

        // Dupe into arena so the cache owns the slice after res.deinit().
        // Never persist (sha, etag) here: `taps.commit_sha` is what upgrade
        // reads as "installed at", so a read-only check must not advance it.
        // Cost: a moved tap costs one 200 per recompute until the next
        // upgrade or `mt tap --refresh` re-pins.
        return a.dupe(u8, final_sha) catch null;
    }
};

/// Resolve a tap package's upstream version from its `.rb` at the tap HEAD.
/// `subtrees` are tried in order (e.g. `Formula/` then a root `<name>.rb`); the
/// first 200 wins. Null on any failure, with a one-line warning so the user
/// (and the regression skip-guards) can tell "up to date" from "couldn't reach
/// the tap". `noun` only colours the unsupported-DSL warning.
fn tapRawLatestVersion(
    alloc: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    io: std.Io,
    environ: std.process.Environ,
    tap_label: []const u8,
    name: []const u8,
    http: *client_mod.HttpClient,
    subtrees: []const forge.RawKind,
    noun: []const u8,
) ?[]u8 {
    const slash = std.mem.findScalar(u8, tap_label, '/') orelse return null;
    if (slash == 0 or slash == tap_label.len - 1) return null;

    // Dedup'd HEAD resolve: N workers for the same tap pay 1 API call,
    // not N (and the rare moved-tap race costs 1 token, not N).
    var rctx = HeadResolverCtx{ .io = io, .environ = environ, .db = db, .offline = http.offline };
    const fresh_sha = head_cache.getOrResolve(tap_label, .{
        .userdata = &rctx,
        .resolve = HeadResolverCtx.resolve,
    }) orelse return null;

    // The .rb fetch is per-package (different name per row), so it stays
    // out of the cache — only the tap-HEAD resolve dedups.
    const urls = tap_mod.resolveTapBaseUrls(alloc, db, tap_label) catch return null;
    defer urls.deinit(alloc);

    // Reuse the caller's pooled client (it already carries the correct
    // offline flag) so every tap row shares one kept-alive connection.
    return tapVersionFromSubtrees(alloc, http, environ, urls.forge, urls.raw_base, fresh_sha, name, subtrees, noun, tap_label, &head_cache.tripped);
}

/// Fetch the `.rb` via the shared `tap.fetchRawFile` leaf (first 200 wins) and
/// parse its `version`, else warn + null. The fetch loop lives in `core/tap`
/// so the upgrade dry-run shares it; the parse + messaging stay here (leaf is
/// UI-agnostic). Driven by a localhost server in tests via `raw_base`.
fn tapVersionFromSubtrees(
    alloc: std.mem.Allocator,
    http: *client_mod.HttpClient,
    environ: std.process.Environ,
    forge_kind: forge.Forge,
    raw_base: []const u8,
    sha: []const u8,
    name: []const u8,
    subtrees: []const forge.RawKind,
    noun: []const u8,
    tap_label: []const u8,
    tripped: ?*tap_mod.TrippedHosts,
) ?[]u8 {
    var fetch = tap_mod.fetchRawFile(http, environ, forge_kind, raw_base, sha, name, subtrees, tripped) catch {
        warnTapCaskFetchFailed(tap_label, name, "Network failure while reading the .rb");
        return null;
    };
    switch (fetch) {
        .not_found => |miss| {
            const status = miss.status;
            var status_buf: [64]u8 = undefined;
            const reason = std.mem.print(&status_buf, "GitHub returned status {d} for the .rb", .{status}) catch "GitHub returned a non-200 status for the .rb";
            warnTapCaskFetchFailed(tap_label, name, reason);
            return null;
        },
        .found => |*rb_resp| {
            defer rb_resp.deinit();
            const rb_info = install_rb_parse_mod.parseRubyFormula(rb_resp.body) orelse {
                if (install_rb_parse_mod.optsOutOfChecksum(rb_resp.body)) {
                    warnTapCaskFetchFailed(tap_label, name, "the recipe " ++ install_rb_parse_mod.checksum_opt_out_reason);
                    return null;
                }
                var dsl_buf: [96]u8 = undefined;
                const reason = std.mem.print(&dsl_buf, "unsupported Ruby DSL shape — use `brew upgrade` for this {s}", .{noun}) catch "unsupported Ruby DSL shape";
                warnTapCaskFetchFailed(tap_label, name, reason);
                return null;
            };
            // Qualify with the .rb revision so a tap revision-only bump is
            // detected, matching the core fetch path. Casks have no revision to
            // qualify with, so a qualified string here could never equal an
            // installed one — see the outdated policy note above.
            // Keyed on the primary subtree, not the list length, so adding a
            // root-layout cask fallback the way `.formula_root` was added
            // cannot silently re-qualify. A keg resolved from `Casks/` on the
            // formula leg lands here too; goreleaser casks carry no `revision`,
            // so the qualification is a no-op and the bare version still matches.
            const is_cask = subtrees.len > 0 and subtrees[0] == .cask;
            const revision = if (is_cask) 0 else rb_info.revision;
            var ver_buf: [256]u8 = undefined;
            const qualified = formula_mod.pkgVersion(&ver_buf, rb_info.version, revision) catch rb_info.version;
            return alloc.dupe(u8, qualified) catch null;
        },
    }
}

/// Tap cask: `Casks/<token>.rb` at the tap HEAD.
fn tapCaskLatestVersion(
    alloc: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    io: std.Io,
    environ: std.process.Environ,
    tap_label: []const u8,
    token: []const u8,
    http: *client_mod.HttpClient,
) ?[]u8 {
    return tapRawLatestVersion(alloc, head_cache, db, io, environ, tap_label, token, http, &.{.cask}, "cask");
}

/// Tap formula, by the keg's side. `.unknown`: `Formula/`, `Casks/` (a tarball
/// cask installed as a keg), lowercase `formula/`, root - the install order.
/// `.formula`: `Formula/`, `formula/`, root, then `Casks/` last, so a same-named
/// cask never shadows it. `.cask`: `Casks/` only.
fn tapFormulaLatestVersion(
    alloc: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    io: std.Io,
    environ: std.process.Environ,
    tap_label: []const u8,
    name: []const u8,
    http: *client_mod.HttpClient,
    side: tap_mod.KegRbSide,
) ?[]u8 {
    return tapRawLatestVersion(alloc, head_cache, db, io, environ, tap_label, name, http, tap_mod.kegRbSubtrees(side), "formula");
}

/// Serial-path single-row check. `latest` is caller-owned.
fn fetchLatest(
    allocator: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    api: *api_mod.BrewApi,
    io: std.Io,
    environ: std.process.Environ,
    kind: Kind,
    row: KegRow,
) std.mem.Allocator.Error!Upstream {
    const v = upstreamLatest(allocator, head_cache, db, api, io, environ, kind, row) orelse return .unresolved;
    // The shared currency policy qualifies the installed side and compares it to
    // the (already revision-qualified) upstream. Anything but a proven match is
    // outdated: malt mirrors the tap as source of truth — see the outdated-policy
    // note above `Disposition`.
    if (formula_mod.isCurrent(row.version, row.revision, v) == .current) {
        allocator.free(v);
        return .current;
    }
    return .{ .latest = v };
}

/// Pull `versions.stable` out of a Homebrew formula JSON document.
/// Returns a fresh caller-owned copy or null if the field is missing /
/// the document is malformed.
pub fn parseFormulaLatest(allocator: std.mem.Allocator, json_bytes: []const u8) ?[]u8 {
    return parseFormulaLatestFor(allocator, json_bytes, cask_variation.runningMacosMajor());
}

/// `parseFormulaLatest` with the host injected. Null too when no bottle
/// fits this macOS: an upgrade the host refuses is not an upgrade.
pub fn parseFormulaLatestFor(allocator: std.mem.Allocator, json_bytes: []const u8, host_major: ?u32) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{}) catch return null;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const versions_val = obj.get("versions") orelse return null;
    const versions_obj = switch (versions_val) {
        .object => |o| o,
        else => return null,
    };
    const stable_val = versions_obj.get("stable") orelse return null;
    const stable = switch (stable_val) {
        .string => |s| s,
        else => return null,
    };
    // Printed raw by `outdated`, and `upgrade` refuses the same record.
    if (path_component.hasControlByte(stable)) return null;
    if (!cask_variation.bottlePourable(obj.get("bottle"), host_major)) return null;
    // Qualify with the top-level revision so the fetch fallback catches a
    // revision-only bump (1.2.3 -> 1.2.3_1), mirroring the map path. Absent or
    // non-integer revision is treated as 0; an overflow degrades to the bare
    // stable rather than dropping the row.
    const revision: i64 = switch (obj.get("revision") orelse std.json.Value{ .integer = 0 }) {
        .integer => |n| n,
        else => 0,
    };
    var buf: [256]u8 = undefined;
    const qualified = formula_mod.pkgVersion(&buf, stable, revision) catch stable;
    return allocator.dupe(u8, qualified) catch null;
}

// --- Pool path ---

const WorkerCtx = struct {
    io: std.Io,
    /// Carried so tap-cask rows can resolve their owning tap's HEAD
    /// through `tap_mod.resolveHeadCommit`, which reads GitHub auth
    /// tokens from the parent process environ.
    environ: std.process.Environ,
    /// Shared dedup cache: N workers checking the same tap_label pay
    /// 1 API call across the whole `mt outdated` invocation.
    head_cache: *TapHeadResolve,
    /// Shared DB pointer for cached-etag lookup / persist. Safe under
    /// SQLite SERIALIZED mode (the build sets THREADSAFE=1) — sibling
    /// workers serialise on the per-statement mutex.
    db: *sqlite.Database,
    arena: std.heap.ArenaAllocator,
    pool: *pool_mod.HttpClientPool,
    cache_dir: []const u8,
    /// Snapshot of `ctx.mirrors.api_base` so workers inherit the
    /// mirror override without re-walking the env on a worker thread.
    api_base: []const u8,
    /// Snapshot of `ctx.offline` so workers gate fetches identically
    /// to the serial path without re-walking the env per thread.
    offline: bool,
    row: KegRow,
    kind: Kind,
    /// Result allocated on the **caller** allocator so it survives
    /// arena teardown.
    out: Upstream = .unresolved,
    /// Out-of-memory from caller-allocator dupe; surfaced after join.
    /// Other failures stay silent to match the serial behaviour.
    err: ?std.mem.Allocator.Error = null,
};

const PoolState = struct {
    next_idx: std.atomic.Value(usize),
    ctxs: []WorkerCtx,
    out_allocator: std.mem.Allocator,
};

fn poolWorker(state: *PoolState) void {
    while (true) {
        const idx = state.next_idx.fetchAdd(1, .acq_rel);
        if (idx >= state.ctxs.len) return;
        const wctx = &state.ctxs[idx];
        runOne(state.out_allocator, wctx);
    }
}

fn runOne(out_alloc: std.mem.Allocator, wctx: *WorkerCtx) void {
    const http = wctx.pool.acquire();
    defer wctx.pool.release(http);

    const arena_alloc = wctx.arena.allocator();
    var local_api = api_mod.BrewApi.init(wctx.io, arena_alloc, http, wctx.cache_dir);
    local_api.base_url = wctx.api_base;
    local_api.offline = wctx.offline;
    const latest = upstreamLatest(arena_alloc, wctx.head_cache, wctx.db, &local_api, wctx.io, wctx.environ, wctx.kind, wctx.row) orelse return;
    // Same shared currency policy as the serial `fetchLatest` path: qualify the
    // installed side so a revision-only bump isn't read as bare.
    if (formula_mod.isCurrent(wctx.row.version, wctx.row.revision, latest) == .current) {
        wctx.out = .current;
        return;
    }

    // Move into the caller's allocator so the result outlives `arena.deinit()`.
    wctx.out = if (out_alloc.dupe(u8, latest)) |owned| .{ .latest = owned } else |e| blk: {
        wctx.err = e;
        break :blk .unresolved;
    };
}

fn runPool(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    head_cache: *TapHeadResolve,
    db: *sqlite.Database,
    cache_dir: []const u8,
    kegs: []const KegRow,
    workers_override: ?usize,
    kind: Kind,
    latest_versions: []Upstream,
) std.mem.Allocator.Error!void {
    const worker_count = outdatedWorkerCount(kegs.len, workers_override);
    std.debug.assert(worker_count > 0);

    var http_pool = try pool_mod.HttpClientPool.init(ctx.io, ctx.environ, allocator, worker_count);
    defer http_pool.deinit();
    http_pool.setOfflineAll(ctx.offline);

    const ctxs = try allocator.alloc(WorkerCtx, kegs.len);
    defer {
        for (ctxs) |*c| c.arena.deinit();
        allocator.free(ctxs);
    }
    // Thread-safe heap for per-row worker arenas.
    for (ctxs, 0..) |*c, i| c.* = .{
        .io = ctx.io,
        .environ = ctx.environ,
        .head_cache = head_cache,
        .db = db,
        .arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator),
        .pool = &http_pool,
        .cache_dir = cache_dir,
        .api_base = ctx.mirrors.api_base,
        .offline = ctx.offline,
        .row = kegs[i],
        .kind = kind,
    };

    var state: PoolState = .{
        .next_idx = std.atomic.Value(usize).init(0),
        .ctxs = ctxs,
        .out_allocator = allocator,
    };

    const threads = try allocator.alloc(std.Thread, worker_count);
    defer allocator.free(threads);

    var spawned: usize = 0;
    for (0..worker_count) |_| {
        if (std.Thread.spawn(.{}, poolWorker, .{&state})) |t| {
            threads[spawned] = t;
            spawned += 1;
        } else |_| {
            // Spawn failure: drain remaining work inline on this thread.
            poolWorker(&state);
        }
    }
    for (threads[0..spawned]) |t| t.join();

    // Move every successful out into the caller's slot first so the
    // caller's errdefer can free partial-success memory if we then
    // surface a worker OOM.
    for (ctxs, 0..) |c, i| {
        latest_versions[i] = c.out;
    }
    for (ctxs) |c| {
        if (c.err) |e| return e;
    }
}

test "WorkerCtx: per-row arena accepts testing.allocator backing without leaking" {
    // Pin the per-row dupe + KB-scale alloc + deinit shape. Production
    // backs the same arena with `smp_allocator`; the inline test
    // guarantees `testing.allocator` still works so future leak coverage
    // can land here without re-plumbing.
    // Field-only smoke: db isn't dereferenced, so an undefined ptr is
    // safe here (mirrors `.pool = undefined`). Real workers always get
    // a live DB from `runPool`.
    var wctx: WorkerCtx = .{
        .io = std.Options.debug_io,
        .environ = std.process.Environ.empty,
        .head_cache = undefined,
        .db = undefined,
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .pool = undefined,
        .cache_dir = "",
        .api_base = "",
        .offline = false,
        .row = .{ .name = "", .version = "" },
        .kind = .formula,
    };
    defer wctx.arena.deinit();

    const a = wctx.arena.allocator();
    _ = try a.dupe(u8, "wget");
    _ = try a.alloc(u8, 1024);
}

test "writeSnapshotEntries writes a snapshot the reader round-trips field-for-field" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const ctx: AppCtx = .{ .io = io, .environ = .empty };

    var s = try Scratch.init("refresh_snapshot_roundtrip");
    defer s.deinit();
    const cache_dir = s.base;

    const formulas = [_]OutdatedEntry{
        .{ .name = @constCast("wget"), .installed = @constCast("1.21.3"), .latest = @constCast("1.21.4") },
    };
    const casks = [_]OutdatedEntry{
        .{ .name = @constCast("firefox"), .installed = @constCast("120.0"), .latest = @constCast("121.0") },
    };

    try writeSnapshotEntries(&ctx, std.testing.allocator, cache_dir, &formulas, &casks);

    // A successful read is the version-2 assertion: `parseSnapshot` refuses any
    // other version, so a non-null result proves the leaf wrote the version-2
    // shape. The entries must survive the round-trip byte-for-byte, and the
    // timestamp policy must stamp a real (non-zero) clock reading.
    const read = snap_mod.readSnapshot(io, std.testing.allocator, cache_dir) orelse
        return error.SnapshotUnreadable;
    defer snap_mod.freeSnapshot(std.testing.allocator, read);

    try std.testing.expect(read.generated_at_ms > 0);
    try std.testing.expectEqual(@as(usize, 1), read.formulas.len);
    try std.testing.expectEqualStrings("wget", read.formulas[0].name);
    try std.testing.expectEqualStrings("1.21.3", read.formulas[0].installed);
    try std.testing.expectEqualStrings("1.21.4", read.formulas[0].latest);
    try std.testing.expectEqual(@as(usize, 1), read.casks.len);
    try std.testing.expectEqualStrings("firefox", read.casks[0].name);
    try std.testing.expectEqualStrings("120.0", read.casks[0].installed);
    try std.testing.expectEqualStrings("121.0", read.casks[0].latest);
}

test "outdatedWorkerCount caps at the default for large N" {
    try std.testing.expectEqual(
        @as(usize, outdated_default_workers),
        outdatedWorkerCount(50, null),
    );
}

test "outdatedWorkerCount returns N when N is below the default" {
    try std.testing.expectEqual(@as(usize, 3), outdatedWorkerCount(3, null));
    try std.testing.expectEqual(@as(usize, 0), outdatedWorkerCount(0, null));
}

test "outdatedWorkerCount respects env overrides above and below the default" {
    try std.testing.expectEqual(@as(usize, 4), outdatedWorkerCount(50, 4));
    // Power-user override: env wins over the default ceiling.
    try std.testing.expectEqual(@as(usize, 16), outdatedWorkerCount(50, 16));
}

test "shouldUsePool flips at the default-worker boundary" {
    try std.testing.expect(!shouldUsePool(0));
    try std.testing.expect(!shouldUsePool(outdated_default_workers - 1));
    try std.testing.expect(shouldUsePool(outdated_default_workers));
    try std.testing.expect(shouldUsePool(50));
}

test "parseWorkersEnv parses a positive integer" {
    try std.testing.expectEqual(@as(?usize, 4), parseWorkersEnv("4"));
    try std.testing.expectEqual(@as(?usize, 16), parseWorkersEnv("16"));
}

test "parseWorkersEnv rejects null, empty, zero, and non-numeric values" {
    try std.testing.expectEqual(@as(?usize, null), parseWorkersEnv(null));
    try std.testing.expectEqual(@as(?usize, null), parseWorkersEnv(""));
    try std.testing.expectEqual(@as(?usize, null), parseWorkersEnv("0"));
    try std.testing.expectEqual(@as(?usize, null), parseWorkersEnv("abc"));
    try std.testing.expectEqual(@as(?usize, null), parseWorkersEnv("-3"));
}

test "warnTapHeadResolveFailed surfaces rate-limit reason with the tap label" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    warnTapHeadResolveFailed("yuzeguitarist/deck", tap_mod.TapError.RateLimited, .github, "github.com");

    try std.testing.expect(std.mem.find(u8, buf.items, "yuzeguitarist/deck") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "Could not resolve") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "rate limit") != null);
}

test "warnTapHeadResolveFailed surfaces network failure for the regression skip-guards" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    warnTapHeadResolveFailed("user/repo", tap_mod.TapError.NetworkError, .github, "github.com");

    // Wording must hit both the user-facing "Could not resolve" header
    // and the existing skip-guard regex (`Network failure`) so the
    // regressions/*.sh scripts can tell a rate-limit fail from a real
    // assertion miss.
    try std.testing.expect(std.mem.find(u8, buf.items, "Could not resolve") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "Network failure") != null);
}

test "warnTapHeadResolveFailed renders the gitlab host + token on the CLI output path" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    warnTapHeadResolveFailed("grp/tap", tap_mod.TapError.RateLimited, .gitlab, "gitlab.com");

    // The whole point: a non-github tap's resolve failure reaches stderr
    // naming its own host + token var, never GitHub's.
    try std.testing.expect(std.mem.find(u8, buf.items, "grp/tap") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "gitlab.com") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "MALT_GITLAB_TOKEN") != null);
    // No github host or token leaked — a single "github" substring would
    // catch either (and avoids hard-coding the token literal the
    // tap-resolution-contract guard forbids outside the forge seam).
    try std.testing.expect(std.mem.find(u8, buf.items, "github") == null);
}

test "warnTapHeadResolveFailed keeps the Network-failure skip-guard phrase for gitea" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    warnTapHeadResolveFailed("team/tap", tap_mod.TapError.NetworkError, .gitea, "git.example.org");

    try std.testing.expect(std.mem.find(u8, buf.items, "git.example.org") != null);
    // The regressions/*.sh skip-guards grep "Network failure" — it must hold
    // for every forge, not just github.
    try std.testing.expect(std.mem.find(u8, buf.items, "Network failure") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "Could not resolve") != null);
}

test "warnTapCaskFetchFailed names both the tap and the token" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    warnTapCaskFetchFailed("yuzeguitarist/deck", "deckclip", "GitHub returned status 404 for the .rb");

    try std.testing.expect(std.mem.find(u8, buf.items, "yuzeguitarist/deck") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "deckclip") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "404") != null);
}

test "buildVersionMap parses tab-delimited entries with stable and revision" {
    const idx = "wget\t1.21.4\t0\nopenssl@3\t3.2.1\t2\n";
    var map = try buildVersionMap(std.testing.allocator, idx);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 2), map.count());
    const w = map.get("wget") orelse return error.MissingEntry;
    try std.testing.expectEqualStrings("1.21.4", w.stable);
    try std.testing.expectEqual(@as(i64, 0), w.revision);
    const o = map.get("openssl@3") orelse return error.MissingEntry;
    try std.testing.expectEqualStrings("3.2.1", o.stable);
    try std.testing.expectEqual(@as(i64, 2), o.revision);
}

test "parseFormulaLatest qualifies stable with the top-level revision" {
    const a = std.testing.allocator;
    // Revision present → revision-qualified.
    const bumped = parseFormulaLatest(a, "{\"versions\":{\"stable\":\"1.2.3\"},\"revision\":1}") orelse return error.ParseFailed;
    defer a.free(bumped);
    try std.testing.expectEqualStrings("1.2.3_1", bumped);

    // Revision absent → bare stable (revision 0).
    const bare = parseFormulaLatest(a, "{\"versions\":{\"stable\":\"1.2.3\"}}") orelse return error.ParseFailed;
    defer a.free(bare);
    try std.testing.expectEqualStrings("1.2.3", bare);
}

// A version that overflows pkgVersion's 256-byte buffer — the only way it
// fails, and the parse hole the union exists to close.
const unparseable_version = "1." ++ (&@as([300]u8, @splat('9')));

test "assembleEntries: only needs_upgrade is a line; proven_current and unknown are both absent" {
    const a = std.testing.allocator;
    const kegs = [_]KegRow{
        .{ .name = "cur", .version = "1.0" },
        .{ .name = "old", .version = "1.0" },
        .{ .name = "unk", .version = "1.0" },
    };
    var ds = [_]Disposition{
        .proven_current,
        .{ .needs_upgrade = try a.dupe(u8, "2.0") },
        .unknown,
    };
    defer for (ds) |d| freeDisposition(a, d);

    const entries = try assembleEntries(a, &kegs, &ds);
    defer {
        for (entries) |e| {
            a.free(e.name);
            a.free(e.installed);
            a.free(e.latest);
        }
        a.free(entries);
    }

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("old", entries[0].name);
    try std.testing.expectEqualStrings("2.0", entries[0].latest);
    // The payload moved into the entry; the slot must not free it again.
    try std.testing.expect(ds[1] == .unknown);
}

test "fetchDisposition: a fetch that resolved nothing is unknown, never proven_current" {
    // The old slot read null as "up to date"; the fetch path has no map, so it
    // cannot prove that — porting the null through would skip a real upgrade.
    try std.testing.expect(fetchDisposition(.unresolved) == .unknown);
}

test "fetchDisposition: a fetched current row stays unknown, never proven_current" {
    // The tri-state exists for the audit's completeness bit only; the upgrade
    // audit still pays a redundant attempt rather than trusting a fetch compare.
    try std.testing.expect(fetchDisposition(.current) == .unknown);
}

test "fetchDisposition: a resolved latest needs upgrade and carries the version" {
    const a = std.testing.allocator;
    const latest = try a.dupe(u8, "2.0.0");
    const d = fetchDisposition(.{ .latest = latest });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .needs_upgrade);
    try std.testing.expectEqualStrings("2.0.0", d.needs_upgrade);
}

test "mapDisposition: an unparseable upstream version yields unknown, never proven_current" {
    const a = std.testing.allocator;
    var map = try buildVersionMap(a, "wget\t" ++ unparseable_version ++ "\t0\n");
    defer map.deinit();

    const d = try mapDisposition(a, &map, .{ .name = "wget", .version = unparseable_version });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .unknown);
}

test "mapDisposition: a core row with byte-equal qualified versions is proven_current" {
    const a = std.testing.allocator;
    var map = try buildVersionMap(a, "wget\t1.21.4\t0\n");
    defer map.deinit();

    const d = try mapDisposition(a, &map, .{ .name = "wget", .version = "1.21.4" });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .proven_current);
}

test "mapDisposition: same version with a different revision needs upgrade, not proven_current" {
    const a = std.testing.allocator;
    var map = try buildVersionMap(a, "wget\t1.21.4\t2\n");
    defer map.deinit();

    const d = try mapDisposition(a, &map, .{ .name = "wget", .version = "1.21.4", .revision = 1 });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .needs_upgrade);
    try std.testing.expectEqualStrings("1.21.4_2", d.needs_upgrade);
}

test "mapDisposition: a core row missing from the map is unknown, not proven_current" {
    const a = std.testing.allocator;
    var map = try buildVersionMap(a, "curl\t8.0.0\t0\n");
    defer map.deinit();

    // The set-difference trap: absent must never read as current.
    const d = try mapDisposition(a, &map, .{ .name = "wget", .version = "1.21.4" });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .unknown);
}

test "mapDisposition: a tap row is unknown even when the map claims it is current" {
    const a = std.testing.allocator;
    var map = try buildVersionMap(a, "wget\t1.21.4\t0\n");
    defer map.deinit();

    // Version-truth must not answer for a row that lives by sha-truth.
    const d = try mapDisposition(a, &map, .{ .name = "wget", .version = "1.21.4", .tap = "user/repo" });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .unknown);
}

test "mapDisposition: a NULL-tap row is core and, absent from the map, is unknown" {
    const a = std.testing.allocator;
    var map = try buildVersionMap(a, "curl\t8.0.0\t0\n");
    defer map.deinit();

    const d = try mapDisposition(a, &map, .{ .name = "firefox", .version = "1.0", .tap = null });
    defer freeDisposition(a, d);
    try std.testing.expect(d == .unknown);
}

test "isCorePathRow routes core rows to the map and third-party taps per-HEAD" {
    // No tap or the homebrew core tap → bulk version map (formula and cask alike).
    try std.testing.expect(isCorePathRow(.{ .name = "wget", .version = "1" }));
    try std.testing.expect(isCorePathRow(.{ .name = "x", .version = "1", .tap = "homebrew/core" }));
    try std.testing.expect(isCorePathRow(.{ .name = "firefox", .version = "1" }));
    try std.testing.expect(isCorePathRow(.{ .name = "f", .version = "1", .tap = "homebrew/cask" }));
    // Third-party tap → per-HEAD `.rb`, for formulae as well as casks.
    try std.testing.expect(!isCorePathRow(.{ .name = "x", .version = "1", .tap = "user/repo" }));
    try std.testing.expect(!isCorePathRow(.{ .name = "f", .version = "1", .tap = "user/repo" }));
}

test "isLocalRow: only a --local keg is out of the audit's scope" {
    try std.testing.expect(isLocalRow(.{ .name = "older", .version = "1", .tap = "local" }));
    try std.testing.expect(!isLocalRow(.{ .name = "wget", .version = "1" }));
    try std.testing.expect(!isLocalRow(.{ .name = "x", .version = "1", .tap = "homebrew/core" }));
    try std.testing.expect(!isLocalRow(.{ .name = "x", .version = "1", .tap = "user/repo" }));
}

// Answers by request path — `/Formula/`, `/Casks/`, `/formula/`, or the root `<name>.rb` —
// with that layout's body, 404 when it is null; so a test can pin which layout
// a subtree list reaches and in what order.
const RbLayoutServer = struct {
    io: std.Io,
    listener: *std.Io.net.Server,
    formula_rb: ?[]const u8 = null,
    cask_rb: ?[]const u8 = null,
    lower_rb: ?[]const u8 = null,
    root_rb: ?[]const u8 = null,
    requests: std.atomic.Value(usize) = .init(0),

    fn serve(self: *RbLayoutServer) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var wbuf: [16 * 1024]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var writer = stream.writer(self.io, &wbuf);
            var srv = std.http.Server.init(&reader.interface, &writer.interface);
            var req = srv.receiveHead() catch return;
            _ = self.requests.fetchAdd(1, .monotonic);
            const target = req.head.target;
            const body: ?[]const u8 = if (std.mem.find(u8, target, "/Formula/") != null)
                self.formula_rb
            else if (std.mem.find(u8, target, "/Casks/") != null)
                self.cask_rb
            else if (std.mem.find(u8, target, "/formula/") != null)
                self.lower_rb
            else
                self.root_rb;
            if (body) |b| {
                req.respond(b, .{ .status = .ok }) catch return;
            } else {
                req.respond("", .{ .status = .not_found }) catch return;
            }
        }
    }
};

// The goreleaser `homebrew_casks` shape: a `Casks/<name>.rb` whose artifact is
// a plain tarball, which install materialises as a keg.
const tarball_cask_rb =
    \\cask "pkg" do
    \\  version "1.13.1"
    \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
    \\  url "https://x/releases/download/v1.13.1/pkg_Darwin_arm64.tar.gz"
    \\end
;

test "tapVersionFromSubtrees falls back to the root layout and parses the version" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // Root-layout formula; no literal `version`, so the version is derived from
    // the url (the koekeishiya/felixkratz shape). url + sha256 are required.
    const root_rb =
        \\class Pkg < Formula
        \\  url "https://x/releases/download/v1.2.3/pkg.tar.gz"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\end
    ;
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .root_rb = root_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{ .formula, .formula_root }, "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.2.3", v.?); // resolved from the root `.rb`
}

test "tapVersionFromSubtrees qualifies the resolved version with the .rb revision" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // A tap .rb whose stable is unchanged but whose revision bumped: the
    // resolved latest must carry `_2` so the fetch fallback flags the bump.
    const rev_rb =
        \\class Pkg < Formula
        \\  url "https://x/pkg-1.2.3.tar.gz"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\  version "1.2.3"
        \\  revision 2
        \\end
    ;
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .root_rb = rev_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{ .formula, .formula_root }, "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.2.3_2", v.?);
}

test "tapVersionFromSubtrees discards the revision on the cask leg" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // A hand-written tap cask carrying a stray `revision`: no Cask DSL stanza
    // produces one, but the shared Ruby parser picks it up anyway.
    const cask_rb =
        \\cask "pkg" do
        \\  version "1.2"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\  url "https://x/pkg-1.2.dmg"
        \\  revision 2
        \\end
    ;
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .cask_rb = cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{.cask}, "cask", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.2", v.?);
    // The convergence that actually failed: byte-equal to the bare `version`
    // upgrade's cask skip decision compares against.
    const parsed = install_rb_parse_mod.parseRubyFormula(cask_rb).?;
    try std.testing.expectEqualStrings(parsed.version, v.?);
}

test "tapVersionFromSubtrees resolves a keg whose .rb lives under Casks/" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // No `Formula/` and no root `.rb`: only the `Casks/` probe can answer, so
    // a list that never asks for it cannot pass by accident.
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .cask_rb = tarball_cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", tap_mod.keg_rb_subtrees, "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    // Bare version: the implicit revision 0 qualifies to nothing, so it stays
    // byte-equal to what install recorded.
    try std.testing.expectEqualStrings("1.13.1", v.?);
}

test "tapVersionFromSubtrees resolves a multi-arch cask whose arch/sha256 kwargs sit at top level" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // The canonical `brew create --cask` shape: no `on_macos` wrapper.
    const cask_rb =
        \\cask "pkg" do
        \\  arch arm: "aarch64", intel: "x64"
        \\  version "0.40.0"
        \\  sha256 arm:   "aaaaaaaa",
        \\         intel: "iiiiiiii"
        \\  url "https://x/releases/download/v#{version}/Pkg_#{version}_#{arch}.dmg"
        \\  app "Pkg.app"
        \\end
    ;
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .cask_rb = cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", tap_mod.keg_rb_subtrees, "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("0.40.0", v.?);
}

test "tapVersionFromSubtrees names sha256 :no_check instead of an unsupported DSL shape" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // A parseable opt-out compares like any recipe; this url cannot be expanded.
    const cask_rb =
        \\cask "pkg" do
        \\  version "2.0"
        \\  sha256 :no_check
        \\  url "https://x/pkg-#{language}.dmg"
        \\end
    ;
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .cask_rb = cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{.cask}, "cask", "user/repo", null);
    output.endStderrCapture();
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v == null);
    try std.testing.expect(std.mem.find(u8, buf.items, "sha256 :no_check") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "unsupported Ruby DSL shape") == null);
}

test "tapVersionFromSubtrees keeps a keg installed from Casks/ on Casks/ when a tap ships both" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    const formula_rb =
        \\class Pkg < Formula
        \\  url "https://x/pkg-2.0.0.tar.gz"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\  version "2.0.0"
        \\end
    ;
    // `mt install --cask` recorded Casks/, so the same-named formula must
    // not become this keg's upstream.
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .formula_rb = formula_rb, .cask_rb = tarball_cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", tap_mod.kegRbSubtrees(.cask), "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.13.1", v.?);
}

test "tapVersionFromSubtrees follows a formula keg to Casks/ when the tap moved the recipe there" {
    // A tap that moves `Formula/x.rb` to `Casks/x.rb` must not strand its formula kegs.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    var srv = RbLayoutServer{ .io = io, .listener = &listener, .cask_rb = tarball_cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", tap_mod.kegRbSubtrees(.formula), "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("1.13.1", v.?);
}

test "tapVersionFromSubtrees keeps a formula keg on formula/ when a same-named cask exists" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    const lower_rb =
        \\class Pkg < Formula
        \\  url "https://x/pkg-3.0.0.tar.gz"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\  version "3.0.0"
        \\end
    ;
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .lower_rb = lower_rb, .cask_rb = tarball_cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", tap_mod.kegRbSubtrees(.formula), "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("3.0.0", v.?);
}

test "tapVersionFromSubtrees reads Formula/ before Casks/ when a tap ships both" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    const formula_rb =
        \\class Pkg < Formula
        \\  url "https://x/pkg-2.0.0.tar.gz"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\  version "2.0.0"
        \\end
    ;
    // Install picks `Formula/` first, so the audit must read the same file.
    var srv = RbLayoutServer{ .io = io, .listener = &listener, .formula_rb = formula_rb, .cask_rb = tarball_cask_rb };
    const thread = try std.Thread.spawn(.{}, RbLayoutServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const v = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", tap_mod.keg_rb_subtrees, "formula", "user/repo", null);
    listener.deinit(io);
    thread.join();

    defer if (v) |vv| std.testing.allocator.free(vv);
    try std.testing.expect(v != null);
    try std.testing.expectEqualStrings("2.0.0", v.?);
    try std.testing.expectEqual(@as(usize, 1), srv.requests.load(.monotonic));
}

test "tapVersionFromSubtrees hands the breaker to the shared fetch so a dead host is paid once" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var srv = tap_mod.DropServer{ .io = io, .listener = &listener };
    const thread = try std.Thread.spawn(.{}, tap_mod.DropServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();
    http.retry_backoff_ms = &.{ 1, 1, 1 };

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tripped = tap_mod.TrippedHosts{};

    const a = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg1", tap_mod.keg_rb_subtrees, "formula", "user/repo", &tripped);
    const b = tapVersionFromSubtrees(std.testing.allocator, &http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg2", tap_mod.keg_rb_subtrees, "formula", "user/repo", &tripped);
    listener.deinit(io);
    thread.join();

    try std.testing.expect(a == null and b == null);
    // One budget for the first row; the second row never dialled.
    try std.testing.expectEqual(http.retry_backoff_ms.len + 1, srv.accepts.load(.monotonic));
}

test "tap rows reuse the caller-supplied client (the tap path constructs no HttpClient)" {
    // The reuse property is the whole point of threading the pooled client:
    // a tap row must fetch its `.rb` through the client it is handed, never a
    // per-row throwaway. Proven network-free with an offline client — only a
    // helper that actually uses the injected client honours its offline flag;
    // a re-introduced self-init would build its own online client and reach
    // the network. Both a formula and a cask row ride the same one client.
    const schema = @import("../../db/schema.zig");

    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    // Seed the HEAD resolve so the row skips the network HEAD leg and reaches
    // the `.rb` fetch, where the injected client governs the outcome.
    var head_cache = TapHeadResolve.init(std.testing.allocator, io);
    defer head_cache.deinit();
    const Seed = struct {
        fn resolve(_: *anyopaque, a: std.mem.Allocator, _: []const u8) ?[]const u8 {
            return a.dupe(u8, "0123456789abcdef0123456789abcdef01234567") catch null;
        }
    };
    var dummy: u8 = 0;
    _ = head_cache.getOrResolve("user/repo", .{ .userdata = &dummy, .resolve = Seed.resolve });

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();
    http.offline = true;

    const f = tapFormulaLatestVersion(std.testing.allocator, &head_cache, &db, io, std.process.Environ.empty, "user/repo", "pkg", &http, .unknown);
    const c = tapCaskLatestVersion(std.testing.allocator, &head_cache, &db, io, std.process.Environ.empty, "user/repo", "tok", &http);
    if (f) |v| std.testing.allocator.free(v);
    if (c) |v| std.testing.allocator.free(v);

    // Offline injected client → the fetch short-circuits, network-free.
    try std.testing.expect(f == null);
    try std.testing.expect(c == null);
}

test "buildVersionMap skips malformed lines without aborting" {
    // Missing fields, empty version, and a non-integer revision must each
    // drop their line, not crash the parse.
    const idx = "good\t1.0\t0\nbadline\nempty\t\t0\nrev\t2.0\tnotnum\n";
    var map = try buildVersionMap(std.testing.allocator, idx);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 1), map.count());
    try std.testing.expect(map.get("good") != null);
}

test "parseFormulaLatest pulls versions.stable from a real-shape document" {
    const json =
        \\{"name":"tree","versions":{"stable":"2.1.1","head":"HEAD","bottle":true},"oldname":null}
    ;
    const v = parseFormulaLatest(std.testing.allocator, json) orelse return error.UnexpectedNull;
    defer std.testing.allocator.free(v);
    try std.testing.expectEqualStrings("2.1.1", v);
}

test "parseFormulaLatestFor reports no upgrade when every bottle needs a newer macOS" {
    const arch = if (@import("builtin").target.cpu.arch == .aarch64) "arm64_" else "";
    const json = "{\"versions\":{\"stable\":\"1.25\"},\"bottle\":{\"stable\":{\"files\":{\"" ++ arch ++ "tahoe\":{}}}}}";
    try std.testing.expect(parseFormulaLatestFor(std.testing.allocator, json, 14) == null);
    const v = parseFormulaLatestFor(std.testing.allocator, json, 26) orelse return error.UnexpectedNull;
    defer std.testing.allocator.free(v);
    try std.testing.expectEqualStrings("1.25", v);
}

test "parseFormulaLatest refuses a stable version holding a control byte" {
    // The fetched version is printed raw by `outdated`, and `upgrade` would
    // refuse the same record, so the row would never clear.
    for ([_][]const u8{
        "{\"versions\":{\"stable\":\"2.0\\u001b]52;c;x\\u0007\"}}",
        "{\"versions\":{\"stable\":\"2.0\\r\"}}",
        "{\"versions\":{\"stable\":\"2.0\\u009b\"}}",
    }) |c| {
        try std.testing.expect(parseFormulaLatest(std.testing.allocator, c) == null);
    }
}

test "parseFormulaLatest returns null for every malformed or missing shape" {
    // One row per shape that should collapse to null. A real upstream
    // failure should land the keg as up-to-date rather than crash the
    // pool worker — `null` is the contract.
    const cases = [_][]const u8{
        "",
        "not-json",
        // Top-level not an object.
        "[]",
        "\"a string\"",
        // No `versions` field.
        "{}",
        // `versions` is not an object.
        "{\"versions\":[]}",
        "{\"versions\":\"1.0\"}",
        // `versions` lacks `stable`.
        "{\"versions\":{\"head\":\"HEAD\"}}",
        // `stable` is not a string.
        "{\"versions\":{\"stable\":42}}",
        "{\"versions\":{\"stable\":null}}",
        "{\"versions\":{\"stable\":[\"1.0\"]}}",
    };
    for (cases) |c| {
        const got = parseFormulaLatest(std.testing.allocator, c);
        if (got) |v| {
            std.testing.allocator.free(v);
            std.debug.print("expected null for input: {s}\n", .{c});
            return error.UnexpectedValue;
        }
    }
}

/// Offline client + API over `cache_dir`; the audit under test sees exactly
/// what the on-disk cache holds and nothing else.
const OfflineAudit = struct {
    threaded: std.Io.Threaded,
    inner: std.http.Client,
    http: client_mod.HttpClient,
    api: api_mod.BrewApi,
    db: sqlite.Database,
    ctx: AppCtx,

    fn init(self: *OfflineAudit, cache_dir: []const u8) !void {
        const schema = @import("../../db/schema.zig");
        self.threaded = .init(std.testing.allocator, .{});
        const io = self.threaded.io();
        self.inner = .{ .allocator = std.testing.allocator, .io = io };
        self.http = client_mod.HttpClient.initWith(&self.inner, io, std.process.Environ.empty, std.testing.allocator);
        self.http.offline = true;
        self.api = api_mod.BrewApi.init(io, std.testing.allocator, &self.http, cache_dir);
        self.api.offline = true;
        self.db = try sqlite.Database.open(":memory:");
        try schema.initSchema(&self.db);
        self.ctx = .{ .io = io, .environ = .empty, .offline = true };
    }

    fn deinit(self: *OfflineAudit) void {
        self.db.close();
        self.http.deinit();
        self.threaded.deinit();
    }
};

test "collectOutdatedFormulas reports an incomplete audit when a core row cannot be checked" {
    var s = try Scratch.init("audit_offline_cold");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    // Offline with a cold cache: the index and the per-keg fetch both fail,
    // so this row's verdict is fabricated if the audit reads as complete.
    const kegs = [_]KegRow{.{ .name = "behind_row", .version = "1.0" }};
    const audit = try collectOutdatedFormulas(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &kegs, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);

    try std.testing.expectEqual(@as(usize, 0), audit.entries.len);
    try std.testing.expect(!audit.complete);
}

test "collectOutdatedFormulas reports a complete audit when the index answered for every row" {
    var s = try Scratch.init("audit_index_current");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    try s.dir.createDirPath(oa.ctx.io, "api");
    const f = try s.dir.createFile(oa.ctx.io, "api/versions_formula.txt", .{});
    try f.writeStreamingAll(oa.ctx.io, "current_row\t1.0\t0\nabsent_row_peer\t2.0\t0\n");
    f.close(oa.ctx.io);

    // A proven-current row and a miss on a healthy index both count as
    // answered: nothing failed, so the empty result is a real all-clear.
    const kegs = [_]KegRow{
        .{ .name = "current_row", .version = "1.0" },
        .{ .name = "missing_row", .version = "1.0" },
    };
    const audit = try collectOutdatedFormulas(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &kegs, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);

    try std.testing.expectEqual(@as(usize, 0), audit.entries.len);
    try std.testing.expect(audit.complete);
}

test "collectOutdatedFormulas reports an incomplete audit from the pool path too" {
    var s = try Scratch.init("audit_pool_offline");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    // Enough rows to cross the pool threshold: the worker reports the
    // tri-state on its own path, so it must taint exactly like the serial one.
    var kegs: [outdated_default_workers]KegRow = undefined;
    for (&kegs) |*k| k.* = .{ .name = "behind_row", .version = "1.0" };
    const audit = try collectOutdatedFormulas(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &kegs, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);

    try std.testing.expectEqual(@as(usize, 0), audit.entries.len);
    try std.testing.expect(!audit.complete);
}

test "collectOutdatedFormulas treats zero kegs as a complete audit" {
    var s = try Scratch.init("audit_zero_kegs");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    const audit = try collectOutdatedFormulas(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &.{}, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);
    try std.testing.expect(audit.complete);
}

test "collectOutdatedFormulas skips a local keg without marking the audit incomplete" {
    var s = try Scratch.init("audit_local_beside_core");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    try s.dir.createDirPath(oa.ctx.io, "api");
    const f = try s.dir.createFile(oa.ctx.io, "api/versions_formula.txt", .{});
    try f.writeStreamingAll(oa.ctx.io, "core_row\t2.0\t0\n");
    f.close(oa.ctx.io);

    // The client is offline with no cached answer for the local keg: had the
    // audit tried to resolve it, the row would come back unresolved and taint
    // `complete`. A complete audit proves the row was never attempted.
    const kegs = [_]KegRow{
        .{ .name = "older", .version = "1.0", .tap = "local" },
        .{ .name = "core_row", .version = "1.0" },
    };
    const audit = try collectOutdatedFormulas(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &kegs, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);

    try std.testing.expect(audit.complete);
    try std.testing.expectEqual(@as(usize, 1), audit.entries.len);
    try std.testing.expectEqualStrings("core_row", audit.entries[0].name);
    try std.testing.expectEqualStrings("2.0", audit.entries[0].latest);
}

test "collectOutdatedFormulas with only a local keg is complete and empty on a cold cache" {
    var s = try Scratch.init("audit_local_only");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    // No index, no per-keg cache: any fetch attempt would fail and clear
    // `complete`, so a complete audit pins that nothing was fetched.
    const kegs = [_]KegRow{.{ .name = "older", .version = "1.0", .tap = "local" }};
    const audit = try collectOutdatedFormulas(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &kegs, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);

    try std.testing.expect(audit.complete);
    try std.testing.expectEqual(@as(usize, 0), audit.entries.len);
}

test "collectOutdatedCasks skips a local row on the cask leg too" {
    var s = try Scratch.init("audit_local_cask");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    // Both kinds share one disposition pass; pin the cask leg so a
    // kind-specific reader can never reintroduce the tap routing.
    const kegs = [_]KegRow{.{ .name = "older", .version = "1.0", .tap = "local" }};
    const audit = try collectOutdatedCasks(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, &kegs, null);
    defer snap_mod.freeEntrySlice(std.testing.allocator, audit.entries);

    try std.testing.expect(audit.complete);
    try std.testing.expectEqual(@as(usize, 0), audit.entries.len);
}

test "refreshSnapshot refuses to write from an audit that could not verify a row" {
    var s = try Scratch.init("refresh_incomplete");
    defer s.deinit();
    var oa: OfflineAudit = undefined;
    try oa.init(s.base);
    defer oa.deinit();

    try oa.db.exec(
        "INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path) " ++
            "VALUES ('behind_row','behind_row','1.0',0,'seedsha','/tmp/c/behind_row/1.0')",
    );

    try std.testing.expectError(error.AuditIncomplete, refreshSnapshot(&oa.ctx, std.testing.allocator, &oa.db, &oa.api, s.base, null));
    try std.testing.expect(snap_mod.readSnapshot(oa.ctx.io, std.testing.allocator, s.base) == null);
}

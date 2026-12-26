//! Tap + local (`.rb`) formula install orchestration: the shared
//! materialise pipeline plus the advisory permission classifier. The
//! pure Ruby/cask DSL parser lives in `rb_parse.zig`. Split out of
//! `cli/install.zig` so the GHCR bottle flow does not recompile when
//! this path changes.

const std = @import("std");

const app_ctx = @import("../../app_ctx.zig");
const AppCtx = app_ctx.AppCtx;
const cask_mod = @import("../../core/cask.zig");
const artefact_cache = @import("../../core/artefact_cache.zig");
const cellar_mod = @import("../../core/cellar.zig");
const formula_mod = @import("../../core/formula.zig");
const hash = @import("../../core/hash.zig");
const linker_mod = @import("../../core/linker.zig");
const tap_mod = @import("../../core/tap.zig");

const forge = @import("../../core/forge.zig");
const tap_cache = @import("../../core/tap_cache.zig");
const sqlite = @import("../../db/sqlite.zig");
const atomic = @import("../../fs/atomic.zig");
const symlink = @import("../../fs/symlink.zig");
const path_component = @import("../../fs/path_component.zig");
const store_path = @import("../../fs/store_path.zig");
const macho_parser = @import("../../macho/parser.zig");
const client_mod = @import("../../net/client.zig");
const output = @import("../../ui/output.zig");
const signals = @import("../../core/signals.zig");
const progress_mod = @import("../../ui/progress.zig");
const install_mod = @import("../install.zig");
const args = @import("args.zig");
const download = @import("download.zig");
const rb_parse = @import("rb_parse.zig");
const RubyFormulaInfo = rb_parse.RubyFormulaInfo;
const parseRubyFormula = rb_parse.parseRubyFormula;
const parseCaskBinary = rb_parse.parseCaskBinary;
const parseCaskApp = rb_parse.parseCaskApp;
const tapCaskArtifactKind = rb_parse.tapCaskArtifactKind;
const record = @import("record.zig");
const InstallError = record.InstallError;
const sink_mod = @import("sink.zig");
const post_install_mod = @import("post_install.zig");
const service_mod = @import("service.zig");
const OutputSink = sink_mod.OutputSink;

/// Maximum size of a `.rb` formula file that `malt install --local`
/// will read. Real Homebrew formulas top out well below this (the
/// current heaviest, `llvm.rb`, is ~60 KB). The cap bounds the single
/// TOCTOU-safe read so a hostile symlink cannot force malt to slurp an
/// unbounded file before parsing.
pub const max_local_formula_bytes: usize = 1 * 1024 * 1024;

/// Post-parse payload shared by the tap and local-file install paths.
/// Slices point into caller-owned memory (parsed `.rb`, interpolated
/// URL buffer) and must outlive `materializeRubyFormula`. `pub` so
/// `tests/install_download_only_test.zig` can drive the materialise
/// path with a fabricated payload (cache-hit fixtures, ndjson event
/// shape).
/// `parseServiceBlock` is tri-state: no block, a readable block, or a block
/// malt cannot read. Only the first may retire a previous registration, so
/// the catch sites must not fold the third into it.
const ParsedService = struct {
    block: ?rb_parse.RubyServiceBlock = null,
    declared: bool = false,
    /// The plist a `name`-only block says the keg carries; lifted after
    /// the keg is on disk.
    shipped_label: ?[]const u8 = null,
    /// Why the block did not lift; only meaningful when `unreadable()`.
    reason: []const u8 = "",

    fn parse(buf: *[rb_parse.max_service_args][]const u8, body: []const u8) ParsedService {
        const block = rb_parse.parseServiceBlock(buf, body) catch |err| return .{
            .declared = true,
            .shipped_label = if (err == error.ShipsOwnPlist) rb_parse.shippedPlistLabel(body) else null,
            .reason = rb_parse.serviceRefusalReason(err),
        };
        return .{ .block = block, .declared = block != null };
    }

    fn unreadable(self: ParsedService) bool {
        return self.declared and self.block == null and self.shipped_label == null;
    }
};

pub const ResolvedRubyFormula = struct {
    /// Short formula name — becomes the Cellar dir, bin basename, and
    /// `kegs.name` column.
    name: []const u8,
    /// Full origin identifier stored in `kegs.full_name`. Tap slugs
    /// carry the `user/repo/formula` form; local installs carry the
    /// realpath so `mt list` shows where the `.rb` came from.
    full_name: []const u8,
    /// Label for the `kegs.tap` column and, optionally, `tap_mod.add`.
    tap_label: []const u8,
    version: []const u8,
    /// `.rb` `revision N` (0 when absent). Names the Cellar leaf and the
    /// keg row as `<version>_N` so the outdated audit, which qualifies
    /// upstream the same way, sees an installed keg as current.
    revision: i64 = 0,
    /// Archive URL post `#{version}` interpolation.
    url: []const u8,
    sha256: []const u8,
    /// The recipe declared `sha256 :no_check` and `--allow-unpinned` admitted
    /// it; `sha256` is then empty and the fetch is transport-only.
    checksum_opted_out: bool = false,
    /// Cask DSL `binary "<x>"` override. Set when the archive's
    /// top-level executable does not match `name` (e.g. the
    /// `longbridge-terminal` cask ships a `longbridge` binary). Null
    /// for formulas and for casks that omit the directive.
    binary_name: ?[]const u8 = null,
    /// The `target: "<name>"` of that directive, when it renames the link.
    binary_target: ?[]const u8 = null,
    /// Cask DSL `app "<x>.app"` directive. Disambiguates `.zip` casks
    /// (which ship a bundle) from formula bottles (which ship a binary
    /// tree). Null for formulas and for casks that omit the directive.
    app_name: ?[]const u8 = null,
    /// Runtime dependencies declared by the `.rb`, already filtered of
    /// `:build`/`:optional`. Borrowed from the formula source, which
    /// outlives the install. Empty when the formula declares none.
    dependencies: []const []const u8 = &.{},
    /// The `:recommended` subset of `dependencies` - the ones the formula
    /// works without if malt cannot install them.
    recommended: []const []const u8 = &.{},
    /// The `.rb`'s `service do` block, raw. Borrowed from the formula
    /// source like `dependencies`. Null when the formula declares none.
    service: ?rb_parse.RubyServiceBlock = null,
    /// True when the `.rb` declares a macOS service, readable or not, so
    /// an unreadable block is not mistaken for a dropped one. A block whose
    /// `run` is keyed for Linux only declares none.
    service_declared: bool = false,
    /// The label of the plist a `name`-only `service do` block says the
    /// keg carries, for `registerRuby` to lift post-commit.
    shipped_label: ?[]const u8 = null,
    /// The `.rb` text, borrowed, for its `def caveats` after install.
    source: []const u8 = "",
    /// When set, the tap is registered in the DB (mirrors the original
    /// tap install behaviour). Local installs leave this null so they
    /// never pollute the tap list.
    tap_registration: ?TapRegistration = null,
    /// Tap subtree that served the `.rb`, recorded so upgrade and outdated
    /// re-read the same file. Null for local installs.
    tap_rb_subtree: ?forge.RawKind = null,
};

/// The Ruby DSL is tap-controlled and both fields land raw in
/// `<prefix>/Cellar/<name>/<version>` - and, under `--force`, in the
/// `deleteTree` that prunes it. Screening at construction rather than at the
/// path sites keeps the refusal next to the malformed input.
fn screenRubyIdentity(sink: OutputSink, name: []const u8, version: []const u8) InstallError!void {
    if (!path_component.isPathComponent(name)) {
        sink.err("Formula declares an unsafe name: {s}", .{name});
        return InstallError.FormulaNotFound;
    }
    // Not echoed: the byte itself would split the error line.
    if (path_component.hasControlByte(name)) {
        sink.err("Formula name holds a control character", .{});
        return InstallError.FormulaNotFound;
    }
    if (!path_component.isPathComponent(version)) {
        sink.err("Formula declares an unsafe version: {s}", .{version});
        return InstallError.FormulaNotFound;
    }
    if (path_component.hasControlByte(version)) {
        sink.err("{s} declares a version holding a control character", .{name});
        return InstallError.FormulaNotFound;
    }
}

/// A bare-asset URL is copied straight to `<keg>/bin/<binary_name>`, so the
/// name must be one component; archives may nest it. Refused, not dropped:
/// falling back to `name` would install a binary the cask never named.
fn screenRawBinaryName(sink: OutputSink, resolved: ResolvedRubyFormula) InstallError!void {
    if (TapArchiveKind.fromUrl(resolved.url) != null) return;
    const bin = resolved.binary_name orelse return;
    if (!path_component.isPathComponent(bin)) {
        sink.err("Formula declares an unsafe binary name: {s}", .{bin});
        return InstallError.FormulaNotFound;
    }
}

/// Refuse an unsafe `bin.install "<f>" => "<n>"` rename. The tap controls the
/// name and it becomes a path component.
fn screenBinInstallTarget(sink: OutputSink, resolved: ResolvedRubyFormula) InstallError!void {
    if (resolved.binary_name != null or TapArchiveKind.fromUrl(resolved.url) == null) return;
    const target = (rb_parse.parseFormulaBinInstall(resolved.source) orelse return).target orelse return;
    if (!path_component.isPathComponent(target) or path_component.hasControlByte(target)) {
        sink.err("Formula declares an unsafe binary name: {s}", .{target});
        return InstallError.FormulaNotFound;
    }
}

/// Copy the first file named `wanted` to `bin/<rename_to or wanted>`.
/// Returns false when no such file exists.
fn promoteBinary(io: std.Io, allocator: std.mem.Allocator, cellar_dir: std.Io.Dir, wanted: []const u8, rename_to: ?[]const u8) bool {
    var walker = cellar_dir.walk(allocator) catch return false;
    defer walker.deinit();

    var dest_buf: [512]u8 = undefined;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const basename = std.Io.Dir.path.basename(entry.path);
        if (!std.mem.eql(u8, basename, wanted)) continue;
        const dest_name = std.mem.print(&dest_buf, "bin/{s}", .{rename_to orelse basename}) catch continue;
        // Executable from the first byte: a read-only source (0555) must not
        // make the copy unopenable, and a source already in bin/ stays intact.
        std.Io.Dir.copyFile(cellar_dir, entry.path, cellar_dir, dest_name, io, .{
            .permissions = std.Io.File.Permissions.fromMode(0o755),
        }) catch continue;
        return true;
    }
    return false;
}

const TapRegistration = struct {
    url: []const u8,
    commit_sha: []const u8,
    /// GitHub ETag for `/commits/HEAD` captured during cold-start
    /// resolve. Persisted alongside `commit_sha` so the next resolve
    /// sends `If-None-Match` and lets stable taps 304 free. Null on
    /// the warm path (cached SHA hit, no resolve needed) and when
    /// the server omitted the header.
    head_etag: ?[]const u8 = null,
};

/// Archive container formats the tap/local install path extracts.
/// `tar_gz` collapses `.tar.gz` and `.tgz` URLs into the same
/// extractor — the variant names match the `archive_mod.extract*`
/// functions called by `materializeRubyFormula`.
const TapArchiveKind = enum {
    tar_gz,
    tar_xz,
    zip,
    /// Uncompressed release binary — the GoReleaser / `bin.install <asset>
    /// => <name>` shape, which carries no archive suffix at all. Never
    /// returned by `fromUrl`; the call site falls back to it and confirms
    /// with a content sniff.
    raw_binary,

    /// Canonical suffix used when staging the downloaded archive on
    /// disk. The `.tgz` alias is accepted on input via `fromUrl` but
    /// the staged file always carries `.tar.gz` so a stray inspection
    /// (or the `defer deleteFile`) finds a predictable name.
    fn extension(self: TapArchiveKind) []const u8 {
        return switch (self) {
            .tar_gz => ".tar.gz",
            .tar_xz => ".tar.xz",
            .zip => ".zip",
            .raw_binary => ".bin",
        };
    }

    /// Classify a tap URL by suffix. Returns null for any extension
    /// the tap installer does not extract — the caller surfaces an
    /// "unsupported archive format" error to the user.
    fn fromUrl(url: []const u8) ?TapArchiveKind {
        for (tap_archive_suffixes) |row| {
            if (std.mem.endsWith(u8, url, row.suffix)) return row.kind;
        }
        return null;
    }
};

/// Extractor-dispatch table for the tap/local archive flow. The parser
/// keeps its own version-stripping list in `rb_parse.zig` so a new
/// format requires updating both — the duplication is intentional:
/// each table represents a different concern.
const tap_archive_suffixes = [_]struct {
    suffix: []const u8,
    kind: TapArchiveKind,
}{
    .{ .suffix = ".tar.gz", .kind = .tar_gz },
    .{ .suffix = ".tgz", .kind = .tar_gz },
    .{ .suffix = ".tar.xz", .kind = .tar_xz },
    .{ .suffix = ".zip", .kind = .zip },
};

/// Selects which subdirectory of the tap the installer probes for the
/// `.rb` file. `.formula_or_cask` (the default for `mt install`) tries
/// `Formula/` first and falls back to `Casks/`; `.cask_only` skips the
/// Formula/ probe entirely and `.formula_only` never reaches `Casks/`, so
/// `--cask`/`--formula` pick one side of a tap that ships both.
/// `.formula_then_cask` is the upgrade of a formula keg: the formula layouts
/// first and `Casks/` last, so a same-named cask never shadows the formula
/// but a tap that moved the recipe to `Casks/` still resolves.
///
/// `.cask_only` exists because the formula branch of
/// `materializeRubyFormula` opens its own DB transaction. Callers
/// holding an open transaction (currently `upgradeRoutedTapCask`)
/// would deadlock if a Formula/ probe accidentally resolved 200 — for
/// example, on a tap that ships both `Formula/<name>.rb` and
/// `Casks/<name>.rb` for the same token. The flag pins the resolver
/// to the cask subdirectory so that branch is structurally
/// unreachable.
const TapResolveKind = enum {
    formula_or_cask,
    formula_only,
    formula_then_cask,
    cask_only,
};

/// Install a tap formula or cask. Probes `Formula/<name>.rb` first and
/// falls back to `Casks/<name>.rb` so a single entry point covers both
/// shapes — the `mt install <user>/<repo>/<name>` form the user types.
pub fn installTapFormula(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    pkg_name: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    sink: OutputSink,
) !void {
    return installTapRb(ctx, allocator, pkg_name, db, linker, prefix, dry_run, force, download_only, .formula_or_cask, null, sink);
}

/// Reinstall a formula keg from its own side: `Formula/`, `formula/`, root,
/// then `Casks/` last.
pub fn installTapFormulaCaskLast(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    pkg_name: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    sink: OutputSink,
) !void {
    return installTapRb(ctx, allocator, pkg_name, db, linker, prefix, dry_run, force, download_only, .formula_then_cask, null, sink);
}

/// `mt install --formula` on a tap name: `Formula/` then the root layout,
/// never `Casks/`.
pub fn installTapFormulaOnly(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    pkg_name: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    sink: OutputSink,
) !void {
    return installTapRb(ctx, allocator, pkg_name, db, linker, prefix, dry_run, force, download_only, .formula_only, null, sink);
}

/// Install a tap cask whose owning tap is already known. Skips the
/// `Formula/` probe — safe to call from inside an open DB transaction
/// because the formula branch of `materializeRubyFormula` (which
/// begins its own transaction) is structurally unreachable.
/// `download_only` is what lets an upgrade warm the cache before it
/// touches the installed app.
///
/// `prefetch_slot` carries that artefact between an upgrade's two passes:
/// the download-only pass fills it and hands over ownership, the install
/// pass consumes it instead of fetching again. Callers with a single pass
/// pass null and keep today's behaviour.
pub fn installTapCask(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    pkg_name: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    prefetch_slot: ?*?[]const u8,
    sink: OutputSink,
) !void {
    return installTapRb(ctx, allocator, pkg_name, db, linker, prefix, dry_run, force, download_only, .cask_only, prefetch_slot, sink);
}

/// True when a row matching `(leaf, tap_slug)` exists. The tap match is what
/// stops `owner/repo/jq` claiming a homebrew/core `jq` of the same leaf name.
fn tapRowExists(db: *sqlite.Database, sql: [:0]const u8, leaf: []const u8, tap_slug: []const u8) bool {
    var stmt = db.prepare(sql) catch return false;
    defer stmt.finalize();
    stmt.bindText(1, leaf) catch return false;
    stmt.bindText(2, tap_slug) catch return false;
    return stmt.step() catch false;
}

pub fn tapKegRecorded(db: *sqlite.Database, leaf: []const u8, tap_slug: []const u8) bool {
    return tapRowExists(db, "SELECT 1 FROM kegs WHERE name=?1 AND tap=?2 LIMIT 1;", leaf, tap_slug);
}

/// `owner/repo/<token>` resolves to a cask as readily as to a formula, so
/// the tap probes have to cover both tables.
pub fn tapCaskRecorded(db: *sqlite.Database, leaf: []const u8, tap_slug: []const u8) bool {
    return tapRowExists(db, "SELECT 1 FROM casks WHERE token=?1 AND tap=?2 LIMIT 1;", leaf, tap_slug);
}

fn installTapRb(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    pkg_name: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    kind: TapResolveKind,
    prefetch_slot: ?*?[]const u8,
    sink: OutputSink,
) !void {
    const parts = args.parseTapName(pkg_name) orelse {
        sink.err("Invalid tap formula format: {s}", .{pkg_name});
        return InstallError.FormulaNotFound;
    };

    // Single construction point for the tap key: the registry row,
    // `kegs.tap`/`casks.tap` and the resolve URLs all inherit it, so
    // canonicalizing here is what keeps one tap from splitting in two.
    var tap_slug_raw_buf: [tap_mod.max_slug_len]u8 = undefined;
    const tap_slug_raw = std.mem.print(&tap_slug_raw_buf, "{s}/{s}", .{ parts.user, parts.repo }) catch
        return InstallError.FormulaNotFound;
    var tap_slug_buf: [tap_mod.max_slug_len]u8 = undefined;
    const tap_slug = tap_mod.canonicalTapSlug(&tap_slug_buf, tap_slug_raw) orelse
        return InstallError.FormulaNotFound;

    // An already-recorded package needs no `.rb` at all - the post-parse
    // checks further down reach the same verdict several round trips later.
    // `--force` and `--download-only` must still re-fetch, and `--dry-run`
    // still owes the user a plan.
    const recorded = tapKegRecorded(db, parts.formula, tap_slug) or
        tapCaskRecorded(db, parts.formula, tap_slug);
    if (!force and !download_only and !dry_run and recorded) {
        sink.info("{s} is already installed", .{parts.formula});
        return;
    }

    sink.info("Resolving tap {s}/{s}/{s}...", .{ parts.user, parts.repo, parts.formula });

    // Determine the commit SHA to fetch against. Prefer the pin
    // already in the DB (set at tap-add or last --refresh); if no pin
    // exists yet, resolve HEAD once and record it below. Refuses to
    // build a URL from a floating HEAD at install time.
    const urls = try tap_mod.resolveTapBaseUrls(allocator, db, tap_slug);
    defer urls.deinit(allocator);

    // Cold-start: pass null for cached_etag (no pin → no etag either);
    // warm-start: skip resolve entirely. The etag captured here is
    // forwarded into TapRegistration so the persist step at the bottom
    // of materializeRubyFormula writes both fields atomically.
    var fresh_head_etag: ?[]const u8 = null;
    defer if (fresh_head_etag) |e| allocator.free(e);
    const commit_sha = blk: {
        if ((tap_mod.getCommitSha(allocator, db, tap_slug) catch null)) |cached| {
            break :blk cached;
        }
        var rerr_buf: [512]u8 = undefined;
        var head_res = tap_mod.resolveHeadCommit(ctx.io, ctx.environ, allocator, ctx.offline, urls.forge, urls.api_head_url, null) catch |e| {
            sink.err("Could not resolve {s}'s HEAD commit: {s}", .{ tap_slug, tap_mod.describeResolveError(&rerr_buf, e, urls.forge, urls.host) });
            return mapTapResolveError(e);
        };
        defer head_res.deinit();
        const sha = head_res.sha orelse {
            sink.err("Could not resolve {s}'s HEAD commit: empty response", .{tap_slug});
            return InstallError.FormulaNotFound;
        };
        const sha_owned = try allocator.dupe(u8, sha);
        if (head_res.etag) |e| fresh_head_etag = try allocator.dupe(u8, e);
        break :blk sha_owned;
    };
    defer allocator.free(commit_sha);

    var http = client_mod.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    http.offline = ctx.offline;

    // First probe: Formula/ for the default mode, Casks/ when the
    // caller has pinned the resolve to cask-only.
    const initial_kind: forge.RawKind = switch (kind) {
        .formula_or_cask, .formula_only, .formula_then_cask => .formula,
        .cask_only => .cask,
    };
    var url_buf: [512]u8 = undefined;
    const rb_url = forge.rawFileUrl(
        &url_buf,
        urls.forge,
        urls.raw_base,
        commit_sha,
        initial_kind,
        parts.formula,
    ) catch return InstallError.FormulaNotFound;

    var rb_resp = tap_mod.getRawFile(&http, ctx.environ, urls.forge, rb_url) catch {
        sink.err("Cannot fetch tap from GitHub", .{});
        return InstallError.FormulaNotFound;
    };
    defer rb_resp.deinit();

    // Distinct handles for the Casks/, formula/ and root-layout retries: each
    // fetch pairs with its own defer, so a future reorder cannot turn
    // the previous single-`resp` reuse into a double-free or
    // use-after-free.
    var cask_resp: ?client_mod.Response = null;
    defer if (cask_resp) |*c| c.deinit();
    var lower_resp: ?client_mod.Response = null;
    defer if (lower_resp) |*l| l.deinit();
    var root_resp: ?client_mod.Response = null;
    defer if (root_resp) |*r| r.deinit();

    var served: forge.RawKind = initial_kind;
    const resp: *const client_mod.Response = blk: {
        if (rb_resp.status == 200) break :blk &rb_resp;
        // `.cask_only` already probed Casks/ — there is no fallback to
        // try, and the downstream `resp.status != 200` check surfaces
        // the not-found error.
        if (kind == .cask_only) break :blk &rb_resp;

        if (kind == .formula_or_cask) {
            const cask_url = forge.rawFileUrl(
                &url_buf,
                urls.forge,
                urls.raw_base,
                commit_sha,
                .cask,
                parts.formula,
            ) catch return InstallError.FormulaNotFound;

            cask_resp = tap_mod.getRawFile(&http, ctx.environ, urls.forge, cask_url) catch {
                sink.err("Cannot fetch tap from GitHub", .{});
                return InstallError.FormulaNotFound;
            };
            if (cask_resp.?.status == 200) {
                served = .cask;
                break :blk &cask_resp.?;
            }
        }

        // A tap authored on a case-insensitive disk may spell the dir `formula/`.
        const lower_url = forge.rawFileUrl(
            &url_buf,
            urls.forge,
            urls.raw_base,
            commit_sha,
            .formula_lower,
            parts.formula,
        ) catch return InstallError.FormulaNotFound;

        lower_resp = tap_mod.getRawFile(&http, ctx.environ, urls.forge, lower_url) catch {
            sink.err("Cannot fetch tap from GitHub", .{});
            return InstallError.FormulaNotFound;
        };
        if (lower_resp.?.status == 200) {
            served = .formula_lower;
            break :blk &lower_resp.?;
        }

        // The older Homebrew layout keeps `<name>.rb` at the repo root
        // (koekeishiya/felixkratz taps). Only reached on the miss path, so the
        // common Formula/ install pays no extra GET. `--formula` still lands
        // here: that layout holds formulas in practice. Last, except for
        // `.formula_then_cask`, which tries Casks/ after it.
        const root_url = forge.rawFileUrl(
            &url_buf,
            urls.forge,
            urls.raw_base,
            commit_sha,
            .formula_root,
            parts.formula,
        ) catch return InstallError.FormulaNotFound;

        root_resp = tap_mod.getRawFile(&http, ctx.environ, urls.forge, root_url) catch {
            sink.err("Cannot fetch tap from GitHub", .{});
            return InstallError.FormulaNotFound;
        };
        served = .formula_root;
        if (root_resp.?.status == 200 or kind != .formula_then_cask) break :blk &root_resp.?;

        // Casks/ last: a formula keg follows a tap that moved the recipe there,
        // but a same-named cask never shadows a formula layout above.
        const cask_url = forge.rawFileUrl(
            &url_buf,
            urls.forge,
            urls.raw_base,
            commit_sha,
            .cask,
            parts.formula,
        ) catch return InstallError.FormulaNotFound;

        cask_resp = tap_mod.getRawFile(&http, ctx.environ, urls.forge, cask_url) catch {
            sink.err("Cannot fetch tap from GitHub", .{});
            return InstallError.FormulaNotFound;
        };
        if (cask_resp.?.status != 200) break :blk &root_resp.?;
        served = .cask;
        break :blk &cask_resp.?;
    };

    if (resp.status != 200) {
        sink.err("Tap formula/cask not found: {s}", .{pkg_name});
        return InstallError.FormulaNotFound;
    }

    // Parse the Ruby formula to extract name, version, URL, SHA256 for current arch
    // An opt-out that still fails to parse keeps its real reason.
    const rb = parseRubyFormula(resp.body) orelse {
        if (rb_parse.optsOutOfChecksum(resp.body))
            sink.err("Cannot parse tap formula: it " ++ rb_parse.checksum_opt_out_reason ++ ". Use: brew install {s}", .{pkg_name})
        else
            sink.err("Cannot parse tap formula (unsupported Ruby DSL shape). Use: brew install {s}", .{pkg_name});
        return InstallError.FormulaNotFound;
    };
    try admitChecksum(ctx, sink, rb, pkg_name);
    // An upgrade's prefetch pass installs nothing; its install pass warns.
    if (rb.checksum_opted_out and !(download_only and prefetch_slot != null)) warnUnverified(pkg_name);

    // Borrows from `resp.body`, which outlives the materialise call below.
    var dep_buf: [64][]const u8 = undefined;
    var rec_buf: [64][]const u8 = undefined;
    const recommended = formula_mod.declaredRecommendedDependencies(&rec_buf, resp.body) catch &.{};
    const deps = formula_mod.declaredInstallDependencies(&dep_buf, resp.body) catch {
        sink.err("{s} declares more than {d} dependencies", .{ parts.formula, dep_buf.len });
        return InstallError.DependencyFailed;
    };

    try screenRubyIdentity(sink, parts.formula, rb.version);

    // Substitute #{version} and #{arch} so the SHA-verified fetch
    // hits the right per-platform asset.
    var final_url_buf: [512]u8 = undefined;
    const final_url = args.interpolateUrl(&final_url_buf, rb.url, rb.version, rb.arch_token);
    var binary_buf: [512]u8 = undefined;
    // Casks carry no service stanza, and a pass that never registers has
    // nothing to warn about.
    const app_name = parseCaskApp(resp.body);
    const is_cask = tapCaskArtifactKind(final_url, app_name != null) != null;
    var svc_buf: [rb_parse.max_service_args][]const u8 = undefined;
    const svc: ParsedService = if (is_cask) .{} else ParsedService.parse(&svc_buf, resp.body);
    if (svc.unreadable() and !dry_run and !download_only)
        sink.warn("could not register service for {s}: {s}", .{ parts.formula, svc.reason });

    const resolved = ResolvedRubyFormula{
        .name = parts.formula,
        .full_name = pkg_name,
        .tap_label = tap_slug,
        .version = rb.version,
        .revision = rb.revision,
        .url = final_url,
        .sha256 = rb.sha256,
        .checksum_opted_out = rb.checksum_opted_out,
        .binary_name = resolvedCaskBinary(&binary_buf, resp.body, rb.version, rb.arch_token),
        .binary_target = rb_parse.parseCaskBinaryTarget(resp.body),
        .app_name = app_name,
        .dependencies = deps,
        .recommended = recommended,
        .service = svc.block,
        .service_declared = svc.declared,
        .source = resp.body,
        .shipped_label = svc.shipped_label,
        .tap_registration = .{
            .url = urls.repo_url,
            .commit_sha = commit_sha,
            .head_etag = fresh_head_etag,
        },
        .tap_rb_subtree = served,
    };
    const cache_dir = atomic.maltCacheDir(allocator) catch {
        sink.err("Failed to resolve cache directory", .{});
        return InstallError.DownloadFailed;
    };
    defer allocator.free(cache_dir);
    try materializeRubyFormula(ctx, allocator, resolved, &http, db, linker, prefix, cache_dir, dry_run, force, download_only, prefetch_slot, sink);
}

/// Install a formula from a local `.rb` file on disk. Gated by the
/// explicit `--local` flag (or autodetection with warning). Reads the
/// file once with a size cap so a hostile symlink cannot force an
/// unbounded read, parses via the same `parseRubyFormula` the tap path
/// uses, and then hands off to the shared materialize helper.
///
/// `pkg_arg` is the argument as typed (possibly relative, possibly with
/// `~/`); the canonical realpath used for messages and DB storage is
/// derived inside the function.
pub fn installLocalFormula(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    pkg_arg: []const u8,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    dry_run: bool,
    force: bool,
    sink: OutputSink,
) InstallError!void {
    // Expand a leading `~/` to `$HOME` so the common "drop it in
    // your dotfiles" path works without requiring shell expansion.
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const expanded = args.expandTildePath(ctx, &home_buf, pkg_arg) orelse {
        sink.err("Cannot resolve home directory for '{s}'", .{pkg_arg});
        return InstallError.LocalFormulaNotReadable;
    };

    // Canonicalise once via open+F_GETPATH. This both checks the file
    // exists AND gives us a symlink-free absolute path for audit
    // messages and the kegs row — defeating the "relative path in a
    // shared Brewfile" footgun.
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // realPathFileAbsolute is just realPathFile on cwd for an absolute path,
    // so one call covers both path kinds.
    const real_n = std.Io.Dir.cwd().realPathFile(ctx.io, expanded, &real_buf) catch {
        sink.err("Cannot open local formula: {s}", .{pkg_arg});
        return InstallError.LocalFormulaNotReadable;
    };
    const realpath = real_buf[0..real_n];
    // A directory component the name screen never sees still lands in
    // `kegs.full_name` and the warning below.
    if (path_component.hasControlByte(realpath)) {
        sink.err("Local formula path holds a control character; move or rename it", .{});
        return InstallError.LocalFormulaNotReadable;
    }

    // Security warning on every install — the `.rb` is a code-execution
    // vector (parse is pure, but post_install + the archive URL trust
    // this file). Printing the realpath surfaces hidden /tmp or
    // world-writable locations to an attentive reader.
    sink.warn("Installing from local file '{s}'. Only install .rb files you trust.", .{realpath});

    // Reject non-regular files outright (directory, socket, device)
    // before allocating a read buffer.
    const f = std.Io.Dir.openFileAbsolute(ctx.io, realpath, .{ .mode = .read_only }) catch {
        sink.err("Cannot open local formula: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    };
    defer f.close(ctx.io);
    const st = f.stat(ctx.io) catch {
        sink.err("Cannot stat local formula: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    };
    if (st.kind != .file) {
        sink.err("Local formula is not a regular file: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    }
    if (st.size > max_local_formula_bytes) {
        sink.err("Local formula exceeds {d}-byte read cap: {s}", .{ max_local_formula_bytes, realpath });
        return InstallError.LocalFormulaNotReadable;
    }

    // Advisory: warn if the file is world-writable or owned by a
    // different user. `--local` is already the trust gate so we don't
    // block — but we make the risk visible on the same line style as
    // the primary security warning.
    if (fstatRisk(f)) |risk| switch (risk) {
        .world_writable => sink.warn("Local formula is world-writable — any local user could rewrite it between reads.", .{}),
        .other_owner => sink.warn("Local formula is not owned by you — another account wrote this file.", .{}),
    };

    const size: usize = @intCast(@min(@as(u64, max_local_formula_bytes), st.size));
    const body_buf = allocator.alloc(u8, size) catch {
        sink.err("Cannot read local formula: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    };
    const n = f.readPositionalAll(ctx.io, body_buf, 0) catch {
        allocator.free(body_buf);
        sink.err("Cannot read local formula: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    };
    const body = if (n == body_buf.len) body_buf else allocator.realloc(body_buf, n) catch {
        allocator.free(body_buf);
        sink.err("Cannot read local formula: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    };
    defer allocator.free(body);

    // Parse the Ruby formula to extract name, version, URL, SHA256 for current arch
    const rb = parseRubyFormula(body) orelse {
        if (rb_parse.optsOutOfChecksum(body))
            sink.err("Cannot parse local formula: it " ++ rb_parse.checksum_opt_out_reason ++ ": {s}", .{realpath})
        else
            sink.err("Cannot parse local formula (missing version/url/sha256 or unsupported DSL shape): {s}", .{realpath});
        return InstallError.FormulaNotFound;
    };
    try admitChecksum(ctx, sink, rb, realpath);
    if (rb.checksum_opted_out) warnUnverified(realpath);

    // Formula name comes from the basename minus `.rb` — mirrors
    // Homebrew's convention where `wget.rb` installs `wget`. This is
    // the canonical surface for the cellar path, bin name, and DB row.
    const base = std.Io.Dir.path.basename(realpath);
    if (!std.mem.endsWith(u8, base, ".rb") or base.len <= 3) {
        sink.err("Local formula must end in .rb: {s}", .{realpath});
        return InstallError.LocalFormulaNotReadable;
    }
    const name = base[0 .. base.len - 3];

    try screenRubyIdentity(sink, name, rb.version);

    var final_url_buf: [512]u8 = undefined;
    const final_url = args.interpolateUrl(&final_url_buf, rb.url, rb.version, rb.arch_token);

    var dep_buf: [64][]const u8 = undefined;
    var rec_buf: [64][]const u8 = undefined;
    const recommended = formula_mod.declaredRecommendedDependencies(&rec_buf, body) catch &.{};
    const deps = formula_mod.declaredInstallDependencies(&dep_buf, body) catch {
        sink.err("{s} declares more than {d} dependencies", .{ name, dep_buf.len });
        return InstallError.DependencyFailed;
    };
    var svc_buf: [rb_parse.max_service_args][]const u8 = undefined;
    const svc = ParsedService.parse(&svc_buf, body);
    if (svc.unreadable() and !dry_run) sink.warn("could not register service for {s}: {s}", .{ name, svc.reason });

    const resolved = ResolvedRubyFormula{
        .name = name,
        .full_name = realpath,
        .tap_label = args.local_tap_label,
        .version = rb.version,
        .revision = rb.revision,
        .url = final_url,
        .sha256 = rb.sha256,
        .checksum_opted_out = rb.checksum_opted_out,
        // Borrows from `body`, which outlives the materialise call below.
        .dependencies = deps,
        .recommended = recommended,
        .service = svc.block,
        .source = body,
        .service_declared = svc.declared,
        .shipped_label = svc.shipped_label,
        // No tap_registration — never pollute `mt tap` with a local path.
    };

    var http = client_mod.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    http.offline = ctx.offline;
    // `--local` is out of scope for `--download-only`: the user already
    // holds the archive on disk so warming a tap-cache entry adds no
    // value. Hard-wire false here rather than threading the flag.
    const cache_dir = atomic.maltCacheDir(allocator) catch {
        sink.err("Failed to resolve cache directory", .{});
        return InstallError.DownloadFailed;
    };
    defer allocator.free(cache_dir);
    try materializeRubyFormula(ctx, allocator, resolved, &http, db, linker, prefix, cache_dir, dry_run, force, false, null, sink);
}

/// A `sha256 :no_check` recipe installs only under `--allow-unpinned`.
fn admitChecksum(ctx: *const AppCtx, sink: OutputSink, rb: RubyFormulaInfo, label: []const u8) InstallError!void {
    if (!rb.checksum_opted_out or ctx.allow_unpinned) return;
    sink.err("Refusing {s}: it " ++ rb_parse.checksum_opt_out_reason ++ "; pass --allow-unpinned to install it unverified", .{label});
    return InstallError.UnpinnedChecksum;
}

/// Shown even under `--quiet`: nothing but TLS ties the artefact to the recipe.
pub fn warnUnverified(label: []const u8) void {
    output.warnAlways("{s} is not checksum-verified: its recipe declares sha256 :no_check, so only TLS protects the download.", .{label});
}

/// Whether any linker-visible dir under `keg_path` holds an entry - the same
/// dir set the linker links, so a bin-, lib-, or header-only keg all count.
fn kegHasLinkableContent(io: std.Io, keg_path: []const u8) bool {
    for (linker_mod.Linker.linkable_dirs) |sub| {
        var buf: [512]u8 = undefined;
        const path = std.mem.print(&buf, "{s}/{s}", .{ keg_path, sub }) catch continue;
        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        if ((it.next(io) catch null) != null) return true;
    }
    return false;
}

fn isLinkableDirName(name: []const u8) bool {
    for (linker_mod.Linker.linkable_dirs) |sub| {
        if (std.mem.eql(u8, sub, name)) return true;
    }
    return false;
}

/// The keg's sole payload directory. Malt's own dotfile markers and the
/// linkable dirs are skipped - the caller only calls this once those are known
/// empty. Null unless exactly one candidate remains, or a stray file sits at
/// the root, since neither is the single-wrapper layout.
fn singlePayloadDir(io: std.Io, keg_path: []const u8, out: []u8) ?[]const u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, keg_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    while (it.next(io) catch return null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (entry.kind != .directory) return null;
        if (isLinkableDirName(entry.name)) continue;
        if (found != null or entry.name.len > out.len) return null;
        @memcpy(out[0..entry.name.len], entry.name);
        found = out[0..entry.name.len];
    }
    return found;
}

fn firstEntryName(io: std.Io, keg_path: []const u8, wrapper: []const u8, out: []u8) ?[]const u8 {
    var path_buf: [1024]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ keg_path, wrapper }) catch return null;
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    const entry = (it.next(io) catch return null) orelse return null;
    if (entry.name.len > out.len) return null;
    @memcpy(out[0..entry.name.len], entry.name);
    return out[0..entry.name.len];
}

/// Whether anything occupies `path` - a dangling symlink included, since
/// `rename` would silently replace one. `deleteDir` clears an empty directory
/// but no-ops on everything else, so existence is what decides a rename is safe.
fn pathExists(io: std.Io, path: []const u8) bool {
    if (std.Io.Dir.openDirAbsolute(io, path, .{})) |d| {
        var dir = d;
        dir.close(io);
        return true;
    } else |_| {}
    if (std.Io.Dir.openFileAbsolute(io, path, .{})) |f| {
        var file = f;
        file.close(io);
        return true;
    } else |_| {}
    // Both opens follow symlinks, so a dangling one reads as absent.
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.readLinkAbsolute(io, path, &link_buf)) |_| return true else |_| {}
    return false;
}

/// The marker `name` stands for, or null.
fn kegMarkerFor(name: []const u8) ?[]const u8 {
    for (cellar_mod.keg_markers) |marker| {
        // ASCII case only. APFS folds more, and a name that folds onto a marker
        // another way is caught by the root collision check in the hoist. That
        // check holds because relocation has just written the stamp there.
        if (std.ascii.eqlIgnoreCase(name, marker)) return marker;
    }
    return null;
}

/// Flatten a keg whose entire payload sits in one wrapper directory. Returns
/// false if anything was left behind: a half-flattened keg has payload nothing
/// will link, so the caller must refuse it rather than accept what did land.
fn hoistSingleWrapperDir(io: std.Io, keg_path: []const u8) bool {
    return hoistWrapperReporting(io, keg_path, null);
}

/// As `hoistSingleWrapperDir`. `stuck` names the keg marker that could not be
/// removed, so the caller does not blame the archive layout for it.
fn hoistWrapperReporting(io: std.Io, keg_path: []const u8, stuck: ?*?[]const u8) bool {
    var wrapper_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const wrapper = singlePayloadDir(io, keg_path, &wrapper_buf) orelse return true;

    // One entry per pass: renaming out of a directory invalidates an open
    // iterator over it. The cap stops a rename that keeps failing from spinning.
    var guard: usize = 0;
    while (guard < 4096) : (guard += 1) {
        var name_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
        const name = firstEntryName(io, keg_path, wrapper, &name_buf) orelse break;
        var from_buf: [1024]u8 = undefined;
        var to_buf: [1024]u8 = undefined;
        const from = std.mem.print(&from_buf, "{s}/{s}/{s}", .{ keg_path, wrapper, name }) catch return false;
        const to = std.mem.print(&to_buf, "{s}/{s}", .{ keg_path, name }) catch return false;
        // A marker inside the wrapper would land at the keg root, where malt
        // reads it as its own verdict. Malt's own marker stays where it is.
        if (kegMarkerFor(name)) |marker| {
            std.Io.Dir.cwd().deleteTree(io, from) catch {
                if (stuck) |out| out.* = marker;
                return false;
            };
            continue;
        }
        // Extraction pre-creates an empty `bin`, and relocation drops its own
        // markers here. Clear only an empty dir; anything still standing is
        // something the archive must not be allowed to overwrite.
        std.Io.Dir.cwd().deleteDir(io, to) catch {};
        if (pathExists(io, to)) return false;
        std.Io.Dir.renameAbsolute(from, to, io) catch return false;
    }

    var wrapper_path_buf: [1024]u8 = undefined;
    const wrapper_path = std.mem.print(&wrapper_path_buf, "{s}/{s}", .{ keg_path, wrapper }) catch return false;
    // deleteDir, not deleteTree: a leftover entry means the hoist was partial
    // and its bytes must not be thrown away silently.
    std.Io.Dir.cwd().deleteDir(io, wrapper_path) catch return false;
    return true;
}

/// Ordered set of advisory risk labels that may fire on a `.rb` file
/// the user asked to install. `world_writable` dominates `other_owner`
/// because any local account can win the TOCTOU race while only the
/// owner can edit a 0o644 file. Pure enum — no allocation, trivially
/// table-testable (see `describeLocalPermissionRisk`).
pub const LocalPermissionRisk = enum { world_writable, other_owner };

/// Classify a local formula's filesystem metadata into at most one
/// advisory risk label. Returns null when the file is plausibly safe
/// (owned by the effective user and not world-writable). The caller
/// uses the result to emit a single extra `⚠` line — never to block
/// the install, since `--local` is itself the explicit trust decision.
pub fn describeLocalPermissionRisk(mode: u32, file_uid: u32, effective_uid: u32) ?LocalPermissionRisk {
    if (mode & 0o002 != 0) return .world_writable;
    if (file_uid != effective_uid) return .other_owner;
    return null;
}

/// Thin wrapper that pulls raw POSIX `st_mode`/`st_uid` from the
/// already-opened handle and routes them through the pure predicate.
/// `Stat` in `std.Io` doesn't surface uid or mode bits directly, so a
/// libc `fstat(2)` is the path of least resistance on macOS.
fn fstatRisk(f: std.Io.File) ?LocalPermissionRisk {
    var raw: std.c.Stat = undefined;
    if (std.c.fstat(f.handle, &raw) != 0) return null;
    const effective = std.c.geteuid();
    return describeLocalPermissionRisk(@intCast(raw.mode), @intCast(raw.uid), @intCast(effective));
}

/// Install a formula's declared runtime deps through the ordinary pipeline.
/// `skip_lock` because the caller already holds `malt.lock`, and BSD flock is
/// per-fd — re-entering would EAGAIN against our own hold. A dep that will not
/// install fails the install: a binary missing its libraries is worse.
fn installDeclaredDeps(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    resolved: ResolvedRubyFormula,
    sink: OutputSink,
) InstallError!void {
    if (resolved.dependencies.len == 0) return;

    const dep_word: []const u8 = if (resolved.dependencies.len == 1) "dependency" else "dependencies";
    sink.info("Installing {d} {s} for {s}...", .{ resolved.dependencies.len, dep_word, resolved.name });
    const link: app_ctx.InstallChain = .{ .full_name = resolved.full_name, .parent = ctx.installing };
    var dep_ctx = ctx.*;
    dep_ctx.installing = &link;
    install_mod.installAll(&dep_ctx, allocator, resolved.dependencies, .{
        .skip_lock = true,
        .sink = sink,
        // Only a real tap owns siblings; a `--local` .rb has none to search.
        .dep_tap = if (resolved.tap_registration != null) resolved.tap_label else null,
        .recommended = resolved.recommended,
    }) catch {
        sink.err("Failed to install dependencies for {s}", .{resolved.name});
        return InstallError.DependencyFailed;
    };
    // A Ctrl-C stops installAll with success; the formula must not go on without its deps.
    if (signals.isInterrupted()) return InstallError.UserInterrupted;
}

/// How many recipes wait on this one. Null when it already waits on itself.
fn chainDepth(ctx: *const AppCtx, full_name: []const u8) ?usize {
    var depth: usize = 0;
    var link = ctx.installing;
    while (link) |l| : (link = l.parent) {
        if (std.mem.eql(u8, l.full_name, full_name)) return null;
        depth += 1;
    }
    return depth;
}

/// Does the staged file open with Mach-O magic? The only signal available
/// once a URL's suffix has told us nothing — a truncated or unreadable file
/// answers no, so the caller refuses rather than guessing.
fn stagedIsMachO(io: std.Io, path: []const u8) bool {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
    defer file.close(io);
    var magic: [4]u8 = undefined;
    const n = file.readPositional(io, &.{&magic}, 0) catch return false;
    return macho_parser.isMachO(magic[0..n]);
}

/// Compose the staging-archive path used by the tap/local install
/// flow. The pid suffix prevents two concurrent invocations from
/// racing on a shared `tap_download.<ext>` filename — without it,
/// one install would overwrite the other's in-flight download.
pub fn formatTapDownloadName(
    buf: []u8,
    prefix: []const u8,
    ext: []const u8,
    pid: i32,
) ![]const u8 {
    return std.mem.print(buf, "{s}/tmp/tap_download.{d}{s}", .{ prefix, pid, ext });
}

/// The staging name is predictable, so what sits there is cleared and the
/// file is made new: a link planted under the name never takes the bytes, and
/// a leftover of an earlier run does not fail the install.
fn createStagingFile(io: std.Io, path: []const u8) !std.Io.File {
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
    return std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true });
}

/// Shared "from parsed `.rb` to linked keg" path, used by the tap and
/// local installers. Does the network fetch for the archive, SHA256
/// verification, cellar materialisation, and DB + linker commit.
/// `cache_dir` is the resolved artefact root (`MALT_CACHE` or
/// `{prefix}/cache`), so the tap/cask tiers land where purge prunes.
/// `pub` so the integration tests can drive the materialise flow with
/// a fabricated `ResolvedRubyFormula` (cache-hit fixtures, ndjson
/// shape) without standing up a tap-resolution stub.
pub fn materializeRubyFormula(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    resolved: ResolvedRubyFormula,
    http: *client_mod.HttpClient,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    prefix: []const u8,
    cache_dir: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    prefetch_slot: ?*?[]const u8,
    sink: OutputSink,
) InstallError!void {
    sink.info("Found {s} {s}", .{ resolved.name, resolved.version });
    const depth = chainDepth(ctx, resolved.full_name) orelse {
        sink.err("Dependency cycle: {s} depends on itself", .{resolved.full_name});
        return InstallError.DependencyFailed;
    };
    artefact_cache.adoptLegacy(ctx.io, prefix, cache_dir);

    // Refuse any scheme other than `https://`. A `.rb` that smuggled
    // `http://` (downgrade), `file:///etc/passwd`, `ftp://`, or a data
    // URI would otherwise be trusted by the HTTP client. Enforced for
    // every caller of this helper — tap and local share the check.
    if (!args.isAllowedArchiveUrl(resolved.url)) {
        sink.err("Refusing to fetch non-HTTPS archive URL for {s}: {s}", .{ resolved.name, resolved.url });
        return InstallError.InsecureArchiveUrl;
    }

    // A quoted "no_check" would reach the cask verifier's opt-out, and a
    // non-hex value would become the cache file name.
    // The opt-out travels only as the tag, and only with the run's opt-in.
    if (resolved.checksum_opted_out) {
        if (!ctx.allow_unpinned) {
            sink.err("Refusing {s}: " ++ rb_parse.checksum_opt_out_reason, .{resolved.name});
            return InstallError.UnpinnedChecksum;
        }
    } else if (!store_path.isValidSha256(resolved.sha256)) {
        sink.err("Refusing {s}: " ++ rb_parse.unpinned_checksum_reason, .{resolved.name});
        return InstallError.UnpinnedChecksum;
    }

    // .dmg/.pkg/.zip-with-app casks route through the cask installer —
    // mounting, ditto, and `installer` live there. Tar.gz/tar.xz/zip
    // formula archives keep the simple-extract path below.
    if (tapCaskArtifactKind(resolved.url, resolved.app_name != null)) |kind| {
        // A .pkg runs `sudo installer -target /`: root code gated only by TLS.
        if (kind == .pkg and resolved.checksum_opted_out) {
            sink.err("Refusing {s}: an unpinned .pkg would run as root with nothing but TLS vouching for it", .{resolved.name});
            return InstallError.UnpinnedChecksum;
        }
        return materializeTapCask(ctx, allocator, resolved, db, kind, cache_dir, dry_run, force, download_only, prefetch_slot, sink);
    }

    // Before deps, download and the --force prune, so a refusal changes nothing.
    try screenRawBinaryName(sink, resolved);
    try screenBinInstallTarget(sink, resolved);

    // Nothing would ever read the warmed entry: an opted-out install never
    // trusts the cache.
    if (download_only and resolved.checksum_opted_out) {
        sink.err("Refusing --download-only for {s}: its recipe declares sha256 :no_check, so a later install fetches it again", .{resolved.name});
        return InstallError.UnpinnedChecksum;
    }

    if (dry_run) {
        sink.info("Dry run: would install {s} {s} from {s}", .{ resolved.name, resolved.version, resolved.url });
        for (resolved.dependencies) |dep| sink.info("Dry run: would install dependency {s}", .{dep});
        return;
    }

    // `--download-only` deliberately skips `isInstalled`: a warm
    // request must refresh the cache regardless of install state.
    if (!download_only and !force and record.isInstalled(db, resolved.name)) {
        sink.info("{s} is already installed", .{resolved.name});
        return;
    }

    // Pick the archive kind early so the cache-or-fetch step below
    // can compose `<cache>/Tap/<sha>.<ext>` before any HTTP
    // work. An unrecognised suffix is not a rejection: many taps ship a
    // bare release binary. It provisionally takes the raw path and the
    // staged bytes decide, once they exist.
    const archive_kind = TapArchiveKind.fromUrl(resolved.url) orelse .raw_binary;
    const archive_ext = archive_kind.extension();

    // Same ndjson event shape as the bottle + cask paths so CI
    // pipelines see one event vocabulary across the dispatcher.
    if (download_only) output.emitNdjsonEvent(.download_started, resolved.name, null);
    // Errdefer guarantees a paired `download_complete` even on the
    // error paths below; the success branch sets the flag first so we
    // never double-fire.
    var dl_complete_emitted = false;
    errdefer if (download_only and !dl_complete_emitted) {
        output.emitNdjsonEvent(.download_complete, resolved.name, "failed");
    };

    // Prefer the persistent cache; fall back to a network fetch that
    // publishes via atomic rename. Either branch yields `cache_path`
    // as the on-disk source the extractor reads from below.
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // The only digest an opted-out recipe has; it never takes the warm branch.
    var fetched_hex: [64]u8 = undefined;
    const cache_path = blk: {
        // Without a pinned digest no warm entry can be trusted.
        if (!resolved.checksum_opted_out and tap_cache.exists(ctx.io, cache_dir, resolved.sha256, archive_ext)) {
            // Warm cache: skip the fetch. SHA-keyed filename is its
            // own verification — a follow-up install of the same
            // formula consumes the warmed bytes instead of refetching.
            break :blk tap_cache.cachePath(&cache_path_buf, cache_dir, resolved.sha256, archive_ext) catch
                return InstallError.DownloadFailed;
        }

        // Cold cache: stream the archive into pid-suffixed staging,
        // SHA-verify the in-memory body, then atomic-rename to the
        // permanent cache path. A crash mid-write leaves only the
        // staging file (which `mt doctor --fix` and the tap-tmp
        // cleanup regression already reclaim).
        // A non-terminal sink (bundle) skips the bar — the global progress
        // mode is set-once and can't be quieted mid-run. Rendered as a
        // one-line group so it disables autowrap and restores on exit.
        var sp: ?progress_mod.SingleBar = if (sink.show_progress) progress_mod.SingleBar.init(resolved.name, 0) else null;
        defer if (sp) |*s| s.finish();
        const bar_cb: ?client_mod.ProgressCallback = if (sp) |*s|
            .{ .context = @ptrCast(s.bind()), .func = &download.progressBridge }
        else
            null;
        // A pinned digest, not the transport, catches a substituted archive;
        // only an opted-out recipe leans on TLS.
        const integrity: client_mod.Integrity = if (resolved.checksum_opted_out) .transport_only else .digest_pinned;
        // A failed download is not done: `finish` only on a 200.
        var download_resp = http.getWithHeaders(resolved.url, &.{}, bar_cb, integrity) catch {
            sink.err("Failed to download {s}", .{resolved.name});
            return InstallError.DownloadFailed;
        };
        defer download_resp.deinit();
        if (sp) |*s| if (download_resp.status == 200) s.bar.finish();

        if (download_resp.status != 200) {
            sink.err("Download failed with status {d}", .{download_resp.status});
            return InstallError.DownloadFailed;
        }

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(download_resp.body, &digest, .{});
        const hex_buf = std.fmt.bytesToHex(digest, .lower);

        // Tap manifest SHAs are public: constant-time here is for uniformity
        // across malt's SHA paths, not to close a live oracle.
        if (!resolved.checksum_opted_out and !hash.eqlHex256(hex_buf, resolved.sha256)) {
            sink.err("SHA256 mismatch for {s}", .{resolved.name});
            return InstallError.DownloadFailed;
        }
        fetched_hex = hex_buf;

        var tmp_buf: [512]u8 = undefined;
        const tmp_archive = formatTapDownloadName(&tmp_buf, prefix, archive_ext, std.c.getpid()) catch
            return InstallError.DownloadFailed;

        const tmp_file = createStagingFile(ctx.io, tmp_archive) catch return InstallError.DownloadFailed;
        tmp_file.writeStreamingAll(ctx.io, download_resp.body) catch {
            tmp_file.close(ctx.io);
            std.Io.Dir.cwd().deleteFile(ctx.io, tmp_archive) catch {};
            return InstallError.DownloadFailed;
        };
        tmp_file.close(ctx.io);
        // promoteStagingToCache succeeds → tmp_archive no longer
        // exists at its source path. On failure we still wipe it so
        // the next run's pid collision space stays clean.
        errdefer std.Io.Dir.cwd().deleteFile(ctx.io, tmp_archive) catch {};
        // Keyed by the computed digest, so the name still vouches for the bytes.
        break :blk tap_cache.promoteStagingToCache(
            ctx.io,
            cache_dir,
            &fetched_hex,
            archive_ext,
            tmp_archive,
            &cache_path_buf,
        ) catch return InstallError.DownloadFailed;
    };

    // The URL suffix said nothing, so the bytes must. Sniff `cache_path`
    // rather than the freshly fetched body: a warm hit re-verifies nothing,
    // and would otherwise walk straight past this check.
    if (archive_kind == .raw_binary and !stagedIsMachO(ctx.io, cache_path)) {
        sink.err("Unsupported archive format for {s}: {s}", .{ resolved.name, resolved.url });
        sink.err("Supported formats: .tar.gz, .tar.xz, .zip, or an uncompressed Mach-O binary.", .{});
        return InstallError.DownloadFailed;
    }

    // `--download-only` stops once the cache holds the SHA-verified
    // bytes — no Cellar writes, no DB inserts. A follow-up
    // `mt install` consumes the warmed entry above.
    if (download_only) {
        output.emitNdjsonEvent(.download_complete, resolved.name, "ok");
        dl_complete_emitted = true;
        sink.success("{s} {s} downloaded to {s}", .{ resolved.name, resolved.version, cache_path });
        return;
    }

    // The leaf is `<version>_<revision>` like a core keg: uninstall, purge
    // and rollback all rebuild it from the row, so the dir must match.
    var pkgver_buf: [128]u8 = undefined;
    const pkg_version = formula_mod.pkgVersion(&pkgver_buf, resolved.version, resolved.revision) catch
        return InstallError.CellarFailed;

    // Extract to Cellar directly (tap-style binaries are simple archives).
    var cellar_buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&cellar_buf, "{s}/Cellar/{s}/{s}", .{ prefix, resolved.name, pkg_version }) catch
        return InstallError.CellarFailed;

    var parent_buf: [512]u8 = undefined;
    const parent = std.mem.print(&parent_buf, "{s}/Cellar/{s}", .{ prefix, resolved.name }) catch
        return InstallError.CellarFailed;
    // The new tree waits in `tmp` while the dependencies install. When it cannot
    // get there, they install first, before the old keg can be lost.
    const has_deps = resolved.dependencies.len > 0;
    var label_buf: [300]u8 = undefined;
    const stage_label = std.mem.print(&label_buf, "staged{d}.{s}", .{ depth, resolved.name }) catch {
        sink.err("Package name is too long: {s}", .{resolved.name});
        return InstallError.CellarFailed;
    };
    const stage = has_deps and canPark(ctx.io, prefix, stage_label);
    if (has_deps and !stage) try installDeclaredDeps(ctx, allocator, resolved, sink);
    // After the early dependency install: a post_install there can link this path.
    try refuseLinkedKegDir(ctx.io, sink, resolved.name, parent);
    std.Io.Dir.createDirAbsolute(ctx.io, parent, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return InstallError.CellarFailed,
    };
    // `--force` extracts into a clean target, but a same-version reinstall
    // (every `version :latest` upgrade) replaces the working keg in place:
    // park it, and put it back if anything fails before the commit.
    // Registered ahead of the park so it relinks after the unpark and rollback.
    var swept_prior_links = false;
    errdefer if (swept_prior_links) install_mod.relinkKegs(db, linker, resolved.name);
    var aside_buf: [512]u8 = undefined;
    var aside: ?[]const u8 = if (force) parkKeg(ctx.io, &aside_buf, prefix, resolved.name, cellar_path) else null;
    errdefer if (aside) |a| {
        if (!unparkKeg(ctx.io, a, cellar_path))
            sink.err("The previous {s} keg is kept at {s}", .{ resolved.name, a });
    };
    // Without the aside copy, the prune removes the old keg before its
    // dependencies are in.
    if (force and stage and aside == null) {
        if (std.Io.Dir.accessAbsolute(ctx.io, cellar_path, .{})) |_| {
            sink.err("Failed to move {s} out of the Cellar", .{resolved.name});
            return InstallError.CellarFailed;
        } else |_| {}
    }
    // False while the new tree is staged: `cellar_path` is not ours then.
    var keg_in_place = true;
    errdefer if (keg_in_place and aside == null) install_mod.dropUnrecordedKeg(ctx.io, db, prefix, resolved.name, pkg_version, cellar_path);
    if (force and aside == null) install_mod.pruneCellarForReinstall(ctx, prefix, resolved.name, pkg_version);
    std.Io.Dir.createDirAbsolute(ctx.io, cellar_path, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return InstallError.CellarFailed,
    };

    var bin_buf: [512]u8 = undefined;
    const bin_path = std.mem.print(&bin_buf, "{s}/bin", .{cellar_path}) catch
        return InstallError.CellarFailed;
    std.Io.Dir.createDirAbsolute(ctx.io, bin_path, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return InstallError.CellarFailed,
    };

    // For casks that declare `binary "<x>"`, the shipped file is named
    // `<x>` while the keg is named by the cask token; match on the
    // declared binary so a tap cask like `longbridge-terminal` lands its
    // `longbridge` executable.

    // A formula names its file in `bin.install`. Archives only: a raw asset
    // is renamed to the formula's binary, so its asset name must not leak in.
    const bin_install = if (archive_kind != .raw_binary and resolved.binary_name == null)
        rb_parse.parseFormulaBinInstall(resolved.source)
    else
        null;
    const target_binary = resolved.binary_name orelse
        if (bin_install) |b| std.Io.Dir.path.basename(b.source) else resolved.name;
    const rename_to = if (bin_install) |b| b.target else null;

    const archive_mod = @import("../../fs/archive.zig");
    switch (archive_kind) {
        .tar_gz => archive_mod.extractTarGz(ctx.io, cache_path, cellar_path) catch {
            sink.err("Failed to extract archive for {s}", .{resolved.name});
            return InstallError.CellarFailed;
        },
        .tar_xz => archive_mod.extractTarXzFile(ctx.io, cache_path, cellar_path) catch {
            sink.err("Failed to extract .tar.xz archive for {s}", .{resolved.name});
            return InstallError.CellarFailed;
        },
        .zip => archive_mod.extractZip(ctx.io, cache_path, cellar_path) catch {
            sink.err("Failed to extract .zip archive for {s}", .{resolved.name});
            return InstallError.CellarFailed;
        },
        // Nothing to unpack: the asset *is* the artifact. Copy it under the
        // name the formula declared — the staged basename is the SHA, and
        // upstream's is `<tool>-<os>-<arch>`, so neither ever matches.
        .raw_binary => {
            var dest_buf: [512]u8 = undefined;
            const dest = std.mem.print(&dest_buf, "{s}/{s}", .{ bin_path, target_binary }) catch
                return InstallError.CellarFailed;
            // Verbatim, and executable from the first byte on disk: the asset is
            // usually signed, and any edit makes an arm64 binary unrunnable.
            std.Io.Dir.copyFileAbsolute(cache_path, dest, ctx.io, .{
                .permissions = std.Io.File.Permissions.fromMode(0o755),
            }) catch {
                sink.err("Failed to stage binary for {s}", .{resolved.name});
                return InstallError.CellarFailed;
            };
        },
    }

    // Whatever malt staged is linked against its author's prefix, which malt
    // does not own — an archive is no different from a bare asset here. Left
    // alone, the binary loads the wrong libraries at runtime, or none.
    cellar_mod.relocateUnbottledKeg(ctx.io, allocator, cellar_path) catch {
        sink.err("Failed to relocate {s} to the malt prefix", .{resolved.name});
        std.Io.Dir.cwd().deleteTree(ctx.io, cellar_path) catch {};
        return InstallError.CellarFailed;
    };

    // Promote the binary to bin/ (GoReleaser may extract directly or
    // into a subdirectory — walk to handle both). The raw path already
    // wrote bin/<target_binary>; re-running the walk would copy that file
    // onto itself.
    if (archive_kind != .raw_binary) {
        var cellar_dir = std.Io.Dir.openDirAbsolute(ctx.io, cellar_path, .{ .iterate = true }) catch return InstallError.CellarFailed;
        defer cellar_dir.close(ctx.io);

        // The formula-named file installed before bin.install was read, so it
        // stays linked even when the formula names a helper first.
        const promoted = promoteBinary(ctx.io, allocator, cellar_dir, target_binary, rename_to);
        // Skip when the formula renamed its own name away or already landed on it.
        if (bin_install != null and (!promoted or (!std.mem.eql(u8, target_binary, resolved.name) and
            !std.mem.eql(u8, rename_to orelse target_binary, resolved.name))))
        {
            _ = promoteBinary(ctx.io, allocator, cellar_dir, resolved.name, null);
        }
    }

    // Refuse a source archive: a formula whose `def install` builds from
    // source (`system "make"`, etc.) ships no prebuilt artifacts, so after
    // extraction + the promote walk none of the keg's linkable dirs hold
    // anything. Detecting it here — on the actual extracted result — is
    // precise where a textual `def install` check is not: a prebuilt
    // formula carries a `def install` too (just `bin.install "<file>"`),
    // and that case lands a binary in bin/ and passes. Gate on the same
    // dir set the linker links so a binary-, lib-, or header-only keg all
    // count as success; only a raw source tree (its files nested under a
    // `<name>-<version>/` wrapper, never at a keg prefix) is empty here.
    // Unwind the half-extracted keg and return ahead of the DB
    // transaction — nothing is recorded.
    {
        // Only when the keg root yielded nothing: a prebuilt archive may nest
        // everything under one `<name>-<version>/` dir, which the formula DSL
        // flattens with `prefix.install Dir["*"]`. Gated so a layout the
        // promote walk already satisfied is never rearranged.
        var stuck_marker: ?[]const u8 = null;
        const intact = kegHasLinkableContent(ctx.io, cellar_path) or
            hoistWrapperReporting(ctx.io, cellar_path, &stuck_marker);
        if (stuck_marker) |marker| {
            sink.err("{s}: could not remove {s} from the archive, so the install stopped.", .{ resolved.name, marker });
            std.Io.Dir.cwd().deleteTree(ctx.io, cellar_path) catch {};
            return InstallError.CellarFailed;
        }
        if (!intact or !kegHasLinkableContent(ctx.io, cellar_path)) {
            sink.err("{s} ships no prebuilt files — its archive builds from source, which malt does not run.", .{resolved.name});
            sink.err("Install it with: brew install {s}", .{resolved.full_name});
            std.Io.Dir.cwd().deleteTree(ctx.io, cellar_path) catch {};
            return InstallError.BuildFromSourceUnsupported;
        }
    }

    // A tap formula names its deps in the `.rb`, not the API, so nothing else
    // would install them. Do it after the source-build refusal, because a
    // refusal must not change the prefix. Stay outside the transaction: they
    // write to the same db.
    if (stage) {
        // A kill during this step must not leave a keg that reads as installed,
        // so the new tree waits outside the Cellar. An old keg stays in use.
        var staged_buf: [512]u8 = undefined;
        const staged = parkKeg(ctx.io, &staged_buf, prefix, stage_label, cellar_path) orelse {
            sink.err("Failed to move {s} out of the Cellar", .{resolved.name});
            return InstallError.CellarFailed;
        };
        errdefer std.Io.Dir.cwd().deleteTree(ctx.io, staged) catch {};
        keg_in_place = false;
        // A failed unpark keeps `aside`: it is then the only way back to the old keg.
        if (aside) |a| {
            if (unparkKeg(ctx.io, a, cellar_path)) aside = null;
        }
        // Fails, as it must, while the parent still holds a keg.
        if (aside == null) std.Io.Dir.deleteDirAbsolute(ctx.io, parent) catch {};

        try installDeclaredDeps(ctx, allocator, resolved, sink);
        // A dependency's post_install can link this path while it runs.
        try refuseLinkedKegDir(ctx.io, sink, resolved.name, parent);

        std.Io.Dir.createDirAbsolute(ctx.io, parent, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => {
                sink.err("Failed to recreate the Cellar entry for {s}", .{resolved.name});
                return InstallError.CellarFailed;
            },
        };
        if (force and aside == null) aside = parkKeg(ctx.io, &aside_buf, prefix, resolved.name, cellar_path);
        std.Io.Dir.renameAbsolute(staged, cellar_path, ctx.io) catch {
            sink.err("Failed to move {s} into the Cellar", .{resolved.name});
            return InstallError.CellarFailed;
        };
        keg_in_place = true;
    }

    sink.info("Linking {s}...", .{resolved.name});

    // Single DB transaction: keg row → optional tap registration →
    // linker work → commit. `errdefer rollback` unwinds cleanly if any
    // step fails before commit.
    db.beginTransaction() catch return InstallError.RecordFailed;
    errdefer db.rollback();

    // Before the sweep: a refusal then leaves every prior link untouched.
    // `--force` clears the keg's own links, so only other kegs' slots block.
    // `link_overwrite` is not parsed from a .rb, so no slot may change hands.
    // A layout change (file <-> directory) of the keg's own links is refused too.
    const all: []linker_mod.Conflict = linker.checkConflicts(cellar_path, false) catch &.{};
    var blocking: usize = 0;
    for (all) |c| {
        if (force and c.owned_by_keg and c.in_cellar and !c.structural and install_mod.kegOwnedBy(c.existing_keg, resolved.name)) {
            allocator.free(c.link_path);
            allocator.free(c.existing_keg);
        } else {
            all[blocking] = c;
            blocking += 1;
        }
    }
    const found = all[0..blocking];
    defer {
        for (found) |c| {
            allocator.free(c.link_path);
            allocator.free(c.existing_keg);
        }
        if (all.len > 0) allocator.free(all);
    }
    if (found.len > 0) {
        install_mod.reportConflicts(sink, found, resolved.name, force);
        return InstallError.LinkFailed;
    }

    // `--force` pre-link: clear every same-name prior install's
    // symlinks so the upcoming linker.link does not collide. Rows
    // + dependencies stay so the recordKeg INSERT OR REPLACE below
    // can inherit the user pin from any stale row via COALESCE-MAX.
    if (force) {
        install_mod.unlinkSameVersionKegLinks(linker, db, resolved.name, cellar_path);
        install_mod.unlinkStaleKegLinks(db, linker, resolved.name, cellar_path);
        swept_prior_links = true;
    }

    var keg_id: i64 = 0;
    {
        // Route through the canonical seam inside the caller-owned txn.
        // The revision is the `.rb`'s so the audit's `isCurrent` compares
        // the same pair it qualifies upstream with; bin_isolated stays 0
        // (no bin-isolation intent) and the seam's default `inherit_pin`
        // reproduces the COALESCE-MAX pin carry-over.
        keg_id = record.recordKegFields(db, .{
            .name = resolved.name,
            .full_name = resolved.full_name,
            .version = resolved.version,
            .revision = resolved.revision,
            .tap = resolved.tap_label,
            .store_sha256 = if (resolved.checksum_opted_out) &fetched_hex else resolved.sha256,
            .cellar_path = cellar_path,
            .install_reason = "direct",
            .bin_isolated = false,
            .tap_commit_sha = if (resolved.tap_registration) |t| t.commit_sha else null,
            .tap_rb_subtree = resolved.tap_rb_subtree,
            .dependencies = resolved.dependencies,
        }, .{ .in_transaction = true }) catch return InstallError.RecordFailed;

        if (resolved.tap_registration) |t| {
            // `COALESCE` in tap_mod.add pins the commit on first install
            // and leaves later pins untouched. Tap row is advisory — keg
            // is already recorded; a missing tap row self-heals next sync.
            // (owner, repo) routes through `effectiveOwnerRepo` so the
            // synthesis used at fetch time and at persist time can't drift.
            if (tap_mod.effectiveOwnerRepo(allocator, db, resolved.tap_label, "github.com")) |pair| {
                defer pair.deinit(allocator);
                tap_mod.add(db, resolved.tap_label, pair.owner, pair.repo, t.commit_sha) catch {};
                if (t.head_etag) |et| tap_mod.updateHead(db, resolved.tap_label, t.commit_sha, et) catch {};
            } else |_| {}
        }
    }

    linker.link(cellar_path, resolved.name, keg_id, false) catch {
        sink.warn("Some links for {s} could not be created", .{resolved.name});
    };
    try commitAndSweep(ctx, allocator, db, linker, sink, prefix, resolved.name, cellar_path, pkg_version, aside, force);

    // After the commit, like the API path: a refused service warns and
    // can never roll back the keg.
    service_mod.registerRuby(ctx.io, ctx.environ, allocator, db, resolved.service, resolved.service_declared, resolved.shipped_label, resolved.name, pkg_version, prefix, sink);

    sink.success("{s} {s} installed", .{ resolved.name, resolved.version });
    if (rb_parse.rubyCaveatsText(allocator, resolved.source, prefix, resolved.name) catch null) |text| {
        defer allocator.free(text);
        install_mod.printExpandedCaveats(resolved.name, text, sink);
    }
}

/// Commit the keg record, repoint opt, then clean up what it replaced. Opt
/// moves before the sweep so a crash mid-sweep never leaves it dangling, and
/// only after the commit so a failed one keeps it on the prior keg. Dirs go
/// last: a failed commit rolls the stale rows back and they need a keg.
pub fn commitAndSweep(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    linker: *linker_mod.Linker,
    sink: OutputSink,
    prefix: []const u8,
    name: []const u8,
    cellar_path: []const u8,
    pkg_version: []const u8,
    aside: ?[]const u8,
    force: bool,
) InstallError!void {
    db.commit() catch return InstallError.RecordFailed;
    linker.linkOpt(name, pkg_version) catch {
        sink.warn("Could not create opt link for {s}", .{name});
    };
    if (aside) |a| std.Io.Dir.cwd().deleteTree(ctx.io, a) catch {};

    if (force) {
        install_mod.dropStaleKegRows(ctx, allocator, db, name, cellar_path);
        install_mod.pruneOtherCellarVersionsForReinstall(ctx, allocator, prefix, name, pkg_version);
    }
}

/// Extracting or moving a keg through a linked package dir writes it wherever
/// the link points, so refuse instead of following it.
fn refuseLinkedKegDir(io: std.Io, sink: OutputSink, name: []const u8, parent: []const u8) InstallError!void {
    if (!symlink.isSymlinkOrUnreadable(io, parent)) return;
    sink.err("Cellar entry for {s}: {s}", .{ name, cellar_mod.describeError(cellar_mod.CellarError.UnsafeCellarLink) });
    return InstallError.CellarFailed;
}

/// Move an installed keg out of the Cellar - pruning there would take it -
/// into `{prefix}/tmp`. Null when there is nothing to park or it will not move.
fn parkKeg(io: std.Io, buf: []u8, prefix: []const u8, name: []const u8, cellar_path: []const u8) ?[]const u8 {
    std.Io.Dir.accessAbsolute(io, cellar_path, .{}) catch return null;
    var tmp_buf: [512]u8 = undefined;
    const tmp = std.mem.print(&tmp_buf, "{s}/tmp", .{prefix}) catch return null;
    std.Io.Dir.createDirAbsolute(io, tmp, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return null,
    };
    const aside = std.mem.print(buf, "{s}/keg-aside.{d}.{s}", .{ tmp, std.c.getpid(), name }) catch return null;
    std.Io.Dir.cwd().deleteTree(io, aside) catch {};
    std.Io.Dir.renameAbsolute(cellar_path, aside, io) catch return null;
    return aside;
}

/// Whether a tree can move from the Cellar to `<prefix>/tmp`. A rename cannot
/// cross volumes, so only a real one gives the answer.
fn canPark(io: std.Io, prefix: []const u8, label: []const u8) bool {
    var probe_buf: [512]u8 = undefined;
    // A dot name in the Cellar root, so a kill here makes no package read as installed.
    const probe = std.mem.print(&probe_buf, "{s}/Cellar/.park-probe.{d}", .{ prefix, std.c.getpid() }) catch return false;
    std.Io.Dir.createDirAbsolute(io, probe, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return false,
    };
    var aside_buf: [512]u8 = undefined;
    const moved = parkKeg(io, &aside_buf, prefix, label, probe);
    std.Io.Dir.deleteDirAbsolute(io, moved orelse probe) catch {};
    return moved != null;
}

fn unparkKeg(io: std.Io, aside: []const u8, cellar_path: []const u8) bool {
    // A linked package dir would send the delete and the rename outside the Cellar.
    const parent = std.Io.Dir.path.dirname(cellar_path) orelse return false;
    if (symlink.isSymlinkOrUnreadable(io, parent)) return false;
    std.Io.Dir.cwd().deleteTree(io, cellar_path) catch {};
    std.Io.Dir.renameAbsolute(aside, cellar_path, io) catch return false;
    return true;
}

/// Whether a PKG cask's sudo confirmation is owed on this pass.
///
/// The upgrade route calls twice and only the first call runs before the old
/// version is removed, so a refusal on the second destroys what nothing puts
/// back. `prefetch_slot` already tells the two passes apart.
fn pkgConfirmationDue(download_only: bool, prefetch_slot: ?*?[]const u8) bool {
    // Outside an upgrade: `--download-only` never escalates, a real install does.
    const slot = prefetch_slot orelse return !download_only;

    // Upgrade: ask on the prefetch pass, reuse that answer on the install pass.
    return slot.* == null;
}

test "pkgConfirmationDue asks once, on the pass that precedes the uninstall" {
    // Plain install escalates, so it confirms.
    try std.testing.expect(pkgConfirmationDue(false, null));
    // `mt install --download-only` only fills the cache.
    try std.testing.expect(!pkgConfirmationDue(true, null));

    // Upgrade prefetch: nothing removed yet, so this is the only safe moment.
    var empty: ?[]const u8 = null;
    try std.testing.expect(pkgConfirmationDue(true, &empty));

    // Upgrade install: the prefetch already asked.
    var filled: ?[]const u8 = "/cache/Cask/tok-1.0.pkg";
    try std.testing.expect(!pkgConfirmationDue(false, &filled));

    // A slot that never got filled still confirms rather than silently
    // escalating — the safe side of an unexpected call order.
    try std.testing.expect(pkgConfirmationDue(false, &empty));
}

/// Hand a tap cask off to the shared `core/cask.zig` installer by
/// minting a Homebrew-API-shaped JSON document from the parsed Ruby
/// directives. Reuses every download/SHA/extract path the brew-API
/// cask flow already exercises — the only thing the tap path adds is
/// the JSON adapter. When `download_only` is set, the cask installer's
/// `downloadOnly` seam reuses the existing `<cache>/Cask/` layout
/// instead of writing to `<cache>/Tap/`.
fn materializeTapCask(
    ctx: *const AppCtx,
    allocator: std.mem.Allocator,
    resolved: ResolvedRubyFormula,
    db: *sqlite.Database,
    kind: cask_mod.ArtifactType,
    cache_dir: []const u8,
    dry_run: bool,
    force: bool,
    download_only: bool,
    prefetch_slot: ?*?[]const u8,
    sink: OutputSink,
) InstallError!void {
    // `--download-only` deliberately ignores `isInstalled` so a user
    // can refresh the cached artefact ahead of an `mt upgrade` even
    // when an older revision is on disk. The regular install path
    // keeps the "already installed" short-circuit.
    if (!download_only and !force and (cask_mod.isInstalled(db, resolved.name) catch |e| {
        sink.err("Could not read the package database for cask {s}: {s}", .{ resolved.name, cask_mod.lookupDetail(e, db) });
        return InstallError.DatabaseError;
    })) {
        sink.info("{s} is already installed", .{resolved.name});
        return;
    }

    if (dry_run) {
        sink.info("Dry run: would install cask {s} {s} from {s}", .{ resolved.name, resolved.version, resolved.url });
        return;
    }

    // Sentinel-terminated copy of the active prefix; the cask installer
    // expects [:0]const u8 because it threads the value into bufPrint
    // formats that share the buffer with C-string consumers.
    const prefix_z = atomic.maltPrefixOrAbort();

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(allocator);
    buildSyntheticCaskJson(allocator, &json_buf, resolved) catch return InstallError.RecordFailed;

    var cask = cask_mod.parseCask(allocator, json_buf.items) catch {
        sink.err("Failed to materialise cask {s} from tap DSL", .{resolved.name});
        return InstallError.CaskNotFound;
    };
    defer cask.deinit();

    var installer = cask_mod.CaskInstaller.init(ctx.io, ctx.environ, allocator, db, prefix_z, cache_dir);
    installer.artifact_type_override = kind;
    installer.offline = ctx.offline;
    // A tap `.rb` yields no steps today, but a declared preflight refuses
    // to install through an installer without a sink, so wire it anyway.
    var flight = post_install_mod.Flight.init(allocator);
    defer flight.deinit();
    installer.flight = flight.sink();

    // A non-terminal sink (bundle) skips the bar — the global progress
    // mode is set-once and can't be quieted mid-run. Rendered as a
    // one-line group so it disables autowrap and restores on exit.
    var sp: ?progress_mod.SingleBar = if (sink.show_progress) progress_mod.SingleBar.init(cask.token, 0) else null;
    defer if (sp) |*s| s.finish();
    if (sp) |*s| {
        installer.progress = .{
            .context = @ptrCast(s.bind()),
            .func = &download.progressBridge,
        };
    }

    if (kind == .pkg) {
        sink.warn("{s} is a PKG cask and requires sudo to install via macOS Installer.", .{cask.token});
        if (pkgConfirmationDue(download_only, prefetch_slot) and !install_mod.confirmPkgSudo(cask.token)) {
            return InstallError.CaskNotFound;
        }
    }

    // `--download-only` for a cask-shaped tap entry reuses the cask
    // cache (`<cache>/Cask/`). The shared
    // `downloadOnly` seam handles sha-verify against the archive
    // bytes; we stop before /Applications writes and DB inserts.
    if (download_only) {
        // An upgrade prefetches through here before it removes the installed
        // version, so a bin entry this cask cannot take over is refused now,
        // while that version is still whole, as the core-API path does.
        installer.checkLinkConflicts(&cask) catch |e| {
            sink.err("Failed to prepare cask {s}: {s}", .{ cask.token, @errorName(e) });
            // Not through the sink: an upgrade runs this pass quiet, and the reason must show.
            if (e == error.AppThroughLink) post_install_mod.reportLinkedApp(&installer, true);
            if (installer.conflictPath()) |p| sink.err("{s} is not this cask's link; remove it first", .{p});
            return switch (e) {
                error.LinkConflict, error.AppThroughLink => InstallError.LinkFailed,
                error.OutOfMemory => InstallError.RecordFailed,
                else => InstallError.CaskNotFound,
            };
        };
        output.emitNdjsonEvent(.download_started, cask.token, null);
        // A failed download is not done: no `finish` on this path.
        const cache_path = installer.downloadOnly(&cask) catch |e| {
            output.emitNdjsonEvent(.download_complete, cask.token, "failed");
            sink.err("Failed to download cask {s}: {s}", .{ cask.token, @errorName(e) });
            return switch (e) {
                error.DownloadFailed, error.Sha256Mismatch, error.Sha256Missing => InstallError.DownloadFailed,
                error.DownloadLocalResourceExhausted => InstallError.LocalResourceExhausted,
                error.OutOfMemory => InstallError.RecordFailed,
                else => InstallError.CaskNotFound,
            };
        };
        if (sp) |*s| s.bar.finish();
        output.emitNdjsonEvent(.download_complete, cask.token, "ok");
        sink.success("{s} {s} downloaded to {s}", .{ cask.token, cask.version, cache_path });
        if (prefetch_slot) |slot| {
            slot.* = cache_path; // ownership moves to the caller
        } else allocator.free(cache_path);
        return;
    }

    // Bytes an upgrade's prefetch already fetched and verified; installing
    // from them is what keeps a cask that pins no digest off the network
    // once its old version is gone.
    if (prefetch_slot) |slot| installer.prefetched_artifact = slot.*;

    const placed = installer.install(&cask);
    if (sp) |*s| if (!std.meta.isError(placed)) s.bar.finish();
    if (installer.preflight_ran) _ = flight.route(cask.token, .preflight, sink);
    const app_path = placed catch |e| {
        install_mod.reportCaskInstallFailure(allocator, &cask, e, sink);
        if (installer.conflictPath()) |p| sink.err("{s} is not this cask's link; remove it first", .{p});
        return switch (e) {
            error.DownloadFailed, error.Sha256Mismatch, error.Sha256Missing => InstallError.DownloadFailed,
            error.DownloadLocalResourceExhausted => InstallError.LocalResourceExhausted,
            error.OutOfMemory => InstallError.RecordFailed,
            error.UserInterrupted => InstallError.UserInterrupted,
            else => InstallError.CaskNotFound,
        };
    };
    defer allocator.free(app_path);

    // `try` is the invariant: success line never fires without a row.
    try finalizeTapCaskInstall(allocator, db, &cask, app_path, resolved.tap_label, resolved.tap_registration, sink);
    if (!flight.runPhase(&installer, cask.token, cask.version, cask.flight_steps.get(.postflight), .postflight, sink)) {
        flight.warnPostflightFailed(cask.token, "installed", sink);
    }

    sink.success("{s} {s} installed", .{ cask.token, cask.version });
    install_mod.warnSkippedWrappers(allocator, &cask, sink);
    install_mod.warnSkippedLicense(&installer, cask.token, sink);
    install_mod.warnIncompleteLinks(&installer, cask.token, cask.version, sink);
    install_mod.printCaskCaveats(allocator, prefix_z, &cask, app_path, sink);
}

/// Serialize a Homebrew-cask-API-shaped JSON document so the existing
/// `parseCask` + `CaskInstaller` pipeline can consume a tap-DSL cask.
/// Both directives are emitted when both appear: the installer places the
/// bundle and links the binary beside or inside it. The DSL's `#{appdir}`
/// interpolation becomes the API's `$APPDIR`; any other `#{...}` is left
/// to fail at resolution.
fn buildSyntheticCaskJson(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    resolved: ResolvedRubyFormula,
) !void {
    try out.appendSlice(allocator, "{\"token\":");
    try writeJsonString(allocator, out, resolved.name);
    try out.appendSlice(allocator, ",\"name\":[");
    try writeJsonString(allocator, out, resolved.name);
    try out.appendSlice(allocator, "],\"version\":");
    try writeJsonString(allocator, out, resolved.version);
    try out.appendSlice(allocator, ",\"url\":");
    try writeJsonString(allocator, out, resolved.url);
    try out.appendSlice(allocator, ",\"sha256\":");
    // The API's own opt-out literal; only the tag can produce it here.
    try writeJsonString(allocator, out, if (resolved.checksum_opted_out) "no_check" else resolved.sha256);
    try out.appendSlice(allocator, ",\"desc\":\"\",\"homepage\":\"\",\"auto_updates\":false,\"artifacts\":[");
    if (resolved.app_name) |app| {
        try out.appendSlice(allocator, "{\"app\":[");
        try writeJsonString(allocator, out, app);
        try out.appendSlice(allocator, "]}");
    }
    if (resolved.binary_name) |bin| {
        if (resolved.app_name != null) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"binary\":[\"");
        const appdir = "#{appdir}/";
        if (std.mem.startsWith(u8, bin, appdir)) {
            try out.appendSlice(allocator, "$APPDIR/");
            try writeJsonBody(allocator, out, bin[appdir.len..]);
        } else {
            try writeJsonBody(allocator, out, bin);
        }
        try out.appendSlice(allocator, "\"]");
        // A target that is not one `bin` entry is dropped, as it always was,
        // rather than failing a cask that installed before.
        if (resolved.binary_target) |t| if (path_component.isPathComponent(t)) {
            try out.appendSlice(allocator, ",\"target\":\"$HOMEBREW_PREFIX/bin/");
            try writeJsonBody(allocator, out, t);
            try out.append(allocator, '"');
        };
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");
}

fn writeJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    try writeJsonBody(allocator, out, s);
    try out.append(allocator, '"');
}

/// The cask's `binary` source with `#{version}` and `#{arch}` expanded the
/// way the url is, so a helper in a versioned or per-arch dir resolves.
fn resolvedCaskBinary(buf: []u8, rb_content: []const u8, version: []const u8, arch_token: []const u8) ?[]const u8 {
    const raw = parseCaskBinary(rb_content) orelse return null;
    return args.interpolateUrl(buf, raw, version, arch_token);
}

fn writeJsonBody(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var hex_buf: [6]u8 = undefined;
                const seq = std.mem.print(&hex_buf, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(allocator, seq);
            },
            else => try out.append(allocator, c),
        }
    }
}

/// Map `tap_mod` resolve errors to specific `InstallError` tags so the
/// dispatch line ("Failed to install X: <tag>") names the cause —
/// `RateLimited` / `NetworkError` instead of collapsing every failure
/// to the misleading `FormulaNotFound`.
fn mapTapResolveError(e: tap_mod.TapError) InstallError {
    return switch (e) {
        error.RateLimited => InstallError.RateLimited,
        error.NetworkError,
        // A too-long token can't reach the network either; same exit path.
        error.AuthTokenTooLong,
        error.OfflineRequired,
        => InstallError.NetworkError,
        error.NotFound,
        error.MalformedJson,
        error.InvalidSha,
        error.ResolveFailed,
        => InstallError.FormulaNotFound,
        error.OutOfMemory => InstallError.RecordFailed,
    };
}

/// Persist before print: any failure surfaces as `RecordFailed` so
/// the caller cannot print "installed" without a committed row. The
/// err wording is a public contract for `scripts/regressions/*.sh`.
fn finalizeTapCaskInstall(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    cask: *const cask_mod.Cask,
    app_path: ?[]const u8,
    tap_label: []const u8,
    tap_registration: ?TapRegistration,
    sink: OutputSink,
) InstallError!void {
    cask_mod.recordInstall(db, cask, app_path, tap_label) catch {
        sink.err("failed to record installed cask {s}", .{cask.token});
        return InstallError.RecordFailed;
    };
    // Tap row + etag are advisory; the cask row is the install
    // source of truth and tap_mod state self-heals on next sync.
    // (owner, repo) routes through `effectiveOwnerRepo` so the
    // persisted pair matches the one fetched against.
    if (tap_registration) |t| {
        if (tap_mod.effectiveOwnerRepo(allocator, db, tap_label, "github.com")) |pair| {
            defer pair.deinit(allocator);
            tap_mod.add(db, tap_label, pair.owner, pair.repo, t.commit_sha) catch {};
            if (t.head_etag) |et| tap_mod.updateHead(db, tap_label, t.commit_sha, et) catch {};
        } else |_| {}
    }
}

test "fromUrl leaves a bare release binary unclassified" {
    // The classifier stays a positive archive-suffix match; the
    // raw-binary fallback is the call site's decision, taken only
    // after the staged bytes have been sniffed.
    try std.testing.expectEqual(@as(?TapArchiveKind, null), TapArchiveKind.fromUrl(
        "https://example.invalid/releases/download/v1.0/tool-darwin-arm64",
    ));
    try std.testing.expectEqual(@as(?TapArchiveKind, null), TapArchiveKind.fromUrl("https://example.invalid/tool"));
    try std.testing.expectEqual(@as(?TapArchiveKind, null), TapArchiveKind.fromUrl("https://example.invalid/tool.bin"));
}

test "fromUrl still classifies every extractable suffix" {
    try std.testing.expectEqual(TapArchiveKind.tar_gz, TapArchiveKind.fromUrl("https://e.invalid/a.tar.gz").?);
    try std.testing.expectEqual(TapArchiveKind.tar_gz, TapArchiveKind.fromUrl("https://e.invalid/a.tgz").?);
    try std.testing.expectEqual(TapArchiveKind.tar_xz, TapArchiveKind.fromUrl("https://e.invalid/a.tar.xz").?);
    try std.testing.expectEqual(TapArchiveKind.zip, TapArchiveKind.fromUrl("https://e.invalid/a.zip").?);
}

test "raw_binary stages under a distinct, stable cache suffix" {
    // The suffix is the cache key's tail, so it must not collide with an
    // archive kind and must not drift.
    try std.testing.expectEqualStrings(".bin", TapArchiveKind.raw_binary.extension());
    for ([_]TapArchiveKind{ .tar_gz, .tar_xz, .zip }) |kind| {
        try std.testing.expect(!std.mem.eql(u8, ".bin", kind.extension()));
    }
}

test "bytesToHex agrees with the retired nibble table for every byte value" {
    // Pins the tap-archive digest encode as byte-identical to the hand-rolled
    // table it replaced: this hex is compared against the tap manifest SHA, so
    // any drift silently breaks cold-cache tap installs.
    for (0..256) |v| {
        const digest: [32]u8 = @splat(@intCast(v));

        var expected: [64]u8 = undefined;
        const hex_chars = "0123456789abcdef";
        for (digest, 0..) |b, i| {
            expected[i * 2] = hex_chars[b >> 4];
            expected[i * 2 + 1] = hex_chars[b & 0x0f];
        }

        try std.testing.expectEqualStrings(&expected, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "tap-archive digest encodes to 64 lowercase hex characters" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("malt", &digest, .{});
    const hex_buf = std.fmt.bytesToHex(digest, .lower);

    try std.testing.expectEqual(@as(usize, 64), hex_buf.len);
    for (hex_buf) |c| {
        try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}

test "digest encode feeds eqlHex256 against a known published hex string" {
    // Exercises the full chain the cold-cache download runs: hash the body,
    // encode, compare against the manifest SHA. Vector is SHA256("abc").
    const known = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &digest, .{});
    const hex_buf = std.fmt.bytesToHex(digest, .lower);

    try std.testing.expectEqualStrings(known, &hex_buf);
    try std.testing.expect(hash.eqlHex256(hex_buf, known));
}

test "formatTapDownloadName encodes pid + extension into tmp/ path" {
    var buf: [128]u8 = undefined;
    const got = try formatTapDownloadName(&buf, "/opt/h", ".tar.gz", 4242);
    try std.testing.expectEqualStrings("/opt/h/tmp/tap_download.4242.tar.gz", got);
}

test "formatTapDownloadName distinct pids produce distinct paths" {
    // Two concurrent `mt install <user>/<tap>/<formula>` invocations
    // must not race on a shared filename — the returned path carries
    // the live process id so each install streams into its own archive.
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    const path_a = try formatTapDownloadName(&a, "/opt/h", ".zip", 1);
    const path_b = try formatTapDownloadName(&b, "/opt/h", ".zip", 2);
    try std.testing.expect(!std.mem.eql(u8, path_a, path_b));
}

test "createStagingFile replaces a link planted under the staging name and a leftover of an earlier run" {
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_stagelink_{d}", .{std.c.getpid()});
    defer a.free(root);
    std.Io.Dir.cwd().deleteTree(test_io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(test_io, root) catch {};
    try std.Io.Dir.cwd().createDirPath(test_io, root);
    const victim = try a.print("{s}/victim", .{root});
    defer a.free(victim);
    try std.Io.Dir.cwd().writeFile(test_io, .{ .sub_path = victim, .data = "keep" });
    const staging = try a.print("{s}/tap_download.1.tar.gz", .{root});
    defer a.free(staging);

    try std.Io.Dir.symLinkAbsolute(test_io, victim, staging, .{});
    {
        const f = try createStagingFile(test_io, staging);
        defer f.close(test_io);
        try f.writeStreamingAll(test_io, "new");
    }
    const kept = try std.Io.Dir.cwd().readFileAlloc(test_io, victim, a, .limited(16));
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);

    // A leftover file of the same name does not fail the install.
    const f2 = try createStagingFile(test_io, staging);
    f2.close(test_io);
}

test "formatTapDownloadName surfaces NoSpaceLeft instead of truncating" {
    var buf: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, formatTapDownloadName(&buf, "/opt/h", ".tar.gz", 4242));
}

test "mapTapResolveError surfaces rate limit and network failure as their own tags" {
    // Bug repro: pre-fix every resolve error collapsed to FormulaNotFound,
    // so "Failed to install X: FormulaNotFound" told the user the wrong
    // story when the real cause was a 60/hr rate-limit or a flaky DNS.
    try std.testing.expectEqual(InstallError.RateLimited, mapTapResolveError(error.RateLimited));
    try std.testing.expectEqual(InstallError.NetworkError, mapTapResolveError(error.NetworkError));
    // A too-long token shares the network exit path, not FormulaNotFound.
    try std.testing.expectEqual(InstallError.NetworkError, mapTapResolveError(error.AuthTokenTooLong));
    // Offline is a "can't reach the forge" outcome, not a missing formula.
    try std.testing.expectEqual(InstallError.NetworkError, mapTapResolveError(error.OfflineRequired));
}

test "mapTapResolveError keeps non-classified causes on FormulaNotFound" {
    try std.testing.expectEqual(InstallError.FormulaNotFound, mapTapResolveError(error.NotFound));
    try std.testing.expectEqual(InstallError.FormulaNotFound, mapTapResolveError(error.MalformedJson));
    try std.testing.expectEqual(InstallError.FormulaNotFound, mapTapResolveError(error.InvalidSha));
    try std.testing.expectEqual(InstallError.FormulaNotFound, mapTapResolveError(error.ResolveFailed));
}

test "mapTapResolveError handles every TapError tag" {
    // Comptime sweep: a future TapError addition without a switch arm
    // fails to compile here, surfacing the gap loudly.
    inline for (@typeInfo(tap_mod.TapError).error_set.error_names.?) |err| {
        const tag = @field(tap_mod.TapError, err);
        const mapped = mapTapResolveError(tag);
        try std.testing.expect(mapped == InstallError.RateLimited or
            mapped == InstallError.NetworkError or
            mapped == InstallError.FormulaNotFound or
            mapped == InstallError.RecordFailed);
    }
}

test "tap presence probes require the owning tap to match" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec(
        \\CREATE TABLE kegs (name TEXT, tap TEXT);
        \\CREATE TABLE casks (token TEXT, tap TEXT);
        \\INSERT INTO kegs VALUES ('jq', 'homebrew/core'), ('prowl', 'caarlos0/tap');
        \\INSERT INTO casks VALUES ('deckclip', 'yuzeguitarist/deck');
    );

    try std.testing.expect(tapKegRecorded(&db, "prowl", "caarlos0/tap"));
    try std.testing.expect(tapCaskRecorded(&db, "deckclip", "yuzeguitarist/deck"));

    // Same leaf name, different owner: claiming this one would install the
    // wrong package under the right name.
    try std.testing.expect(!tapKegRecorded(&db, "jq", "caarlos0/tap"));
    try std.testing.expect(!tapCaskRecorded(&db, "deckclip", "someone/else"));

    // The two tables are not interchangeable.
    try std.testing.expect(!tapKegRecorded(&db, "deckclip", "yuzeguitarist/deck"));
    try std.testing.expect(!tapCaskRecorded(&db, "prowl", "caarlos0/tap"));
}

test "finalizeTapCaskInstall persists the cask row on the happy path" {
    // Guards against "always RecordFailed" or a recordInstall arg-swap
    // regression that the failure-mode test alone would not catch.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec(
        \\CREATE TABLE casks (
        \\    id INTEGER PRIMARY KEY,
        \\    token TEXT NOT NULL UNIQUE,
        \\    name TEXT NOT NULL,
        \\    version TEXT NOT NULL,
        \\    url TEXT NOT NULL,
        \\    sha256 TEXT,
        \\    app_path TEXT,
        \\    auto_updates INTEGER NOT NULL DEFAULT 0,
        \\    pinned INTEGER NOT NULL DEFAULT 0,
        \\    tap TEXT,
        \\    flight_steps TEXT
        \\);
    );

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(std.testing.allocator);
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, .{
        .name = "deckclip",
        .full_name = "yuzeguitarist/deck/deckclip",
        .tap_label = "yuzeguitarist/deck",
        .version = "1.4.5",
        .url = "https://example.com/Deck.dmg",
        .sha256 = "deadbeefcafe",
        .app_name = "Deck.app",
    });

    var cask = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer cask.deinit();

    try finalizeTapCaskInstall(std.testing.allocator, &db, &cask, "/tmp/Deck.app", "yuzeguitarist/deck", null, sink_mod.terminal);

    var stmt = try db.prepare("SELECT version, tap FROM casks WHERE token = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, "deckclip");
    try std.testing.expect(try stmt.step());
    try std.testing.expectEqualStrings("1.4.5", std.mem.sliceTo(stmt.columnText(0) orelse "", 0));
    try std.testing.expectEqualStrings("yuzeguitarist/deck", std.mem.sliceTo(stmt.columnText(1) orelse "", 0));
}

test "finalizeTapCaskInstall stamps the owning tap when tap_registration is set" {
    // tap row + etag must persist so subsequent `mt upgrade` pre-routes
    // via `casks.tap` instead of probing every registered tap.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec(
        \\CREATE TABLE casks (
        \\    id INTEGER PRIMARY KEY,
        \\    token TEXT NOT NULL UNIQUE,
        \\    name TEXT NOT NULL,
        \\    version TEXT NOT NULL,
        \\    url TEXT NOT NULL,
        \\    sha256 TEXT,
        \\    app_path TEXT,
        \\    auto_updates INTEGER NOT NULL DEFAULT 0,
        \\    pinned INTEGER NOT NULL DEFAULT 0,
        \\    tap TEXT,
        \\    flight_steps TEXT
        \\);
    );
    try db.exec(
        \\CREATE TABLE taps (
        \\    name TEXT PRIMARY KEY,
        \\    url TEXT NOT NULL,
        \\    commit_sha TEXT,
        \\    head_etag TEXT,
        \\    github_owner TEXT NOT NULL DEFAULT '',
        \\    github_repo TEXT NOT NULL DEFAULT '',
        \\    host TEXT NOT NULL DEFAULT 'github.com',
        \\    forge TEXT
        \\);
    );

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(std.testing.allocator);
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, .{
        .name = "deckclip",
        .full_name = "yuzeguitarist/deck/deckclip",
        .tap_label = "yuzeguitarist/deck",
        .version = "1.4.5",
        .url = "https://example.com/Deck.dmg",
        .sha256 = "deadbeefcafe",
        .app_name = "Deck.app",
    });

    var cask = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer cask.deinit();

    // updateHead validates SHA shape; a short SHA silently skips etag.
    const sha = "0123456789abcdef0123456789abcdef01234567";
    try finalizeTapCaskInstall(std.testing.allocator, &db, &cask, "/tmp/Deck.app", "yuzeguitarist/deck", .{
        .url = "https://github.com/yuzeguitarist/homebrew-deck",
        .commit_sha = sha,
        .head_etag = "\"etag-abc\"",
    }, sink_mod.terminal);

    var stmt = try db.prepare("SELECT commit_sha, head_etag FROM taps WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, "yuzeguitarist/deck");
    try std.testing.expect(try stmt.step());
    try std.testing.expectEqualStrings(sha, std.mem.sliceTo(stmt.columnText(0) orelse "", 0));
    try std.testing.expectEqualStrings("\"etag-abc\"", std.mem.sliceTo(stmt.columnText(1) orelse "", 0));
}

test "buildSyntheticCaskJson emits both the app and the binary a tap cask declares" {
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(std.testing.allocator);
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, .{
        .name = "zed",
        .full_name = "zed-industries/zed/zed",
        .tap_label = "zed-industries/zed",
        .version = "0.1.0",
        .url = "https://example.com/Zed.dmg",
        .sha256 = "deadbeefcafe",
        .app_name = "Zed.app",
        .binary_name = "#{appdir}/Zed.app/Contents/MacOS/cli",
        .binary_target = "zed",
    });

    // The API shape is what the installer understands: `$APPDIR/...` for a
    // source inside the bundle, the target as a prefix bin path.
    var cask = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer cask.deinit();
    try std.testing.expectEqualStrings("Zed.app", cask_mod.parseAppName(cask.parsed.value.object).?);
    const entries = (try cask_mod.collectBinaryArtifacts(std.testing.allocator, cask.parsed.value.object)).?;
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("$APPDIR/Zed.app/Contents/MacOS/cli", entries[0].source);
    try std.testing.expectEqualStrings("zed", entries[0].target.?);
}

test "buildSyntheticCaskJson hands the cask verifier its opt-out only from the tag" {
    const base: ResolvedRubyFormula = .{ .name = "foo", .full_name = "u/t/foo", .tap_label = "u/t", .version = "1.0", .url = "https://example.com/Foo.dmg", .sha256 = "", .app_name = "Foo.app" };
    var opted = base;
    opted.checksum_opted_out = true;

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(std.testing.allocator);
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, opted);
    var cask = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer cask.deinit();
    try std.testing.expectEqual(client_mod.Integrity.transport_only, cask_mod.artifactIntegrity(cask.sha256));

    // Without the tag the empty digest stays a digest, never the opt-out.
    json_buf.clearRetainingCapacity();
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, base);
    var plain = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer plain.deinit();
    try std.testing.expectEqualStrings("", plain.sha256.?);
}

test "a tap binary source carries the same interpolations as the url" {
    // The GoReleaser layout: the helper sits in a versioned, per-arch dir.
    const rb =
        \\cask "foo" do
        \\  version "1.2.3"
        \\  app "Foo.app"
        \\  binary "#{staged_path}/foo-#{version}-#{arch}/foo"
        \\end
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("foo-1.2.3-arm64/foo", resolvedCaskBinary(&buf, rb, "1.2.3", "arm64").?);
    try std.testing.expect(resolvedCaskBinary(&buf, "cask \"x\" do\nend", "1", "arm64") == null);
}

test "a tap binary source keeps #{appdir} for the synthetic JSON while expanding #{version}" {
    // `#{appdir}/` is rewritten later by buildSyntheticCaskJson, so the
    // expander must pass it through and still expand the fields it knows.
    const rb =
        \\cask "foo" do
        \\  version "1.2.3"
        \\  app "Foo.app"
        \\  binary "#{appdir}/Foo.app/Contents/MacOS/foo-#{version}"
        \\end
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "#{appdir}/Foo.app/Contents/MacOS/foo-1.2.3",
        resolvedCaskBinary(&buf, rb, "1.2.3", "arm64").?,
    );
}

test "buildSyntheticCaskJson keeps a binary-only tap cask and an unusable target as before" {
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(std.testing.allocator);
    // A target that is not one bin entry is dropped rather than refused, so
    // a tap cask that installed before keeps installing.
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, .{
        .name = "longbridge-terminal",
        .full_name = "longbridge/tap/longbridge-terminal",
        .tap_label = "longbridge/tap",
        .version = "1.0",
        .url = "https://example.com/lb.tar.gz",
        .sha256 = "deadbeefcafe",
        .binary_name = "longbridge",
        .binary_target = "/usr/local/bin/lb",
    });
    var cask = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer cask.deinit();
    try std.testing.expect(cask_mod.parseAppName(cask.parsed.value.object) == null);
    const entries = (try cask_mod.collectBinaryArtifacts(std.testing.allocator, cask.parsed.value.object)).?;
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqualStrings("longbridge", entries[0].source);
    try std.testing.expect(entries[0].target == null);
}

test "finalizeTapCaskInstall fails loud when the cask DB row cannot persist" {
    // Reproduces the partial-success bug: persist failure must NOT
    // collapse to "installed" stdout + exit 0.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    // No schema → recordInstall fails at prepare (no casks table).

    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(std.testing.allocator);
    try buildSyntheticCaskJson(std.testing.allocator, &json_buf, .{
        .name = "deckclip",
        .full_name = "yuzeguitarist/deck/deckclip",
        .tap_label = "yuzeguitarist/deck",
        .version = "1.4.5",
        .url = "https://example.com/Deck.dmg",
        .sha256 = "deadbeefcafe",
        .app_name = "Deck.app",
    });

    var cask = try cask_mod.parseCask(std.testing.allocator, json_buf.items);
    defer cask.deinit();

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &captured);
    defer output.endStderrCapture();

    // Mirror the materializeTapCask call site shape. The terminal sink
    // forwards to `ui/output`, so the captured stderr below still sees
    // finalize's error line — proving the diagnostic survives the sink.
    var finalize_err: ?InstallError = null;
    finalizeTapCaskInstall(std.testing.allocator, &db, &cask, null, "yuzeguitarist/deck", null, sink_mod.terminal) catch |e| {
        finalize_err = e;
    };
    if (finalize_err == null) {
        output.success("{s} {s} installed", .{ cask.token, cask.version });
        return error.TestExpectedRecordFailed;
    }
    try std.testing.expectEqual(InstallError.RecordFailed, finalize_err.?);

    // Substring is the public contract for the regression skip-classifier.
    try std.testing.expect(std.mem.find(u8, captured.items, "failed to record installed cask") != null);
    // Success line must never fire on a failed persist.
    try std.testing.expect(std.mem.find(u8, captured.items, "deckclip 1.4.5 installed") == null);
}

const test_io = std.Options.debug_io;

var hoist_seq: std.atomic.Value(u32) = .init(0);

/// Stands in for std.testing.tmpDir, which builds under .zig-cache - a tree the
/// build system rewrites underneath concurrent test runs.
fn hoistScratch(comptime tag: []const u8, allocator: std.mem.Allocator) ![:0]const u8 {
    const raw = try allocator.printSentinel(
        "/tmp/malt_hoist_" ++ tag ++ "_{d}_{d}",
        .{ std.c.getpid(), hoist_seq.fetchAdd(1, .monotonic) },
        0,
    );
    std.Io.Dir.cwd().deleteTree(test_io, raw) catch {};
    try std.Io.Dir.cwd().createDirPath(test_io, raw);
    return raw;
}

test "promoteBinary keeps a read-only executable the archive ships nested" {
    // zip and system tar keep mode 0555; the copy must still install.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("ro_nested", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/bin", .{keg}));
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/sub", .{keg}));
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&buf, "{s}/sub/mdd", .{keg}), .{
        .permissions = std.Io.File.Permissions.fromMode(0o555),
    })).close(test_io);

    var dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{ .iterate = true });
    defer dir.close(test_io);
    try std.testing.expect(promoteBinary(test_io, std.testing.allocator, dir, "mdd", null));
    try dir.access(test_io, "bin/mdd", .{ .execute = true });
}

test "promoteBinary does not delete a read-only binary the archive ships in bin" {
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("ro_inbin", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/bin", .{keg}));
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&buf, "{s}/bin/mdd", .{keg}), .{
        .permissions = std.Io.File.Permissions.fromMode(0o555),
    })).close(test_io);

    var dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{ .iterate = true });
    defer dir.close(test_io);
    try std.testing.expect(promoteBinary(test_io, std.testing.allocator, dir, "mdd", null));
    try dir.access(test_io, "bin/mdd", .{ .execute = true });
}

test "hoistSingleWrapperDir flattens a prebuilt archive nested under one dir" {
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("flatten", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var bin_buf: [512]u8 = undefined;
    const nested_bin = try std.mem.print(&bin_buf, "{s}/mongodb-macos-aarch64--8.3.7/bin", .{keg});
    try std.Io.Dir.cwd().createDirPath(test_io, nested_bin);
    var exe_buf: [512]u8 = undefined;
    const nested_exe = try std.mem.print(&exe_buf, "{s}/mongod", .{nested_bin});
    (try std.Io.Dir.createFileAbsolute(test_io, nested_exe, .{})).close(test_io);

    try std.testing.expect(!kegHasLinkableContent(test_io, keg));
    _ = hoistSingleWrapperDir(test_io, keg);
    try std.testing.expect(kegHasLinkableContent(test_io, keg));
}

test "hoistSingleWrapperDir flattens past malt's markers and a pre-created empty bin" {
    // The real extracted shape: metadata dotfiles and an empty `bin` sit
    // beside the wrapper, so a plain single-entry test would never fire.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("markers", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/bin", .{keg}));
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&buf, "{s}/.malt-reloc-version", .{keg}), .{})).close(test_io);
    const nested = try std.mem.print(&buf, "{s}/mongodb-macos-aarch64--8.3.7/bin", .{keg});
    try std.Io.Dir.cwd().createDirPath(test_io, nested);
    var exe_buf: [512]u8 = undefined;
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&exe_buf, "{s}/mongod", .{nested}), .{})).close(test_io);

    try std.testing.expect(!kegHasLinkableContent(test_io, keg));
    _ = hoistSingleWrapperDir(test_io, keg);
    try std.testing.expect(kegHasLinkableContent(test_io, keg));
}

test "hoistSingleWrapperDir drops a marker the archive shipped inside the wrapper" {
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("shipped_marker", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    const nested_bin = try std.mem.print(&buf, "{s}/tool-1.0/bin", .{keg});
    try std.Io.Dir.cwd().createDirPath(test_io, nested_bin);
    var exe_buf: [512]u8 = undefined;
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&exe_buf, "{s}/tool", .{nested_bin}), .{})).close(test_io);
    for (cellar_mod.keg_markers) |name| {
        var m_buf: [512]u8 = undefined;
        (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&m_buf, "{s}/tool-1.0/{s}", .{ keg, name }), .{})).close(test_io);
    }

    try std.testing.expect(hoistSingleWrapperDir(test_io, keg));
    try std.testing.expect(kegHasLinkableContent(test_io, keg));
    for (cellar_mod.keg_markers) |name| {
        var m_buf: [512]u8 = undefined;
        const marker = try std.mem.print(&m_buf, "{s}/{s}", .{ keg, name });
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(test_io, marker, .{}));
    }
}

test "hoistSingleWrapperDir never moves a marker out of the wrapper" {
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("marker_root_dir", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    // The strip could not delete a directory of the marker's name, so it is
    // still at the root and `pathExists` would let the rename through.
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/.malt-unrelocated", .{keg}));
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-1.0/bin", .{keg}));
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&buf, "{s}/tool-1.0/bin/tool", .{keg}), .{})).close(test_io);
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&buf, "{s}/tool-1.0/.malt-unrelocated", .{keg}), .{})).close(test_io);

    try std.testing.expect(hoistSingleWrapperDir(test_io, keg));
    const st = try std.Io.Dir.cwd().statFile(test_io, try std.mem.print(&buf, "{s}/.malt-unrelocated", .{keg}), .{ .follow_symlinks = false });
    try std.testing.expect(st.kind != .file);
}

test "hoistSingleWrapperDir keeps malt's own stamp over one in the wrapper" {
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("marker_own_stamp", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{});
    defer keg_dir.close(test_io);
    try keg_dir.writeFile(test_io, .{ .sub_path = ".malt-reloc-version", .data = "7" });
    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-1.0/bin", .{keg}));
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/bin/tool", .data = "x" });
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/.malt-reloc-version", .data = "attacker" });

    try std.testing.expect(hoistSingleWrapperDir(test_io, keg));
    var read_buf: [32]u8 = undefined;
    var f = try std.Io.Dir.openFileAbsolute(test_io, try std.mem.print(&buf, "{s}/.malt-reloc-version", .{keg}), .{});
    defer f.close(test_io);
    const n = try f.readPositional(test_io, &.{&read_buf}, 0);
    try std.testing.expectEqualStrings("7", read_buf[0..n]);
}

test "hoistSingleWrapperDir drops a marker whose case differs" {
    // APFS folds case, so this name would land on the marker malt reads.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("marker_case", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{});
    defer keg_dir.close(test_io);
    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-1.0/bin", .{keg}));
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/bin/tool", .data = "x" });
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/.MALT-UNRELOCATED", .data = "3\n" });

    try std.testing.expect(hoistSingleWrapperDir(test_io, keg));
    try std.testing.expectError(error.FileNotFound, keg_dir.access(test_io, ".MALT-UNRELOCATED", .{}));
}

test "hoistSingleWrapperDir names the marker it cannot remove" {
    // Root ignores mode bits, so the delete would succeed.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("marker_stuck", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    const wrapper = try std.mem.print(&buf, "{s}/tool-1.0", .{keg});
    try std.Io.Dir.cwd().createDirPath(test_io, wrapper);
    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{});
    defer keg_dir.close(test_io);
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/.malt-unrelocated", .data = "3\n" });
    // A read-only wrapper refuses the delete of the marker inside it.
    var wrapper_dir = try std.Io.Dir.openDirAbsolute(test_io, wrapper, .{});
    defer wrapper_dir.close(test_io);
    const handle: std.Io.File = .{ .handle = wrapper_dir.handle, .flags = .{ .nonblocking = false } };
    handle.setPermissions(test_io, std.Io.File.Permissions.fromMode(0o555)) catch return error.SkipZigTest;
    defer handle.setPermissions(test_io, std.Io.File.Permissions.fromMode(0o755)) catch {};

    var stuck: ?[]const u8 = null;
    try std.testing.expect(!hoistWrapperReporting(test_io, keg, &stuck));
    try std.testing.expectEqualStrings(".malt-unrelocated", stuck.?);
}

test "hoistSingleWrapperDir refuses a name that only Unicode case folding ties to the stamp" {
    // APFS folds more than ASCII case: U+017F resolves to `s`. `kegMarkerFor`
    // does not know that, so the root collision check is what holds.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("marker_unicode_fold", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{});
    defer keg_dir.close(test_io);
    try keg_dir.writeFile(test_io, .{ .sub_path = ".malt-reloc-version", .data = "7" });
    // A case-sensitive volume does not tie the two names, so there is no fold to pin.
    keg_dir.access(test_io, ".malt-reloc-ver\u{17F}ion", .{}) catch return error.SkipZigTest;
    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-1.0/bin", .{keg}));
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/bin/tool", .data = "x" });
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/.malt-reloc-ver\u{17F}ion", .data = "attacker" });

    try std.testing.expect(!hoistSingleWrapperDir(test_io, keg));
    var read_buf: [32]u8 = undefined;
    var f = try keg_dir.openFile(test_io, ".malt-reloc-version", .{});
    defer f.close(test_io);
    const n = try f.readPositional(test_io, &.{&read_buf}, 0);
    try std.testing.expectEqualStrings("7", read_buf[0..n]);
}

test "hoistSingleWrapperDir leaves a keg whose payload is already at the root" {
    // Rearranging a working layout is the one thing this must never do.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("rooted", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/bin", .{keg}));
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/share", .{keg}));

    _ = hoistSingleWrapperDir(test_io, keg);
    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{ .iterate = true });
    defer keg_dir.close(test_io);
    var n: usize = 0;
    var it = keg_dir.iterate();
    while (try it.next(test_io)) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 2), n);
}

test "hoistSingleWrapperDir leaves a source tree that flattens to nothing linkable" {
    // A real source archive also nests under one dir; hoisting it is harmless
    // but must not manufacture linkable content the caller would accept.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("source", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-1.0/src", .{keg}));

    _ = hoistSingleWrapperDir(test_io, keg);
    try std.testing.expect(!kegHasLinkableContent(test_io, keg));
}

test "hoistSingleWrapperDir leaves a keg holding two payload directories" {
    // Two candidates means no single wrapper; guessing one would strand the
    // other's files where nothing links them.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("two", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-a-1.0/bin", .{keg}));
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-b-1.0/bin", .{keg}));

    var name_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    try std.testing.expect(singlePayloadDir(test_io, keg, &name_buf) == null);
}

test "singlePayloadDir refuses a keg with a stray file beside the wrapper" {
    // A loose file at the root is not the single-wrapper layout, and hoisting
    // around it would leave the keg half-flattened.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("stray", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(test_io, try std.mem.print(&buf, "{s}/tool-1.0/bin", .{keg}));
    (try std.Io.Dir.createFileAbsolute(test_io, try std.mem.print(&buf, "{s}/README", .{keg}), .{})).close(test_io);

    var name_buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    try std.testing.expect(singlePayloadDir(test_io, keg, &name_buf) == null);
}

test "hoistSingleWrapperDir refuses to overwrite a file already at the keg root" {
    // A dotfile can already sit at the keg root when the hoist runs. An
    // archive entry of the same name must not be able to replace it.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("collide", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var buf: [512]u8 = undefined;
    const marker = try std.mem.print(&buf, "{s}/.hidden", .{keg});
    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{});
    defer keg_dir.close(test_io);
    try keg_dir.writeFile(test_io, .{ .sub_path = ".hidden", .data = "7" });

    var nest_buf: [512]u8 = undefined;
    const nested = try std.mem.print(&nest_buf, "{s}/tool-1.0", .{keg});
    try std.Io.Dir.cwd().createDirPath(test_io, nested);
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/.hidden", .data = "attacker" });

    try std.testing.expect(!hoistSingleWrapperDir(test_io, keg));

    // The original marker survived untouched.
    var read_buf: [32]u8 = undefined;
    var f = try std.Io.Dir.openFileAbsolute(test_io, marker, .{});
    defer f.close(test_io);
    const n = try f.readPositional(test_io, &.{&read_buf}, 0);
    try std.testing.expectEqualStrings("7", read_buf[0..n]);
}

test "hoistSingleWrapperDir will not replace a dangling dotfile symlink at the keg root" {
    // Dotfiles are the entries singlePayloadDir skips, so they are the ones
    // that can still be sitting at a rename destination. Both opens follow a
    // symlink, so a dangling one reads as absent and rename would replace it.
    const allocator = std.testing.allocator;
    const keg = try hoistScratch("dangling", allocator);
    defer allocator.free(keg);
    defer std.Io.Dir.cwd().deleteTree(test_io, keg) catch {};

    var keg_dir = try std.Io.Dir.openDirAbsolute(test_io, keg, .{});
    defer keg_dir.close(test_io);
    try keg_dir.symLink(test_io, "nowhere", ".hidden", .{});

    var buf: [512]u8 = undefined;
    const nested = try std.mem.print(&buf, "{s}/tool-1.0", .{keg});
    try std.Io.Dir.cwd().createDirPath(test_io, nested);
    try keg_dir.writeFile(test_io, .{ .sub_path = "tool-1.0/.hidden", .data = "attacker" });

    try std.testing.expect(!hoistSingleWrapperDir(test_io, keg));

    // The link is still a link, not the archive's file.
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var target_buf: [512]u8 = undefined;
    const link_path = try std.mem.print(&target_buf, "{s}/.hidden", .{keg});
    const n = try std.Io.Dir.readLinkAbsolute(test_io, link_path, &link_buf);
    try std.testing.expectEqualStrings("nowhere", link_buf[0..n]);
}

test "screenRubyIdentity refuses a name or version that escapes the Cellar" {
    // `isPathComponent` owns its own contract; this pins the wiring - both
    // fields screened, both refusals tagged the same.
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "..", "1.0"));
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "probe", "../../../escaped"));
}

test "screenRubyIdentity also screens a version derived from the URL" {
    // A formula with no `version` line still gets one, from a URL path
    // segment that only has to start with a digit - so the screen has to sit
    // at construction, not on the `version "..."` extractor.
    const body =
        \\class Probe < Formula
        \\  url "https://example.invalid/r/releases/download/1../../../escaped/probe.tar.gz"
        \\  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
        \\end
    ;
    const rb = parseRubyFormula(body).?;
    try std.testing.expectEqualStrings("1..", rb.version);
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "probe", rb.version));
}

test "screenRubyIdentity refuses a name or version holding a control byte" {
    // A line break splits every progress and `list` line; an ESC is scrubbed
    // on display, so the name shown could not be typed back to `uninstall`.
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "lx\nformula evil", "1.0"));
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "lx\rz", "1.0"));
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "probe", "1.0\x1bz"));
    try std.testing.expectError(InstallError.FormulaNotFound, screenRubyIdentity(sink_mod.silent, "probe", "1.0\xc2\x9b2J"));
}

test "screenRubyIdentity accepts the shapes real formula versions take" {
    // Refusing a legitimate version would be its own bug: the predicate is
    // charset-agnostic on purpose.
    try screenRubyIdentity(sink_mod.silent, "python@3.14", "3.14.0");
    try screenRubyIdentity(sink_mod.silent, "probe", "3.2.1+dfsg");
}

test "screenRawBinaryName refuses an unsafe binary name on a bare-asset url" {
    // The name is the sink path under `<keg>/bin/`; any hop or separator
    // writes the downloaded asset outside the keg.
    for ([_][]const u8{ "../../x", "a/b", "..", ".", "", "a\x00b" }) |bad| {
        const resolved: ResolvedRubyFormula = .{ .name = "tool", .full_name = "u/t/tool", .tap_label = "u/t", .version = "1.0", .url = "https://example.invalid/tool-darwin-arm64", .sha256 = "", .binary_name = bad };
        try std.testing.expectError(InstallError.FormulaNotFound, screenRawBinaryName(sink_mod.silent, resolved));
    }
}

test "screenRawBinaryName screens every url the install routes to the raw sink" {
    // A query string hides the archive suffix, so the install copies the
    // asset verbatim; the screen has to agree on what counts as raw.
    const resolved: ResolvedRubyFormula = .{ .name = "tool", .full_name = "u/t/tool", .tap_label = "u/t", .version = "1.0", .url = "https://example.invalid/tool.tar.gz?download=1", .sha256 = "", .binary_name = "../../x" };
    try std.testing.expectEqual(@as(?TapArchiveKind, null), TapArchiveKind.fromUrl(resolved.url));
    try std.testing.expectError(InstallError.FormulaNotFound, screenRawBinaryName(sink_mod.silent, resolved));
}

test "screenRawBinaryName leaves safe and archive binary names alone" {
    const base: ResolvedRubyFormula = .{ .name = "tool", .full_name = "u/t/tool", .tap_label = "u/t", .version = "1.0", .url = "https://example.invalid/tool-darwin-arm64", .sha256 = "" };
    var plain = base;
    plain.binary_name = "tool";
    try screenRawBinaryName(sink_mod.silent, plain);
    // No directive falls back to the already-screened `name`.
    try screenRawBinaryName(sink_mod.silent, base);
    // Archives legitimately nest the binary.
    var archive = base;
    archive.url = "https://example.invalid/foo.tar.gz";
    archive.binary_name = "foo-1.2.3-arm64/foo";
    try screenRawBinaryName(sink_mod.silent, archive);
}

test "screenBinInstallTarget refuses an unsafe rename on an archive url" {
    var resolved: ResolvedRubyFormula = .{ .name = "tool", .full_name = "u/t/tool", .tap_label = "u/t", .version = "1.0", .url = "https://example.invalid/tool.tar.gz", .sha256 = "" };
    for ([_][]const u8{ "bin.install \"a\" => \"../x\"", "bin.install \"a\" => \"d/x\"", "bin.install \"a\" => \"\"", "bin.install \"a\" => \".\"", "bin.install \"a\" => \"..\"", "bin.install \"a\" => \"x\ty\"" }) |src| {
        resolved.source = src;
        try std.testing.expectError(InstallError.FormulaNotFound, screenBinInstallTarget(sink_mod.silent, resolved));
    }
}

test "screenBinInstallTarget leaves safe, absent and raw-asset names alone" {
    var resolved: ResolvedRubyFormula = .{ .name = "tool", .full_name = "u/t/tool", .tap_label = "u/t", .version = "1.0", .url = "https://example.invalid/tool.tar.gz", .sha256 = "" };
    resolved.source = "bin.install \"a\" => \"b\"";
    try screenBinInstallTarget(sink_mod.silent, resolved);
    resolved.source = "bin.install \"a\"";
    try screenBinInstallTarget(sink_mod.silent, resolved);
    // A raw asset never reads `bin.install`, so its rename is not screened.
    resolved.url = "https://example.invalid/tool-darwin-arm64";
    resolved.source = "bin.install \"a\" => \"../x\"";
    try screenBinInstallTarget(sink_mod.silent, resolved);
}

test "ParsedService keeps a block malt cannot read apart from no block at all" {
    // Only "no block" may retire a previous registration; folding the
    // unreadable case into it would delete a service the formula declares.
    var buf: [rb_parse.max_service_args][]const u8 = undefined;
    const readable = ParsedService.parse(&buf,
        \\  service do
        \\    run [opt_bin/"x"]
        \\  end
    );
    try std.testing.expect(readable.block != null);
    try std.testing.expect(readable.declared);

    const no_run = ParsedService.parse(&buf,
        \\  service do
        \\    keep_alive true
        \\  end
    );
    try std.testing.expect(no_run.block == null);
    try std.testing.expect(no_run.declared);

    const none = ParsedService.parse(&buf, "class X < Formula\nend\n");
    try std.testing.expect(none.block == null);
    try std.testing.expect(!none.declared);

    // A shipped plist is declared with no block to read; the label names
    // the keg file `registerRuby` lifts once the keg exists, so the parse
    // site has nothing to warn about yet.
    const shipped = ParsedService.parse(&buf,
        \\  service do
        \\    name macos: "x"
        \\  end
    );
    try std.testing.expect(shipped.declared);
    try std.testing.expect(shipped.block == null);
    try std.testing.expectEqualStrings("x", shipped.shipped_label.?);
    try std.testing.expect(!shipped.unreadable());
    try std.testing.expectEqualStrings("unsupported service block", no_run.reason);

    // A label the scanner cannot resolve names no file: declared and
    // unreadable, with its own reason.
    const unresolved = ParsedService.parse(&buf,
        \\  service do
        \\    name macos: "#{plist_name}"
        \\  end
    );
    try std.testing.expect(unresolved.unreadable());
    try std.testing.expect(unresolved.shipped_label == null);
    try std.testing.expectEqualStrings("formula ships its own plist, but malt could not read its label", unresolved.reason);

    // A Linux-only `run` is no macOS service: not declared, so an upgrade
    // retires the previous registration instead of keeping it.
    const linux_only = ParsedService.parse(&buf,
        \\  service do
        \\    run linux: [opt_bin/"x"]
        \\  end
    );
    try std.testing.expect(!linux_only.declared);
    try std.testing.expect(!linux_only.unreadable());
}

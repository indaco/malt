//! malt — cask module
//! Cask JSON parsing and installation (DMG, PKG, ZIP, tar.gz).

const std = @import("std");
const builtin = @import("builtin");
const system_tools = @import("../system_tools.zig");

const sqlite = @import("../db/sqlite.zig");
const client_mod = @import("../net/client.zig");
const archive_mod = @import("../fs/archive.zig");
const clonefile = @import("../fs/clonefile.zig");
const atomic = @import("../fs/atomic.zig");
const path_component = @import("../fs/path_component.zig");
const tap_slug = @import("../tap_slug.zig");
const confined_source = @import("../fs/confined_source.zig");
const prefix_path = @import("../fs/prefix_path.zig");
const hash_mod = @import("hash.zig");
const sandbox = @import("dsl/sandbox.zig");
const child_mod = @import("child.zig");
const signals = @import("signals.zig");
const cask_font = @import("cask_font.zig");
const plist_mod = @import("services/plist.zig");
const caveats_mod = @import("caveats.zig");
const cask_variation = @import("../net/cask_variation.zig");
const steps_mod = @import("post_install_steps.zig");

pub const FlightLog = steps_mod.FallbackLog;

pub const CaskError = error{
    /// A declared preflight step failed, so the artefact was never placed.
    PreflightFailed,
    ParseFailed,
    DownloadFailed,
    InstallFailed,
    // Distinct from InstallFailed so callers can say *why*: the disk is full.
    NoSpace,
    // Distinct from InstallFailed so callers can say *why*: `<prefix>/bin`
    // already holds an entry this cask does not own, and taking it over
    // would silently shadow a formula's executable.
    LinkConflict,
    // Distinct from InstallFailed so callers can say *why*: a parent of the
    // app path is a link, so the app would not land in the app directory.
    AppThroughLink,
    // Distinct from InstallFailed so callers can say *why*: the archive holds
    // nothing this cask's stanzas let malt place.
    NothingToPlace,
    // A restored version is back in place and recorded, but a command-line
    // link it declares could not be created: the caller reports, not undoes.
    LinksIncomplete,
    UninstallFailed,
    // Distinct from UninstallFailed so callers can say *why*: the app is live.
    AppRunning,
    Sha256Mismatch,
    // Distinct from Sha256Mismatch: the manifest declared no digest at all.
    // Callers retry a mismatch as transient corruption; this one never
    // succeeds on a retry, so it must not wear the same name.
    Sha256Missing,
    // Also never succeeds on a retry: the manifest asked for a cleartext
    // origin for an artifact it declined to pin.
    InsecureOrigin,
    // This machine ran out of threads or descriptors; the origin was never
    // reached, so reporting it as a download failure sends the user to the
    // wrong place.
    DownloadLocalResourceExhausted,
    // Distinct from InstallFailed: the user pressed Ctrl-C, nothing broke.
    // Not `Interrupted`: std uses that name for EINTR.
    UserInterrupted,
    OutOfMemory,
};

/// `uninstall` lets the `removeRecord` SQLite failure bubble through so
/// the CLI caller can log `db.errMsg()` instead of swallowing it.
pub const UninstallError = CaskError || sqlite.SqliteError;

/// Parsed Homebrew cask. Every `[]const u8` borrows from `parsed`; valid
/// only until `deinit()`. Callers holding strings past that point must dupe.
pub const Cask = struct {
    /// Borrowed from `parsed`.
    token: []const u8,
    /// Borrowed from `parsed`.
    name: []const u8,
    /// Borrowed from `parsed`.
    version: []const u8,
    /// Borrowed from `parsed`.
    desc: []const u8,
    /// Borrowed from `parsed`.
    homepage: []const u8,
    /// Borrowed from `parsed`.
    url: []const u8,
    /// Borrowed from `parsed` when present.
    sha256: ?[]const u8,
    auto_updates: bool,
    git_subtree: ?GitSubtree = null,
    container_type: ArtifactType = .unknown,
    /// Borrowed from `parsed` when present.
    nested_container: ?[]const u8 = null,
    /// False when `depends_on.macos` rules out the running macOS.
    os_supported: bool = true,
    /// False when the pkg stanza holds choices installer cannot apply.
    /// Parse still succeeds so `info` can show the cask; install refuses it.
    pkg_choices_valid: bool = true,
    /// The `depends_on.macos` clause, borrowed from `parsed`, for the
    /// refusal message. Null only when the cask declares none, so it is
    /// always set when `os_supported` is false.
    os_requirement: ?cask_variation.Requirement = null,
    /// Declared `*_steps` per phase, borrowed from `parsed`; null when the
    /// cask ships none for that phase.
    flight_steps: FlightSteps = FlightSteps.initFill(null),
    /// Notes for the user after install. Borrowed from `parsed`; raw prose,
    /// so scrub it at output.
    caveats: ?[]const u8 = null,

    parsed: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *Cask) void {
        self.parsed.deinit();
    }

    pub fn artifactType(self: *const Cask) ArtifactType {
        if (self.git_subtree != null) return .tar_gz;
        return if (self.container_type != .unknown) self.container_type else artifactTypeFromUrl(self.url);
    }
};

/// The four points at which a cask may declare steps, in install order.
pub const FlightPhase = enum {
    preflight,
    postflight,
    uninstall_preflight,
    uninstall_postflight,

    /// The artifact key the phase ships under.
    pub fn key(self: FlightPhase) []const u8 {
        return switch (self) {
            inline else => |p| @tagName(p) ++ "_steps",
        };
    }
};

pub const FlightSteps = std.EnumArray(FlightPhase, ?[]const std.json.Value);

/// Collect each phase's `steps` from its artifact entry. The DSL emits one
/// entry per phase, so the first well-formed one wins.
fn parseFlightSteps(obj: std.json.ObjectMap) FlightSteps {
    var out = FlightSteps.initFill(null);
    for (std.enums.values(FlightPhase)) |phase| {
        const entries = firstArtifactArray(obj, phase.key()) orelse continue;
        for (entries.items) |entry| {
            const steps = switch (entry) {
                .object => |o| o.get("steps") orelse continue,
                else => continue,
            };
            if (steps == .array) {
                out.set(phase, steps.array.items);
                break;
            }
        }
    }
    return out;
}

/// Homebrew resolves artifact paths relative to url_specs.only_path.
/// A branch and a tree path are distinct from Git revision expressions.
const GitSubtree = struct {
    branch: []const u8,
    path: []const u8,
    /// Set only from history: a rollback takes the commit it installed.
    commit: ?[]const u8 = null,

    fn parse(obj: std.json.ObjectMap, url: []const u8) !?GitSubtree {
        if (!std.mem.endsWith(u8, url, ".git")) return null;
        const specs = obj.get("url_specs") orelse return null;
        if (specs != .object or !specs.object.contains("only_path")) return null;
        if (!std.mem.startsWith(u8, url, "https://") or path_component.hasControlByte(url) or
            specs.object.contains("revision") or specs.object.contains("tag")) return error.ParseFailed;
        const branch = getStr(specs.object, "branch") orelse return error.ParseFailed;
        const path = getStr(specs.object, "only_path") orelse return error.ParseFailed;
        if (!path_component.isRelativeSubpath(branch) or branch[0] == '-' or
            !path_component.isRelativeSubpath(path) or path_component.hasControlByte(path)) return error.ParseFailed;
        for (branch) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-._/", c) == null)
            return error.ParseFailed;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, ".")) return error.ParseFailed;
        return .{ .branch = branch, .path = path };
    }
};

/// A full object name as git writes it (SHA-1 or SHA-256). Anything else
/// would reach git's argv as a revision expression or an option.
fn isCommitId(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

/// The commit `refs/heads/<branch>` names in the bare repo at `dir`. A loose
/// ref wins over packed-refs, as in git; a depth-1 clone writes only the latter.
fn readBranchCommit(io: std.Io, allocator: std.mem.Allocator, dir: []const u8, branch: []const u8, out: *[64]u8) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const loose = try std.mem.print(&buf, "{s}/refs/heads/{s}", .{ dir, branch });
    if (std.Io.Dir.cwd().readFileAlloc(io, loose, allocator, .limited(256))) |bytes| {
        defer allocator.free(bytes);
        return copyCommit(std.mem.trimEnd(u8, bytes, "\n"), out);
    } else |err| if (err != error.FileNotFound) return err;
    const packed_path = try std.mem.print(&buf, "{s}/packed-refs", .{dir});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, packed_path, allocator, .limited(1024 * 1024));
    defer allocator.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const sp = std.mem.findScalar(u8, line, ' ') orelse continue;
        const name = line[sp + 1 ..];
        if (std.mem.startsWith(u8, name, "refs/heads/") and std.mem.eql(u8, name["refs/heads/".len..], branch))
            return copyCommit(line[0..sp], out);
    }
    return error.GitRefMissing;
}

fn copyCommit(id: []const u8, out: *[64]u8) ![]const u8 {
    if (!isCommitId(id)) return error.GitRefMalformed;
    @memcpy(out[0..id.len], id);
    return out[0..id.len];
}

/// Deepest `[]`/`{}` nesting a cask may carry; the root object is level 1.
pub const max_json_depth: usize = 64;

/// Parse cask JSON from Homebrew API, resolved for the running macOS.
pub fn parseCask(allocator: std.mem.Allocator, json_bytes: []const u8) !Cask {
    return parseCaskWithMajor(allocator, json_bytes, cask_variation.runningMacosMajor());
}

/// `parseCask` with the macOS product major injected, so tests never depend
/// on the host. Null (unreadable sysctl) keeps the top-level fields and
/// gates nothing, as brew does on an OS it does not know.
pub fn parseCaskWithMajor(allocator: std.mem.Allocator, json_bytes: []const u8, macos_major: ?u32) !Cask {
    // Before the parse: the parser and the sidecar writers both recurse, and
    // the writers abort past 256 levels, after the app is already placed.
    if (!jsonDepthWithin(json_bytes, max_json_depth)) return CaskError.ParseFailed;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{}) catch
        return CaskError.ParseFailed;
    errdefer parsed.deinit();

    // A non-object root is an inactive union field: reading a field off it
    // aborts the process instead of failing the command.
    const obj: *std.json.ObjectMap = switch (parsed.value) {
        .object => |*o| o,
        else => return CaskError.ParseFailed,
    };

    // Overlay before any screening so a variation is held to the same
    // path rules as the top-level fields it replaces.
    if (macos_major) |major| try overlayVariation(parsed.arena.allocator(), obj, major);

    const token = getStr(obj.*, "token") orelse return CaskError.ParseFailed;
    const url = getStr(obj.*, "url") orelse return CaskError.ParseFailed;
    const version = getStr(obj.*, "version") orelse "unknown";
    // `token` and `version` are interpolated verbatim into Caskroom,
    // cache, and mount paths, so a value that escapes its own path
    // component must be rejected here — the one ingestion choke point —
    // before any sink sees it. A compromised tap is the threat. They are also
    // a line-framed identity (progress, `list`, sidecars): no control bytes.
    if (!path_component.isPathComponent(token) or !path_component.isPathComponent(version)) return CaskError.ParseFailed;
    if (path_component.hasControlByte(token) or path_component.hasControlByte(version)) return CaskError.ParseFailed;
    // Caskroom/<token>/<version> is best-effort on install, so a longer
    // version would be recorded yet never read back.
    if (version.len > std.Io.Dir.max_name_bytes) return CaskError.ParseFailed;
    // Artifact strings are the *other* half of the tap-controlled path surface:
    // `app` lands in `<app_dir>/<name>` ahead of a `deleteTree`, and `binary`
    // resolves under the keg and symlinks into `<prefix>/bin`. Screen them at
    // the same choke point rather than at each sink.
    try validateArtifactPaths(obj.*);

    const container: ?std.json.ObjectMap = if (obj.get("container")) |v| switch (v) {
        .object => |o| o,
        else => null,
    } else null;
    const declared_nested = if (container) |c| getStr(c, "nested") else null;
    if (declared_nested) |path| if (!path_component.isRelativeSubpath(path) or path_component.hasControlByte(path))
        return CaskError.ParseFailed;
    // Only a nested tarball has an installer. Other payloads keep the plain
    // ZIP placement.
    const nested = if (declared_nested) |path| switch (artifactTypeFromUrl(path)) {
        .tar_gz, .tar_xz => path,
        else => null,
    } else null;

    // Read after the overlay so a variation's own clause is the one judged.
    const requirement = cask_variation.macosRequirement(obj.get("depends_on"));
    return .{
        .token = token,
        .name = getFirstName(obj.*) orelse token,
        .version = version,
        .desc = getStr(obj.*, "desc") orelse "",
        .homepage = getStr(obj.*, "homepage") orelse "",
        .url = url,
        .git_subtree = try GitSubtree.parse(obj.*, url),
        .sha256 = getStr(obj.*, "sha256"),
        .auto_updates = getBool(obj.*, "auto_updates") orelse false,
        .container_type = if (container) |c| if (getStr(c, "type")) |tag| artifactTypeFromTag(tag) else .unknown else .unknown,
        .nested_container = nested,
        .os_supported = cask_variation.osSupported(requirement, macos_major),
        .os_requirement = requirement,
        .pkg_choices_valid = if (pkgChoices(obj.*, null)) |_| true else |_| false,
        .flight_steps = parseFlightSteps(obj.*),
        .caveats = caveats_mod.blankToNull(getStr(obj.*, "caveats")),
        .parsed = parsed,
    };
}

/// True when `[]`/`{}` nest at most `limit` deep. A flat scan with a counter,
/// so hostile input costs no stack; brackets inside strings do not count.
fn jsonDepthWithin(bytes: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return false;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return true;
}

/// Replace the path placeholders in cask caveat text with real paths.
pub fn expandCaveats(allocator: std.mem.Allocator, text: []const u8, prefix: []const u8, app_dir: []const u8) std.mem.Allocator.Error![]u8 {
    return caveats_mod.expand(allocator, text, &.{
        .{ .token = "$HOMEBREW_PREFIX", .value = prefix },
        .{ .token = "$APPDIR", .value = app_dir },
    });
}

/// Fields a variation may replace. Copied into the top-level object one by
/// one — a variation only carries what differs — so every later reader,
/// including the artifact walkers, sees the resolved cask.
const variation_fields = [_][]const u8{ "url", "sha256", "version", "artifacts", "depends_on", "container" };

fn overlayVariation(arena: std.mem.Allocator, obj: *std.json.ObjectMap, major: u32) CaskError!void {
    var key_buf: [32]u8 = undefined;
    const key = cask_variation.variationKey(&key_buf, major) orelse return;
    const variation = cask_variation.variationObject(obj.get("variations"), key) orelse return;
    for (variation_fields) |field| {
        if (variation.get(field)) |val| obj.put(arena, field, val) catch return CaskError.OutOfMemory;
    }
}

/// Record cask installation in database.
/// The COALESCE subquery on `pinned` carries any existing user pin
/// across INSERT OR REPLACE so a force-upgrade doesn't silently clear
/// the hold; first-time installs default to 0. `tap` is NULL for casks
/// installed from the core Homebrew API and the tap label
/// (`user/repo`) for those installed from a third-party tap — read at
/// upgrade time so `mt upgrade <token>` can pre-route to the owning
/// tap without probing the rest of the registered list.
pub fn recordInstall(
    db: *sqlite.Database,
    cask: *const Cask,
    app_path: ?[]const u8,
    tap: ?[]const u8,
) (sqlite.SqliteError || error{OutOfMemory})!void {
    // No COALESCE on the steps: an upgrade whose new version dropped them
    // must not keep replaying the old ones. Rollback carries them over
    // explicitly instead.
    var stmt = try db.prepare(
        "INSERT OR REPLACE INTO casks (token, name, version, url, sha256, app_path, auto_updates, pinned, tap, flight_steps)" ++
            " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, COALESCE((SELECT pinned FROM casks WHERE token = ?1), 0), ?8, ?9);",
    );
    defer stmt.finalize();

    try stmt.bindText(1, cask.token);
    try stmt.bindText(2, cask.name);
    try stmt.bindText(3, cask.version);
    try stmt.bindText(4, cask.url);
    if (cask.sha256) |s| try stmt.bindText(5, s) else try stmt.bindNull(5);
    if (app_path) |p| try stmt.bindText(6, p) else try stmt.bindNull(6);
    try stmt.bindInt(7, if (cask.auto_updates) 1 else 0);
    if (tap) |t| try stmt.bindText(8, t) else try stmt.bindNull(8);
    // The parse arena owns the JSON so nothing outlives `cask.deinit`.
    // A row that lost its uninstall gates to an allocation miss must not exist.
    if (try flightStepsJson(cask.parsed.arena.allocator(), cask.flight_steps)) |j| try stmt.bindText(9, j) else try stmt.bindNull(9);
    _ = try stmt.step();
}

/// The declared phases as one JSON object keyed by artifact name, or null
/// when the cask declares none.
fn flightStepsJson(allocator: std.mem.Allocator, steps: FlightSteps) error{OutOfMemory}!?[]const u8 {
    var any = false;
    for (std.enums.values(FlightPhase)) |phase| any = any or steps.get(phase) != null;
    if (!any) return null;
    return try std.json.Stringify.valueAlloc(allocator, .{
        .preflight_steps = steps.get(.preflight),
        .postflight_steps = steps.get(.postflight),
        .uninstall_preflight_steps = steps.get(.uninstall_preflight),
        .uninstall_postflight_steps = steps.get(.uninstall_postflight),
    }, .{ .emit_null_optional_fields = false });
}

/// The flight steps a cask's row stored at install time.
pub const StoredFlight = struct {
    parsed: std.json.Parsed(std.json.Value),

    pub fn get(self: *const StoredFlight, phase: FlightPhase) ?[]const std.json.Value {
        const v = self.parsed.value.object.get(phase.key()) orelse return null;
        return if (v == .array) v.array.items else null;
    }

    pub fn deinit(self: *StoredFlight) void {
        self.parsed.deinit();
    }
};

pub const FlightReadError = LookupError || error{ParseFailed};

/// Null when the row is missing or stored no steps. A row that holds
/// something unreadable is an error, not "none": the uninstall phases exist
/// to gate a removal, so the caller must know the gate did not run.
pub fn readFlightSteps(db: *sqlite.Database, allocator: std.mem.Allocator, token: []const u8) FlightReadError!?StoredFlight {
    var stmt = try db.prepare("SELECT flight_steps FROM casks WHERE token = ?1 LIMIT 1;");
    defer stmt.finalize();
    try stmt.bindText(1, token);
    if (!try stmt.step()) return null;
    const raw = stmt.columnText(0) orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, std.mem.sliceTo(raw, 0), .{}) catch
        return error.ParseFailed;
    if (parsed.value != .object) {
        parsed.deinit();
        return error.ParseFailed;
    }
    return .{ .parsed = parsed };
}

/// Remove cask record from database.
pub fn removeRecord(db: *sqlite.Database, token: []const u8) sqlite.SqliteError!void {
    var stmt = try db.prepare("DELETE FROM casks WHERE token = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, token);
    _ = try stmt.step();
}

/// Append a row to the per-version cask history. Called from `install`
/// (and any other code path that materialises a cask version on disk)
/// so `mt rollback <cask> --list / --to` can retrieve the URL, SHA256,
/// artifact type, and cache path needed to reinstall later. INSERT OR
/// IGNORE keeps reinstalls of the same version idempotent.
pub fn recordCaskVersion(
    db: *sqlite.Database,
    token: []const u8,
    version: []const u8,
    url: []const u8,
    sha256: ?[]const u8,
    artifact_type: []const u8,
    cache_path: ?[]const u8,
) sqlite.SqliteError!void {
    var stmt = try db.prepare(
        \\INSERT OR IGNORE INTO cask_versions
        \\    (token, version, url, sha256, artifact_type, cache_path)
        \\VALUES (?1, ?2, ?3, ?4, ?5, ?6);
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    try stmt.bindText(3, url);
    if (sha256) |s| try stmt.bindText(4, s) else try stmt.bindNull(4);
    try stmt.bindText(5, artifact_type);
    if (cache_path) |p| try stmt.bindText(6, p) else try stmt.bindNull(6);
    _ = try stmt.step();
}

/// Set the nested archive on the history row of `(token, version)`.
/// A reinstall of the same version keeps its row, so this also clears it.
pub fn recordNestedContainer(db: *sqlite.Database, token: []const u8, version: []const u8, nested: ?[]const u8) sqlite.SqliteError!void {
    var stmt = try db.prepare("UPDATE cask_versions SET nested_container = ?3 WHERE token = ?1 AND version = ?2;");
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    if (nested) |n| try stmt.bindText(3, n) else try stmt.bindNull(3);
    _ = try stmt.step();
}

/// Snapshot of a single `cask_versions` row, owned by the caller.
/// Returned by `lookupCaskVersion`. Free via `deinit`.
pub const CaskVersion = struct {
    token: []u8,
    version: []u8,
    url: []u8,
    sha256: ?[]u8,
    artifact_type: []u8,
    cache_path: ?[]u8,
    nested_container: ?[]u8,

    pub fn deinit(self: *CaskVersion, allocator: std.mem.Allocator) void {
        allocator.free(self.token);
        allocator.free(self.version);
        allocator.free(self.url);
        if (self.sha256) |s| allocator.free(s);
        allocator.free(self.artifact_type);
        if (self.cache_path) |p| allocator.free(p);
        if (self.nested_container) |n| allocator.free(n);
    }
};

pub const LookupError = sqlite.SqliteError || std.mem.Allocator.Error;

/// Existing-cask metadata the rollback path must preserve across a
/// reinstall — `auto_updates` and the owning `tap`. Mirrors the keg
/// rollback's pin-preservation: a rolled-back cask must not silently
/// flip these fields back to "fresh install" defaults.
pub const ReinstallMeta = struct {
    auto_updates: bool,
    tap: ?[]u8,

    pub fn deinit(self: *ReinstallMeta, allocator: std.mem.Allocator) void {
        if (self.tap) |t| allocator.free(t);
    }
};

/// Read `auto_updates` and `tap` from the current `casks` row for
/// `token`. Returns defaults (`false`, `null`) when the row is absent
/// — the rollback caller refuses earlier if the cask isn't installed,
/// so the default branch only fires under truly anomalous DB state.
pub fn readReinstallMeta(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    token: []const u8,
) LookupError!ReinstallMeta {
    var stmt = try db.prepare("SELECT auto_updates, tap FROM casks WHERE token = ?1 LIMIT 1;");
    defer stmt.finalize();
    try stmt.bindText(1, token);
    if (!(try stmt.step())) return .{ .auto_updates = false, .tap = null };
    const au = stmt.columnBool(0);
    const tap_dup = try dupColumn(allocator, stmt.columnText(1));
    return .{ .auto_updates = au, .tap = tap_dup };
}

/// Look up the cask_versions row for `(token, version)`. Returns null
/// when no row matches — the caller decides whether that's a rollback
/// refusal or a re-download trigger.
pub fn lookupCaskVersion(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    token: []const u8,
    version: []const u8,
) LookupError!?CaskVersion {
    var stmt = try db.prepare(
        \\SELECT token, version, url, sha256, artifact_type, cache_path, nested_container
        \\FROM cask_versions WHERE token = ?1 AND version = ?2 LIMIT 1;
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    if (!(try stmt.step())) return null;

    // Stage every dup in a slot tracked by `cleanup`; the cleanup runs
    // on every error path so a mid-row OOM doesn't leak the earlier dups.
    var slots: [7]?[]u8 = @splat(null);
    errdefer for (slots) |s| if (s) |buf| allocator.free(buf);

    inline for (.{ 0, 1, 2, 3, 4, 5, 6 }) |idx| {
        slots[idx] = try dupColumn(allocator, stmt.columnText(idx));
    }

    // Required columns: token, version, url, artifact_type. NULL here
    // means the row is malformed; refuse cleanly so the caller can fall
    // back to "no rollback target".
    if (slots[0] == null or slots[1] == null or slots[2] == null or slots[4] == null) {
        for (slots) |sl| if (sl) |buf| allocator.free(buf);
        return null;
    }

    return .{
        .token = slots[0].?,
        .version = slots[1].?,
        .url = slots[2].?,
        .sha256 = slots[3],
        .artifact_type = slots[4].?,
        .cache_path = slots[5],
        .nested_container = slots[6],
    };
}

/// Duplicate a SQLite text column into an allocator-owned slice. NULL
/// columns map to `null`; rows whose schema is shorter than the index
/// also return `null` to keep the caller's error space tight.
fn dupColumn(allocator: std.mem.Allocator, raw: ?[*:0]const u8) std.mem.Allocator.Error!?[]u8 {
    const ptr = raw orelse return null;
    return try allocator.dupe(u8, std.mem.sliceTo(ptr, 0));
}

/// Render an `ArtifactType` enum tag for storage in `cask_versions.artifact_type`.
/// Symmetric with `artifactTypeFromTag` so writes and reads agree byte-for-byte.
pub fn artifactTypeTag(t: ArtifactType) []const u8 {
    return switch (t) {
        .dmg => "dmg",
        .zip => "zip",
        .pkg => "pkg",
        .tar_gz => "tar_gz",
        .tar_xz => "tar_xz",
        .unknown => "unknown",
    };
}

/// Delete the per-version cache file for one `(token, version)` pair.
/// Writes to the `<cache>/Cask/<token>-<version>.<ext>` naming and
/// stays surgical so `purge --old-versions` can drop a stale version
/// without touching the current one. Iterates every known extension because
/// `cask_versions.artifact_type` is nullable on rows backfilled
/// before v7. Returns true when every file that existed was removed
/// (or none existed); false when an existing file could not be
/// deleted — the caller uses that signal to gate the DB row delete
/// so a read-only mount doesn't orphan history.
/// `keep` spares one already-fetched artefact, so an upgrade's uninstall
/// cannot wipe the bytes it is about to install.
pub fn deletePerVersionCacheFile(io: std.Io, cache_dir: []const u8, token: []const u8, version: []const u8, keep: ?[]const u8) bool {
    for (cache_extensions ++ sidecar_extensions) |ext| {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buf, "{s}/Cask/{s}-{s}{s}", .{ cache_dir, token, version, ext }) catch continue;
        if (keep) |k| if (std.mem.eql(u8, path, k)) continue;
        std.Io.Dir.accessAbsolute(io, path, .{}) catch continue;
        std.Io.Dir.cwd().deleteFile(io, path) catch return false;
    }
    return true;
}

/// Delete the cached per-version artefacts this token owns, resolved from
/// its `cask_versions` history rather than a lexical `{token}-` prefix. A
/// bare prefix also matches sibling tokens (`git` is a prefix of `git-lfs`),
/// and versions legitimately contain dashes, so the recorded version list is
/// the only signal that separates a real version from a sibling's suffix.
/// Enumerates every history row so stale rollback artefacts are swept too.
/// Best-effort: a failed delete never gates uninstall. Call BEFORE the
/// history rows are deleted, or the version list is already empty.
/// `keep` is an artefact an in-flight upgrade already fetched; wiping it would
/// force a second download of bytes we are about to install.
pub fn sweepOwnedVersionCache(io: std.Io, db: *sqlite.Database, cache_dir: []const u8, token: []const u8, keep: ?[]const u8) void {
    var stmt = db.prepare("SELECT version FROM cask_versions WHERE token = ?1;") catch return;
    defer stmt.finalize();
    stmt.bindText(1, token) catch return;

    while (stmt.step() catch false) {
        const ver_ptr = stmt.columnText(0) orelse continue;
        _ = deletePerVersionCacheFile(io, cache_dir, token, std.mem.sliceTo(ver_ptr, 0), keep);
    }
}

pub fn artifactTypeFromTag(tag: []const u8) ArtifactType {
    if (std.mem.eql(u8, tag, "dmg")) return .dmg;
    if (std.mem.eql(u8, tag, "zip")) return .zip;
    if (std.mem.eql(u8, tag, "pkg")) return .pkg;
    if (std.mem.eql(u8, tag, "tar_gz")) return .tar_gz;
    if (std.mem.eql(u8, tag, "tar_xz")) return .tar_xz;
    return .unknown;
}

/// Determine the artifact type from the cask download URL.
/// `tar_gz` covers both `.tar.gz` and `.tgz`, `tar_xz` both `.tar.xz` and
/// `.txz` — each pair is one container format with one extractor.
pub const ArtifactType = enum { dmg, zip, pkg, tar_gz, tar_xz, unknown };

/// Every suffix a cached artefact can carry on disk. Sweeps iterate it
/// rather than the recorded type because `cask_versions.artifact_type` is
/// nullable on rows backfilled before v7. The `.tgz`/`.txz` aliases are
/// absent on purpose: `downloadToCache` always stages the canonical name.
pub const cache_extensions = [_][]const u8{ ".dmg", ".zip", ".pkg", ".tar.gz", ".tar.xz" };

/// Per-version stanza sidecars that travel with the artefact and go with it.
pub const sidecar_extensions = [_][]const u8{ ".fonts", ".binaries", ".pkg-spec", ".git-spec" };

/// Canonical suffix a downloaded artefact is staged under. Aliases collapse
/// here (`.tgz` stages as `.tar.gz`) so the sweep only has to know one name
/// per format. Every value must appear in `cache_extensions`.
pub fn artifactExtension(t: ArtifactType) []const u8 {
    return switch (t) {
        .dmg => ".dmg",
        .zip => ".zip",
        .pkg => ".pkg",
        .tar_gz => ".tar.gz",
        .tar_xz => ".tar.xz",
        .unknown => ".bin",
    };
}

/// Suffix → type, longest first so `.tar.gz` is not read as a bare `.gz`
/// sibling of `.tgz`. Query strings and fragments follow the same table.
const artifact_suffixes = [_]struct { suffix: []const u8, type: ArtifactType }{
    .{ .suffix = ".dmg", .type = .dmg },
    .{ .suffix = ".zip", .type = .zip },
    .{ .suffix = ".pkg", .type = .pkg },
    .{ .suffix = ".tar.gz", .type = .tar_gz },
    .{ .suffix = ".tgz", .type = .tar_gz },
    .{ .suffix = ".tar.xz", .type = .tar_xz },
    .{ .suffix = ".txz", .type = .tar_xz },
};

pub fn artifactTypeFromUrl(url: []const u8) ArtifactType {
    for (artifact_suffixes) |row| {
        if (std.mem.endsWith(u8, url, row.suffix)) return row.type;
    }
    // Some URLs carry a query string or fragment after the extension.
    for (artifact_suffixes) |row| {
        var pos: usize = 0;
        while (std.mem.findPos(u8, url, pos, row.suffix)) |at| : (pos = at + 1) {
            const next = at + row.suffix.len;
            if (next < url.len and (url[next] == '?' or url[next] == '#')) return row.type;
        }
    }
    return .unknown;
}

/// Detect artifact type from a Content-Disposition header value.
/// Handles both `filename="X.dmg"` and `filename*=UTF-8''X.dmg`.
pub fn artifactTypeFromContentDisposition(header: []const u8) ArtifactType {
    const filename = extractFilename(header) orelse return .unknown;
    return artifactTypeFromUrl(filename);
}

/// Combined resolution: URL extension first, then Content-Disposition.
/// `content_disposition` is nullable — pass the header from a HEAD
/// response when the URL alone is ambiguous.
pub fn resolveArtifactType(
    _: std.mem.Allocator,
    url: []const u8,
    content_disposition: ?[]const u8,
) ArtifactType {
    const from_url = artifactTypeFromUrl(url);
    if (from_url != .unknown) return from_url;

    if (content_disposition) |cd| {
        const from_cd = artifactTypeFromContentDisposition(cd);
        if (from_cd != .unknown) return from_cd;
    }

    return .unknown;
}

fn extractFilename(header: []const u8) ?[]const u8 {
    // Try filename*= first (RFC 5987), then filename=
    for ([_][]const u8{ "filename*=", "filename=" }) |key| {
        var pos: usize = 0;
        while (pos < header.len) {
            if (std.mem.findPos(u8, header, pos, key)) |start| {
                var val_start = start + key.len;
                // Skip whitespace after '='
                while (val_start < header.len and header[val_start] == ' ') val_start += 1;

                if (std.mem.eql(u8, key, "filename*=")) {
                    // Skip charset and language: e.g. UTF-8''
                    if (std.mem.findPos(u8, header, val_start, "''")) |ticks| {
                        val_start = ticks + 2;
                    }
                }

                // Strip optional quotes
                if (val_start < header.len and header[val_start] == '"') {
                    val_start += 1;
                    if (std.mem.findPos(u8, header, val_start, "\"")) |end| {
                        return header[val_start..end];
                    }
                }
                // Unquoted: run until semicolon, space, or end
                const end = blk: {
                    for (header[val_start..], val_start..) |ch, i| {
                        if (ch == ';' or ch == ' ') break :blk i;
                    }
                    break :blk header.len;
                };
                if (end > val_start) return header[val_start..end];
                pos = val_start;
            } else break;
        }
    }

    // Also handle `filename =` (space before equals)
    if (std.mem.find(u8, header, "filename")) |fn_start| {
        var i = fn_start + "filename".len;
        while (i < header.len and (header[i] == ' ' or header[i] == '=')) i += 1;
        if (i < header.len and header[i] == '"') {
            i += 1;
            if (std.mem.findPos(u8, header, i, "\"")) |end| {
                return header[i..end];
            }
        }
    }

    return null;
}

/// Extract the .app bundle name from cask JSON artifacts array.
/// Homebrew cask JSON: "artifacts": [{"app": ["Firefox.app"]}, ...]
pub fn parseAppName(obj: std.json.ObjectMap) ?[]const u8 {
    const arr = firstArtifactArray(obj, "app") orelse return null;
    if (arr.items.len == 0) return null;
    return switch (arr.items[0]) {
        .string => |s| s,
        else => null,
    };
}

/// One `binary` stanza: the file to link and, when the cask renames it,
/// the link name it gets in `<prefix>/bin`.
pub const BinaryEntry = struct {
    source: []const u8,
    target: ?[]const u8,
    wrapper: ?std.json.Value = null,
};

/// Every `binary` stanza in artifact order: a cask may declare one per
/// command-line tool, and all of them must be placed and rolled back.
/// Slices borrow `obj`'s arena; the caller owns the returned array.
pub fn collectBinaryArtifacts(alloc: std.mem.Allocator, obj: std.json.ObjectMap) !?[]BinaryEntry {
    const artifacts = switch (obj.get("artifacts") orelse return null) {
        .array => |a| a,
        else => return null,
    };

    var entries: std.ArrayList(BinaryEntry) = .empty;
    errdefer entries.deinit(alloc);

    for (artifacts.items) |item| {
        const art = switch (item) {
            .object => |o| o,
            else => continue,
        };
        if (try parseCommandWrapper(art)) |entry| {
            try entries.append(alloc, entry);
            continue;
        }
        const arr = switch (art.get("binary") orelse continue) {
            .array => |a| a,
            else => continue,
        };
        if (arr.items.len == 0) continue;
        const source = switch (arr.items[0]) {
            .string => |s| s,
            else => continue,
        };
        var target: ?[]const u8 = null;
        if (art.get("target")) |tv| if (tv == .string) {
            target = binaryLinkName(tv.string);
        };
        for (arr.items[1..]) |opt| if (opt == .object) {
            if (opt.object.get("target")) |tv| if (tv == .string) {
                target = binaryLinkName(tv.string);
            };
        };
        try entries.append(alloc, .{ .source = source, .target = target });
    }

    if (entries.items.len == 0) {
        entries.deinit(alloc);
        return null;
    }
    return try entries.toOwnedSlice(alloc);
}

/// Homebrew lets a `binary` source name the prefix explicitly; the remainder is
/// still a subpath and is screened as one.
const homebrew_prefix_var = "$HOMEBREW_PREFIX/";

/// A `binary` source inside the placed bundle, e.g. `$APPDIR/X.app/Contents/MacOS/x`.
const appdir_var = "$APPDIR/";

/// Links an app cask placed beside its bundle, one absolute path per line
/// under `Caskroom/<token>/<version>/`. A bundle has one `app_path`
/// column, so the extra links need their own record for uninstall.
pub const LINKS_MANIFEST_NAME = ".malt-links";

/// Whether every stanza lives inside a bundle and none names `app_name`:
/// the volume's bundle is then not the one the cask declares.
fn appdirStanzasExclude(entries: ?[]const BinaryEntry, app_name: []const u8) bool {
    const list = entries orelse return false;
    if (list.len == 0) return false;
    var names_it = false;
    for (list) |e| {
        if (!std.mem.startsWith(u8, e.source, appdir_var)) return false;
        if (std.mem.eql(u8, firstComponent(e.source[appdir_var.len..]), firstComponent(app_name))) names_it = true;
    }
    return !names_it;
}

/// True when any stanza links from the Caskroom copy rather than from a
/// placed bundle: a binary-only cask links everything from there, an app
/// cask keeps a copy of its stage for these.
fn hasCaskroomBinary(entries: []const BinaryEntry) bool {
    for (entries) |e| if (!std.mem.startsWith(u8, e.source, appdir_var)) return true;
    return false;
}

/// A source the Caskroom copy of the stage must hold: neither inside the
/// placed bundle nor an explicit prefix path.
fn linksFromCaskroom(source: []const u8) bool {
    return !std.mem.startsWith(u8, source, appdir_var) and !std.mem.startsWith(u8, source, homebrew_prefix_var);
}

/// A `<prefix>/bin` symlink a link pass replaced, kept so a failed pass can put it back.
const ReplacedLink = struct { link: []u8, target: []u8 };

fn firstComponent(path: []const u8) []const u8 {
    return path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
}

/// The link name a `binary` target denotes, or null when it names anywhere
/// but one entry in `<prefix>/bin`: the API spells a target either as the
/// bare name or as the full `$HOMEBREW_PREFIX/bin/<name>` path.
fn binaryLinkName(target: []const u8) ?[]const u8 {
    const bin_dir = homebrew_prefix_var ++ "bin/";
    const name = if (std.mem.startsWith(u8, target, bin_dir)) target[bin_dir.len..] else target;
    return if (path_component.isPathComponent(name) and !path_component.hasControlByte(name)) name else null;
}

/// Wrappers share binary ownership and history, but retain their launch options.
fn parseCommandWrapper(art: std.json.ObjectMap) CaskError!?BinaryEntry {
    const val = art.get("command_wrapper") orelse return null;
    // A form malt does not run is skipped, so the rest of the cask still
    // parses and installs.
    if (!isRunnableWrapper(val)) return null;
    const name = val.array.items[0];
    const options = val.array.items[1];
    if (name != .string or binaryLinkName(name.string) == null or
        !path_component.isPathComponent(name.string)) return error.ParseFailed;
    try validateWrapperOptions(options);
    if (art.get("target")) |target| {
        if (target != .string) return error.ParseFailed;
        const link_name = binaryLinkName(target.string) orelse return error.ParseFailed;
        if (!std.mem.eql(u8, link_name, name.string)) return error.ParseFailed;
    }
    const source = if (isContentWrapper(.{ .source = "", .target = null, .wrapper = options })) "" else options.object.get("executable").?.string;
    return .{ .source = source, .target = name.string, .wrapper = options };
}

/// Upper bound for an inline wrapper script.
const wrapper_content_max = 64 * 1024;

const wrapper_option_keys = std.StaticStringMap(void).initComptime(.{ .{"executable"}, .{"env"}, .{"args"} });

/// The script of a `content` wrapper, or null when the options are not
/// that form. The script stands alone: it takes no other option.
fn wrapperScript(options: std.json.Value) ?[]const u8 {
    if (options != .object or options.object.count() != 1) return null;
    const script = options.object.get("content") orelse return null;
    if (script != .string or script.string.len > wrapper_content_max) return null;
    if (std.mem.findScalar(u8, script.string, 0) != null) return null;
    return script.string;
}

/// The first path component a content script reads under this cask's
/// Caskroom directory, or null when it names none.
fn contentStageEntry(script: []const u8, cask: *const Cask) ?[]const u8 {
    var needle_buf: [512]u8 = undefined;
    const needle = std.mem.print(&needle_buf, "Caskroom/{s}/{s}/", .{ cask.token, cask.version }) catch return null;
    const at = std.mem.find(u8, script, needle) orelse return null;
    const rest = script[at + needle.len ..];
    const end = std.mem.findAny(u8, rest, "/'\" \n$\\") orelse rest.len;
    const name = rest[0..end];
    // Same name rules as a link target: no `.`, `..` or control bytes.
    if (!path_component.isPathComponent(name) or path_component.hasControlByte(name)) return null;
    return name;
}

fn isContentWrapper(entry: BinaryEntry) bool {
    const options = entry.wrapper orelse return false;
    return options == .object and options.object.get("content") != null;
}

/// The forms malt runs: an `executable` inside the cask, with optional `env`
/// and `args`, or a stand-alone `content` script. A system executable and a
/// prefix path outside the Caskroom are not.
fn isRunnableWrapper(val: std.json.Value) bool {
    if (val != .array or val.array.items.len != 2) return false;
    const options = val.array.items[1];
    if (options != .object) return false;
    if (options.object.get("content") != null) return wrapperScript(options) != null;
    for (options.object.keys()) |key| if (!wrapper_option_keys.has(key)) return false;
    const exe = options.object.get("executable") orelse return false;
    if (exe != .string or std.mem.startsWith(u8, exe.string, "/")) return false;
    if (std.mem.startsWith(u8, exe.string, homebrew_prefix_var)) {
        const rel = exe.string[homebrew_prefix_var.len..];
        // Only a flight step makes such a path, and the link opens the
        // executable inside the Caskroom. An escaping path is still refused.
        if (path_component.isRelativeSubpath(rel) and !std.mem.startsWith(u8, rel, "Caskroom/")) return false;
    }
    return true;
}

/// Names of the `command_wrapper` stanzas malt skips, so the CLI can say that
/// no link was made. A value with no string name has nothing to report; an
/// unsafe name is returned as an empty string.
/// Slices borrow `obj`'s arena; the caller owns the returned array.
pub fn skippedCommandWrappers(alloc: std.mem.Allocator, obj: std.json.ObjectMap) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(alloc);
    const artifacts = switch (obj.get("artifacts") orelse return names.toOwnedSlice(alloc)) {
        .array => |a| a,
        else => return names.toOwnedSlice(alloc),
    };
    for (artifacts.items) |item| {
        if (item != .object) continue;
        const val = item.object.get("command_wrapper") orelse continue;
        if (isRunnableWrapper(val)) continue;
        if (val != .array or val.array.items.len == 0 or val.array.items[0] != .string) continue;
        // An unsafe name is left out, so it cannot forge a line in the warning.
        try names.append(alloc, binaryLinkName(val.array.items[0].string) orelse "");
    }
    return names.toOwnedSlice(alloc);
}

fn validateWrapperOptions(options: std.json.Value) CaskError!void {
    if (options != .object) return error.ParseFailed;
    if (options.object.get("content") != null) {
        _ = wrapperScript(options) orelse return error.ParseFailed;
        return;
    }
    for (options.object.keys()) |key| if (!wrapper_option_keys.has(key)) return error.ParseFailed;
    const exe = options.object.get("executable") orelse return error.ParseFailed;
    if (exe != .string) return error.ParseFailed;
    const rel = if (std.mem.startsWith(u8, exe.string, homebrew_prefix_var))
        exe.string[homebrew_prefix_var.len..]
    else
        exe.string;
    if (!path_component.isRelativeSubpath(rel) or path_component.hasControlByte(rel)) return error.ParseFailed;
    if (options.object.get("env")) |env| {
        if (env != .object) return error.ParseFailed;
        var it = env.object.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            if (key.len == 0) return error.ParseFailed;
            for (key, 0..) |ch, i| {
                if (ch != '_' and !std.ascii.isAlphabetic(ch) and
                    !(i > 0 and std.ascii.isDigit(ch))) return error.ParseFailed;
            }
            try validateWrapperString(kv.value_ptr.*);
        }
    }
    if (options.object.get("args")) |args| switch (args) {
        .array => |arr| for (arr.items) |arg| try validateWrapperString(arg),
        .string => try validateWrapperString(args),
        else => return error.ParseFailed,
    };
}

/// True when an `env` value or an arg holds `$APPDIR`. Call only after
/// `validateWrapperOptions`, which makes sure each value is a string.
fn wrapperNamesAppDir(options: std.json.Value) bool {
    const token = "$APPDIR";
    if (options.object.get("env")) |env| {
        for (env.object.values()) |v| if (std.mem.find(u8, v.string, token) != null) return true;
    }
    if (options.object.get("args")) |args| {
        const values = if (args == .array) args.array.items else &.{args};
        for (values) |arg| if (std.mem.find(u8, arg.string, token) != null) return true;
    }
    return false;
}

fn validateWrapperString(value: std.json.Value) CaskError!void {
    if (value != .string or std.mem.findScalar(u8, value.string, 0) != null) return error.ParseFailed;
}

fn appendShellWord(out: *std.ArrayList(u8), allocator: std.mem.Allocator, word: []const u8) !void {
    try out.append(allocator, '\'');
    for (word) |ch| {
        if (ch == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, ch);
    }
    try out.append(allocator, '\'');
}

/// An app name is a path under the app directory that names one entry.
fn validAppName(name: []const u8) bool {
    return path_component.isRelativeSubpath(name) and !namesDirectory(name) and !path_component.hasControlByte(name);
}

/// The first link among the parents of `dst` under `dir`, copied into `buf`.
fn linkInParents(io: std.Io, dir: []const u8, dst: []const u8, buf: []u8) ?[]const u8 {
    if (!confined_source.pathHasPrefix(dst, dir)) return null;
    var end = dir.len;
    while (std.mem.findScalarPos(u8, dst, end + 1, '/')) |next| : (end = next) {
        if (isLink(io, dst[0..next])) {
            const n = @min(next, buf.len);
            @memcpy(buf[0..n], dst[0..n]);
            return buf[0..n];
        }
    }
    return null;
}

/// An app that sits outside the current app directory has no known root, so
/// any link among its parents counts, except the system's own (`/tmp` is
/// `/private/tmp`).
fn otherDirParentLinked(io: std.Io, app_path: []const u8) bool {
    var parent = std.Io.Dir.path.dirname(app_path) orelse return false;
    while (parent.len > 1) : (parent = std.Io.Dir.path.dirname(parent) orelse break) {
        if (!isLink(io, parent)) continue;
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var want_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const want = std.mem.print(&want_buf, "/private{s}", .{parent}) catch return true;
        const n = std.Io.Dir.realPathFileAbsolute(io, parent, &real_buf) catch return true;
        if (!std.mem.eql(u8, real_buf[0..n], want)) return true;
    }
    return false;
}

pub fn isLink(io: std.Io, path: []const u8) bool {
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return if (std.Io.Dir.readLinkAbsolute(io, path, &link_buf)) |_| true else |_| false;
}

/// A step can make `Caskroom/<token>` a link; a write or delete of a version
/// below it would then land elsewhere. A name too long to check counts as a link.
pub fn tokenDirIsLink(io: std.Io, prefix: []const u8, token: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&buf, "{s}/Caskroom/{s}", .{ prefix, token }) catch return true;
    return isLink(io, path);
}

/// True for a path that ends in `.`, `..` or `/`: it does not name an app.
fn namesDirectory(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, "/")) return true;
    const last = std.Io.Dir.path.basename(path);
    return std.mem.eql(u8, last, ".") or std.mem.eql(u8, last, "..");
}

/// Remove an app tree. A path that does not name an app is left alone.
fn deleteAppTree(io: std.Io, path: []const u8) void {
    if (namesDirectory(path)) return;
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
}

/// Only a PKG may link out of its staging area. Require a specific install
/// tree declared by the cask, never all of /Applications or a sibling tree.
fn pkgBinaryRoot(obj: std.json.ObjectMap, source: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, source, "/Applications/")) return null;
    _ = firstArtifactArray(obj, "pkg") orelse return null;
    const uninstall = firstArtifactArray(obj, "uninstall") orelse return null;
    if (uninstall.items.len == 0 or uninstall.items[0] != .object) return null;
    const deletes = uninstall.items[0].object.get("delete") orelse return null;
    const roots = if (deletes == .array) deletes.array.items else &[_]std.json.Value{deletes};
    if (!path_component.isRelativeSubpath(source[1..]) or
        path_component.hasControlByte(source) or std.mem.find(u8, source, "/./") != null) return null;
    for (roots) |candidate| {
        if (candidate != .string) continue;
        const root = candidate.string;
        if (root.len > "/Applications/".len and root.len < source.len and
            source[root.len] == '/' and std.mem.startsWith(u8, source, root)) return root;
    }
    return null;
}

/// Only selected component changes are supported. Never silently fall back
/// to installer defaults when a recipe supplied malformed choices.
fn pkgChoices(obj: std.json.ObjectMap, writer: ?*std.Io.Writer) !bool {
    const pkg = firstArtifactArray(obj, "pkg") orelse return false;
    if (pkg.items.len < 2 or pkg.items[1] != .object) return false;
    const choices = pkg.items[1].object.get("choices") orelse return false;
    if (choices == .null) return false;
    if (choices != .array) return error.ParseFailed;
    if (choices.array.items.len == 0) return false;
    if (writer) |w| try w.writeAll("<?xml version=\"1.0\"?><plist version=\"1.0\"><array>");
    for (choices.array.items) |item| {
        if (item != .object) return error.ParseFailed;
        const id = getStr(item.object, "choiceIdentifier") orelse return error.ParseFailed;
        const attr = getStr(item.object, "choiceAttribute") orelse return error.ParseFailed;
        const value = item.object.get("attributeSetting") orelse return error.ParseFailed;
        if (id.len == 0 or path_component.hasControlByte(id) or !std.mem.eql(u8, attr, "selected") or
            value != .integer or (value.integer != 0 and value.integer != 1)) return error.ParseFailed;
        if (writer) |w| {
            try w.writeAll("<dict><key>choiceIdentifier</key><string>");
            try plist_mod.writeEscaped(w, id);
            try w.writeAll("</string><key>choiceAttribute</key><string>selected</string>");
            try w.print("<key>attributeSetting</key><integer>{d}</integer></dict>", .{value.integer});
        }
    }
    if (writer) |w| try w.writeAll("</array></plist>");
    return true;
}

/// Reject any `app`, `binary` or `command_wrapper` artifact string that would
/// escape the directory it is resolved against. Only the artifact kinds malt
/// actually turns into paths are screened: `font` has its own sanitizer in
/// `cask_font.zig`, and `pkg` reaches the installer as the cached download
/// path, not as a name.
fn validateArtifactPaths(obj: std.json.ObjectMap) CaskError!void {
    const artifacts = switch (obj.get("artifacts") orelse return) {
        .array => |a| a,
        else => return,
    };

    for (artifacts.items) |item| {
        const art = switch (item) {
            .object => |o| o,
            else => continue,
        };

        _ = try parseCommandWrapper(art);

        // `app` — every string entry becomes `<app_dir>/<name>`.
        if (art.get("app")) |val| if (val == .array) {
            for (val.array.items) |entry| switch (entry) {
                .string => |s| if (!validAppName(s)) return CaskError.ParseFailed,
                else => {},
            };
        };

        // `binary` — items[0] is the source under the keg; any trailing object
        // may carry a `target` rename hint that becomes `<prefix>/bin/<target>`.
        if (art.get("binary")) |val| if (val == .array) {
            for (val.array.items, 0..) |entry, i| switch (entry) {
                .string => |s| {
                    // The pkg stanza decides, not the URL: many pkg URLs name
                    // no file and resolve their type on download.
                    if (i == 0 and pkgBinaryRoot(obj, s) != null) continue;
                    const rel = if (std.mem.startsWith(u8, s, homebrew_prefix_var))
                        s[homebrew_prefix_var.len..]
                    else
                        s;
                    if (!path_component.isRelativeSubpath(rel) or path_component.hasControlByte(rel)) return CaskError.ParseFailed;
                },
                .object => |o| {
                    // Only the first element is the source; later objects are
                    // option hashes, and `target` is the one malt honours.
                    if (i == 0) continue;
                    if (o.get("target")) |tv| switch (tv) {
                        .string => |t| if (binaryLinkName(t) == null) return CaskError.ParseFailed,
                        else => {},
                    };
                },
                else => {},
            };
            // The API also emits `target` beside `binary`, as a full path.
            if (art.get("target")) |tv| switch (tv) {
                .string => |t| if (binaryLinkName(t) == null) return CaskError.ParseFailed,
                else => {},
            };
        };
    }
}

/// The artifact object carrying `key`, for the option keys that sit beside
/// the array rather than inside it.
fn firstArtifactObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const artifacts_val = obj.get("artifacts") orelse return null;
    if (artifacts_val != .array) return null;
    for (artifacts_val.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get(key)) |val| if (val == .array) return item.object;
    }
    return null;
}

fn firstArtifactArray(obj: std.json.ObjectMap, key: []const u8) ?std.json.Array {
    const artifacts_val = obj.get("artifacts") orelse return null;
    const artifacts = switch (artifacts_val) {
        .array => |a| a,
        else => return null,
    };
    for (artifacts.items) |item| {
        switch (item) {
            .object => |art_obj| {
                if (art_obj.get(key)) |val| {
                    switch (val) {
                        .array => |arr| return arr,
                        else => {},
                    }
                }
            },
            else => {},
        }
    }
    return null;
}

const license_key = "<key>LPic</key>";
/// Same length as the key it replaces, so no offset in the image moves.
const license_key_masked = "<key>XPic</key>";

const XmlRegion = struct { start: u64, end: u64 };

/// Where the UDIF trailer says the XML resource region lies; null when the
/// file is no UDIF image. The trailer is untrusted: the region must end
/// before it starts.
fn xmlRegion(io: std.Io, file: std.Io.File) !?XmlRegion {
    const size = (try file.stat(io)).size;
    var trailer: [512]u8 = undefined;
    if (size < trailer.len) return null;
    const end = size - trailer.len;
    if (try file.readPositionalAll(io, &trailer, end) != trailer.len or
        !std.mem.eql(u8, trailer[0..4], "koly")) return null;
    const start = std.mem.readInt(u64, trailer[216..224], .big);
    const len = std.mem.readInt(u64, trailer[224..232], .big);
    if (start > end or len > end - start) return null;
    return .{ .start = start, .end = start + len };
}

/// The offset of the first license key in `region`.
fn findLicenseKey(io: std.Io, file: std.Io.File, region: XmlRegion) !?u64 {
    var buf: [8192]u8 = undefined;
    var offset = region.start;
    while (region.end - @min(offset, region.end) >= license_key.len) {
        const n: usize = @intCast(@min(region.end - offset, buf.len));
        if (try file.readPositionalAll(io, buf[0..n], offset) != n) return null;
        if (std.mem.find(u8, buf[0..n], license_key)) |at| return offset + at;
        // Overlap reads so a key split across two chunks is still found.
        offset += n - license_key.len + 1;
    }
    return null;
}

/// Whether the image embeds a license. An attach of such an image asks for a
/// decision that a captured run cannot give, so malt must know before it
/// attaches.
fn hasEmbeddedLicense(io: std.Io, path: []const u8) !bool {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const region = try xmlRegion(io, file) orelse return false;
    return try findLicenseKey(io, file, region) != null;
}

/// Rename every license key in `path`, which must be a private copy. Without
/// the key hdiutil finds no license and attaches without a prompt. The data
/// checksums do not cover this region, so the image stays valid.
fn maskEmbeddedLicense(io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const region = try xmlRegion(io, file) orelse return;
    // One read and at most one write per chunk, however many keys it holds:
    // an untrusted image must not set the run time.
    var buf: [8192]u8 = undefined;
    var offset = region.start;
    while (region.end - offset >= license_key.len) {
        const n: usize = @intCast(@min(region.end - offset, buf.len));
        if (try file.readPositionalAll(io, buf[0..n], offset) != n) return;
        var changed = false;
        var from: usize = 0;
        while (std.mem.find(u8, buf[from..n], license_key)) |hit| {
            @memcpy(buf[from + hit ..][0..license_key.len], license_key_masked);
            from += hit + license_key.len;
            changed = true;
        }
        if (changed) try file.writePositionalAll(io, buf[0..n], offset);
        if (offset + n >= region.end) return;
        // Overlap reads so a key split across two chunks is still found.
        offset += n - license_key.len + 1;
    }
}

/// A full disk keeps its own name, and a stopped copy is a Ctrl-C; any
/// other copy failure is an install failure.
fn copyFailure(e: anyerror) CaskError {
    return switch (e) {
        error.NoSpace, error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.Stopped => error.UserInterrupted,
        else => error.InstallFailed,
    };
}

/// A private copy of the cached image with its license masked. A clone keeps
/// the mode of the source, so a read-only cache entry still takes the write.
fn copyWithoutLicense(io: std.Io, src: []const u8, dst: []const u8, stop: ?clonefile.StopFn) !void {
    try clonefile.cloneFile(io, src, dst, stop);
    const file = try std.Io.Dir.openFileAbsolute(io, dst, .{});
    defer file.close(io);
    try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o600));
    try maskEmbeddedLicense(io, dst);
}

/// Unmount `mount_point` and report nothing: this is teardown, and a failed
/// attach left nothing to unmount. A volume that another process still reads
/// is forced, because an image that stays attached holds its file's blocks.
fn detachMount(io: std.Io, allocator: std.mem.Allocator, mount_point: []const u8, comptime Runner: type) void {
    const argv = [_][]const u8{ system_tools.hdiutil, "detach", mount_point, "-quiet", "-force" };
    for ([_]usize{ argv.len - 1, argv.len }) |len| {
        const report = Runner.run(io, allocator, argv[0..len]) catch return;
        defer report.deinit(allocator);
        if (report.code == 0) return;
    }
}

/// hdiutil prints this when the disk image service is busy with another
/// attach. A later attempt can succeed; any other failure repeats.
const busy_attach_marker = "Resource temporarily unavailable";
/// Under parallel attaches the service refuses some at once. The waits give
/// the other attaches time to finish before the next attempt.
const attach_backoff_ms = [_]u32{ 1000, 2000, 4000, 8000 };

/// Attach `dmg_path` at `mount_point`, and retry while the service is busy.
/// A refused attach can keep the image attached with nothing mounted. That
/// device blocks the next attach of the same file and stays until reboot,
/// so each failure detaches it first.
/// With `stop_on_interrupt` false a Ctrl-C does not stop the attach. An
/// upgrade put-back uses this: it repairs a failed upgrade, and a second
/// Ctrl-C still kills.
/// `Runner` is `child_mod`; tests pass a fake that scripts the outcomes.
fn attachDmg(
    io: std.Io,
    allocator: std.mem.Allocator,
    dmg_path: []const u8,
    mount_point: []const u8,
    backoff_ms: []const u32,
    stop_on_interrupt: bool,
    comptime Runner: type,
) (child_mod.ChildError || error{UserInterrupted})!void {
    const argv = [_][]const u8{
        system_tools.hdiutil, "attach",
        "-nobrowse",          "-readonly",
        "-mountpoint",        mount_point,
        dmg_path,
    };
    var retry: usize = 0;
    while (true) : (retry += 1) {
        const report = try Runner.run(io, allocator, &argv);
        defer report.deinit(allocator);
        if (report.code == 0) return;

        detachStale(io, allocator, dmg_path, Runner);
        // A Ctrl-C during the attach can be why it failed; hdiutil's text
        // would then name a cause that is not the real one.
        if (stop_on_interrupt and signals.isInterrupted()) return error.UserInterrupted;
        const busy = std.mem.indexOf(u8, report.stderr, busy_attach_marker) != null;
        if (busy and retry < backoff_ms.len) {
            if (backoffWait(io, backoff_ms[retry], stop_on_interrupt)) continue;
            // The user stopped the install; the busy text is not the reason.
            return error.UserInterrupted;
        }
        // The user sees hdiutil's reason, as runOrFail shows it.
        Runner.replay(io, report);
        return error.NonZeroExit;
    }
}

/// Wait `ms`, and stop at Ctrl-C when `stop_on_interrupt` is set. std.Io
/// cancellation is not armed in this process, so a plain sleep waits out the
/// interrupt and the install goes on. Returns false when the user interrupted.
fn backoffWait(io: std.Io, ms: u32, stop_on_interrupt: bool) bool {
    const slice_ms: u32 = 50;
    var waited: u32 = 0;
    while (!(stop_on_interrupt and signals.isInterrupted())) {
        if (waited >= ms) return true;
        const step = @min(slice_ms, ms - waited);
        std.Io.sleep(io, .fromMilliseconds(step), .awake) catch {};
        waited += step;
    }
    return false;
}

/// Detach each device that a failed attach left for `dmg_path`. This is
/// cleanup on a path that already failed, so its own errors are dropped.
fn detachStale(io: std.Io, allocator: std.mem.Allocator, dmg_path: []const u8, comptime Runner: type) void {
    const info_argv = [_][]const u8{ system_tools.hdiutil, "info", "-plist" };
    const info = Runner.run(io, allocator, &info_argv) catch return;
    defer info.deinit(allocator);
    // A cut listing can end a device name early and name another disk.
    if (info.code != 0 or info.truncated) return;

    var buf: [8][]const u8 = undefined;
    for (staleDisks(info.stdout, dmg_path, &buf)) |disk| {
        const detach_argv = [_][]const u8{ system_tools.hdiutil, "detach", disk, "-quiet" };
        const report = Runner.run(io, allocator, &detach_argv) catch continue;
        report.deinit(allocator);
    }
}

/// Read `hdiutil info -plist` and return the whole disk of each attach of
/// `dmg_path` that has nothing mounted. Detaching the whole disk also
/// detaches its slices and any APFS container on it. An attach with a
/// mounted volume is skipped, because it can be the user's own mount.
/// An attach of the same file that is still in progress in another process
/// also has nothing mounted yet, so it can be detached too. hdiutil gives no
/// way to tell the two apart, and only malt attaches files in its cache.
/// The plist and not the text form: a name can hold any text form line,
/// but the plist escapes `<`, so a name cannot add a tag.
fn staleDisks(info: []const u8, dmg_path: []const u8, out: [][]const u8) [][]const u8 {
    // The root dict holds the images array; each image dict holds the
    // system-entities array of device dicts.
    const image_depth = 2;
    const device_depth = 3;
    var n: usize = 0;
    var depth: usize = 0;
    var key: []const u8 = "";
    var target = false;
    var mounted = false;
    var whole: ?[]const u8 = null;
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, info, pos, '<')) |open| {
        const close = std.mem.findScalarPos(u8, info, open, '>') orelse break;
        const tag = info[open + 1 .. close];
        pos = close + 1;
        // Element text runs to the next tag; a cut listing has none.
        const text_end = std.mem.findScalarPos(u8, info, pos, '<') orelse break;
        const text = info[pos..text_end];
        switch (plist_tags.get(tag) orelse continue) {
            .dict_open => {
                depth += 1;
                if (depth == image_depth) {
                    target = false;
                    mounted = false;
                    whole = null;
                }
            },
            .dict_close => {
                if (depth == image_depth and target and !mounted and n < out.len) {
                    if (whole) |dev| {
                        out[n] = dev;
                        n += 1;
                    }
                }
                depth -|= 1;
            },
            .key => key = text,
            .string => {
                if (depth == image_depth and std.mem.eql(u8, key, "image-path")) {
                    target = plistTextEql(text, dmg_path);
                } else if (depth == device_depth and std.mem.eql(u8, key, "dev-entry")) {
                    if (whole == null) whole = text;
                } else if (depth == device_depth and std.mem.eql(u8, key, "mount-point")) {
                    if (text.len > 0) mounted = true;
                }
            },
        }
    }
    return out[0..n];
}

/// Compare plist element text with a plain string. The plist escapes `&`,
/// `<` and `>` in a path. An entity that is not known is no match, so
/// nothing is detached, which is the safe side.
fn plistTextEql(text: []const u8, plain: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < text.len) : (j += 1) {
        if (j == plain.len) return false;
        var c = text[i];
        i += 1;
        if (c == '&') {
            const semi = std.mem.findScalarPos(u8, text, i, ';') orelse return false;
            c = xml_entities.get(text[i..semi]) orelse return false;
            i = semi + 1;
        }
        if (c != plain[j]) return false;
    }
    return j == plain.len;
}

const xml_entities = std.StaticStringMap(u8).initComptime(.{
    .{ "amp", '&' },
    .{ "lt", '<' },
    .{ "gt", '>' },
    .{ "quot", '"' },
    .{ "apos", '\'' },
});

const PlistTag = enum { dict_open, dict_close, key, string };
const plist_tags = std.StaticStringMap(PlistTag).initComptime(.{
    .{ "dict", .dict_open },
    .{ "/dict", .dict_close },
    .{ "key", .key },
    .{ "string", .string },
});

/// CaskInstaller — handles DMG, ZIP, and PKG cask installations.
pub const CaskInstaller = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    prefix: [:0]const u8,
    /// Root of the artefact cache (`<cache_dir>/Cask`), resolved by the
    /// cli/ caller so `MALT_CACHE` is honoured without core/ reading env.
    cache_dir: []const u8,
    db: *sqlite.Database,
    progress: ?client_mod.ProgressCallback,
    /// Pre-resolved type for extensionless URLs (HEAD fallback).
    artifact_type_override: ?ArtifactType = null,
    /// Font stanzas to place instead of parsing them from the cask JSON.
    /// Set by `reinstallFromHistory` from the per-version sidecar so a
    /// rollback's synthetic, artifact-less cask still restores its fonts.
    font_entries_override: ?[]const cask_font.FontEntry = null,
    /// Same contract for `binary` stanzas, read from the `.binaries` sidecar.
    /// A caller may pre-set it as a stand-in for a version with no sidecar.
    binary_entries_override: ?[]const BinaryEntry = null,
    /// The `<prefix>/bin` entry a `LinkConflict` refused, for the caller's
    /// message.
    conflict_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    conflict_len: usize = 0,
    /// The link in a parent of the app path that `AppThroughLink` refused, and
    /// the app path an uninstall left alone for the same reason.
    linked_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    linked_len: usize = 0,
    left_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    left_len: usize = 0,
    /// The bundle the `casks` row names while `install` runs, so links into
    /// it count as this cask's own even when the bundle name or app dir
    /// changes between versions.
    recorded_bundle: ?InstalledCask = null,
    /// Set by `reinstallFromHistory`: the version being placed is one the
    /// user already had, so a link that cannot be created is reported
    /// rather than paid for with the bundle.
    restoring: bool = false,
    /// The commit the last git subtree fetch archived; `.git-spec` records it.
    git_commit_buf: [64]u8 = undefined,
    git_commit_len: usize = 0,
    /// Set by an upgrade before it puts the old version back. The old
    /// version is already gone, so a Ctrl-C does not stop the attach. A
    /// rollback keeps its current version, so it stops at a Ctrl-C.
    put_back: bool = false,
    links_incomplete: bool = false,
    /// A pkg put back from history with no `.pkg-spec`: installer used its
    /// defaults and no command was linked. The caller warns.
    pkg_spec_missing: bool = false,
    /// Runs `sudo installer`; a test swaps it so no package reaches the host.
    pkg_run: *const fn (std.Io, []const []const u8) child_mod.ChildError!void = child_mod.runOrFailInherit,
    /// Runs `git` for a subtree fetch; a test swaps it so nothing dials out.
    git_run: *const fn (std.Io, std.mem.Allocator, []const []const u8, *const std.process.Environ.Map) child_mod.ChildError!void = child_mod.runOrFailEnv,
    /// Largest git archive accepted, as for an HTTP download; a test lowers it.
    git_archive_budget: u64 = 2 * 1024 * 1024 * 1024,
    /// Mirrors `ctx.offline` from the cli/ caller. Threaded onto the
    /// internal HttpClient so a download miss surfaces `OfflineRequired`
    /// instead of stalling on connect.
    offline: bool = false,
    /// An artefact the caller already fetched and verified. `install`
    /// consumes it instead of re-fetching and `uninstall` leaves it alone,
    /// which is what lets an upgrade survive a failed download even for a
    /// cask that pins no digest and so can never be validated from cache.
    prefetched_artifact: ?[]const u8 = null,
    /// What an unpinned zip may inflate to; injectable so a test need not
    /// build a 16 GiB archive.
    unverified_zip_budget: u64 = archive_mod.max_decompressed_bytes,
    /// The waits between busy DMG attaches; injectable so a test that
    /// expects the attach to fail need not wait them out.
    attach_waits_ms: []const u32 = &attach_backoff_ms,
    /// An upgrade's uninstall is not the end of the cask: its history rows
    /// and cached artefacts stay, so a failed install can put the old
    /// version back and `mt rollback` can still reach it afterwards.
    retain_history: bool = false,
    /// Upgrades replace the bundle without requiring its process to stop.
    allow_running_app: bool = false,
    /// Where declared flight steps report. Null skips them, so callers that
    /// only stage or roll back are unaffected.
    flight: ?FlightSink = null,
    /// Set once `install` reaches the preflight, so a caller reports that
    /// phase only when it ran: a download that failed first has no phase.
    preflight_ran: bool = false,
    /// Set when `install` placed an image without showing the license it
    /// embeds, so the caller can tell the user.
    license_skipped: bool = false,

    /// The log borrows every detail from `allocator`, so both must outlive
    /// the caller's routing of the outcome.
    pub const FlightSink = struct {
        log: *FlightLog,
        allocator: std.mem.Allocator,
    };

    pub fn init(io: std.Io, environ: std.process.Environ, allocator: std.mem.Allocator, db: *sqlite.Database, prefix: [:0]const u8, cache_dir: []const u8) CaskInstaller {
        return .{ .allocator = allocator, .io = io, .environ = environ, .db = db, .prefix = prefix, .cache_dir = cache_dir, .progress = null };
    }

    /// Fetch + sha-verify the cask artefact into `<cache>/Cask/` and
    /// return the on-disk path. No `/Applications` writes, no DB inserts —
    /// the seam `mt install --download-only --cask <token>` reuses to warm
    /// the cache before going offline. Caller owns the returned slice.
    /// Run one phase's steps. `staged_path` defaults to the Caskroom version
    /// dir, which is where a tarball unpacks and what upstream means by it
    /// after staging. False when a step was fatal; the sink's log says why.
    pub fn runFlight(self: *CaskInstaller, token: []const u8, version: []const u8, steps: []const std.json.Value, staged_path: ?[]const u8) bool {
        const ctx = self.flightCtx(token, version, staged_path) orelse return false;
        // Judged on this phase's own entries: the log may carry an earlier one.
        const start = ctx.flog.entries().len;
        steps_mod.runSteps(ctx, steps);
        return !ctx.flog.hasFatalSince(start);
    }

    /// Re-run an install phase's steps in uninstall mode, before the
    /// artefact goes, so a `staged_path` source still resolves to the
    /// Caskroom version dir. That is where a tarball unpacked; a zip or dmg
    /// preflight saw a temporary stage instead, so its links never match.
    pub fn runFlightUninstall(self: *CaskInstaller, token: []const u8, version: []const u8, steps: []const std.json.Value) void {
        const ctx = self.flightCtx(token, version, null) orelse return;
        steps_mod.runUninstallSteps(ctx, steps);
    }

    fn flightCtx(self: *CaskInstaller, token: []const u8, version: []const u8, staged_path: ?[]const u8) ?steps_mod.StepsCtx {
        // No sink is a caller bug, and a silent pass would be the declared
        // gate skipped; fail the phase instead.
        const sink = self.flight orelse return null;
        return self.flightCtxWith(sink, token, version, staged_path) catch {
            // An empty log would read as a clean phase; say why nothing ran.
            sink.log.log(.{ .formula = token, .reason = .system_command_failed, .detail = "could not build the step context", .loc = null });
            return null;
        };
    }

    fn flightCtxWith(self: *CaskInstaller, sink: FlightSink, token: []const u8, version: []const u8, staged_path: ?[]const u8) error{OutOfMemory}!steps_mod.StepsCtx {
        const a = sink.allocator;
        var app_dir_buf: AppDirBuf = undefined;
        const caskroom_path = try a.print("{s}/Caskroom/{s}", .{ self.prefix, token });
        return .{
            .io = self.io,
            .allocator = a,
            .name = token,
            .version = version,
            .prefix = self.prefix,
            .keg_path = caskroom_path,
            .subject = .{
                .cask = .{
                    .staged_path = staged_path orelse try a.print("{s}/{s}", .{ caskroom_path, version }),
                    .caskroom_path = caskroom_path,
                    // Duped: the buffer dies with this frame, the log does not.
                    .appdir = try a.dupe(u8, applicationsDir(self.io, self.environ, self.prefix, &app_dir_buf)),
                    .home = std.process.Environ.getPosix(self.environ, "HOME") orelse "",
                },
            },
            .flog = sink.log,
            .environ = self.environ,
        };
    }

    /// Preflight over the staged tree, before any artifact moves.
    fn preflight(self: *CaskInstaller, cask: *const Cask, staged_path: ?[]const u8) CaskError!void {
        const steps = cask.flight_steps.get(.preflight) orelse return;
        self.preflight_ran = true;
        if (!self.runFlight(cask.token, cask.version, steps, staged_path)) return CaskError.PreflightFailed;
        if (self.caskroomLinked(cask)) return CaskError.PreflightFailed;
    }

    pub fn downloadOnly(self: *CaskInstaller, cask: *const Cask) CaskError![]const u8 {
        const artifact_type = self.artifact_type_override orelse cask.artifactType();
        if (artifact_type == .unknown) return CaskError.InstallFailed;
        // The cached ZIP is `<token>-<version>.zip`, and the install refuses a
        // pattern in that name. An upgrade fetches here before it removes the
        // old version, so refuse the name now.
        if (artifact_type == .zip and unzipReadsArchive(cask) and
            (zipNameIsPattern(cask.token) or zipNameIsPattern(cask.version))) return CaskError.InstallFailed;

        var cache_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cache_dir = std.mem.print(&cache_buf, "{s}/Cask", .{self.cache_dir}) catch
            return CaskError.OutOfMemory;
        // Recursive: nothing creates `$MALT_CACHE` itself.
        std.Io.Dir.cwd().createDirPath(self.io, cache_dir) catch return CaskError.InstallFailed;

        const fetched = self.downloadToCache(cask, cache_dir, self.progress) catch |e| switch (e) {
            // A retry re-fetches the same manifest and refuses identically, so
            // this must not reach the user wearing a transient error's name.
            error.InsecureUrlScheme => return CaskError.InsecureOrigin,
            error.WatchdogSpawnFailed => return CaskError.DownloadLocalResourceExhausted,
            error.UserInterrupted => return CaskError.UserInterrupted,
            else => return CaskError.DownloadFailed,
        };
        const cache_path = fetched.path;
        errdefer {
            std.Io.Dir.cwd().deleteFile(self.io, cache_path) catch {};
            self.allocator.free(cache_path);
        }

        if (!fetched.verified) self.verifySha256(cache_path, cask.sha256) catch |e| switch (e) {
            // A retry re-downloads and fails identically, so it must not
            // reach the caller wearing the transient error's name.
            error.Sha256Missing => return CaskError.Sha256Missing,
            else => return CaskError.Sha256Mismatch,
        };

        return cache_path;
    }

    pub const SpaceShortfall = struct { needed: u64, free: u64 };

    /// Whether the private copy `install` makes of a licensed image fits on
    /// the disk; null when it fits, when the copy is a clone, when no copy is
    /// made, or when the free space is not known. An upgrade asks before it
    /// removes the old version: after that, the put-back needs the same disk.
    pub fn copyShortfall(self: *CaskInstaller, path: []const u8) ?SpaceShortfall {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tmp = std.mem.print(&buf, "{s}/tmp", .{self.prefix}) catch return null;
        return self.shortfallIfCopied(path, tmp, !clonefile.canClone(path, tmp));
    }

    /// Which image of an upgrade has no room for its private copy.
    pub const UpgradeShortfall = struct {
        /// True when the put-back of the installed version is short, not the incoming one.
        installed: bool,
        space: SpaceShortfall,
    };

    /// `copyShortfall` for both images an upgrade copies: the incoming one,
    /// and the cached image of the installed version that a failed upgrade
    /// puts back. Both are checked before the old app is removed.
    pub fn upgradeShortfall(self: *CaskInstaller, token: []const u8, installed_version: []const u8, incoming: []const u8) ?UpgradeShortfall {
        if (self.copyShortfall(incoming)) |space| return .{ .installed = false, .space = space };
        var row = (lookupCaskVersion(self.allocator, self.db, token, installed_version) catch return null) orelse return null;
        defer row.deinit(self.allocator);
        // The put-back opens the computed path, so size it. After a cache move
        // only the row may still name the image.
        const computed = self.versionCachePath(token, row.version, artifactExtension(artifactTypeFromTag(row.artifact_type))) catch return null;
        defer self.allocator.free(computed);
        const recorded = row.cache_path orelse "";
        // A damaged row can hold a relative path, which the open would assert on.
        const cached = if (pathExists(self.io, computed)) computed else if (std.Io.Dir.path.isAbsolute(recorded)) recorded else return null;
        const space = self.copyShortfall(cached) orelse return null;
        return .{ .installed = true, .space = space };
    }

    /// `copyShortfall` with the clone decision given, so a test needs no
    /// second volume.
    fn shortfallIfCopied(self: *CaskInstaller, path: []const u8, tmp: []const u8, full_copy: bool) ?SpaceShortfall {
        if (!full_copy) return null;
        if (!(hasEmbeddedLicense(self.io, path) catch return null)) return null;
        const file = std.Io.Dir.openFileAbsolute(self.io, path, .{}) catch return null;
        defer file.close(self.io);
        const needed = (file.stat(self.io) catch return null).size;
        // A copy a killed run left can be what fills the disk.
        self.sweepStaleImages();
        const free = clonefile.freeBytes(tmp) orelse return null;
        return if (free < needed) .{ .needed = needed, .free = free } else null;
    }

    /// Remove the mounts and image copies a killed run left under
    /// `<prefix>/tmp`. The caller holds the malt lock, so no live install owns
    /// them. Mounts go first, because an attached image holds its copy.
    fn sweepStaleImages(self: *CaskInstaller) void {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&buf, "{s}/tmp", .{self.prefix}) catch return;
        for ([_]enum { mount, convert }{ .mount, .convert }) |kind| {
            var tmp = std.Io.Dir.openDirAbsolute(self.io, path, .{ .iterate = true }) catch return;
            defer tmp.close(self.io);
            var it = tmp.iterate();
            while (it.next(self.io) catch return) |entry| {
                if (entry.kind != .directory) continue;
                switch (kind) {
                    // Never a tree delete: the directory can be a mounted volume.
                    .mount => if (std.mem.startsWith(u8, entry.name, "cask_mount_")) {
                        tmp.deleteDir(self.io, entry.name) catch {
                            var mount_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                            const mount = std.mem.print(&mount_buf, "{s}/{s}", .{ path, entry.name }) catch continue;
                            detachMount(self.io, self.allocator, mount, child_mod);
                            tmp.deleteDir(self.io, entry.name) catch {};
                        };
                    },
                    .convert => if (std.mem.startsWith(u8, entry.name, "cask_convert_"))
                        tmp.deleteTree(self.io, entry.name) catch {},
                }
            }
        }
    }

    /// Install a cask. Downloads, verifies SHA256, and installs based on artifact type.
    /// Returns the installed app path on success.
    pub fn install(self: *CaskInstaller, cask: *const Cask) CaskError![]const u8 {
        const artifact_type = self.artifact_type_override orelse cask.artifactType();
        if (artifact_type == .unknown) return CaskError.InstallFailed;
        if (self.caskroomLinked(cask)) return CaskError.InstallFailed;
        // Before the download: installer would fall back to its defaults.
        if (!cask.pkg_choices_valid) return CaskError.ParseFailed;
        self.links_incomplete = false;

        self.sweepStaleImages();

        // Determine target: prefix-aware sandbox / /Applications / ~/Applications.
        var app_dir_buf: AppDirBuf = undefined;
        const app_dir = applicationsDir(self.io, self.environ, self.prefix, &app_dir_buf);

        // A bin entry this cask cannot take over is refused now, while the
        // version on disk is still whole: after placement the refusal would
        // cost the user the bundle.
        defer self.recorded_bundle = null;
        try self.checkLinkConflicts(cask);

        const cache_path = if (self.prefetched_artifact) |p|
            try self.allocator.dupe(u8, p)
        else
            try self.downloadOnly(cask);
        errdefer {
            // A failed mount or copy says nothing about the bytes, and
            // `rollback --to` reads this exact file. An unpinned artefact
            // still goes: it can never be validated, so it is not reusable.
            if (artifactIntegrity(cask.sha256) != .digest_pinned) {
                std.Io.Dir.cwd().deleteFile(self.io, cache_path) catch {};
            }
            self.allocator.free(cache_path);
        }

        // Install based on type
        const app_path = switch (artifact_type) {
            .dmg => self.installDmg(cache_path, app_dir, cask) catch |e| return installError(e),
            .zip => self.installZip(cache_path, app_dir, cask) catch |e| return installError(e),
            .pkg => blk: {
                // No staging for a package: upstream's staged_path is the
                // Caskroom dir the .pkg would sit in.
                try self.preflight(cask, null);
                break :blk self.installPkg(cache_path, cask) catch return CaskError.InstallFailed;
            },
            .tar_gz, .tar_xz => self.installTarball(cache_path, app_dir, cask, artifact_type) catch |e| return installError(e),
            .unknown => return CaskError.InstallFailed,
        };
        errdefer self.allocator.free(app_path);

        // An app cask's helpers are linked once its bundle is in place,
        // whatever container it came in. A pkg links inside installPkg; a font
        // cask and a binary-only cask (which returns its first link) have
        // nothing left to link.
        var bin_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const bin_dir = std.mem.print(&bin_dir_buf, "{s}/bin/", .{self.prefix}) catch return CaskError.InstallFailed;
        const placed_bundle = artifact_type != .pkg and
            !std.mem.eql(u8, std.Io.Dir.path.basename(app_path), cask_font.MANIFEST_NAME) and
            !std.mem.startsWith(u8, app_path, bin_dir);
        if (placed_bundle) self.linkPlacedBinaries(cask, app_path) catch |e| {
            if (self.restoring) {
                // The stanzas were recorded or guessed for a bundle that may
                // differ from this one; the bundle stays, the gap is named.
                self.links_incomplete = true;
            } else {
                // A placed bundle with no row is a half-install nothing can
                // uninstall or roll back; the Caskroom copy or stage goes too.
                self.removeApp(app_path);
                self.wipeCaskroomVersion(cask);
                return installError(e);
            }
        };

        // Best effort; rollback relies on this dir to find a pkg install.
        self.recordCaskroom(cask) catch {};

        // Persist the binary stanzas next to the cached artefact so a later
        // rollback re-links offline without the cask JSON. Best-effort, as
        // with the history row: a lost sidecar only degrades that rollback.
        // A record that just failed to link is not worth keeping.
        if (artifact_type == .pkg) {
            // The binary sources need their declared roots, and a rollback
            // must use this version's component selection.
            if (!self.restoring) self.writePkgSpec(cask) catch {};
        } else if (!self.links_incomplete) self.writeLinkedBinarySpec(cask) catch {};
        // A rollback rebuilds the cask from history, which has no url_specs.
        if (cask.git_subtree != null and !self.restoring) self.writeGitSpec(cask) catch {};

        // History row for `mt rollback <cask> --list / --to`. Best-effort:
        // a failed history insert must not undo a successful install.
        recordCaskVersion(
            self.db,
            cask.token,
            cask.version,
            cask.url,
            cask.sha256,
            artifactTypeTag(artifact_type),
            cache_path,
        ) catch {};
        // Without the nested name, a restore reads the ZIP as a plain app
        // archive.
        recordNestedContainer(self.db, cask.token, cask.version, cask.nested_container) catch {};

        // Clean up cache file (keep for uninstall/upgrade reference if desired)
        // We keep the cache file so reinstalls are faster.

        self.allocator.free(cache_path);
        return app_path;
    }

    /// The refusals a caller can act on keep their names through the
    /// per-type catch-alls.
    fn installError(e: anyerror) CaskError {
        return switch (e) {
            error.PreflightFailed => CaskError.PreflightFailed,
            error.LinkConflict => CaskError.LinkConflict,
            error.NothingToPlace => CaskError.NothingToPlace,
            error.UserInterrupted => CaskError.UserInterrupted,
            error.NoSpace => CaskError.NoSpace,
            else => CaskError.InstallFailed,
        };
    }

    /// The `<prefix>/bin` entry the last `LinkConflict` refused.
    pub fn conflictPath(self: *const CaskInstaller) ?[]const u8 {
        return if (self.conflict_len == 0) null else self.conflict_buf[0..self.conflict_len];
    }

    /// The link `checkLinkConflicts` found in a parent of the app path.
    pub fn linkedParent(self: *const CaskInstaller) ?[]const u8 {
        return if (self.linked_len == 0) null else self.linked_buf[0..self.linked_len];
    }

    /// The app path the last `uninstall` did not delete because a parent of
    /// it became a link.
    pub fn leftInPlace(self: *const CaskInstaller) ?[]const u8 {
        return if (self.left_len == 0) null else self.left_buf[0..self.left_len];
    }

    /// Refuse, before anything is placed, every link name this install
    /// would create over an entry that is not this cask's own. Public so an
    /// upgrade can ask before it removes the old version.
    pub fn checkLinkConflicts(self: *CaskInstaller, cask: *const Cask) CaskError!void {
        self.linked_len = 0;
        // A font cask links no binaries.
        const obj = cask.parsed.value.object;
        if (try cask_font.collectFontArtifacts(self.allocator, obj)) |fonts| {
            self.allocator.free(fonts);
            return;
        }
        if (parseAppName(obj)) |name| {
            var dir_buf: AppDirBuf = undefined;
            const dir = applicationsDir(self.io, self.environ, self.prefix, &dir_buf);
            const dst = try self.allocator.print("{s}/{s}", .{ dir, name });
            defer self.allocator.free(dst);
            // Asked here so an upgrade is refused while the old app is whole.
            sandbox.validateWriteDir(self.io, dst, dir, dir) catch {
                if (linkInParents(self.io, dir, dst, &self.linked_buf)) |link| self.linked_len = link.len;
                return CaskError.AppThroughLink;
            };
        }
        const entries = if (self.binary_entries_override) |o|
            try self.allocator.dupe(BinaryEntry, o)
        else
            (try collectBinaryArtifacts(self.allocator, obj)) orelse return;
        defer self.allocator.free(entries);
        // Stays set for the link pass that follows; `install` clears it.
        self.recorded_bundle = lookupInstalledChecked(self.db, cask.token) catch return error.InstallFailed;
        // The bundle this install will place, when the cask names it; the
        // one on record covers a rollback's synthetic cask.
        var app_dir_buf: AppDirBuf = undefined;
        var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root: ?[]const u8 = if (parseAppName(cask.parsed.value.object)) |name|
            std.mem.print(&root_buf, "{s}/{s}", .{ applicationsDir(self.io, self.environ, self.prefix, &app_dir_buf), name }) catch null
        else
            null;
        for (entries) |e| {
            if ((self.artifact_type_override orelse cask.artifactType()) == .pkg and
                (e.wrapper != null or pkgBinaryRoot(obj, e.source) == null)) continue;
            const name = e.target orelse std.Io.Dir.path.basename(e.source);
            var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const link_path = std.mem.print(&link_buf, "{s}/bin/{s}", .{ self.prefix, name }) catch return CaskError.InstallFailed;
            if (self.binEntryOwner(cask.token, root, link_path) == .foreign) return self.linkConflict(link_path);
        }
    }

    fn linkConflict(self: *CaskInstaller, link_path: []const u8) error{LinkConflict} {
        self.conflict_len = @min(link_path.len, self.conflict_buf.len);
        @memcpy(self.conflict_buf[0..self.conflict_len], link_path[0..self.conflict_len]);
        return error.LinkConflict;
    }

    const BinEntry = enum { absent, owned, foreign };

    /// Whether a `<prefix>/bin` entry is this cask's to replace or remove: a
    /// symlink resolving into its Caskroom, into the bundle on record, or
    /// into `root`. Anything else is a formula's link or the user's own file
    /// and is refused, as brew does. Links store resolved paths, so every
    /// root is resolved before the boundary-aware compare.
    fn binEntryOwner(self: *CaskInstaller, token: []const u8, root: ?[]const u8, link_path: []const u8) BinEntry {
        var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const target = if (std.Io.Dir.readLinkAbsolute(self.io, link_path, &target_buf)) |n|
            target_buf[0..n]
        else |e|
            return if (e == error.FileNotFound) .absent else .foreign;
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}", .{ self.prefix, token }) catch return .foreign;
        const recorded: ?[]const u8 = if (self.recorded_bundle) |*r| r.appPath() else null;
        for ([_]?[]const u8{ caskroom, root, recorded }) |candidate| {
            // The root itself may already be gone (a wiped Caskroom, a
            // replaced bundle) while its link still counts as ours, so the
            // parent is what gets resolved.
            const c = candidate orelse continue;
            var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = std.Io.Dir.realPathFileAbsolute(self.io, std.Io.Dir.path.dirname(c) orelse continue, &real_buf) catch continue;
            var owned_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const owned = std.mem.print(&owned_buf, "{s}/{s}", .{ real_buf[0..n], std.Io.Dir.path.basename(c) }) catch continue;
            if (confined_source.pathHasPrefix(target, owned)) return .owned;
        }
        return .foreign;
    }

    /// The token directory or the version directory below it is a link: a step
    /// can make either, and a write or delete below would then land elsewhere.
    fn caskroomLinked(self: *CaskInstaller, cask: *const Cask) bool {
        if (tokenDirIsLink(self.io, self.prefix, cask.token)) return true;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const ver = std.mem.print(&buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, cask.token, cask.version }) catch return true;
        return isLink(self.io, ver);
    }

    /// Remove `Caskroom/<token>/<version>` and the token dir when that was
    /// its only version.
    fn wipeCaskroomVersion(self: *CaskInstaller, cask: *const Cask) void {
        if (self.caskroomLinked(cask)) return;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, cask.token, cask.version }) catch return;
        std.Io.Dir.cwd().deleteTree(self.io, caskroom_ver) catch {};
        if (std.Io.Dir.path.dirname(caskroom_ver)) |token_dir| std.Io.Dir.deleteDirAbsolute(self.io, token_dir) catch {};
    }

    /// Uninstall a cask by token. Looks up app_path from DB, removes app, cleans up.
    /// `removeRecord` propagates its SQLite failure so the CLI caller can
    /// log `db.errMsg()` instead of marking a half-cleaned DB as success.
    pub fn uninstall(self: *CaskInstaller, token: []const u8) UninstallError!void {
        self.left_len = 0;
        // Copy app_path out of SQLite-owned memory and finalize the SELECT
        // before any later DB op. Otherwise the SELECT's deferred finalize
        // runs *after* `removeRecord` fails and resets `db.errMsg()` to
        // "not an error", blanking the message the caller wants to log.
        var app_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var app_path_len: usize = 0;
        var version_buf: [256]u8 = undefined;
        var version_len: usize = 0;
        {
            var stmt = self.db.prepare(
                "SELECT app_path, version FROM casks WHERE token = ?1 LIMIT 1;",
            ) catch return CaskError.UninstallFailed;
            defer stmt.finalize();
            stmt.bindText(1, token) catch return CaskError.UninstallFailed;

            const found = stmt.step() catch return CaskError.UninstallFailed;
            if (!found) return CaskError.UninstallFailed;

            if (stmt.columnText(0)) |p| {
                // sqlite3_column_text returns a null-terminated UTF-8 string per
                // the SQLite C API contract. There is an inherent TOCTOU window
                // between this read and the `deleteTree` below — accepted
                // because cask uninstall is a single-user operation and the
                // bundle is protected by filesystem permissions.
                const slice = std.mem.sliceTo(p, 0);
                app_path_len = @min(slice.len, app_path_buf.len);
                @memcpy(app_path_buf[0..app_path_len], slice[0..app_path_len]);
            }
            if (stmt.columnText(1)) |v| {
                // A truncated version would silently miss the links manifest.
                const slice = std.mem.sliceTo(v, 0);
                if (slice.len > version_buf.len) return CaskError.UninstallFailed;
                version_len = slice.len;
                @memcpy(version_buf[0..version_len], slice);
            }
        }

        // A PKG cask records its cached artefact as `app_path`, so this can name
        // the very file an upgrade prefetched for the install pass to read.
        const spared = if (self.prefetched_artifact) |k|
            std.mem.eql(u8, k, app_path_buf[0..app_path_len])
        else
            false;

        // The file stays for the install pass, but the old links go now: the
        // Caskroom wipe below removes the anchors they point at.
        if (spared) self.removeOwnedLinks(token, version_buf[0..version_len], null, null);
        if (app_path_len > 0 and !spared) {
            const app_path = app_path_buf[0..app_path_len];

            if (std.mem.eql(u8, std.Io.Dir.path.basename(app_path), cask_font.MANIFEST_NAME)) {
                // Font cask: app_path is the manifest, not a removable bundle.
                // Unlink each placed font; the Caskroom wipe below removes the
                // manifest itself.
                self.removeManifestedPaths(app_path);
            } else {
                if (!self.allow_running_app and isAppRunning(self.io, app_path)) return CaskError.AppRunning;

                // The links this cask placed, while their targets still
                // resolve; the manifest goes with the Caskroom wipe below.
                self.removeOwnedLinks(token, version_buf[0..version_len], app_path, null);
                var dir_buf: AppDirBuf = undefined;
                const dir = applicationsDir(self.io, self.environ, self.prefix, &dir_buf);
                // A parent that became a link since the install would send the delete elsewhere.
                const under_dir = confined_source.pathHasPrefix(app_path, dir);
                if (if (under_dir)
                    std.meta.isError(sandbox.validateWriteDir(self.io, app_path, dir, dir))
                else
                    otherDirParentLinked(self.io, app_path))
                {
                    self.left_len = @min(app_path.len, self.left_buf.len);
                    @memcpy(self.left_buf[0..self.left_len], app_path[0..self.left_len]);
                } else {
                    // app may already be gone (manual delete); continue to DB cleanup.
                    self.removeApp(app_path);
                }
            }
        }

        // Caskroom bookkeeping; continue so later removals still run.
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_path = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}", .{ self.prefix, token }) catch "";
        if (caskroom_path.len > 0) std.Io.Dir.cwd().deleteTree(self.io, caskroom_path) catch {};

        if (!self.retain_history) {
            // Clean up cached artefacts. Two name shapes coexist: the legacy
            // `<token>.<ext>` and the per-version `<token>-<version>.<ext>`
            // shape that retains rollback targets. Wipe both for `uninstall`,
            // since after uninstall there is no version left to roll back to.
            var cache_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            for (cache_extensions) |ext| {
                const cache_file = std.mem.print(&cache_buf, "{s}/Cask/{s}{s}", .{ self.cache_dir, token, ext }) catch continue;
                if (self.prefetched_artifact) |k| if (std.mem.eql(u8, k, cache_file)) continue;
                std.Io.Dir.cwd().deleteFile(self.io, cache_file) catch {};
            }
            // Must precede the history wipe below — the sweep reads the version
            // list from `cask_versions`, which the DELETE would otherwise empty.
            sweepOwnedVersionCache(self.io, self.db, self.cache_dir, token, self.prefetched_artifact);

            // Drop every history row so a future install starts clean.
            if (self.db.prepare("DELETE FROM cask_versions WHERE token = ?1;")) |prepared| {
                var hist_stmt = prepared;
                defer hist_stmt.finalize();
                hist_stmt.bindText(1, token) catch {};
                _ = hist_stmt.step() catch false;
            } else |_| {}
        }

        // DB row cleanup. User-visible work is done; surfacing the
        // failure lets the CLI caller log `db.errMsg()` instead of
        // silently leaving the row behind.
        try removeRecord(self.db, token);
    }

    /// Unlink every path recorded in the manifest at `manifest_path` (placed
    /// fonts, or the links of an app cask). Best-effort by contract: a
    /// missing manifest (manual Caskroom deletion) reads as empty and an
    /// already-removed path unlinks as a no-op, so uninstall always proceeds
    /// to DB cleanup. The manifest file itself is left for the caller's
    /// Caskroom wipe to remove.
    fn removeManifestedPaths(self: *CaskInstaller, manifest_path: []const u8) void {
        // A read error (e.g. permissions) leaves the paths in place rather
        // than aborting uninstall — drift is recoverable, a stuck row is not.
        const bytes = cask_font.readManifest(self.io, self.allocator, manifest_path) catch return;
        defer self.allocator.free(bytes);

        // A cask's own steps can write this file, so a line only counts when it
        // names one entry of the fonts directory, where malt placed it.
        var fonts_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const fonts_dir = std.mem.trimEnd(u8, cask_font.resolveFontsDir(self.prefix, std.process.Environ.getPosix(self.environ, "HOME"), &fonts_buf), "/");
        if (isLink(self.io, fonts_dir)) return;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            // Only absolute paths were ever written; anything else is damage,
            // and `deleteFileAbsolute` asserts rather than erroring on it.
            if (line.len == 0 or line[0] != '/') continue;
            const dir = std.Io.Dir.path.dirname(line) orelse continue;
            if (!std.mem.eql(u8, dir, fonts_dir) or !path_component.isPathComponent(std.Io.Dir.path.basename(line))) continue;
            // Stale entry (already gone) is a no-op; never abort here.
            std.Io.Dir.deleteFileAbsolute(self.io, line) catch {};
        }
    }

    /// Unlink the `<prefix>/bin` entries the `(token, version)` links
    /// manifest names, but only those that still resolve into this cask:
    /// an archive can plant the manifest, and a formula may have taken a
    /// name over since. `keep` are lines to leave alone. Best-effort, like
    /// the font manifest.
    fn removeOwnedLinks(self: *CaskInstaller, token: []const u8, version: []const u8, bundle: ?[]const u8, keep: ?[]const u8) void {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buf, "{s}/Caskroom/{s}/{s}/{s}", .{ self.prefix, token, version, LINKS_MANIFEST_NAME }) catch return;
        const bytes = cask_font.readManifest(self.io, self.allocator, path) catch return;
        defer self.allocator.free(bytes);

        var bin_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const bin_dir = std.mem.print(&bin_buf, "{s}/bin/", .{self.prefix}) catch return;
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, bin_dir) or !path_component.isPathComponent(line[bin_dir.len..])) continue;
            if (keep) |k| if (manifestHasLine(k, line)) continue;
            if (self.binEntryOwner(token, bundle, line) != .owned) continue;
            std.Io.Dir.deleteFileAbsolute(self.io, line) catch {};
        }
    }

    fn manifestHasLine(bytes: []const u8, line: []const u8) bool {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |l| if (std.mem.eql(u8, l, line)) return true;
        return false;
    }

    /// Reinstall a previously-installed cask version from history. Drives
    /// the same `install` pipeline used for fresh installs, but sources
    /// (url, sha256, artifact_type) come from the `cask_versions` row
    /// instead of an API parse. Uses the cached artefact when present;
    /// otherwise re-downloads from the recorded URL.
    pub fn reinstallFromHistory(
        self: *CaskInstaller,
        token: []const u8,
        target_version: []const u8,
    ) CaskError!void {
        const row_opt = lookupCaskVersion(self.allocator, self.db, token, target_version) catch
            return CaskError.InstallFailed;
        var row = row_opt orelse return CaskError.InstallFailed;
        defer row.deinit(self.allocator);
        // The synthetic cask below skips parseCask and its version cap.
        if (row.version.len > std.Io.Dir.max_name_bytes) return CaskError.InstallFailed;

        // Refuse if the recorded artifact type isn't one this binary can
        // install — silently picking `.unknown` would land an empty
        // install and corrupt the rollback contract.
        const at = artifactTypeFromTag(row.artifact_type);
        if (at == .unknown) return CaskError.InstallFailed;
        self.artifact_type_override = at;
        defer self.artifact_type_override = null;

        // Preserve `auto_updates` + owning `tap` across the rollback so
        // a held cask doesn't silently regress to install defaults. The
        // keg path gets the same guarantee on `pinned` via the COALESCE
        // inside recordInstall; cask fields aren't COALESCE-able from
        // there because install/upgrade legitimately overwrite them.
        var meta = readReinstallMeta(self.allocator, self.db, token) catch
            return CaskError.InstallFailed;
        defer meta.deinit(self.allocator);

        const spec = if (at == .pkg) self.readPkgSpec(token, row.version) catch
            return CaskError.InstallFailed else null;
        defer if (spec) |bytes| self.allocator.free(bytes);
        self.pkg_spec_missing = at == .pkg and spec == null;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, spec orelse "{}", .{}) catch
            return CaskError.ParseFailed;
        defer parsed.deinit();
        if (parsed.value != .object) return CaskError.ParseFailed;
        // Without its recorded branch and path, a subtree cask would be
        // fetched as a plain GET of the repository URL.
        var git_spec: ?std.json.Parsed(std.json.Value) = null;
        defer if (git_spec) |*g| g.deinit();
        if (std.mem.endsWith(u8, row.url, ".git")) {
            git_spec = (self.readGitSpec(token, row.version) catch return CaskError.InstallFailed) orelse
                return CaskError.InstallFailed;
        }
        if (spec != null) {
            try validateArtifactPaths(parsed.value.object);
            _ = pkgChoices(parsed.value.object, null) catch return CaskError.ParseFailed;
            // The recorded stanzas are this version's own; an upgrade's
            // stand-in names the version that just failed.
            self.binary_entries_override = null;
        }

        var synthetic: Cask = .{
            .token = row.token,
            .name = row.token,
            .version = row.version,
            .desc = "",
            .homepage = "",
            .url = row.url,
            .sha256 = if (row.sha256) |s| s else null,
            .auto_updates = meta.auto_updates,
            .parsed = parsed,
        };
        if (git_spec) |g| {
            if (g.value != .object) return CaskError.ParseFailed;
            synthetic.git_subtree = (GitSubtree.parse(g.value.object, row.url) catch return CaskError.ParseFailed) orelse
                return CaskError.InstallFailed;
            // The branch has moved on since; only the commit is this version.
            const commit = getStr(g.value.object, "commit") orelse return CaskError.ParseFailed;
            if (!isCommitId(commit)) return CaskError.ParseFailed;
            synthetic.git_subtree.?.commit = commit;
        }
        // The target version's own steps are not on record; the ones the
        // current install stored are the best guide for its later uninstall.
        // Read now, attached only after the install below: they are recorded,
        // never run, so a rollback needs no flight sink. Unreadable is none.
        var stored = readFlightSteps(self.db, self.allocator, token) catch null;
        defer if (stored) |*s| s.deinit();

        // Re-source font stanzas for this version from the sidecar: the
        // synthetic cask carries no artifacts, so without this a font cask
        // would fall through to the .app path and fail. Non-font casks have no
        // sidecar — the override stays null and behaviour is unchanged. A read
        // error degrades to "no override" (a font cask then fails loud at the
        // .app path); it never aborts the rollback before the install attempt.
        var spec_opt = self.readFontSpec(row.token, row.version) catch null;
        defer if (spec_opt) |*s| s.deinit(self.allocator);
        if (spec_opt) |*s| self.font_entries_override = s.entries;
        defer self.font_entries_override = null;
        // A caller's stand-in stays when the version predates the sidecar.
        var bin_spec_opt = if (at == .pkg) null else self.readBinarySpec(row.token, row.version) catch null;
        defer if (bin_spec_opt) |*s| s.deinit(self.allocator);
        if (bin_spec_opt) |*s| self.binary_entries_override = s.entries;
        defer self.binary_entries_override = null;
        synthetic.nested_container = row.nested_container;

        self.restoring = true;
        self.links_incomplete = false;
        defer {
            self.restoring = false;
            self.links_incomplete = false;
        }
        const app_path = try self.install(&synthetic);
        defer self.allocator.free(app_path);

        // The swap installs over the outgoing version without uninstalling
        // it, so a link the target version does not declare would otherwise
        // survive, pointing at a helper the older bundle no longer ships.
        // Only after the install: a failed one must leave the outgoing
        // version whole.
        if (lookupInstalledChecked(self.db, token) catch return error.InstallFailed) |*cur| {
            var new_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const new_manifest = std.mem.print(&new_buf, "{s}/Caskroom/{s}/{s}/{s}", .{ self.prefix, token, row.version, LINKS_MANIFEST_NAME }) catch "";
            const keep = if (new_manifest.len == 0) null else cask_font.readManifest(self.io, self.allocator, new_manifest) catch null;
            defer if (keep) |k| self.allocator.free(k);
            self.removeOwnedLinks(token, cur.version(), cur.appPath(), keep);
            // A roll-forward re-installs from the cached artefact, so the
            // outgoing version's Caskroom dir has nothing left to serve.
            if (!std.mem.eql(u8, cur.version(), row.version) and !tokenDirIsLink(self.io, self.prefix, token)) {
                var out_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                if (std.mem.print(&out_buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, token, cur.version() })) |outgoing| {
                    std.Io.Dir.cwd().deleteTree(self.io, outgoing) catch {};
                } else |_| {}
            }
        }
        if (stored) |*s| for (std.enums.values(FlightPhase)) |phase| synthetic.flight_steps.set(phase, s.get(phase));

        // Flip the `casks` row to the rolled-back version. `pinned`
        // survives via recordInstall's COALESCE; `auto_updates` and
        // `tap` survive via the preserved values above.
        recordInstall(self.db, &synthetic, app_path, meta.tap) catch return CaskError.InstallFailed;
        // Read before the defer above clears it.
        if (self.links_incomplete) return CaskError.LinksIncomplete;
    }

    /// Check installed version vs API version. Returns true if outdated.
    /// SQLite errors flow up as `SqliteError` so the caller can log
    /// `db.errMsg()` instead of silently treating a broken row as fresh.
    pub fn isOutdated(
        self: *CaskInstaller,
        token: []const u8,
        latest_version: []const u8,
    ) sqlite.SqliteError!bool {
        var stmt = try self.db.prepare(
            "SELECT version FROM casks WHERE token = ?1 LIMIT 1;",
        );
        defer stmt.finalize();
        try stmt.bindText(1, token);

        const found = try stmt.step();
        if (!found) return false;

        // SQLite NULL in `version` is structurally impossible (NOT NULL
        // column); treat the absent pointer as "no installed row" so the
        // caller's not-outdated default still kicks in for that one case.
        const ver_ptr = stmt.columnText(0) orelse return false;
        const installed = std.mem.sliceTo(ver_ptr, 0);
        return !std.mem.eql(u8, installed, latest_version);
    }

    // --- Private helpers ---

    /// `verified` marks a cache hit whose hash was already checked here, so
    /// `downloadOnly` does not hash the same payload a second time.
    const CachedArtifact = struct { path: []const u8, verified: bool };

    fn pathExists(io: std.Io, path: []const u8) bool {
        std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
        return true;
    }

    /// Names a version's cached artefact the way `downloadToCache` does, so the
    /// put-back size check opens the file the put-back opens.
    fn versionCachePath(self: *CaskInstaller, token: []const u8, version: []const u8, ext: []const u8) ![]u8 {
        return self.allocator.print("{s}/Cask/{s}-{s}{s}", .{ self.cache_dir, token, version, ext });
    }

    /// A bare partial clone and an archive of one tree avoid a checkout
    /// and feed the normal cache, digest, extraction and rollback paths.
    /// The developer tools location and a proxy are all git keeps from the
    /// caller's environment.
    const git_env_passthrough = [_][]const u8{ "DEVELOPER_DIR", "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };

    fn downloadGitSubtree(self: *CaskInstaller, url: []const u8, spec: GitSubtree, dest: []const u8) !void {
        if (self.offline) return error.OfflineRequired;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try self.freshTempDir(&buf, "git", "repo");
        defer std.Io.Dir.cwd().deleteTree(self.io, dir) catch {};
        // A tap picks this URL, so git reads none of the user's config, hooks
        // or GIT_* variables, and never stops to prompt.
        var env = std.process.Environ.Map.init(self.allocator);
        defer env.deinit();
        try env.put("HOME", dir);
        try env.put("PATH", "/usr/bin:/bin");
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try env.put("GIT_TERMINAL_PROMPT", "0");
        for (git_env_passthrough) |name| {
            if (std.process.Environ.getPosix(self.environ, name)) |v| try env.put(name, v);
        }
        // std has no git client, so the system tool is the interface here.
        const git = [_][]const u8{ system_tools.git, "-C", dir } ++ [_][]const u8{
            "-c", "protocol.allow=never",
            "-c", "protocol.https.allow=always",
            "-c", "http.followRedirects=false",
            "-c", "http.sslVerify=true",
            "-c", "core.hooksPath=/dev/null",
            "-c", "credential.helper=",
            "-c", "credential.interactive=false",
            // Below 1 KiB/s for 30 s ends the transfer instead of hanging.
            "-c", "http.lowSpeedLimit=1024",
            "-c", "http.lowSpeedTime=30",
        };
        const commit = if (spec.commit) |pinned| commit: {
            try self.runGit(&(git ++ [_][]const u8{ "init", "--quiet", "--bare" }), &env);
            try self.runGit(&(git ++ [_][]const u8{ "remote", "add", "origin", url }), &env);
            // No fallback to the branch: its tip is another version.
            try self.runGit(&(git ++ [_][]const u8{ "fetch", "--quiet", "--depth=1", "--filter=blob:none", "origin", pinned }), &env);
            break :commit pinned;
        } else commit: {
            try self.runGit(&(git ++ [_][]const u8{
                "clone", "--quiet", "--bare", "--depth=1", "--filter=blob:none", "--single-branch", "--branch", spec.branch, "--", url, ".",
            }), &env);
            const tip = try readBranchCommit(self.io, self.allocator, dir, spec.branch, &self.git_commit_buf);
            self.git_commit_len = tip.len;
            break :commit tip;
        };
        // The commit, not the branch name, so the archive is what is recorded.
        const tree = try self.allocator.print("{s}:{s}", .{ commit, spec.path });
        defer self.allocator.free(tree);
        // Beside the cache entry, so the final rename never crosses a volume.
        // git opens its output by path and follows links, so the file goes in
        // a fresh 0700 dir where nobody else can plant one.
        var nonce: [16]u8 = undefined;
        self.io.randomSecure(&nonce) catch return error.InstallFailed;
        const part_dir = try self.allocator.print("{s}.part-{s}", .{ dest, std.fmt.bytesToHex(nonce, .lower) });
        defer self.allocator.free(part_dir);
        try std.Io.Dir.createDirAbsolute(self.io, part_dir, std.Io.File.Permissions.fromMode(0o700));
        defer std.Io.Dir.cwd().deleteTree(self.io, part_dir) catch {};
        const part = try self.allocator.print("{s}/payload.tar.gz", .{part_dir});
        defer self.allocator.free(part);
        const output = try self.allocator.print("--output={s}", .{part});
        defer self.allocator.free(output);
        try self.runGit(&(git ++ [_][]const u8{ "archive", "--format=tar.gz", output, tree }), &env);
        const size = (try std.Io.Dir.cwd().statFile(self.io, part, .{})).size;
        if (size > self.git_archive_budget) return error.ArchiveTooLarge;
        try atomic.atomicRename(self.io, self.allocator, part, dest);
    }

    /// git shares the terminal's process group, so Ctrl-C ends it first; its
    /// failed exit is then the interrupt, not a failed fetch.
    fn runGit(self: *CaskInstaller, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
        self.git_run(self.io, self.allocator, argv, env) catch |e| {
            if (signals.isInterrupted()) return error.UserInterrupted;
            return e;
        };
    }

    fn downloadToCache(self: *CaskInstaller, cask: *const Cask, cache_dir: []const u8, progress: ?client_mod.ProgressCallback) !CachedArtifact {
        // One installer runs a whole batch: never record another cask's commit.
        self.git_commit_len = 0;
        const resolved = self.artifact_type_override orelse cask.artifactType();
        const ext_str = artifactExtension(resolved);
        // Per-version filename so older versions' artefacts survive a
        // newer install — `mt rollback <cask> --to <ver>` reaches for
        // the cached file at `<token>-<version>.<ext>` before falling
        // back to a fresh download.
        const dest = try self.allocator.print("{s}/{s}-{s}{s}", .{ cache_dir, cask.token, cask.version, ext_str });
        errdefer self.allocator.free(dest);

        // A pinned digest proves the cached file is this exact artefact, so an
        // upgrade's prefetch makes the install that follows it free. Casks that
        // pin nothing reuse one filename across releases and must re-fetch.
        if (artifactIntegrity(cask.sha256) == .digest_pinned) reuse: {
            // A planted cache file must not let a `file://` or `data:`
            // manifest install without ever facing the scheme check.
            client_mod.HttpClient.requireSecureOrigin(cask.url, .digest_pinned) catch break :reuse;
            verifyFileSha256(self.io, dest, cask.sha256) catch break :reuse;
            return .{ .path = dest, .verified = true };
        }

        if (cask.git_subtree) |spec| {
            try self.downloadGitSubtree(cask.url, spec, dest);
            return .{ .path = dest, .verified = false };
        }

        // Download via HTTP client
        var http = client_mod.HttpClient.init(self.io, self.environ, self.allocator);
        defer http.deinit();
        http.offline = self.offline;

        var resp = try http.getWithHeaders(cask.url, &.{}, progress, artifactIntegrity(cask.sha256));
        defer resp.deinit();

        if (resp.status != 200) return error.DownloadFailed;

        // Write to file
        // Replaced, not opened: a link planted under this name must not take the bytes.
        try atomic.atomicWriteFile(self.io, dest, resp.body);

        return .{ .path = dest, .verified = false };
    }

    fn verifySha256(self: *CaskInstaller, file_path: []const u8, expected: ?[]const u8) !void {
        return verifyFileSha256(self.io, file_path, expected);
    }

    /// A private directory under `<prefix>/tmp` that cannot have been planted:
    /// the name carries OS entropy and creation is exclusive, so an existing
    /// path is an error rather than something to adopt. `buf` owns the result.
    fn freshTempDir(self: *CaskInstaller, buf: []u8, kind: []const u8, token: []const u8) ![]const u8 {
        var nonce: [16]u8 = undefined;
        self.io.randomSecure(&nonce) catch return error.InstallFailed;
        const path = std.mem.print(buf, "{s}/tmp/cask_{s}_{s}_{s}", .{
            self.prefix, kind, token, std.fmt.bytesToHex(nonce, .lower),
        }) catch return error.InstallFailed;
        std.Io.Dir.createDirAbsolute(self.io, path, std.Io.File.Permissions.fromMode(0o700)) catch
            return error.InstallFailed;
        return path;
    }

    /// Whether the regular files under `root` total at most `limit` bytes.
    /// Symlinks are not followed. A directory that cannot be opened is
    /// skipped, as `ditto` cannot copy it either; any other failure to read
    /// the volume counts as over budget.
    fn volumeWithin(self: *CaskInstaller, root: []const u8, limit: u64) bool {
        var dir = std.Io.Dir.openDirAbsolute(self.io, root, .{ .iterate = true }) catch return false;
        defer dir.close(self.io);
        var walker = dir.walkSelectively(self.allocator) catch return false;
        defer {
            // deinit frees memory only; an early return leaves entered dirs open.
            if (walker.stack.items.len > 1) {
                for (walker.stack.items[1..]) |item| item.iter.reader.dir.close(self.io);
            }
            walker.deinit();
        }
        var total: u64 = 0;
        while (walker.next(self.io) catch return false) |entry| {
            switch (entry.kind) {
                .file => {
                    const st = entry.dir.statFile(self.io, entry.basename, .{ .follow_symlinks = false }) catch return false;
                    total +|= st.size;
                    if (total > limit) return false;
                },
                .directory => walker.enter(self.io, entry) catch |e| switch (e) {
                    error.AccessDenied, error.PermissionDenied => {},
                    else => return false,
                },
                else => {},
            }
        }
        return true;
    }

    /// Copy a tree out of a volume or stage. The source's ACLs and group or
    /// other write bits must not reach the install.
    fn copyTree(self: *CaskInstaller, src: []const u8, dst: []const u8) !void {
        const copy_argv = [_][]const u8{ system_tools.ditto, "--noacl", src, dst };
        child_mod.runOrFail(self.io, self.allocator, &copy_argv) catch return error.InstallFailed;
        const mode_argv = [_][]const u8{ system_tools.chmod, "-R", "go-w", dst };
        child_mod.runOrFail(self.io, self.allocator, &mode_argv) catch return error.InstallFailed;
    }

    /// A volume with no bundle: keep the entries the binary stanzas name under
    /// the Caskroom (the volume is unmounted on return) and link from there.
    fn placeBinariesOnly(self: *CaskInstaller, stage: []const u8, cask: *const Cask, entries: []const BinaryEntry) ![]const u8 {
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, cask.token, cask.version }) catch
            return error.InstallFailed;
        // A leftover copy may be partial or stale (a killed run, a forced
        // reinstall), so the entries are copied fresh.
        self.wipeCaskroomVersion(cask);
        if (!try self.keepStageCopy(cask, stage, "", entries)) return error.NothingToPlace;
        errdefer self.wipeCaskroomVersion(cask);
        return (try self.linkStanzas(cask, null, caskroom_ver, entries)) orelse error.InstallFailed;
    }

    fn installDmg(self: *CaskInstaller, dmg_path: []const u8, app_dir: []const u8, cask: *const Cask) ![]const u8 {
        // A token-derived path is guessable, so it can be planted and then
        // adopted - mounted over, and removed on teardown.
        var mount_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const mount_point = try self.freshTempDir(&mount_buf, "mount", cask.token);

        var copy_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var copy_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var copy_dir: ?[]const u8 = null;
        defer if (copy_dir) |dir| std.Io.Dir.cwd().deleteTree(self.io, dir) catch {};

        // Unmount on any exit, also after a failed attach: hdiutil can exit
        // non-zero with the volume mounted, and the empty directory must go.
        // The kernel reaps stuck mounts on reboot if both fail.
        defer {
            detachMount(self.io, self.allocator, mount_point, child_mod);
            std.Io.Dir.deleteDirAbsolute(self.io, mount_point) catch {};
        }
        // As Homebrew does, mount a copy without the license: malt must not
        // agree to it for the user. The copy holds the same bytes, so it
        // does not change what the volume can hold.
        const image = if (try hasEmbeddedLicense(self.io, dmg_path)) blk: {
            copy_dir = try self.freshTempDir(&copy_dir_buf, "convert", cask.token);
            const copy = try std.mem.print(&copy_path_buf, "{s}/image.dmg", .{copy_dir.?});
            copyWithoutLicense(self.io, dmg_path, copy, if (self.put_back) null else signals.isInterrupted) catch |e| return copyFailure(e);
            // The copy runs in-process, so no child stops on Ctrl-C.
            if (!self.put_back and signals.isInterrupted()) return error.UserInterrupted;
            self.license_skipped = true;
            break :blk copy;
        } else dmg_path;
        attachDmg(self.io, self.allocator, image, mount_point, self.attach_waits_ms, !self.put_back, child_mod) catch |e|
            return if (e == error.UserInterrupted) error.UserInterrupted else error.InstallFailed;

        // A read-only mount is the staged tree here; a step that writes into
        // it fails loudly, as it would on any read-only stage.
        try self.preflight(cask, mount_point);
        // Nothing vouches for unpinned bytes, so bound what the volume holds,
        // as the zip path does.
        if (artifactIntegrity(cask.sha256) == .transport_only and !self.volumeWithin(mount_point, self.unverified_zip_budget))
            return error.InstallFailed;

        // Find the .app bundle name (from JSON artifacts or by scanning mount point).
        // app_name_buf owns the fallback name past iterator teardown.
        var app_name_buf: [256]u8 = undefined;
        // A helper beside the bundle is unmounted with the volume unless the
        // stage is copied first.
        const stanzas = try self.binaryStanzas(cask);
        defer if (stanzas) |e| self.allocator.free(e);
        // A declared or restored bundle wins; a stray .app on a binary-only
        // volume must not replace an installed one.
        const bundle_name = try self.placedBundleName(cask, mount_point, &app_name_buf);
        if (bundle_name == null) if (stanzas) |entries| if (hasCaskroomBinary(entries))
            return self.placeBinariesOnly(mount_point, cask, entries);
        const app_name = bundle_name orelse
            findAppInDir(self.io, mount_point, &app_name_buf) orelse
            return error.NothingToPlace;
        // A found bundle is a guess: not on a restore whose row placed none,
        // and not when the stanzas name another one.
        if (bundle_name == null and (self.restoring or appdirStanzasExclude(stanzas, app_name))) return error.NothingToPlace;
        return self.promoteBundle(mount_point, app_name, app_dir, cask, stanzas);
    }

    fn installZip(self: *CaskInstaller, zip_path: []const u8, app_dir: []const u8, cask: *const Cask) ![]const u8 {
        // A token-derived path is guessable, so it can be planted and then
        // extracted through.
        var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const extract_dir = try self.freshTempDir(&tmp_buf, "extract", cask.token);
        // temp extract dir; leftover tolerated if teardown races.
        defer std.Io.Dir.cwd().deleteTree(self.io, extract_dir) catch {};

        // Hold the directory itself and make it the child's cwd. `fchdir`
        // anchors ditto to the created inode, closing the check/use gap that a
        // later pathname replacement would otherwise reopen.
        const extract_handle = std.Io.Dir.openDirAbsolute(self.io, extract_dir, .{
            .follow_symlinks = false,
        }) catch return error.InstallFailed;
        defer extract_handle.close(self.io);

        // unzip reads a wildcard in the archive's file name as a pattern. The
        // pattern can open a different cached file than the one checked.
        if (unzipReadsArchive(cask) and zipNameIsPattern(zip_path)) return error.InstallFailed;
        // Nothing vouches for unpinned bytes, so bound what they inflate to.
        // Pinned casks skip this pass because the digest check covers their bytes.
        if (artifactIntegrity(cask.sha256) == .transport_only)
            archive_mod.checkZipExpansion(self.io, zip_path, self.unverified_zip_budget) catch return error.InstallFailed;

        var argv_buf: [6][]const u8 = undefined;
        child_mod.runOrFailInDir(self.io, self.allocator, zipExtractArgv(&argv_buf, cask.nested_container != null, zip_path), extract_handle) catch
            return error.InstallFailed;

        if (cask.nested_container) |nested| {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try std.mem.print(&path_buf, "{s}/{s}", .{ extract_dir, nested });
            var source = try confined_source.openFile(self.io, self.allocator, extract_dir, path, .read_only);
            defer source.deinit(self.io);
            return switch (artifactTypeFromUrl(nested)) {
                .tar_gz, .tar_xz => |kind| self.installTarball(source.path, app_dir, cask, kind),
                else => error.InstallFailed,
            };
        }

        return self.placeExtracted(extract_dir, app_dir, cask);
    }

    /// Dispatch a freshly-extracted zip to its placement strategy. Public so
    /// the dispatch is exercisable in tests without driving ditto extraction
    /// or the network. Returns the path recorded as `app_path`.
    pub fn placeExtracted(self: *CaskInstaller, extract_dir: []const u8, app_dir: []const u8, cask: *const Cask) ![]const u8 {
        try self.preflight(cask, extract_dir);

        // Rollback re-sources the stanzas via this override (the synthetic
        // cask's JSON is empty); a fresh install collects them from the JSON.
        if (self.font_entries_override) |entries| {
            return self.installFontArtifacts(extract_dir, cask, entries);
        }

        // Font casks carry one `font` stanza per file and no `.app`; route
        // them to the leaf before the .app demand below. Everything else
        // falls through to the unchanged bundle-promotion path.
        if (try cask_font.collectFontArtifacts(self.allocator, cask.parsed.value.object)) |entries| {
            defer self.allocator.free(entries);
            return self.installFontArtifacts(extract_dir, cask, entries);
        }

        // A bare executable and nothing else, as the tarball path already
        // handles. The stage is deleted on return, so the binary is kept
        // under the Caskroom and linked from there. A cask that places a
        // bundle takes the path below; `install` links its binaries once the
        // bundle is placed.
        const stanzas = try self.binaryStanzas(cask);
        defer if (stanzas) |e| self.allocator.free(e);
        var app_name_buf: [256]u8 = undefined;
        const bundle_name = try self.placedBundleName(cask, extract_dir, &app_name_buf);
        if (bundle_name == null) if (stanzas) |entries| if (hasCaskroomBinary(entries)) {
            var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const caskroom_ver = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, cask.token, cask.version }) catch
                return error.InstallFailed;
            std.Io.Dir.cwd().createDirPath(self.io, caskroom_ver) catch return error.InstallFailed;
            // Nothing else reclaims the copy if a link below fails.
            errdefer self.wipeCaskroomVersion(cask);
            try self.copyTree(extract_dir, caskroom_ver);
            return (try self.linkStanzas(cask, null, caskroom_ver, entries)) orelse error.InstallFailed;
        };

        const app_name = bundle_name orelse
            findAppInDir(self.io, extract_dir, &app_name_buf) orelse
            return error.NothingToPlace;
        return self.promoteBundle(extract_dir, app_name, app_dir, cask, stanzas);
    }

    /// The bundle this install places, when known before the stage is read:
    /// the one the cask declares, or on a rollback (whose synthetic cask
    /// declares nothing) the one the stage holds - but only when the row
    /// says the outgoing version placed a bundle. A binary-only cask's
    /// archive may carry a `.app` that was never meant to be installed.
    fn placedBundleName(self: *CaskInstaller, cask: *const Cask, stage: []const u8, buf: []u8) CaskError!?[]const u8 {
        if (parseAppName(cask.parsed.value.object)) |name| return name;
        if (!self.restoring) return null;
        if (lookupInstalledChecked(self.db, cask.token) catch return error.InstallFailed) |*cur| {
            var bin_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const bin_dir = std.mem.print(&bin_buf, "{s}/bin/", .{self.prefix}) catch return null;
            if (std.mem.startsWith(u8, cur.appPath() orelse "", bin_dir)) return null;
        }
        return findAppInDir(self.io, stage, buf);
    }

    /// Copy `<stage>/<app_name>` to `<app_dir>/<app_name>`, keeping under
    /// the Caskroom whatever the `binary` stanzas link from the stage.
    /// Returns the placed bundle path, owned by the caller.
    fn promoteBundle(
        self: *CaskInstaller,
        stage: []const u8,
        app_name: []const u8,
        app_dir: []const u8,
        cask: *const Cask,
        stanzas: ?[]const BinaryEntry,
    ) ![]const u8 {
        var src_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const src_app = std.mem.print(&src_buf, "{s}/{s}", .{ stage, app_name }) catch
            return error.InstallFailed;
        // A bundle that is a link would copy whatever it points at.
        const top = std.Io.Dir.cwd().statFile(self.io, src_app, .{ .follow_symlinks = false }) catch return error.InstallFailed;
        if (top.kind == .sym_link) return error.InstallFailed;

        // Before the bundle moves, so a failed copy leaves nothing placed.
        const kept_copy = try self.keepStageCopy(cask, stage, app_name, stanzas orelse &.{});
        errdefer if (kept_copy) self.wipeCaskroomVersion(cask);

        const dst_app = try self.allocator.print("{s}/{s}", .{ app_dir, app_name });
        errdefer self.allocator.free(dst_app);

        // A link in a parent of the name would send the delete and the copy elsewhere.
        sandbox.validateWriteDir(self.io, dst_app, app_dir, app_dir) catch return error.InstallFailed;
        try self.placeBundle(src_app, dst_app, true);
        return dst_app;
    }

    /// Place a bundle over `dst`. The old app goes first, so versions never
    /// mix. A failed copy takes its own debris away only when nothing of the
    /// old app was left behind: what stays is the old version's, as before.
    fn placeBundle(self: *CaskInstaller, src: []const u8, dst: []const u8, comptime full_copy: bool) !void {
        self.removeApp(dst);
        // A link that the delete could not remove would send the copy elsewhere.
        if (isLink(self.io, dst)) return error.InstallFailed;
        const old_gone = goneOrEmptyDir(self.io, dst);
        errdefer if (old_gone) self.removeApp(dst);
        if (full_copy) {
            try self.copyTree(src, dst);
        } else {
            const argv = [_][]const u8{ system_tools.ditto, src, dst };
            child_mod.runOrFail(self.io, self.allocator, &argv) catch return error.InstallFailed;
        }
    }

    /// Delete an app bundle. A read-only entry inside it stops the first
    /// delete, so a second try follows a chmod. `-P` keeps chmod on links, and
    /// its output is captured, so a file it cannot change is not reported.
    fn removeApp(self: *CaskInstaller, path: []const u8) void {
        // A path such as `.` names a directory, not one app.
        if (namesDirectory(path)) return;
        const cwd = std.Io.Dir.cwd();
        cwd.deleteTree(self.io, path) catch {};
        if (goneOrEmptyDirExact(self.io, path)) return;
        const argv = [_][]const u8{ system_tools.chmod, "-R", "-P", "u+rwx", path };
        if (child_mod.run(self.io, self.allocator, &argv)) |report| report.deinit(self.allocator) else |_| {}
        cwd.deleteTree(self.io, path) catch {};
    }

    /// Copy the top-level stage entries the caskroom-rooted stanzas live
    /// under to `Caskroom/<token>/<version>`: the root a relative `binary`
    /// source resolves against once the zip stage is deleted or the dmg
    /// detached. Only those entries, never the whole stage: the bundle is
    /// linked from where it lands, a dmg volume carries dot-directories no
    /// stanza names, and a symlinked entry can host no link source. Nothing
    /// is deleted inside the copy, so a planted symlink cannot redirect a
    /// removal. Returns whether a copy was made.
    fn keepStageCopy(self: *CaskInstaller, cask: *const Cask, stage: []const u8, app_name: []const u8, entries: []const BinaryEntry) !bool {
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, cask.token, cask.version }) catch
            return error.InstallFailed;
        const bundle_top = firstComponent(app_name);
        var copied = false;
        errdefer if (copied) self.wipeCaskroomVersion(cask);
        for (entries) |e| {
            var top_buf: [256]u8 = undefined;
            // A script runs its payload by Caskroom path; keep the entry it names.
            const from_script = isContentWrapper(e);
            // A damaged side-car entry has no script to read; it keeps nothing.
            const top = if (from_script)
                contentStageEntry(wrapperScript(e.wrapper.?) orelse continue, cask) orelse continue
            else if (linksFromCaskroom(e.source))
                try self.stageEntryOf(stage, e.source, &top_buf)
            else
                continue;
            if (std.mem.eql(u8, top, bundle_top) or !path_component.isPathComponent(top)) continue;
            var dst_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dst = std.mem.print(&dst_buf, "{s}/{s}", .{ caskroom_ver, top }) catch return error.InstallFailed;
            if (std.Io.Dir.accessAbsolute(self.io, dst, .{})) |_| continue else |_| {}
            var src_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const src = std.mem.print(&src_buf, "{s}/{s}", .{ stage, top }) catch return error.InstallFailed;
            // A name read from free-form script text may be no stage entry at all.
            const st = std.Io.Dir.cwd().statFile(self.io, src, .{ .follow_symlinks = false }) catch
                if (from_script) continue else return error.InstallFailed;
            if (st.kind == .sym_link) return error.InstallFailed;
            if (!copied) {
                std.Io.Dir.cwd().createDirPath(self.io, caskroom_ver) catch return error.InstallFailed;
                copied = true;
            }
            try self.copyTree(src, dst);
        }
        return copied;
    }

    /// The top-level stage entry a caskroom-rooted source lives under: its
    /// first component, or for a bare name the first component of where
    /// the stage holds it. A name the stage lacks is the missing helper
    /// `install` refuses to ship without.
    fn stageEntryOf(self: *CaskInstaller, stage: []const u8, source: []const u8, buf: []u8) ![]const u8 {
        if (std.mem.findScalar(u8, source, '/') != null) return firstComponent(source);
        const found = (findFileInTree(self.io, self.allocator, stage, source) catch null) orelse return error.InstallFailed;
        defer self.allocator.free(found);
        const rel = found[stage.len + 1 ..];
        const top = firstComponent(rel);
        if (top.len > buf.len) return error.InstallFailed;
        @memcpy(buf[0..top.len], top);
        return buf[0..top.len];
    }

    /// Font branch of the zip dispatch. Wires the installer's environ,
    /// prefix, and Caskroom layout to the leaf, which owns all font-
    /// specific policy (destination, sanitization, manifest format).
    /// Places every artifact, persists the placed-paths manifest under
    /// `Caskroom/<token>/<version>/`, and returns that manifest path —
    /// recorded as `app_path` so uninstall reads it back. Caller owns the
    /// returned slice.
    fn installFontArtifacts(
        self: *CaskInstaller,
        extract_dir: []const u8,
        cask: *const Cask,
        entries: []const cask_font.FontEntry,
    ) ![]const u8 {
        var fonts_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const env_home = std.process.Environ.getPosix(self.environ, "HOME");
        const fonts_dir = cask_font.resolveFontsDir(self.prefix, env_home, &fonts_buf);

        const manifest = try cask_font.placeFonts(self.io, self.allocator, extract_dir, fonts_dir, entries);
        defer self.allocator.free(manifest);

        // Create Caskroom/<token>/<version>/ before the manifest write,
        // mirroring recordCaskroom's ordering.
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{
            self.prefix, cask.token, cask.version,
        }) catch return error.InstallFailed;

        const manifest_path = try self.allocator.print("{s}/{s}", .{ caskroom_ver, cask_font.MANIFEST_NAME });
        errdefer self.allocator.free(manifest_path);
        try cask_font.writeManifest(self.io, manifest_path, manifest);

        // Persist the stanzas next to the cached artifact so a later rollback
        // restores them offline. Best-effort: a failed sidecar only degrades a
        // future rollback, never this install (as with recordCaskVersion).
        self.writeSpec(cask.token, cask.version, ".fonts", entries) catch {};

        return manifest_path;
    }

    /// Per-version sidecar of the placed stanzas, co-located with the
    /// cached artifact at `<cache>/Cask/<token>-<version>.<ext>`. It
    /// lets `reinstallFromHistory` re-place them offline without the cask
    /// JSON, which the synthetic rollback cask lacks. Format: one
    /// `source\ttarget` line per stanza; a tab-less line has no rename target.
    /// A binary list with a `command_wrapper` is a `\x00json` line, then the
    /// entries as JSON, because the line form cannot keep env and args.
    /// Sanitization still runs at placement, so the persisted strings are
    /// re-validated there rather than trusted here.
    pub fn Spec(comptime Entry: type) type {
        return struct {
            bytes: []u8,
            entries: []Entry,
            json: ?std.json.Parsed([]Entry) = null,

            pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                if (self.json) |*parsed| parsed.deinit() else allocator.free(self.entries);
                allocator.free(self.bytes);
            }
        };
    }
    pub const FontSpec = Spec(cask_font.FontEntry);
    pub const BinarySpec = Spec(BinaryEntry);

    fn specPath(self: *CaskInstaller, token: []const u8, version: []const u8, ext: []const u8, buf: []u8) ![]const u8 {
        return std.mem.print(buf, "{s}/Cask/{s}-{s}{s}", .{ self.cache_dir, token, version, ext });
    }

    fn writePkgSpec(self: *CaskInstaller, cask: *const Cask) !void {
        const artifacts = cask.parsed.value.object.get("artifacts") orelse return;
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, .{ .url = cask.url, .artifacts = artifacts }, .{});
        defer self.allocator.free(bytes);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try atomic.atomicWriteFile(self.io, try self.specPath(cask.token, cask.version, ".pkg-spec", &buf), bytes);
    }

    fn readPkgSpec(self: *CaskInstaller, token: []const u8, version: []const u8) !?[]u8 {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try self.specPath(token, version, ".pkg-spec", &buf);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null, // History recorded before PKG sidecars.
            else => return err,
        };
    }

    fn writeGitSpec(self: *CaskInstaller, cask: *const Cask) !void {
        const url_specs = cask.parsed.value.object.get("url_specs") orelse return;
        // Served from the cache: no commit is known, so no rollback is offered.
        if (self.git_commit_len == 0) return;
        const commit = self.git_commit_buf[0..self.git_commit_len];
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, .{ .url_specs = url_specs, .commit = commit }, .{});
        defer self.allocator.free(bytes);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try atomic.atomicWriteFile(self.io, try self.specPath(cask.token, cask.version, ".git-spec", &buf), bytes);
    }

    fn readGitSpec(self: *CaskInstaller, token: []const u8, version: []const u8) !?std.json.Parsed(std.json.Value) {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try self.specPath(token, version, ".git-spec", &buf);
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(bytes);
        return try std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{ .allocate = .alloc_always });
    }

    /// Record the stanzas this install linked, so a rollback re-links them
    /// offline. Rollback's own override is recorded back as-is.
    fn writeLinkedBinarySpec(self: *CaskInstaller, cask: *const Cask) !void {
        const entries = (try self.binaryStanzas(cask)) orelse return;
        defer self.allocator.free(entries);
        for (entries) |entry| if (entry.wrapper != null) {
            const json = try std.json.Stringify.valueAlloc(self.allocator, entries, .{});
            defer self.allocator.free(json);
            const bytes = try self.allocator.print("\x00json\n{s}", .{json});
            defer self.allocator.free(bytes);
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try self.specPath(cask.token, cask.version, ".binaries", &buf);
            try atomic.atomicWriteFile(self.io, path, bytes);
            return;
        };
        if (entries.len != 0) try self.writeSpec(cask.token, cask.version, ".binaries", entries);
    }

    fn writeSpec(self: *CaskInstaller, token: []const u8, version: []const u8, ext: []const u8, entries: anytype) !void {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try self.specPath(token, version, ext, &path_buf);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);
        for (entries) |e| {
            try bytes.appendSlice(self.allocator, e.source);
            if (e.target) |t| {
                try bytes.append(self.allocator, '\t');
                try bytes.appendSlice(self.allocator, t);
            }
            try bytes.append(self.allocator, '\n');
        }

        if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(self.io, dir);
        try atomic.atomicWriteFile(self.io, path, bytes.items);
    }

    /// Read the sidecar for `(token, version)`, or null when none was written
    /// (a cask without that stanza kind, or a pre-sidecar install). Entries
    /// borrow the returned `bytes`, or the JSON arena for the JSON form;
    /// free both via `deinit`.
    pub fn readFontSpec(self: *CaskInstaller, token: []const u8, version: []const u8) !?FontSpec {
        return self.readSpec(cask_font.FontEntry, token, version, ".fonts");
    }

    pub fn readBinarySpec(self: *CaskInstaller, token: []const u8, version: []const u8) !?BinarySpec {
        return self.readSpec(BinaryEntry, token, version, ".binaries");
    }

    fn readSpec(self: *CaskInstaller, comptime Entry: type, token: []const u8, version: []const u8, ext: []const u8) !?Spec(Entry) {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try self.specPath(token, version, ext, &path_buf);

        const file = std.Io.Dir.openFileAbsolute(self.io, path, .{}) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        defer file.close(self.io);

        const stat = try file.stat(self.io);
        const bytes = try self.allocator.alloc(u8, stat.size);
        errdefer self.allocator.free(bytes);
        const n = try file.readPositionalAll(self.io, bytes, 0);
        const data = bytes[0..n];
        // The NUL marker cannot collide with the legacy line-based paths.
        if (Entry == BinaryEntry and std.mem.startsWith(u8, data, "\x00json\n")) {
            const parsed = try std.json.parseFromSlice([]Entry, self.allocator, data[6..], .{});
            return .{ .bytes = bytes, .entries = parsed.value, .json = parsed };
        }

        var count: usize = 0;
        var counter = std.mem.splitScalar(u8, data, '\n');
        while (counter.next()) |line| {
            if (line.len != 0) count += 1;
        }

        const entries = try self.allocator.alloc(Entry, count);
        errdefer self.allocator.free(entries);

        var i: usize = 0;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.findScalar(u8, line, '\t')) |t| {
                entries[i] = .{ .source = line[0..t], .target = line[t + 1 ..] };
            } else {
                entries[i] = .{ .source = line, .target = null };
            }
            i += 1;
        }

        return .{ .bytes = bytes, .entries = entries };
    }

    /// Install a tarball cask. Two shapes are supported:
    ///   1. `binary` artifacts — extract into `Caskroom/<token>/<version>/`
    ///      and symlink the first `binary` entry into `<prefix>/bin/`.
    ///   2. `app` artifacts — extract and promote the `.app` to `app_dir`,
    ///      mirroring the zip path for the rare tarball-wrapped bundle.
    ///
    /// Only the decompressor differs between gzip and xz; everything after
    /// extraction is identical, so both share this path.
    ///
    /// Returns the bin symlink for binary casks, the `.app` path for app
    /// casks — whichever the uninstaller needs to remove later.
    fn installTarball(
        self: *CaskInstaller,
        archive_path: []const u8,
        app_dir: []const u8,
        cask: *const Cask,
        artifact_type: ArtifactType,
    ) ![]const u8 {
        // Caskroom/<token>/<version>/ doubles as the extraction root so
        // the extracted payload is already at its final home — binaries
        // then just need a stable symlink off `<prefix>/bin/`.
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{
            self.prefix, cask.token, cask.version,
        }) catch return error.InstallFailed;
        std.Io.Dir.cwd().createDirPath(self.io, caskroom_ver) catch return error.InstallFailed;

        (switch (artifact_type) {
            .tar_gz => archive_mod.extractTarGz(self.io, archive_path, caskroom_ver),
            .tar_xz => archive_mod.extractTarXzFile(self.io, archive_path, caskroom_ver),
            else => return error.InstallFailed,
        }) catch return error.InstallFailed;
        // The stage is the Caskroom dir itself, so nothing else reclaims it
        // when anything after extraction fails; the token dir goes too when
        // this was its only version.
        errdefer self.wipeCaskroomVersion(cask);
        try self.preflight(cask, caskroom_ver);

        // Same precedence as the zip dispatch: fonts first (they carry no
        // `.app` and no `binary`), then binaries, then a wrapped bundle.
        if (self.font_entries_override) |entries| {
            return self.installFontArtifacts(caskroom_ver, cask, entries);
        }
        if (try cask_font.collectFontArtifacts(self.allocator, cask.parsed.value.object)) |entries| {
            defer self.allocator.free(entries);
            return self.installFontArtifacts(caskroom_ver, cask, entries);
        }

        const stanzas = try self.binaryStanzas(cask);
        defer if (stanzas) |e| self.allocator.free(e);
        var app_name_buf: [256]u8 = undefined;
        const bundle_name = try self.placedBundleName(cask, caskroom_ver, &app_name_buf);
        if (bundle_name == null) if (stanzas) |entries| if (hasCaskroomBinary(entries))
            return (try self.linkStanzas(cask, null, caskroom_ver, entries)) orelse error.InstallFailed;

        // Fallback: .app inside a tar.gz (uncommon but valid). Reuse the
        // zip path's "promote .app to app_dir" shape; the stage already is
        // the Caskroom dir, so a helper beside the bundle links from there
        // without a copy.
        const app_name = bundle_name orelse
            findAppInDir(self.io, caskroom_ver, &app_name_buf) orelse
            return error.NothingToPlace;

        var src_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const src_app = std.mem.print(&src_buf, "{s}/{s}", .{ caskroom_ver, app_name }) catch
            return error.InstallFailed;

        const dst_app = try self.allocator.print("{s}/{s}", .{ app_dir, app_name });
        errdefer self.allocator.free(dst_app);

        // A link in a parent of the name would send the delete and the copy elsewhere.
        sandbox.validateWriteDir(self.io, dst_app, app_dir, app_dir) catch return error.InstallFailed;
        try self.placeBundle(src_app, dst_app, false);
        // The duplicate bundle under the Caskroom is only wasted disk, so
        // reclaiming it never fails an install whose bundle is in place. A
        // nested name is left alone: its parent could be an archive symlink
        // and the removal would follow it.
        if (std.mem.findScalar(u8, app_name, '/') == null) deleteAppTree(self.io, src_app);
        return dst_app;
    }

    /// The `binary` stanzas to place: rollback's override, else the cask
    /// JSON. Caller owns the slice.
    fn binaryStanzas(self: *CaskInstaller, cask: *const Cask) !?[]BinaryEntry {
        if (self.binary_entries_override) |o| return try self.allocator.dupe(BinaryEntry, o);
        return collectBinaryArtifacts(self.allocator, cask.parsed.value.object);
    }

    /// Link every binary of an app cask once its bundle sits at `app_path`:
    /// `$APPDIR/...` sources from the bundle, the rest from the Caskroom copy
    /// of its stage. Public so the pass is testable without ditto.
    pub fn linkPlacedBinaries(self: *CaskInstaller, cask: *const Cask, app_path: []const u8) !void {
        const entries = (try self.binaryStanzas(cask)) orelse return;
        defer self.allocator.free(entries);
        var caskroom_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&caskroom_buf, "{s}/Caskroom/{s}/{s}", .{ self.prefix, cask.token, cask.version }) catch
            return error.InstallFailed;
        if (try self.linkStanzas(cask, app_path, caskroom_ver, entries)) |first| self.allocator.free(first);
    }

    /// Link every stanza, each against its own root, unwinding them all if
    /// one fails, and record every link under the Caskroom so `uninstall`
    /// removes them all: `app_path` can carry only one. One pass for both
    /// roots because the manifest is written with replace semantics.
    /// Returns the first link (owned by the caller), or null when no stanza
    /// applied.
    fn linkStanzas(self: *CaskInstaller, cask: *const Cask, bundle: ?[]const u8, caskroom_ver: []const u8, entries: []const BinaryEntry) !?[]const u8 {
        var manifest: std.ArrayList(u8) = .empty;
        defer manifest.deinit(self.allocator);
        // A link this pass replaces is put back when a later stanza fails.
        var replaced: std.ArrayList(ReplacedLink) = .empty;
        defer {
            for (replaced.items) |r| {
                self.allocator.free(r.link);
                self.allocator.free(r.target);
            }
            replaced.deinit(self.allocator);
        }
        errdefer {
            var it = std.mem.splitScalar(u8, manifest.items, '\n');
            while (it.next()) |line| if (line.len != 0) std.Io.Dir.deleteFileAbsolute(self.io, line) catch {};
            var i = replaced.items.len;
            while (i > 0) {
                i -= 1;
                const r = replaced.items[i];
                std.Io.Dir.deleteFileAbsolute(self.io, r.link) catch {};
                std.Io.Dir.symLinkAbsolute(self.io, r.target, r.link, .{}) catch {};
            }
        }
        var first: ?[]const u8 = null;
        errdefer if (first) |f| self.allocator.free(f);
        for (entries) |e| {
            // A source inside the bundle - spelled `$APPDIR/X.app/...` or by
            // its staged name `X.app/...` - is linked from where the bundle
            // landed, as upstream's post-move symlink lets it resolve. With
            // no bundle placed it is a declaration this install cannot
            // honour, not a skip.
            const in_bundle = std.mem.startsWith(u8, e.source, appdir_var) or
                (bundle != null and std.mem.eql(u8, firstComponent(e.source), std.Io.Dir.path.basename(bundle.?)));
            const root = if (in_bundle) bundle orelse return error.InstallFailed else caskroom_ver;
            const root_kind: BinaryRoot = if (in_bundle) .bundle else .caskroom;
            const name = e.target orelse std.Io.Dir.path.basename(e.source);
            if (path_component.isPathComponent(name)) self.noteReplacedLink(&replaced, name);
            const link = if ((self.artifact_type_override orelse cask.artifactType()) == .pkg) pkg: {
                if (e.wrapper != null) continue;
                const dir = pkgBinaryRoot(cask.parsed.value.object, e.source) orelse continue;
                break :pkg try self.linkPkgBinary(cask.token, caskroom_ver, dir, e.source, name);
            } else if (e.wrapper) |options|
                try self.linkCommandWrapper(cask.token, caskroom_ver, root, root_kind, e.source, name, options)
            else
                try self.linkCaskBinary(cask.token, root, root_kind, e.source, name);
            try manifest.appendSlice(self.allocator, link);
            try manifest.append(self.allocator, '\n');
            if (first == null) first = link else self.allocator.free(link);
        }
        if (first == null) return null;

        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&path_buf, "{s}/Caskroom/{s}/{s}/{s}", .{
            self.prefix, cask.token, cask.version, LINKS_MANIFEST_NAME,
        }) catch return error.InstallFailed;
        if (self.caskroomLinked(cask)) return error.InstallFailed;
        cask_font.writeManifest(self.io, path, manifest.items) catch return error.InstallFailed;
        return first;
    }

    /// Remember the symlink at `<prefix>/bin/<name>`, if any, before it is replaced.
    /// Best effort: a failure here only means that link is not restored.
    fn noteReplacedLink(self: *CaskInstaller, list: *std.ArrayList(ReplacedLink), name: []const u8) void {
        const link = self.allocator.print("{s}/bin/{s}", .{ self.prefix, name }) catch return;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.readLinkAbsolute(self.io, link, &buf) catch {
            self.allocator.free(link);
            return;
        };
        const target = self.allocator.dupe(u8, buf[0..n]) catch {
            self.allocator.free(link);
            return;
        };
        list.append(self.allocator, .{ .link = link, .target = target }) catch {
            self.allocator.free(link);
            self.allocator.free(target);
        };
    }

    /// What a `binary` source resolves against: the Caskroom copy of the
    /// stage, or the bundle an app cask just placed.
    const BinaryRoot = enum { caskroom, bundle };

    /// Resolve the source path of a `binary` artifact. Four shapes
    /// appear in the wild:
    ///   - Bare name (`copilot`) — walk the extraction tree.
    ///   - Relative path (`darwin-arm64/btp`) — join to the extraction
    ///     root; matches the `Caskroom/<token>/<version>/` layout.
    ///   - Homebrew `$HOMEBREW_PREFIX/...` absolute path — rewrite the
    ///     prefix to malt's active one; the tail already points at the
    ///     extracted file since Caskroom lives under the prefix.
    ///   - `$APPDIR/<Name>.app/...` - inside the bundle at `root`, and only
    ///     that bundle; the other shapes never resolve against a bundle.
    /// Returned slice is owned by the caller.
    fn resolveCaskBinaryPath(self: *CaskInstaller, root: []const u8, root_kind: BinaryRoot, src: []const u8) ![]u8 {
        if (root_kind == .bundle) {
            const rel = if (std.mem.startsWith(u8, src, appdir_var)) src[appdir_var.len..] else src;
            if (!path_component.isRelativeSubpath(rel)) return error.InstallFailed;
            // Second line of defence, as below: a stanza naming a neighbour
            // bundle would otherwise be opened read-write and chmod'd.
            const bundle_name = rel[0 .. std.mem.findScalar(u8, rel, '/') orelse rel.len];
            if (!std.mem.eql(u8, bundle_name, std.Io.Dir.path.basename(root))) return error.InstallFailed;
            const app_dir = std.Io.Dir.path.dirname(root) orelse return error.InstallFailed;
            return try self.allocator.print("{s}/{s}", .{ app_dir, rel });
        }
        if (std.mem.startsWith(u8, src, appdir_var)) return error.InstallFailed;
        const env_prefix = "$HOMEBREW_PREFIX/";
        if (std.mem.startsWith(u8, src, env_prefix)) {
            const rel = src[env_prefix.len..];
            // Second line of defence: `parseCask` already screened this, but the
            // resolved path is opened read-write and chmod 0755'd, so the sink
            // does not lean on an upstream guard.
            if (!path_component.isRelativeSubpath(rel)) return error.InstallFailed;
            return try self.allocator.print(
                "{s}/{s}",
                .{ self.prefix, rel },
            );
        }
        if (std.mem.findScalar(u8, src, '/') != null) {
            if (!path_component.isRelativeSubpath(src)) return error.InstallFailed;
            return try self.allocator.print("{s}/{s}", .{ root, src });
        }
        return (findFileInTree(self.io, self.allocator, root, src) catch null) orelse
            error.InstallFailed;
    }

    /// Resolve `src_name` inside `root`, chmod +x, and symlink it at
    /// `<prefix>/bin/<link_name>`. `src_name` and `link_name` diverge when
    /// the cask uses the `binary [..., {target: ...}]` rename form. Returns
    /// the symlink path, which the caller records so `uninstall` knows what
    /// to remove.
    fn linkCaskBinary(
        self: *CaskInstaller,
        cask_token: []const u8,
        root: []const u8,
        root_kind: BinaryRoot,
        src_name: []const u8,
        link_name: []const u8,
    ) ![]const u8 {
        const candidate = try self.resolveCaskBinaryPath(root, root_kind, src_name);
        defer self.allocator.free(candidate);
        return self.linkResolvedBinary(cask_token, root, candidate, link_name);
    }

    /// `linkCaskBinary` for a source already resolved to `candidate`.
    fn linkResolvedBinary(
        self: *CaskInstaller,
        cask_token: []const u8,
        root: []const u8,
        candidate: []const u8,
        link_name: []const u8,
    ) ![]const u8 {
        var source = confined_source.openFile(
            self.io,
            self.allocator,
            root,
            candidate,
            .read_write,
        ) catch return error.InstallFailed;
        defer source.deinit(self.io);

        // Archives sometimes land without the x-bit when built on CI.
        // chmod may fail on FUSE/NFS mounts; symlink still works if bit was set.
        source.file.setPermissions(self.io, std.Io.File.Permissions.fromMode(0o755)) catch {};

        return self.placeBinLink(cask_token, root, source.path, link_name);
    }

    /// PKG payloads can be root-owned. Open read-only, never chmod, and
    /// anchor the link in the version directory for the usual ownership checks.
    fn linkPkgBinary(self: *CaskInstaller, token: []const u8, room: []const u8, root: []const u8, path: []const u8, name: []const u8) ![]const u8 {
        if (!path_component.isPathComponent(name) or path_component.hasControlByte(name)) return error.InstallFailed;
        var source = try confined_source.openFile(self.io, self.allocator, root, path, .read_only);
        defer source.deinit(self.io);
        if (!confined_source.pathHasPrefix(source.path, root) or
            (try source.file.stat(self.io)).permissions.toMode() & 0o111 == 0) return error.InstallFailed;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const real_room = try std.Io.Dir.realPathFileAbsoluteAlloc(self.io, room, self.allocator);
        defer self.allocator.free(real_room);
        const anchor = try std.mem.print(&buf, "{s}/.pkg-{s}", .{ real_room, name });
        std.Io.Dir.symLinkAbsolute(self.io, source.path, anchor, .{}) catch |err| {
            if (err != error.PathAlreadyExists) return err;
            var old_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try std.Io.Dir.readLinkAbsolute(self.io, anchor, &old_buf);
            if (!std.mem.eql(u8, old_buf[0..n], source.path)) return error.InstallFailed;
            return self.placeBinLink(token, room, anchor, name);
        };
        errdefer std.Io.Dir.deleteFileAbsolute(self.io, anchor) catch {};
        return self.placeBinLink(token, room, anchor, name);
    }

    fn placeBinLink(self: *CaskInstaller, cask_token: []const u8, root: []const u8, target: []const u8, link_name: []const u8) ![]const u8 {
        // The link name is one entry in `<prefix>/bin`; a `target` carrying a
        // separator would delete and re-create somewhere else entirely.
        if (!path_component.isPathComponent(link_name)) return error.InstallFailed;

        var bin_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const bin_parent = std.mem.print(&bin_parent_buf, "{s}/bin", .{self.prefix}) catch
            return error.InstallFailed;
        std.Io.Dir.cwd().createDirPath(self.io, bin_parent) catch return error.InstallFailed;

        const link_path = try self.allocator.print("{s}/{s}", .{ bin_parent, link_name });
        errdefer self.allocator.free(link_path);

        // Second look at the same rule `checkLinkConflicts` applied: the
        // entry may have changed hands since.
        if (self.binEntryOwner(cask_token, root, link_path) == .foreign) return self.linkConflict(link_path);
        std.Io.Dir.cwd().deleteFile(self.io, link_path) catch {};
        std.Io.Dir.symLinkAbsolute(self.io, target, link_path, .{}) catch return error.InstallFailed;
        return link_path;
    }

    fn linkCommandWrapper(
        self: *CaskInstaller,
        token: []const u8,
        caskroom: []const u8,
        root: []const u8,
        root_kind: BinaryRoot,
        executable: []const u8,
        name: []const u8,
        options: std.json.Value,
    ) ![]const u8 {
        try validateWrapperOptions(options);
        if (!path_component.isPathComponent(name) or path_component.hasControlByte(name)) return error.InstallFailed;
        if (wrapperScript(options)) |script| return self.linkScriptWrapper(token, caskroom, name, script);
        const candidate = try self.resolveCaskBinaryPath(root, root_kind, executable);
        defer self.allocator.free(candidate);
        var source = try confined_source.openFile(self.io, self.allocator, root, candidate, .read_write);
        defer source.deinit(self.io);
        // Same as a plain binary: a mount that refuses chmod keeps the bit it has.
        source.file.setPermissions(self.io, std.Io.File.Permissions.fromMode(0o755)) catch {};

        // The API spells install paths as placeholders in env and args too.
        // Resolving the app dir creates it, so do that only when a value names it.
        var app_dir_buf: AppDirBuf = undefined;
        const app_dir = if (root_kind == .bundle)
            std.Io.Dir.path.dirname(root) orelse return error.InstallFailed
        else if (wrapperNamesAppDir(options))
            applicationsDir(self.io, self.environ, self.prefix, &app_dir_buf)
        else
            "";

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);
        // File contents only: installation never invokes an interpreter.
        try bytes.appendSlice(self.allocator, "#!/bin/sh\n");
        if (options.object.get("env")) |env| {
            var it = env.object.iterator();
            while (it.next()) |kv| {
                const value = try expandCaveats(self.allocator, kv.value_ptr.string, self.prefix, app_dir);
                defer self.allocator.free(value);
                try bytes.appendSlice(self.allocator, "export ");
                try bytes.appendSlice(self.allocator, kv.key_ptr.*);
                try bytes.append(self.allocator, '=');
                try appendShellWord(&bytes, self.allocator, value);
                try bytes.append(self.allocator, '\n');
            }
        }
        try bytes.appendSlice(self.allocator, "exec ");
        try appendShellWord(&bytes, self.allocator, source.path);
        if (options.object.get("args")) |args| {
            const values = if (args == .array) args.array.items else &.{args};
            for (values) |arg| {
                const value = try expandCaveats(self.allocator, arg.string, self.prefix, app_dir);
                defer self.allocator.free(value);
                try bytes.append(self.allocator, ' ');
                try appendShellWord(&bytes, self.allocator, value);
            }
        }
        try bytes.appendSlice(self.allocator, " \"$@\"\n");
        return self.placeWrapper(token, caskroom, name, bytes.items, source.path);
    }

    /// A cask-supplied script, with the install paths filled in. Nothing
    /// runs it here: it is file contents until the user calls the command.
    fn linkScriptWrapper(self: *CaskInstaller, token: []const u8, caskroom: []const u8, name: []const u8, script: []const u8) ![]const u8 {
        var app_dir_buf: AppDirBuf = undefined;
        const app_dir = if (std.mem.find(u8, script, "$APPDIR") != null)
            applicationsDir(self.io, self.environ, self.prefix, &app_dir_buf)
        else
            "";
        const body = try expandCaveats(self.allocator, script, self.prefix, app_dir);
        defer self.allocator.free(body);
        return self.placeWrapper(token, caskroom, name, body, null);
    }

    fn placeWrapper(self: *CaskInstaller, token: []const u8, caskroom: []const u8, name: []const u8, bytes: []const u8, payload: ?[]const u8) ![]const u8 {
        try std.Io.Dir.cwd().createDirPath(self.io, caskroom);
        const wrapper_name = try self.allocator.print(".malt-wrapper-{s}", .{name});
        defer self.allocator.free(wrapper_name);
        const path = try self.allocator.print("{s}/{s}", .{ caskroom, wrapper_name });
        defer self.allocator.free(path);
        if (payload) |p| if (std.mem.eql(u8, std.Io.Dir.path.basename(p), wrapper_name)) return error.InstallFailed;
        try atomic.atomicWriteFileMode(self.io, path, bytes, std.Io.File.Permissions.fromMode(0o755));
        // By its exact path: a name lookup walks the tree and can meet a
        // payload file with the same name first.
        return self.linkResolvedBinary(token, caskroom, path, name);
    }

    fn installPkg(self: *CaskInstaller, pkg_path: []const u8, cask: *const Cask) ![]const u8 {
        // The CLI gate already refused off a TTY and took the user's
        // confirmation, so sudo here has a terminal to prompt on. Inherit
        // stdio (not the captured `run`) so the password prompt and the
        // installer's progress reach the user live, not as a post-mortem dump.
        const argv = [_][]const u8{ system_tools.sudo, system_tools.installer, "-pkg", pkg_path, "-target", "/" };
        var xml: std.Io.Writer.Allocating = .init(self.allocator);
        defer xml.deinit();
        if (try pkgChoices(cask.parsed.value.object, &xml.writer)) {
            var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir = try self.freshTempDir(&tmp_buf, "choices", cask.token);
            defer std.Io.Dir.cwd().deleteTree(self.io, dir) catch {};
            const path = try self.allocator.print("{s}/choices.plist", .{dir});
            defer self.allocator.free(path);
            try cask_font.writeManifest(self.io, path, xml.written());
            try self.pkg_run(self.io, &(argv ++ [_][]const u8{ "-applyChoiceChangesXML", path }));
        } else try self.pkg_run(self.io, &argv);
        try self.recordCaskroom(cask);
        // The package is on the host now; failing here would leave it with
        // no record to uninstall or roll back.
        self.linkPlacedBinaries(cask, pkg_path) catch {
            self.links_incomplete = true;
        };
        // PKG installs don't have a single app path — record the pkg location
        return self.allocator.print("{s}", .{pkg_path}) catch return error.OutOfMemory;
    }

    /// Public wrapper for isAppRunning (used by uninstall.zig).
    pub fn isAppRunningPub(io: std.Io, app_path: []const u8) bool {
        return isAppRunning(io, app_path);
    }

    fn recordCaskroom(self: *CaskInstaller, cask: *const Cask) !void {
        // Create Caskroom/{token}/{version}/ to match Homebrew layout
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const caskroom_ver = std.mem.print(&buf, "{s}/Caskroom/{s}/{s}", .{
            self.prefix, cask.token, cask.version,
        }) catch return;
        // Best effort, but rollback reads a pkg's install from this dir.
        std.Io.Dir.cwd().createDirPath(self.io, caskroom_ver) catch {};
    }
};

/// Walk `root` looking for a regular file whose basename equals `name`
/// and return its absolute path (owned by the caller). tar.gz archives
/// often nest the binary one or two levels deep, so the installer can't
/// assume it sits at the extraction root. Returns null on no match.
pub fn findFileInTree(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    name: []const u8,
) !?[]u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var walker = dir.walk(allocator) catch return null;
    defer walker.deinit();

    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, std.Io.Dir.path.basename(entry.path), name)) continue;
        return try allocator.print("{s}/{s}", .{ root, entry.path });
    }
    return null;
}

/// Scan `dir_path` for a `.app` bundle and copy its name into `out_buf`.
/// Returns a slice of `out_buf` (owned by the caller) — the iterator's
/// internal entry buffer dies with the iterator, so the name must be
/// copied out before `dir.close()` fires. Returns null if no `.app`
/// exists, the directory can't be opened, or the name does not fit.
pub fn findAppInDir(io: std.Io, dir_path: []const u8, out_buf: []u8) ?[]const u8 {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind == .directory and std.mem.endsWith(u8, entry.name, ".app")) {
            if (entry.name.len > out_buf.len) return null;
            @memcpy(out_buf[0..entry.name.len], entry.name);
            return out_buf[0..entry.name.len];
        }
    }
    return null;
}

/// Compute the SHA256 of `file_path` as lowercase hex. Delegates to
/// the shared streaming helper so the chunk loop and buffer size are
/// defined in exactly one place.
pub fn hashFileSha256(io: std.Io, file_path: []const u8) ![64]u8 {
    return hash_mod.hashFileSha256Hex(io, file_path);
}

/// Verify `file_path` hashes to `expected` (lowercase hex). The literal
/// `"no_check"` skips verification — Homebrew's escape hatch for casks that
/// cannot be pinned (auto-updating installers).
///
/// An *absent* hash is not that escape hatch. Homebrew always emits `sha256`
/// for a cask, so a null here means a malformed or hostile manifest; treating
/// it as "verified" would silently drop every cask to transport-only integrity,
/// and `installPkg` hands the result to `sudo installer -target /`.
pub fn verifyFileSha256(io: std.Io, file_path: []const u8, expected: ?[]const u8) !void {
    const expected_hash = expected orelse return error.Sha256Missing;
    if (std.mem.eql(u8, expected_hash, "no_check")) return;

    const got = try hashFileSha256(io, file_path);
    // Cask manifest SHAs are public: constant-time here is for uniformity
    // across malt's SHA paths, not to close a live oracle.
    if (!hash_mod.eqlHex256(got, expected_hash)) return error.Sha256Mismatch;
}

/// unzip matches wildcards only in the archive's file name, so a pattern
/// in a directory name is harmless.
fn zipNameIsPattern(zip_path: []const u8) bool {
    return std.mem.findAny(u8, std.Io.Dir.path.basename(zip_path), "*?[]\\") != null;
}

/// unzip decodes a nested container, and it measures an unpinned ZIP.
fn unzipReadsArchive(cask: *const Cask) bool {
    return cask.nested_container != null or artifactIntegrity(cask.sha256) == .transport_only;
}

/// Nested containers may have a signature before the ZIP header (Steam).
/// unzip accepts these. ditto keeps macOS metadata for app ZIPs.
fn zipExtractArgv(buf: *[6][]const u8, nested: bool, zip_path: []const u8) []const []const u8 {
    if (nested) {
        // With a dummy password, an encrypted entry fails at once. unzip
        // does not wait for a password on the terminal.
        buf.* = .{ system_tools.unzip, "-q", "-o", "-P", "x", zip_path };
        return buf;
    }
    buf[0..4].* = .{ system_tools.ditto, "-xk", zip_path, "." };
    return buf[0..4];
}

test "only a wildcard in the ZIP file name is a pattern to unzip" {
    try std.testing.expect(zipNameIsPattern("/c/Cask/t-1.[0].zip"));
    try std.testing.expect(zipNameIsPattern("/c/Cask/t-1.0*.zip"));
    try std.testing.expect(zipNameIsPattern("/c/Cask/t-1\\0.zip"));
    try std.testing.expect(!zipNameIsPattern("/c[1]/Cask/t-1.0.zip"));
    try std.testing.expect(!zipNameIsPattern("/c/Cask/t-1.0.zip"));
}

test "a nested ZIP is decoded with a dummy password and a plain ZIP by ditto" {
    // Without a password, unzip waits on the terminal for an encrypted entry.
    var buf: [6][]const u8 = undefined;
    const nested = zipExtractArgv(&buf, true, "/c/a.zip");
    try std.testing.expectEqualStrings(system_tools.unzip, nested[0]);
    const pw = for (nested, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "-P")) break i;
    } else return error.TestUnexpectedResult;
    // The password value sits between the flag and the archive.
    try std.testing.expect(pw + 2 < nested.len);
    try std.testing.expectEqualStrings("/c/a.zip", nested[nested.len - 1]);

    var plain_buf: [6][]const u8 = undefined;
    const plain = zipExtractArgv(&plain_buf, false, "/c/a.zip");
    try std.testing.expectEqualStrings(system_tools.ditto, plain[0]);
    try std.testing.expectEqualStrings("/c/a.zip", plain[2]);
}

/// What backs a cask's artifact once it is off the wire — the mirror image of
/// `verifyFileSha256`, decided before the fetch instead of after it.
///
/// Only the casks that hash-verify nothing are left leaning on the transport,
/// and those are the only ones a cleartext origin actually endangers.
pub fn artifactIntegrity(sha256: ?[]const u8) client_mod.Integrity {
    const h = sha256 orelse return .transport_only;
    if (std.mem.eql(u8, h, "no_check")) return .transport_only;
    return .digest_pinned;
}

test "artifactIntegrity: only an opted-out or absent digest falls back to the transport" {
    // The split has to track `verifyFileSha256` exactly: a cask that will be
    // hash-checked gains nothing from refusing http, and one that will not is
    // the whole reason the rule exists.
    try std.testing.expectEqual(client_mod.Integrity.transport_only, artifactIntegrity(null));
    try std.testing.expectEqual(client_mod.Integrity.transport_only, artifactIntegrity("no_check"));
    try std.testing.expectEqual(
        client_mod.Integrity.digest_pinned,
        artifactIntegrity("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
    );
}

/// ERE metacharacters, which a bundle name may legitimately contain.
const ere_meta = "\\.[]()*+?{}|^$";

/// Quote `app_path` into a `pgrep -f` pattern: it must match the app's own argv but
/// never the literal path, since every probe carries the pattern in its own command
/// line and would otherwise read a racing probe as the app running. Null if it does
/// not fit `buf`.
pub fn pgrepPattern(buf: []u8, app_path: []const u8) ?[]const u8 {
    if (app_path.len == 0) return null;
    var w: std.Io.Writer = .fixed(buf); // a short path only overruns on absurd input
    const quote = std.mem.findAny(u8, app_path, ere_meta) != null;
    var prev: u8 = 0;
    for (app_path, 0..) |c, i| {
        // Rows recorded before trailing slashes were trimmed carry `//`; argv never does.
        if (c == '/' and prev == '/') continue;
        prev = c;
        if (quote) {
            if (std.mem.findScalar(u8, ere_meta, c) != null) w.writeByte('\\') catch return null;
            w.writeByte(c) catch return null;
        } else if (i == 0) {
            // Nothing to quote, so the pattern still reads as itself: class the first byte.
            w.print("[{c}]", .{c}) catch return null;
        } else {
            w.writeByte(c) catch return null;
        }
    }
    return w.buffered();
}

/// Check if an application is currently running by its path.
fn isAppRunning(io: std.Io, app_path: []const u8) bool {
    // pgrep -f reads its pattern as a regex over every process's whole command line.
    var pat_buf: [std.Io.Dir.max_path_bytes * 2 + 2]u8 = undefined;
    const pattern = pgrepPattern(&pat_buf, app_path) orelse return false;
    const argv = [_][]const u8{ system_tools.pgrep, "-f", pattern };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0, // pgrep exits 0 if match found
        .signal, .stopped, .unknown => false,
    };
}

/// True iff `prefix` is one of the well-known default install roots.
/// These keep the legacy system `/Applications` behavior; anything else
/// is treated as a sandbox and routes casks under the prefix.
pub fn isDefaultPrefix(prefix: []const u8) bool {
    const trimmed = if (prefix.len > 0 and prefix[prefix.len - 1] == '/')
        prefix[0 .. prefix.len - 1]
    else
        prefix;
    return std.mem.eql(u8, trimmed, "/opt/malt") or
        std.mem.eql(u8, trimmed, "/opt/homebrew");
}

/// Pure resolver for "where do cask `.app` bundles go?" — split from
/// the FS-touching wrapper so the policy is unit-testable. Priority:
///   1. `MALT_APPDIR` env override (caller passes the value): absolute,
///      non-root, traversal-free; anything else is ignored.
///   2. Non-default prefix → `<prefix>/Applications` (sandboxed).
///   3. Default prefix + writable system `/Applications` → `/Applications`.
///   4. Default prefix + per-user `HOME` → `<HOME>/Applications`.
///   5. Last resort → `/Applications` so a misconfigured host fails loudly.
pub fn resolveAppDir(
    prefix: []const u8,
    env_appdir: ?[]const u8,
    env_home: ?[]const u8,
    system_writable: bool,
    out: []u8,
) []const u8 {
    if (env_appdir) |dir| {
        // Trailing slashes are trimmed so `app_path` keeps one separator and
        // the running-app guard still matches it; a bare `/` trims to empty.
        const slice = std.mem.trimEnd(u8, std.mem.sliceTo(dir, 0), "/");
        const ok = if (prefix_path.validateShape(slice)) true else |_| false;
        if (ok and slice.len <= out.len) {
            @memcpy(out[0..slice.len], slice);
            return out[0..slice.len];
        }
    }
    if (!isDefaultPrefix(prefix)) {
        return std.mem.print(out, "{s}/Applications", .{prefix}) catch "/Applications";
    }
    if (system_writable) return "/Applications";
    if (env_home) |home| {
        const home_slice = std.mem.sliceTo(home, 0);
        return std.mem.print(out, "{s}/Applications", .{home_slice}) catch "/Applications";
    }
    return "/Applications";
}

/// Full-size so a valid prefix never overflows into the `/Applications`
/// fallback; `applicationsDir` takes a pointer so a smaller buffer won't compile.
const AppDirBuf = [std.Io.Dir.max_path_bytes]u8;

/// Determine the applications directory honouring `MALT_PREFIX`. Wraps
/// `resolveAppDir` with the env probes and an mkdir on the chosen path
/// so `ditto`/`unzip` can write there immediately. The caller owns `out`;
/// the returned slice is either a compile-time literal or a slice of `out`.
fn applicationsDir(io: std.Io, environ: std.process.Environ, prefix: []const u8, out: *AppDirBuf) []const u8 {
    const env_appdir = std.process.Environ.getPosix(environ, "MALT_APPDIR");
    const env_home = std.process.Environ.getPosix(environ, "HOME");

    const test_path = "/Applications/.malt_write_test";
    const probe = std.Io.Dir.createFileAbsolute(io, test_path, .{});
    const system_writable = if (probe) |f| blk: {
        f.close(io);
        // probe file cleanup; leaving it behind would still be benign.
        std.Io.Dir.cwd().deleteFile(io, test_path) catch {};
        break :blk true;
    } else |_| false;

    const chosen = resolveAppDir(prefix, env_appdir, env_home, system_writable, out);

    // mkdir the chosen path unless it's the system /Applications (which
    // is a literal, not a slice of `out`, and either pre-exists or we
    // already proved it unwritable above).
    if (chosen.ptr != "/Applications".ptr) {
        std.Io.Dir.createDirAbsolute(io, chosen, .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return "/Applications",
        };
    }
    return chosen;
}

/// Installed cask info with owned copies of strings.
pub const InstalledCask = struct {
    // parseCask caps a version at a filename, so this fits any recorded one.
    version_buf: [std.Io.Dir.max_name_bytes]u8 = undefined,
    version_len: usize = 0,
    app_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    app_path_len: usize = 0,
    has_app_path: bool = false,
    tap_buf: [tap_slug.max_slug_len]u8 = undefined,
    tap_len: usize = 0,
    has_tap: bool = false,

    pub fn version(self: *const InstalledCask) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn appPath(self: *const InstalledCask) ?[]const u8 {
        if (!self.has_app_path) return null;
        return self.app_path_buf[0..self.app_path_len];
    }

    /// Owning tap label (`user/repo`) or null when the cask was
    /// installed from the core Homebrew API. Drives `mt upgrade`'s
    /// pre-routing decision — non-null skips the multi-tap probe loop.
    pub fn tap(self: *const InstalledCask) ?[]const u8 {
        if (!self.has_tap) return null;
        return self.tap_buf[0..self.tap_len];
    }
};

/// Look up installed cask info from DB. Copies data to avoid dangling pointers.
/// Neither is a miss: a miss sends callers to a same-named formula or a fresh
/// install. A too-long field is no value malt records, so the row is damaged.
pub const InstalledLookupError = error{ Unreadable, FieldTooLong };

/// Why a `lookupInstalledChecked` failed, for the caller's error line. A
/// too-long field follows a successful step, so SQLite's message says nothing.
pub fn lookupDetail(e: InstalledLookupError, db: *sqlite.Database) []const u8 {
    return switch (e) {
        error.Unreadable => db.errMsg(),
        // One error for every field: a name per field grows the binary a page.
        error.FieldTooLong => "a recorded field is longer than malt accepts",
    };
}

pub fn lookupInstalledChecked(db: *sqlite.Database, token: []const u8) InstalledLookupError!?InstalledCask {
    var stmt = db.prepare(
        "SELECT version, app_path, tap FROM casks WHERE token = ?1 LIMIT 1;",
    ) catch return error.Unreadable;
    defer stmt.finalize();
    stmt.bindText(1, token) catch return error.Unreadable;

    const found = stmt.step() catch return error.Unreadable;
    if (!found) return null;

    var result: InstalledCask = .{};

    const ver_ptr = stmt.columnText(0) orelse return null;
    const ver_slice = std.mem.sliceTo(ver_ptr, 0);
    if (ver_slice.len > result.version_buf.len) return error.FieldTooLong;
    @memcpy(result.version_buf[0..ver_slice.len], ver_slice);
    result.version_len = ver_slice.len;

    if (stmt.columnText(1)) |path_ptr| {
        const path_slice = std.mem.sliceTo(path_ptr, 0);
        if (path_slice.len > result.app_path_buf.len) return error.FieldTooLong;
        @memcpy(result.app_path_buf[0..path_slice.len], path_slice);
        result.app_path_len = path_slice.len;
        result.has_app_path = true;
    }

    if (stmt.columnText(2)) |tap_ptr| {
        const tap_slice = std.mem.sliceTo(tap_ptr, 0);
        if (tap_slice.len > result.tap_buf.len) return error.FieldTooLong;
        @memcpy(result.tap_buf[0..tap_slice.len], tap_slice);
        result.tap_len = tap_slice.len;
        result.has_tap = true;
    }

    return result;
}

/// Path to probe for a lost install, or null if the row records none. A pkg's
/// `app_path` is its cached installer, which a cache prune removes, so a pkg
/// uses its Caskroom dir instead.
pub fn placedProbePath(row: *const InstalledCask, prefix: []const u8, token: []const u8, is_pkg: bool, buf: []u8) ?[]const u8 {
    const app = row.appPath() orelse return null;
    if (!is_pkg) return app;
    return std.mem.print(buf, "{s}/Caskroom/{s}/{s}", .{ prefix, token, row.version() }) catch null;
}

/// True when nothing is at `path`, or only an empty directory: what a
/// delete leaves when the parent directory is not writable. Other errors read
/// as "something is there".
pub fn goneOrEmptyDir(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return e == error.FileNotFound;
    defer dir.close(io);
    var it = dir.iterate();
    return (it.next(io) catch return false) == null;
}

/// Like `goneOrEmptyDir`, but an empty directory counts as still there: the
/// delete is retried so the directory itself goes when it can.
fn goneOrEmptyDirExact(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |e| return e == error.FileNotFound;
    return false;
}

/// True only when `path` does not exist; other errors go to the caller.
/// `cwd().access` accepts the relative path a damaged row can hold.
pub fn pathGone(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |e| return if (e == error.FileNotFound) true else e;
    return false;
}

/// Check if a cask is installed (by token).
pub fn isInstalled(db: *sqlite.Database, token: []const u8) InstalledLookupError!bool {
    return try lookupInstalledChecked(db, token) != null;
}

// --- JSON helpers ---

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

fn getFirstName(obj: std.json.ObjectMap) ?[]const u8 {
    const val = obj.get("name") orelse return null;
    switch (val) {
        .array => |arr| {
            if (arr.items.len > 0) {
                return switch (arr.items[0]) {
                    .string => |s| s,
                    else => null,
                };
            }
            return null;
        },
        .string => |s| return s,
        else => return null,
    }
}

test "pgrepPattern escapes the dot every .app bundle carries" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/tmp/x/Running\\.app",
        pgrepPattern(&buf, "/tmp/x/Running.app").?,
    );
}

test "pgrepPattern quotes the metacharacters a bundle name can hold" {
    // An unquoted `Notepad++.app` is an invalid regex: pgrep errors out and the
    // running app reads as stopped.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/A/Notepad\\+\\+\\.app",
        pgrepPattern(&buf, "/A/Notepad++.app").?,
    );
    try std.testing.expectEqualStrings(
        "/A/Foo \\(2\\)\\.app",
        pgrepPattern(&buf, "/A/Foo (2).app").?,
    );
}

test "pgrepPattern collapses a doubled separator so rows recorded with one still match" {
    // A trailing-slash MALT_APPDIR used to store `<appdir>//<Name>.app`; the
    // live argv never carries `//`, so the guard silently missed those rows.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/A/Foo\\.app", pgrepPattern(&buf, "/A//Foo.app").?);
    try std.testing.expectEqualStrings("[/]tmp/plain", pgrepPattern(&buf, "/tmp///plain").?);
}

test "pgrepPattern classes the first byte when a path has nothing to quote" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("[/]tmp/plain", pgrepPattern(&buf, "/tmp/plain").?);
    try std.testing.expectEqualStrings("[x]", pgrepPattern(&buf, "x").?); // shortest path
}

test "pgrepPattern never yields the raw path, so a concurrent probe cannot match it" {
    // Each probe carries the pattern in its own argv; matching it would report the
    // app running whenever two uninstalls race.
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "/tmp/x/Running.app", "/tmp/plain" }) |path| // the second has nothing to escape
        try std.testing.expect(std.mem.find(u8, pgrepPattern(&buf, path).?, path) == null);
}

test "pgrepPattern rejects an empty path and a buffer it would overrun" {
    var buf: [64]u8 = undefined;
    try std.testing.expect(pgrepPattern(&buf, "") == null);
    var tiny: [4]u8 = undefined;
    try std.testing.expect(pgrepPattern(&tiny, "/tmp/x/Running.app") == null);
}

test "isAppRunning ignores a PATH-resident pgrep shim" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try a.printSentinel("/tmp/malt_pgrep_shim_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const shim = try a.print("{s}/pgrep", .{root});
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.symLinkAbsolute(io, "/usr/bin/true", shim, .{});

    const path_entry = try a.printSentinel("PATH={s}", .{root}, 0);
    const entries = [_:null]?[*:0]const u8{path_entry.ptr};
    const environ: std.process.Environ = .{ .block = .{ .slice = &entries } };
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{ .environ = environ });
    defer threaded.deinit();

    try std.testing.expect(!isAppRunning(threaded.io(), "/nonexistent/Malt-test-never-running.app"));
}

/// A cask whose one `slot` value nests `levels` arrays deep, so a test can
/// place the same hostile value in any field.
fn deepCaskJson(a: std.mem.Allocator, comptime shape: []const u8, levels: usize) ![]u8 {
    const open = try a.alloc(u8, levels);
    defer a.free(open);
    @memset(open, '[');
    const close = try a.alloc(u8, levels);
    defer a.free(close);
    @memset(close, ']');
    return std.mem.replaceOwned(u8, a, shape, "SLOT", try std.mem.concat(a, u8, &.{ open, close }));
}

const deep_step_shape =
    \\{"token":"deep","version":"1","url":"https://e.test/x.zip",
    \\ "artifacts":[{"postflight_steps":[{"steps":[SLOT]}]}]}
;
const deep_artifact_shape =
    \\{"token":"deep","version":"1","url":"https://e.test/x.zip",
    \\ "artifacts":[{"zap":[SLOT]}]}
;
const deep_url_specs_shape =
    \\{"token":"deep","version":"1","url":"https://e.test/x.zip",
    \\ "url_specs":{"verified":SLOT}}
;

test "parseCask refuses a nesting depth the writers cannot emit" {
    // Stringify aborts past 256 levels in a safe build, and recordInstall runs
    // after the app is placed: a deep value must be refused before any placement.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ deep_step_shape, deep_artifact_shape, deep_url_specs_shape }) |shape| {
        try std.testing.expectError(error.ParseFailed, parseCask(a, try deepCaskJson(a, shape, 300)));
        try std.testing.expectError(error.ParseFailed, parseCask(a, try deepCaskJson(a, shape, max_json_depth)));
    }
}

test "parseCask accepts the deepest value the limit allows and every writer can emit it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `levels` counts the slot's own arrays; the root object and the wrapping
    // artifact containers use the rest of the budget.
    const step_levels = max_json_depth - 6;
    var cask = try parseCask(a, try deepCaskJson(a, deep_step_shape, step_levels));
    const json = (try flightStepsJson(a, cask.flight_steps)).?;
    try std.testing.expect(json.len > step_levels);
    // The sidecar writers wrap the value in one more object.
    const art = cask.parsed.value.object.get("artifacts").?;
    _ = try std.json.Stringify.valueAlloc(a, .{ .url = cask.url, .artifacts = art }, .{});
    var specs = try parseCask(a, try deepCaskJson(a, deep_url_specs_shape, max_json_depth - 2));
    const url_specs = specs.parsed.value.object.get("url_specs").?;
    _ = try std.json.Stringify.valueAlloc(a, .{ .url_specs = url_specs, .commit = "c" }, .{});
}

test "parseCask counts structure, not brackets inside strings or after escapes" {
    // The depth scan must count structure, not text: a string full of brackets
    // is flat, and an escaped quote does not end the string early.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const brackets = try a.alloc(u8, 500);
    @memset(brackets, '[');
    const flat = try std.mem.concat(a, u8, &.{
        \\{"token":"t","version":"1","url":"https://e.test/x.zip","desc":"\"
        ,
        brackets,
        "\"}",
    });
    var ok = try parseCask(a, flat);
    ok.deinit();
}

test "parseCask rejects a JSON root that is not an object" {
    const a = std.testing.allocator;
    // A mirror or a corrupted cache file can hand us any root shape. One entry
    // per `std.json.Value` tag: each was its own abort before the guard landed.
    const roots = [_][]const u8{ "[]", "\"x\"", "42", "1.5", "null", "true", "[{\"token\":\"ok\"}]" };
    for (roots) |json| {
        try std.testing.expectError(error.ParseFailed, parseCask(a, json));
    }
}

test "parseCask rejects path-traversal in token or version" {
    const a = std.testing.allocator;
    // Each carries a `/`, `..`, lone `.`, or NUL in `token` or `version` —
    // all of which become raw path segments downstream. The `\u0000`
    // sequences are JSON escapes the parser turns into real NUL bytes.
    const bad = [_][]const u8{
        \\{"token":"ev/../x","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"a/b","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"..","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":".","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0/../../../../tmp/x","url":"https://e/x.dmg"}
        ,
        \\{"token":"a..b","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"a..b","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok\u0000x","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0\u0000","url":"https://e/x.dmg"}
        ,
        // A control byte splits every line-framed surface the identity reaches.
        \\{"token":"a\nb","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"a\rb","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"a\u001bb","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"a\u007fb","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"a\u009bb","version":"1.0","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0\n","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0\r","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0\u001b","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0\u007f","url":"https://e/x.dmg"}
        ,
        \\{"token":"ok","version":"1.0\u009b","url":"https://e/x.dmg"}
        ,
    };
    for (bad) |json| {
        try std.testing.expectError(error.ParseFailed, parseCask(a, json));
    }
}

test "parseCask rejects path-traversal in an app artifact" {
    const a = std.testing.allocator;
    // `app` names are interpolated into `<app_dir>/<name>` and handed to
    // `deleteTree` before the copy runs, so a climbing name is a destructive
    // primitive for a hostile tap — reject it at the same choke point that
    // already screens token/version.
    const bad = [_][]const u8{
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["../Evil.app"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["../../../../Users/x/Documents"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["/Applications/Evil.app"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["Sub/../../Evil.app"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":[""]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["Evil\u0000.app"]}]}
        ,
    };
    for (bad) |json| {
        try std.testing.expectError(error.ParseFailed, parseCask(a, json));
    }
}

test "parseCask rejects an app name that names the app directory itself" {
    const a = std.testing.allocator;
    for ([_][]const u8{ ".", "./.", "X.app/.", "A/B/." }) |name| {
        var buf: [256]u8 = undefined;
        const json = try std.mem.print(&buf, "{{\"token\":\"ok\",\"version\":\"1.0\",\"url\":\"https://e/x.zip\",\"artifacts\":[{{\"app\":[\"{s}\"]}}]}}", .{name});
        try std.testing.expectError(error.ParseFailed, parseCask(a, json));
    }
    // A leading `./` is still a name.
    var ok = try parseCask(a,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["./X.app"]}]}
    );
    ok.deinit();
}

test "parseCask rejects an app name with a control byte" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "X\\u001b[2J.app", "X\\n.app", "X\\u007f.app", "X\\u0085.app" }) |name| {
        var buf: [256]u8 = undefined;
        const json = try std.mem.print(&buf, "{{\"token\":\"ok\",\"version\":\"1.0\",\"url\":\"https://e/x.zip\",\"artifacts\":[{{\"app\":[\"{s}\"]}}]}}", .{name});
        try std.testing.expectError(error.ParseFailed, parseCask(a, json));
    }
    var ok = try parseCask(a,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["Fine App.app"]}]}
    );
    ok.deinit();
}

test "deleteAppTree leaves a path that does not name an app" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var base_buf: [64]u8 = undefined;
    const base = try std.mem.print(&base_buf, "/tmp/malt_dotpath_test_{d}", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    var keep_buf: [96]u8 = undefined;
    const keep = try std.mem.print(&keep_buf, "{s}/Keep.app", .{base});
    var file_buf: [96]u8 = undefined;
    const file = try std.mem.print(&file_buf, "{s}/f", .{keep});
    try std.Io.Dir.cwd().createDirPath(io, keep);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "x" });
    // `.`, `..` and a trailing slash all reach the directory, not one app.
    for ([_][]const u8{ "{s}/.", "{s}/Keep.app/.", "{s}/Keep.app/..", "{s}/", "{s}/Keep.app/../." }) |shape| {
        var p_buf: [128]u8 = undefined;
        const path = if (std.mem.eql(u8, shape, "{s}/"))
            try std.mem.print(&p_buf, "{s}/", .{base})
        else if (std.mem.eql(u8, shape, "{s}/."))
            try std.mem.print(&p_buf, "{s}/.", .{base})
        else if (std.mem.eql(u8, shape, "{s}/Keep.app/."))
            try std.mem.print(&p_buf, "{s}/Keep.app/.", .{base})
        else if (std.mem.eql(u8, shape, "{s}/Keep.app/.."))
            try std.mem.print(&p_buf, "{s}/Keep.app/..", .{base})
        else
            try std.mem.print(&p_buf, "{s}/Keep.app/../.", .{base});
        deleteAppTree(io, path);
        try std.Io.Dir.cwd().access(io, file, .{});
    }
    deleteAppTree(io, keep);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, keep, .{}));
}

var app_rig_seq: std.atomic.Value(u32) = .init(0);

/// A scratch tree for `promoteBundle`: `stage/` is the source, `apps/` the
/// app directory, `outside/` a directory next to it.
const AppRig = struct {
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    base: [:0]const u8,

    fn init(tag: []const u8) !*AppRig {
        const r = try std.testing.allocator.create(AppRig);
        r.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        r.threaded = .init(std.heap.c_allocator, .{});
        const a = r.arena.allocator();
        r.base = try a.printSentinel("/tmp/malt_apprig_{s}_{d}_{d}", .{ tag, std.c.getpid(), app_rig_seq.fetchAdd(1, .monotonic) }, 0);
        const io = r.threaded.io();
        std.Io.Dir.cwd().deleteTree(io, r.base) catch {};
        for ([_][]const u8{ "stage", "apps", "outside", "prefix/db" }) |d|
            try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/{s}", .{ r.base, d }));
        return r;
    }

    fn deinit(r: *AppRig) void {
        std.Io.Dir.cwd().deleteTree(r.threaded.io(), r.base) catch {};
        r.threaded.deinit();
        r.arena.deinit();
        std.testing.allocator.destroy(r);
    }

    fn path(r: *AppRig, comptime fmt: []const u8) []const u8 {
        return r.arena.allocator().print("{s}" ++ fmt, .{r.base}) catch @panic("OOM");
    }

    fn put(r: *AppRig, sub: []const u8, data: []const u8) !void {
        const full = try r.arena.allocator().print("{s}/{s}", .{ r.base, sub });
        if (std.Io.Dir.path.dirname(full)) |dir| try std.Io.Dir.cwd().createDirPath(r.threaded.io(), dir);
        try std.Io.Dir.cwd().writeFile(r.threaded.io(), .{ .sub_path = full, .data = data });
    }

    fn exists(r: *AppRig, sub: []const u8) bool {
        const full = r.arena.allocator().print("{s}/{s}", .{ r.base, sub }) catch @panic("OOM");
        return if (std.Io.Dir.accessAbsolute(r.threaded.io(), full, .{})) |_| true else |_| false;
    }

    fn place(r: *AppRig, app_name: []const u8) !void {
        var cask = try parseCask(r.arena.allocator(),
            \\{"token":"half","name":["Half"],"version":"1.0","url":"https://example.invalid/half.zip","sha256":"no_check","artifacts":[]}
        );
        defer cask.deinit();
        var installer: CaskInstaller = .{
            .allocator = r.arena.allocator(),
            .io = r.threaded.io(),
            .environ = .empty,
            .prefix = try r.arena.allocator().printSentinel("{s}/prefix", .{r.base}, 0),
            .cache_dir = unused_cache_dir,
            .db = undefined,
            .progress = null,
        };
        _ = try installer.promoteBundle(r.path("/stage"), app_name, r.path("/apps"), &cask, null);
    }
};

test "placing an app named for the app directory leaves the other apps" {
    const r = try AppRig.init("dot");
    defer r.deinit();
    try r.put("stage/x", "new");
    try r.put("apps/Other.app/f", "keep");
    // Parsing refuses such a name; a row or a caller could still hand one over.
    r.place(".") catch {};
    try std.testing.expect(r.exists("apps/Other.app/f"));
}

test "placing an app whose parent is a link out of the app directory touches nothing outside" {
    const r = try AppRig.init("link_out");
    defer r.deinit();
    const io = r.threaded.io();
    try r.put("stage/Link/Real.app/x", "new");
    try r.put("outside/Real.app/keep", "keep");
    try std.Io.Dir.symLinkAbsolute(io, r.path("/outside"), r.path("/apps/Link"), .{});
    try std.testing.expectError(error.InstallFailed, r.place("Link/Real.app"));
    try std.testing.expect(r.exists("outside/Real.app/keep"));
    try std.testing.expect(!r.exists("outside/Real.app/x"));
}

test "placing an app whose parent is a link to .. touches nothing above the app directory" {
    const r = try AppRig.init("link_up");
    defer r.deinit();
    const io = r.threaded.io();
    try r.put("stage/Up/Real.app/x", "new");
    try r.put("Real.app/keep", "keep");
    try std.Io.Dir.cwd().symLink(io, "..", r.path("/apps/Up"), .{});
    try std.testing.expectError(error.InstallFailed, r.place("Up/Real.app"));
    try std.testing.expect(r.exists("Real.app/keep"));
}

test "placing an app over a link at the last component that cannot be removed writes nothing through it" {
    const r = try AppRig.init("last_link");
    defer r.deinit();
    const io = r.threaded.io();
    const a = r.arena.allocator();
    try r.put("stage/Real.app/x", "new");
    try r.put("outside/keep", "keep");
    try std.Io.Dir.symLinkAbsolute(io, r.path("/outside"), r.path("/apps/Real.app"), .{});
    // The link stays because the directory holding it is read-only.
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "555", r.path("/apps") });
    defer child_mod.runOrFail(io, a, &.{ system_tools.chmod, "755", r.path("/apps") }) catch {};
    try std.testing.expectError(error.InstallFailed, r.place("Real.app"));
    try std.testing.expect(!r.exists("outside/x"));
    try std.testing.expect(r.exists("outside/keep"));
}

test "placing an app works when the app directory itself is a link" {
    const r = try AppRig.init("appdir_link");
    defer r.deinit();
    const io = r.threaded.io();
    try r.put("stage/Real.app/x", "new");
    try std.Io.Dir.cwd().createDirPath(io, r.path("/real_apps"));
    try std.Io.Dir.cwd().deleteDir(io, r.path("/apps"));
    try std.Io.Dir.symLinkAbsolute(io, r.path("/real_apps"), r.path("/apps"), .{});
    try r.place("Real.app");
    try std.testing.expect(r.exists("real_apps/Real.app/x"));
}

/// Runs the tarball placement directly, without the checks `install` runs first.
fn placeTarball(r: *AppRig, app_name: []const u8) !void {
    const a = r.arena.allocator();
    const archive = r.path("/stage.tar.gz");
    try child_mod.runOrFail(r.threaded.io(), a, &.{ "/usr/bin/tar", "-czf", archive, "-C", r.path("/stage"), "." });
    const json = try a.print(
        \\{{"token":"half","name":["Half"],"version":"1.0","url":"https://example.invalid/half.tar.gz","sha256":"no_check","artifacts":[{{"app":["{s}"]}}]}}
    , .{app_name});
    var cask = try parseCask(a, json);
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = r.threaded.io(),
        .environ = .empty,
        .prefix = try a.printSentinel("{s}/prefix", .{r.base}, 0),
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    _ = try installer.installTarball(archive, r.path("/apps"), &cask, .tar_gz);
}

test "a tarball placement refuses a parent link out of the app directory" {
    const r = try AppRig.init("tar_link_out");
    defer r.deinit();
    try r.put("stage/Link/Real.app/Contents/x", "new");
    try r.put("outside/Real.app/keep", "keep");
    try std.Io.Dir.symLinkAbsolute(r.threaded.io(), r.path("/outside"), r.path("/apps/Link"), .{});
    try std.testing.expectError(error.InstallFailed, placeTarball(r, "Link/Real.app"));
    try std.testing.expect(r.exists("outside/Real.app/keep"));
    try std.testing.expect(!r.exists("outside/Real.app/Contents"));
}

test "a tarball placement refuses a parent link to .." {
    const r = try AppRig.init("tar_link_up");
    defer r.deinit();
    try r.put("stage/Up/Real.app/Contents/x", "new");
    try r.put("Real.app/keep", "keep");
    try std.Io.Dir.cwd().symLink(r.threaded.io(), "..", r.path("/apps/Up"), .{});
    try std.testing.expectError(error.InstallFailed, placeTarball(r, "Up/Real.app"));
    try std.testing.expect(r.exists("Real.app/keep"));
    try std.testing.expect(!r.exists("Real.app/Contents"));
}

test "a tarball placement over a link at the last component that cannot be removed writes nothing through it" {
    const r = try AppRig.init("tar_last_link");
    defer r.deinit();
    const io = r.threaded.io();
    const a = r.arena.allocator();
    try r.put("stage/Real.app/Contents/x", "new");
    try r.put("outside/keep", "keep");
    try std.Io.Dir.symLinkAbsolute(io, r.path("/outside"), r.path("/apps/Real.app"), .{});
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "555", r.path("/apps") });
    defer child_mod.runOrFail(io, a, &.{ system_tools.chmod, "755", r.path("/apps") }) catch {};
    try std.testing.expectError(error.InstallFailed, placeTarball(r, "Real.app"));
    try std.testing.expect(!r.exists("outside/Contents"));
}

test "placing an app with an ordinary nested name still installs" {
    const r = try AppRig.init("nested");
    defer r.deinit();
    try r.put("stage/Sub/Real.app/x", "new");
    try r.place("Sub/Real.app");
    try std.testing.expect(r.exists("apps/Sub/Real.app/x"));
}

test "parseCask rejects path-traversal in a binary artifact" {
    const a = std.testing.allocator;
    // The `binary` source resolves under the keg and the `target` rename hint
    // becomes `<prefix>/bin/<target>` for a deleteFile + symlink pair. Both
    // escape their root if a `..` survives ingestion.
    const bad = [_][]const u8{
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["../../../etc/evil"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["/etc/passwd"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["tool",{"target":"../../../../Users/x/.zshenv"}]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["tool",{"target":"sub/tool"}]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["$HOMEBREW_PREFIX/../../etc/evil"]}]}
        ,
    };
    for (bad) |json| {
        try std.testing.expectError(error.ParseFailed, parseCask(a, json));
    }
}

test "an app artifact's target hint is ignored, so it never becomes a path" {
    const a = std.testing.allocator;
    // `binary` targets are screened because malt turns them into
    // `<prefix>/bin/<target>`. `app` targets are not screened because nothing
    // reads them — `parseAppName` takes the first string and stops. Pin that,
    // so the asymmetry stays a decision rather than looking like an oversight.
    const json =
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["Real.app",{"target":"../../../Evil.app"}]}]}
    ;
    var cask = try parseCask(a, json);
    defer cask.deinit();
    try std.testing.expectEqualStrings("Real.app", parseAppName(cask.parsed.value.object).?);
}

test "parseCask accepts the artifact shapes real casks use" {
    const a = std.testing.allocator;
    // The guard must not narrow what already installs: nested app bundles,
    // a binary nested under the extracted tree, the `$HOMEBREW_PREFIX/` form,
    // and a plain rename target all stay valid.
    const ok = [_][]const u8{
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["Firefox.app"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"app":["Sub Dir/My App.app"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["bin/tool"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["$HOMEBREW_PREFIX/bin/tool"]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.tar.gz","artifacts":[{"binary":["codex-aarch64-apple-darwin",{"target":"codex"}]}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.zip","artifacts":[{"font":["Some.ttf"],"target":"whatever/ignored"}]}
        ,
        \\{"token":"ok","version":"1.0","url":"https://e/x.pkg","artifacts":[{"pkg":["Thing.pkg"]}]}
        ,
    };
    for (ok) |json| {
        var cask = try parseCask(a, json);
        cask.deinit();
    }
}

var git_ref_seq: std.atomic.Value(u32) = .init(0);

/// A bare repo holding `loose` as refs/heads/main (when set) and `packed_refs`.
fn gitRefRepo(a: std.mem.Allocator, loose: ?[]const u8, packed_refs: ?[]const u8) ![]const u8 {
    const io = std.Options.debug_io;
    const dir = try a.print("/tmp/malt_git_ref_{d}_{d}", .{ std.c.getpid(), git_ref_seq.fetchAdd(1, .monotonic) });
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/refs/heads", .{dir}));
    if (loose) |l| try atomic.atomicWriteFile(io, try a.print("{s}/refs/heads/main", .{dir}), l);
    if (packed_refs) |pr| try atomic.atomicWriteFile(io, try a.print("{s}/packed-refs", .{dir}), pr);
    return dir;
}

test "readBranchCommit takes the branch line from packed-refs, past comments, peeled tags and look-alike names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try gitRefRepo(a, null,
        \\# pack-refs with: peeled fully-peeled sorted
        \\1111111111111111111111111111111111111111 refs/heads/main-old
        \\2222222222222222222222222222222222222222 refs/tags/main
        \\^3333333333333333333333333333333333333333
        \\4444444444444444444444444444444444444444 refs/remotes/origin/main
        \\7fd1a60b01f91b314f59955a4e4d4e80d8edf11d refs/heads/main
        \\
    );
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, dir) catch {};
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("7fd1a60b01f91b314f59955a4e4d4e80d8edf11d", try readBranchCommit(std.Options.debug_io, a, dir, "main", &out));
}

test "readBranchCommit prefers a loose ref over packed-refs, as git does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try gitRefRepo(a, "553c2077f0edc3d5dc5d17262f6aa498e69d6f8e\n", "7fd1a60b01f91b314f59955a4e4d4e80d8edf11d refs/heads/main\n");
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, dir) catch {};
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("553c2077f0edc3d5dc5d17262f6aa498e69d6f8e", try readBranchCommit(std.Options.debug_io, a, dir, "main", &out));
}

test "readBranchCommit accepts a SHA-256 object name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const dir = try gitRefRepo(a, null, id ++ " refs/heads/main\n");
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, dir) catch {};
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings(id, try readBranchCommit(std.Options.debug_io, a, dir, "main", &out));
}

test "readBranchCommit refuses a missing branch and an id that is not a full object name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.Options.debug_io;
    var out: [64]u8 = undefined;
    const none = try gitRefRepo(a, null, "7fd1a60b01f91b314f59955a4e4d4e80d8edf11d refs/heads/other\n");
    defer std.Io.Dir.cwd().deleteTree(io, none) catch {};
    try std.testing.expectError(error.GitRefMissing, readBranchCommit(io, a, none, "main", &out));
    const no_file = try gitRefRepo(a, null, null);
    defer std.Io.Dir.cwd().deleteTree(io, no_file) catch {};
    try std.testing.expectError(error.FileNotFound, readBranchCommit(io, a, no_file, "main", &out));
    const bad = [_][]const u8{
        "7fd1a60b01f91b314f59955a4e4d4e80d8edf11", // 39
        "7fd1a60b01f91b314f59955a4e4d4e80d8edf11dd", // 41
        "7FD1A60B01F91B314F59955A4E4D4E80D8EDF11D", // git writes lower case
        "7fd1a60b01f91b314f59955a4e4d4e80d8edf11g",
        "ref: refs/heads/other",
    };
    for (bad) |id| {
        const loose = try gitRefRepo(a, try a.print("{s}\n", .{id}), null);
        defer std.Io.Dir.cwd().deleteTree(io, loose) catch {};
        _ = readBranchCommit(io, a, loose, "main", &out) catch |e| {
            std.testing.expectEqual(error.GitRefMalformed, e) catch |e2| {
                std.debug.print("id: {s}\n", .{id});
                return e2;
            };
            continue;
        };
        std.debug.print("id: {s}\n", .{id});
        return error.TestExpectedError;
    }
}

test "verifyFileSha256 refuses an artifact with no declared hash" {
    // Homebrew always emits `sha256` for a cask — a real digest or the literal
    // `no_check`. Treating an *absent* field as "verified" silently downgrades
    // every such cask to transport-only integrity, and `installPkg` hands the
    // result to `sudo installer`.
    const io = std.Options.debug_io;
    const a = std.testing.allocator;
    // Process-unique so overlapping test runs can't share the fixture.
    const f = try a.print("/tmp/malt_cask_nosha_{d}", .{std.c.getpid()});
    defer a.free(f);
    defer std.Io.Dir.cwd().deleteFile(io, f) catch {};
    {
        const fh = try std.Io.Dir.createFileAbsolute(io, f, .{ .truncate = true });
        defer fh.close(io);
        try fh.writeStreamingAll(io, "TAMPERED");
    }

    try std.testing.expectError(error.Sha256Missing, verifyFileSha256(io, f, null));
    // The explicit opt-out still works, and a real digest still verifies.
    try verifyFileSha256(io, f, "no_check");
    const good = try hashFileSha256(io, f);
    try verifyFileSha256(io, f, &good);
}

test "parseCask accepts legitimate token and version" {
    const a = std.testing.allocator;
    // The guard is charset-agnostic, so real versions an allowlist would
    // reject — uppercase, comma, colon, space — must survive, and the
    // absent-version `"unknown"` default must too.
    const ok = [_][]const u8{
        \\{"token":"google-chrome","version":"1.2.3,400","url":"https://e/x.dmg"}
        ,
        \\{"token":"firefox","version":"2.0:1 (Beta)","url":"https://e/x.dmg"}
        ,
        \\{"token":"firefox","url":"https://e/x.dmg"}
        ,
    };
    for (ok) |json| {
        var cask = try parseCask(a, json);
        cask.deinit();
    }
}

/// Never reached: the tests below plant no cache artefact.
const unused_cache_dir = "/nonexistent/malt_cask_test_cache";

test "linkCaskBinary refuses a source symlink outside Caskroom" {
    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_binary_source_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const root = try a.print("{s}/Caskroom/tool/1.0", .{prefix});
    const victim = try a.print("{s}/private", .{base});
    const bin_dir = try a.print("{s}/bin", .{root});
    const link = try a.print("{s}/tool", .{bin_dir});
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, victim, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "PRIVATE");
    }
    try std.Io.Dir.symLinkAbsolute(io, victim, link, .{});

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    try std.testing.expectError(
        error.InstallFailed,
        installer.linkCaskBinary("tool", root, .caskroom, "bin/tool", "tool"),
    );
}

test "linkCaskBinary refuses a prefix path outside its Caskroom version" {
    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_binary_prefix_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const root = try a.print("{s}/Caskroom/tool/1.0", .{prefix});
    const victim = try a.print("{s}/etc/private", .{prefix});
    try std.Io.Dir.cwd().createDirPath(io, root);
    if (std.Io.Dir.path.dirname(victim)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, victim, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "PRIVATE");
    }

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    try std.testing.expectError(
        error.InstallFailed,
        installer.linkCaskBinary("tool", root, .caskroom, "$HOMEBREW_PREFIX/etc/private", "tool"),
    );
}

test "resolveCaskBinaryPath resolves an APPDIR source only inside the placed bundle" {
    var installer: CaskInstaller = .{
        .allocator = std.testing.allocator,
        .io = std.Options.debug_io,
        .environ = .empty,
        .prefix = "/opt/h",
        .cache_dir = "/alt",
        .db = undefined,
        .progress = null,
    };
    const bundle = "/opt/h/Applications/Editor.app";

    const inside = try installer.resolveCaskBinaryPath(bundle, .bundle, "$APPDIR/Editor.app/Contents/MacOS/editor");
    defer std.testing.allocator.free(inside);
    try std.testing.expectEqualStrings("/opt/h/Applications/Editor.app/Contents/MacOS/editor", inside);

    // A neighbour bundle, a traversal, and the Caskroom root are all refused;
    // so is any other shape against a bundle root.
    for ([_]struct { root_kind: CaskInstaller.BinaryRoot, src: []const u8 }{
        .{ .root_kind = .bundle, .src = "$APPDIR/Other.app/Contents/MacOS/x" },
        .{ .root_kind = .bundle, .src = "$APPDIR/Editor.app/../Other.app/x" },
        .{ .root_kind = .bundle, .src = "$APPDIR//Editor.app/x" },
        .{ .root_kind = .bundle, .src = "$APPDIR/" },
        .{ .root_kind = .caskroom, .src = "$APPDIR/Editor.app/Contents/MacOS/editor" },
        .{ .root_kind = .bundle, .src = "editor" },
        .{ .root_kind = .bundle, .src = "$HOMEBREW_PREFIX/bin/editor" },
    }) |case| {
        try std.testing.expectError(error.InstallFailed, installer.resolveCaskBinaryPath(bundle, case.root_kind, case.src));
    }
}

test "hasCaskroomBinary is false when every stanza lives inside the bundle" {
    const inside = [_]BinaryEntry{
        .{ .source = "$APPDIR/A.app/Contents/MacOS/a", .target = "a" },
        .{ .source = "$APPDIR/A.app/Contents/MacOS/b", .target = null },
    };
    try std.testing.expect(!hasCaskroomBinary(&inside));
    try std.testing.expect(!hasCaskroomBinary(&.{}));
    const mixed = inside ++ [_]BinaryEntry{.{ .source = "cli", .target = null }};
    try std.testing.expect(hasCaskroomBinary(&mixed));
}

test "linkCaskBinary links regular relative and in-prefix Caskroom sources" {
    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_binary_regular_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const root = try a.print("{s}/Caskroom/tool/1.0", .{prefix});
    const bin_dir = try a.print("{s}/bin", .{root});
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    const cases = [_]struct {
        src_name: []const u8,
        source_leaf: []const u8,
        link_name: []const u8,
    }{
        .{ .src_name = "bin/relative-tool", .source_leaf = "relative-tool", .link_name = "relative-tool" },
        .{
            .src_name = "$HOMEBREW_PREFIX/Caskroom/tool/1.0/bin/prefix-tool",
            .source_leaf = "prefix-tool",
            .link_name = "prefix-tool",
        },
    };

    for (cases) |case| {
        const source = try a.print("{s}/{s}", .{ bin_dir, case.source_leaf });
        {
            const f = try std.Io.Dir.createFileAbsolute(io, source, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, "binary");
        }

        const linked = try installer.linkCaskBinary("tool", root, .caskroom, case.src_name, case.link_name);
        const expected_link = try a.print("{s}/bin/{s}", .{ prefix, case.link_name });
        try std.testing.expectEqualStrings(expected_link, linked);
        var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const target_len = try std.Io.Dir.readLinkAbsolute(io, linked, &target_buf);
        var source_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const source_real_len = try std.Io.Dir.cwd().realPathFile(io, source, &source_real_buf);
        try std.testing.expectEqualStrings(source_real_buf[0..source_real_len], target_buf[0..target_len]);
        const stat = try std.Io.Dir.cwd().statFile(io, source, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
    }
}

test "keepStageCopy copies only the stage entries the caskroom-rooted stanzas need" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_stage_copy_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const stage = try a.print("{s}/stage", .{base});
    for ([_][]const u8{ "Pad.app/Contents/MacOS/pad", "pad-cli", "Extras/pad.sh", "Extras/Manual.pdf", "Other.app/Contents/Info.plist", ".Trashes/x", "Foo..bar/x" }) |rel| {
        const path = try a.print("{s}/{s}", .{ stage, rel });
        try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(path).?);
        const f = try std.Io.Dir.createFileAbsolute(io, path, .{});
        f.close(io);
    }
    try std.Io.Dir.symLinkAbsolute(io, "/Applications", try a.print("{s}/Applications", .{stage}), .{});

    var cask = try parseCask(a,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.dmg","sha256":"no_check","artifacts":[{"app":["Pad.app"]}]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    const copy = try a.print("{s}/Caskroom/pad/1.0", .{prefix});

    // Both containers share this copy, so what a relative source resolves
    // against is pinned here: the named entries, whole, and nothing else.
    const stanzas = [_]BinaryEntry{
        .{ .source = "pad-cli", .target = null },
        .{ .source = "Extras/pad.sh", .target = "pad-sh" },
        .{ .source = "Pad.app/Contents/MacOS/pad", .target = null },
        .{ .source = "$APPDIR/Pad.app/Contents/MacOS/pad", .target = "pad2" },
        .{ .source = "$HOMEBREW_PREFIX/bin/pad3", .target = null },
    };
    try std.testing.expect(try installer.keepStageCopy(&cask, stage, "Pad.app", &stanzas));
    for ([_][]const u8{ "pad-cli", "Extras/pad.sh", "Extras/Manual.pdf" }) |rel| {
        try std.Io.Dir.accessAbsolute(io, try a.print("{s}/{s}", .{ copy, rel }), .{});
    }
    for ([_][]const u8{ "Pad.app", "Other.app", ".Trashes", "Applications" }) |rel| {
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/{s}", .{ copy, rel }), .{}));
    }
    try std.Io.Dir.accessAbsolute(io, try a.print("{s}/Pad.app/Contents/MacOS/pad", .{stage}), .{});

    // Nothing to copy when every stanza resolves elsewhere.
    std.Io.Dir.cwd().deleteTree(io, copy) catch {};
    try std.testing.expect(!try installer.keepStageCopy(&cask, stage, "Pad.app", stanzas[2..]));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, copy, .{}));

    // A content script names its payload by Caskroom path; that entry is kept
    // and a script that names none copies nothing.
    std.Io.Dir.cwd().deleteTree(io, copy) catch {};
    const named = [_]BinaryEntry{.{ .source = "", .target = null, .wrapper = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"content\":\"cd '$HOMEBREW_PREFIX/Caskroom/pad/1.0/Extras' && ./pad.sh\"}",
        .{},
    ) }};
    try std.testing.expect(try installer.keepStageCopy(&cask, stage, "Pad.app", &named));
    try std.Io.Dir.accessAbsolute(io, try a.print("{s}/Extras/pad.sh", .{copy}), .{});
    std.Io.Dir.cwd().deleteTree(io, copy) catch {};
    const unnamed = [_]BinaryEntry{.{ .source = "", .target = null, .wrapper = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"content\":\"echo hi\\n\"}",
        .{},
    ) }};
    try std.testing.expect(!try installer.keepStageCopy(&cask, stage, "Pad.app", &unnamed));

    // A source that leaves the stage, or starts at its root, names no entry
    // (`./tool` is older coverage; `../x` is the one the name check adds).
    for ([_][]const u8{ "./tool", "../x" }) |src| {
        std.Io.Dir.cwd().deleteTree(io, copy) catch {};
        const odd = [_]BinaryEntry{.{ .source = src, .target = null }};
        try std.testing.expect(!try installer.keepStageCopy(&cask, stage, "Pad.app", &odd));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, copy, .{}));
    }

    // Free-form script text is not trusted to name a real, plain entry.
    // `Foo..bar` exists in the stage, so only the name check keeps it out.
    for ([_][]const u8{
        "{\"content\":\"cd '$HOMEBREW_PREFIX/Caskroom/pad/1.0/./x'\"}",
        "{\"content\":\"cd '$HOMEBREW_PREFIX/Caskroom/pad/1.0/Gone/x'\"}",
        // `isPathComponent` also refuses an embedded `..`: such a name is not kept.
        "{\"content\":\"cd '$HOMEBREW_PREFIX/Caskroom/pad/1.0/Foo..bar/x'\"}",
        "{\"content\":1}",
        "{\"content\":\"a\",\"args\":[]}",
    }) |json| {
        std.Io.Dir.cwd().deleteTree(io, copy) catch {};
        const odd = [_]BinaryEntry{.{ .source = "", .target = null, .wrapper = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) }};
        try std.testing.expect(!try installer.keepStageCopy(&cask, stage, "Pad.app", &odd));
    }

    // A helper the stage lacks, or one reachable only through a symlink, is
    // refused before the bundle moves, and leaves no Caskroom dir behind.
    const token_dir = try a.print("{s}/Caskroom/pad", .{prefix});
    const missing = [_]BinaryEntry{ .{ .source = "pad-cli", .target = null }, .{ .source = "gone", .target = null } };
    try std.testing.expectError(error.InstallFailed, installer.keepStageCopy(&cask, stage, "Pad.app", &missing));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, token_dir, .{}));
    const through_link = [_]BinaryEntry{.{ .source = "Applications/Utilities/x", .target = null }};
    try std.testing.expectError(error.InstallFailed, installer.keepStageCopy(&cask, stage, "Pad.app", &through_link));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, token_dir, .{}));
}

test "installZip does not extract through a pre-existing predictable symlink" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_zip_root_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const tmp_dir = try a.print("{s}/tmp", .{prefix});
    const extract_link = try a.print("{s}/cask_extract_evil", .{tmp_dir});
    const outside = try a.print("{s}/outside", .{base});
    const source = try a.print("{s}/source/Evil.app/Contents", .{base});
    const source_root = try a.print("{s}/source/Evil.app", .{base});
    const payload = try a.print("{s}/payload", .{source});
    const zip_path = try a.print("{s}/evil.zip", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});

    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    try std.Io.Dir.cwd().createDirPath(io, outside);
    try std.Io.Dir.cwd().createDirPath(io, source);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, payload, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "OWNED");
    }
    try std.Io.Dir.symLinkAbsolute(io, outside, extract_link, .{});

    const zip_argv = [_][]const u8{ system_tools.ditto, "-c", "-k", "--keepParent", source_root, zip_path };
    try child_mod.runOrFail(io, a, &zip_argv);

    var cask = try parseCask(a,
        \\{"token":"evil","name":["Evil"],"version":"1.0","url":"https://example.invalid/evil.zip","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","artifacts":[{"app":["Evil.app"]}]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };

    const installed = try installer.installZip(zip_path, app_dir, &cask);
    a.free(installed);

    const escaped_payload = try a.print("{s}/Evil.app/Contents/payload", .{outside});
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io, escaped_payload, .{}),
    );
}

test "installZip bounds what an unpinned zip inflates to, and only an unpinned one" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_zip_budget_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const source = try a.print("{s}/source/Big.app/Contents", .{base});
    const source_root = try a.print("{s}/source/Big.app", .{base});
    const zip_path = try a.print("{s}/big.zip", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    try std.Io.Dir.cwd().createDirPath(io, source);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    {
        const zeros = try a.alloc(u8, 64 * 1024);
        @memset(zeros, 0);
        const f = try std.Io.Dir.createFileAbsolute(io, try a.print("{s}/payload", .{source}), .{});
        defer f.close(io);
        try f.writeStreamingAll(io, zeros);
    }
    try child_mod.runOrFail(io, a, &.{ system_tools.ditto, "-c", "-k", "--keepParent", source_root, zip_path });

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
        .unverified_zip_budget = 4096,
    };
    const placed = try a.print("{s}/Big.app", .{app_dir});

    var unpinned = try parseCask(a,
        \\{"token":"big","name":["Big"],"version":"1.0","url":"https://example.invalid/big.zip","sha256":"no_check","artifacts":[{"app":["Big.app"]}]}
    );
    defer unpinned.deinit();
    try std.testing.expectError(error.InstallFailed, installer.installZip(zip_path, app_dir, &unpinned));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, placed, .{}));

    // A pinned digest already vouches for the bytes, so the budget is not consulted.
    var pinned = try parseCask(a,
        \\{"token":"big","name":["Big"],"version":"1.0","url":"https://example.invalid/big.zip","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","artifacts":[{"app":["Big.app"]}]}
    );
    defer pinned.deinit();
    a.free(try installer.installZip(zip_path, app_dir, &pinned));
    try std.Io.Dir.accessAbsolute(io, placed, .{});
}

test "an unpinned ZIP whose file name holds a wildcard is refused" {
    // The size check runs unzip too. `big-1.0[a].zip` measures the small
    // `big-1.0a.zip`, and ditto then extracts the large file.
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_zip_glob_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/big/Big.app/Contents", .{base}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/small", .{base}));
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    for ([_][]const u8{ "big/Big.app/Contents/payload", "small/f" }, [_][]const u8{ &@as([64 * 1024]u8, @splat(0)), "" }) |sub, body| {
        const f = try std.Io.Dir.createFileAbsolute(io, try a.print("{s}/{s}", .{ base, sub }), .{});
        defer f.close(io);
        try f.writeStreamingAll(io, body);
    }
    const zip_path = try a.print("{s}/big-1.0[a].zip", .{base});
    try child_mod.runOrFail(io, a, &.{ system_tools.ditto, "-c", "-k", try a.print("{s}/small", .{base}), try a.print("{s}/big-1.0a.zip", .{base}) });
    try child_mod.runOrFail(io, a, &.{ system_tools.ditto, "-c", "-k", try a.print("{s}/big", .{base}), zip_path });

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
        .unverified_zip_budget = 4096,
    };
    var unpinned = try parseCask(a,
        \\{"token":"big","name":["Big"],"version":"1.0[a]","url":"https://example.invalid/big.zip","sha256":"no_check","artifacts":[{"app":["Big.app"]}]}
    );
    defer unpinned.deinit();
    try std.testing.expectError(error.InstallFailed, installer.installZip(zip_path, app_dir, &unpinned));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/Big.app", .{app_dir}), .{}));
}

test "parseCask does not length-cap a clean version" {
    const a = std.testing.allocator;
    // Versions have no length convention: the only cap is the filename
    // limit they have to fit, and a long clean version stays under it.
    var ver: [200]u8 = undefined;
    @memset(&ver, '9');
    const json = try a.print(
        \\{{"token":"firefox","version":"{s}","url":"https://e/x.dmg"}}
    ,
        .{ver},
    );
    defer a.free(json);
    var cask = try parseCask(a, json);
    cask.deinit();
}

test "parseCask caps a version at the filename limit it has to fit" {
    const a = std.testing.allocator;
    // The version names Caskroom/<token>/<version>; a longer one could be
    // recorded but never read back or removed.
    inline for (.{ std.Io.Dir.max_name_bytes, std.Io.Dir.max_name_bytes + 1 }) |len| {
        const json = "{\"token\":\"box\",\"version\":\"" ++ &@as([len]u8, @splat('9')) ++ "\",\"url\":\"https://e/x.dmg\"}";
        if (len <= std.Io.Dir.max_name_bytes) {
            var cask = try parseCask(a, json);
            cask.deinit();
        } else {
            try std.testing.expectError(CaskError.ParseFailed, parseCask(a, json));
        }
    }
}

/// Answers `hdiutil attach`, `info` and `detach` the way the real tool does.
/// Attach outcomes play back in order; `info` always lists `info_text`.
/// `replay` keeps what production would print, so tests can read it.
const FakeHdiutil = struct {
    const Outcome = struct { code: u8, stderr: []const u8 };
    var attach_outcomes: []const Outcome = &.{};
    var info_text: []const u8 = "";
    var info_truncated = false;
    var attaches: usize = 0;
    var infos: usize = 0;
    var detaches: usize = 0;
    var last_detach_buf: [64]u8 = undefined;
    var last_detach: []const u8 = "";
    /// How many detaches answer "Resource busy"; a forced one never does.
    var busy_detaches: usize = 0;
    var replayed_buf: [256]u8 = undefined;
    var replayed: []const u8 = "";

    fn script(outcomes: []const Outcome, info: []const u8) void {
        attach_outcomes = outcomes;
        info_text = info;
        info_truncated = false;
        attaches = 0;
        infos = 0;
        detaches = 0;
        last_detach = "";
        busy_detaches = 0;
        replayed = "";
    }

    pub fn run(_: std.Io, allocator: std.mem.Allocator, argv: []const []const u8) child_mod.ChildError!child_mod.RunReport {
        const verb = argv[1];
        if (std.mem.eql(u8, verb, "info")) {
            infos += 1;
            const stdout = try allocator.dupe(u8, info_text);
            errdefer allocator.free(stdout);
            return .{ .code = 0, .stdout = stdout, .stderr = try allocator.alloc(u8, 0), .truncated = info_truncated };
        }
        const empty = try allocator.alloc(u8, 0);
        errdefer allocator.free(empty);
        if (std.mem.eql(u8, verb, "attach")) {
            const o = attach_outcomes[attaches];
            attaches += 1;
            return .{ .code = o.code, .stdout = empty, .stderr = try allocator.dupe(u8, o.stderr) };
        }
        std.debug.assert(std.mem.eql(u8, verb, "detach"));
        detaches += 1;
        @memcpy(last_detach_buf[0..argv[2].len], argv[2]);
        last_detach = last_detach_buf[0..argv[2].len];
        const forced = std.mem.eql(u8, argv[argv.len - 1], "-force");
        const busy = !forced and busy_detaches > 0;
        if (busy) busy_detaches -= 1;
        return .{ .code = if (busy) 16 else 0, .stdout = empty, .stderr = try allocator.alloc(u8, 0) };
    }

    pub fn replay(_: std.Io, report: child_mod.RunReport) void {
        const out = std.mem.print(&replayed_buf, "{s}{s}", .{ report.stderr, report.stdout }) catch unreachable;
        replayed = out;
    }
};

const busy_attach_stderr = "hdiutil: attach failed - Resource temporarily unavailable\n";
/// Same number of retries as production, without the waits.
const no_wait: [attach_backoff_ms.len]u32 = @splat(0);
const fake_dmg = "/cache/sp ace/a b.dmg";
const fake_mount = "/prefix/tmp/mount_x";

/// `hdiutil info -plist` as macOS prints it, with `images` the image dicts.
fn infoPlist(comptime images: []const u8) []const u8 {
    return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
        "<plist version=\"1.0\">\n<dict>\n" ++
        "\t<key>framework</key>\n\t<string>683.160.3.702.1</string>\n" ++
        "\t<key>images</key>\n\t<array>\n" ++ images ++ "\t</array>\n" ++
        "\t<key>vendor</key>\n\t<string>Apple</string>\n</dict>\n</plist>\n";
}

/// One image dict; `devices` are its system-entities dicts.
fn imageDict(comptime path: []const u8, comptime devices: []const u8) []const u8 {
    return "\t\t<dict>\n" ++
        "\t\t\t<key>autodiskmount</key>\n\t\t\t<true/>\n" ++
        "\t\t\t<key>hdid-pid</key>\n\t\t\t<integer>15603</integer>\n" ++
        "\t\t\t<key>image-path</key>\n\t\t\t<string>" ++ path ++ "</string>\n" ++
        "\t\t\t<key>system-entities</key>\n\t\t\t<array>\n" ++ devices ++ "\t\t\t</array>\n" ++
        "\t\t\t<key>writeable</key>\n\t\t\t<false/>\n" ++
        "\t\t</dict>\n";
}

/// One system-entities dict; a null `mount` prints no mount-point key.
fn deviceDict(comptime dev: []const u8, comptime hint: []const u8, comptime mount: ?[]const u8) []const u8 {
    return "\t\t\t\t<dict>\n" ++
        "\t\t\t\t\t<key>content-hint</key>\n\t\t\t\t\t<string>" ++ hint ++ "</string>\n" ++
        "\t\t\t\t\t<key>dev-entry</key>\n\t\t\t\t\t<string>" ++ dev ++ "</string>\n" ++
        (if (mount) |m| "\t\t\t\t\t<key>mount-point</key>\n\t\t\t\t\t<string>" ++ m ++ "</string>\n" else "") ++
        "\t\t\t\t</dict>\n";
}

/// The target image attached with nothing mounted, then another image with
/// nothing mounted. Only the path tells the two apart.
const leaked_info = infoPlist(
    imageDict(fake_dmg, deviceDict("/dev/disk4", "GUID_partition_scheme", null) ++
        deviceDict("/dev/disk4s1", "7C3457EF-0000-11AA-AA11-00306543ECAC", null) ++
        deviceDict("/dev/disk5", "EF57347C-0000-11AA-AA11-00306543ECAC", null) ++
        deviceDict("/dev/disk5s1", "41504653-0000-11AA-AA11-00306543ECAC", null)) ++
        imageDict("/tmp/other.dmg", deviceDict("/dev/disk8", "GUID_partition_scheme", null) ++
            deviceDict("/dev/disk9s1", "41504653-0000-11AA-AA11-00306543ECAC", null)),
);

test "staleDisks names the whole disk of the target image only" {
    var buf: [8][]const u8 = undefined;
    const disks = staleDisks(leaked_info, fake_dmg, &buf);
    // The first device is the whole disk; detaching it takes the
    // synthesized APFS container and every slice with it.
    try std.testing.expectEqual(@as(usize, 1), disks.len);
    try std.testing.expectEqualStrings("/dev/disk4", disks[0]);
}

test "staleDisks leaves a mounted copy of the target image alone" {
    // A user may mount the cached image by hand; that mount is not ours.
    const mounted = infoPlist(imageDict(fake_dmg, deviceDict("/dev/disk4", "GUID_partition_scheme", null) ++
        deviceDict("/dev/disk5s1", "41504653-0000-11AA-AA11-00306543ECAC", "/Volumes/A B")));
    var buf: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), staleDisks(mounted, fake_dmg, &buf).len);
}

test "staleDisks does not let a crafted image name add an attach of the target" {
    // In the text form this name starts a new block that names the cached
    // image and a disk that is not its own. The plist escapes the name, so
    // it stays one string of another image.
    const forged_name = "/tmp/x.dmg\n================================================\n" ++
        "image-path      : " ++ fake_dmg ++ "\n/dev/disk2\tGUID_partition_scheme\t\n" ++
        "&lt;/string&gt;&lt;key&gt;image-path&lt;/key&gt;&lt;string&gt;" ++ fake_dmg;
    const crafted = infoPlist(imageDict(forged_name, deviceDict("/dev/disk2", "GUID_partition_scheme", null)));
    var buf: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), staleDisks(crafted, fake_dmg, &buf).len);
}

test "staleDisks finds the target when its path holds characters the plist escapes" {
    // A cache path can hold `&`, `<` or `>`; the plist writes them as entities.
    const escaped = infoPlist(imageDict("/cache/a&amp;b &lt;c&gt;.dmg", deviceDict("/dev/disk4", "GUID_partition_scheme", null)));
    var buf: [8][]const u8 = undefined;
    const disks = staleDisks(escaped, "/cache/a&b <c>.dmg", &buf);
    try std.testing.expectEqual(@as(usize, 1), disks.len);
    try std.testing.expectEqualStrings("/dev/disk4", disks[0]);
}

test "staleDisks detaches nothing when the image path holds an entity it does not know" {
    // Guessing what an entity means could name the wrong image.
    const unknown = infoPlist(imageDict("/cache/a&#38;b.dmg", deviceDict("/dev/disk4", "GUID_partition_scheme", null)));
    var buf: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), staleDisks(unknown, "/cache/a&b.dmg", &buf).len);
}

test "attachDmg reports a Ctrl-C during the attach, not hdiutil's text" {
    // An interrupted attach fails with a text that names another cause.
    defer signals.setInterruptedForTest(false);
    FakeHdiutil.script(&.{.{ .code = 1, .stderr = "hdiutil: attach failed - no such file or directory\n" }}, leaked_info);
    signals.setInterruptedForTest(true);
    try std.testing.expectError(error.UserInterrupted, attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, true, FakeHdiutil));
    try std.testing.expectEqualStrings("", FakeHdiutil.replayed);
    // The device the failed attach left still goes.
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.detaches);
}

test "attachDmg detaches nothing when the hdiutil info listing was cut short" {
    // A cut can end a device name early (/dev/disk12 reads as /dev/disk1),
    // which would detach a disk that is not ours.
    FakeHdiutil.script(&.{.{ .code = 1, .stderr = "hdiutil: attach failed - image not recognized\n" }}, leaked_info);
    FakeHdiutil.info_truncated = true;
    try std.testing.expectError(error.NonZeroExit, attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, true, FakeHdiutil));
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.infos);
    try std.testing.expectEqual(@as(usize, 0), FakeHdiutil.detaches);
}

test "attachDmg stops waiting and does not attach again after Ctrl-C" {
    // The user asked to stop; a later attach that works would install anyway.
    defer signals.armInterruptAfterForTest(0);
    defer signals.setInterruptedForTest(false);
    FakeHdiutil.script(&.{
        .{ .code = 1, .stderr = busy_attach_stderr },
        .{ .code = 0, .stderr = "" },
    }, leaked_info);
    // The second poll is inside the wait, so a wait that sleeps the whole
    // 2 s without a poll attaches again and passes.
    signals.armInterruptAfterForTest(2);
    try std.testing.expectError(error.UserInterrupted, attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &.{2000}, true, FakeHdiutil));
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.attaches);
    // The user stopped the install, so the busy text is not shown as a cause.
    try std.testing.expectEqualStrings("", FakeHdiutil.replayed);
}

test "attachDmg keeps retrying after Ctrl-C when it puts a version back" {
    // A put-back repairs a failed upgrade; stopping it leaves no version.
    defer signals.setInterruptedForTest(false);
    FakeHdiutil.script(&.{
        .{ .code = 1, .stderr = busy_attach_stderr },
        .{ .code = 0, .stderr = "" },
    }, leaked_info);
    signals.setInterruptedForTest(true);
    try attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, false, FakeHdiutil);
    try std.testing.expectEqual(@as(usize, 2), FakeHdiutil.attaches);
}

test "attachDmg does not query hdiutil after a clean attach" {
    FakeHdiutil.script(&.{.{ .code = 0, .stderr = "" }}, leaked_info);
    try attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, true, FakeHdiutil);
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.attaches);
    try std.testing.expectEqual(@as(usize, 0), FakeHdiutil.infos);
    try std.testing.expectEqual(@as(usize, 0), FakeHdiutil.detaches);
}

test "attachDmg detaches what a busy refusal left attached, then retries" {
    // The refused attach keeps the image attached, and that device blocks
    // the next attach of the same file, so it goes before each retry.
    FakeHdiutil.script(&.{
        .{ .code = 1, .stderr = busy_attach_stderr },
        .{ .code = 1, .stderr = busy_attach_stderr },
        .{ .code = 0, .stderr = "" },
    }, leaked_info);
    try attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, true, FakeHdiutil);
    try std.testing.expectEqual(@as(usize, 3), FakeHdiutil.attaches);
    try std.testing.expectEqual(@as(usize, 2), FakeHdiutil.detaches);
    try std.testing.expectEqualStrings("/dev/disk4", FakeHdiutil.last_detach);
}

test "attachDmg gives up on a service that stays busy, and leaks no device" {
    // A bound keeps a stuck service from hanging the install.
    const busy: [no_wait.len + 1]FakeHdiutil.Outcome = @splat(.{ .code = 1, .stderr = busy_attach_stderr });
    FakeHdiutil.script(&busy, leaked_info);
    try std.testing.expectError(error.NonZeroExit, attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, true, FakeHdiutil));
    try std.testing.expectEqual(@as(usize, no_wait.len + 1), FakeHdiutil.attaches);
    try std.testing.expectEqual(@as(usize, no_wait.len + 1), FakeHdiutil.detaches);
}

test "attachDmg does not retry an image the service rejects, and leaks no device" {
    // A corrupt or unsupported image fails the same way on every attempt.
    FakeHdiutil.script(&.{
        .{ .code = 1, .stderr = "hdiutil: attach failed - image not recognized\n" },
        .{ .code = 0, .stderr = "" },
    }, leaked_info);
    try std.testing.expectError(error.NonZeroExit, attachDmg(std.testing.io, std.testing.allocator, fake_dmg, fake_mount, &no_wait, true, FakeHdiutil));
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.attaches);
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.detaches);
    // The user sees why hdiutil refused the image.
    try std.testing.expectEqualStrings("hdiutil: attach failed - image not recognized\n", FakeHdiutil.replayed);
}

/// Write `data`, an XML region and a UDIF trailer that points at the region.
fn writeUdif(io: std.Io, path: []const u8, data: []const u8, xml: []const u8) !void {
    var trailer: [512]u8 = @splat(0);
    @memcpy(trailer[0..4], "koly");
    std.mem.writeInt(u64, trailer[216..224], data.len, .big);
    std.mem.writeInt(u64, trailer[224..232], xml.len, .big);
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    for ([_][]const u8{ data, xml, &trailer }) |part| try file.writeStreamingAll(io, part);
}

fn licenseTestPath(buf: []u8) ![]const u8 {
    return std.mem.print(buf, "/tmp/malt_license_{d}_{d}.dmg", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) });
}

test "hasEmbeddedLicense reads the resource fork the trailer names, including split keys" {
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const data: [8192]u8 = @splat(0);

    // A real image keeps its data before the XML, so the offset is not 0.
    try writeUdif(io, path, &data, license_key);
    try std.testing.expect(try hasEmbeddedLicense(io, path));

    // The key crosses the end of the first read.
    var split: [8224]u8 = @splat(0);
    @memcpy(split[8188..][0..license_key.len], license_key);
    try writeUdif(io, path, &data, &split);
    try std.testing.expect(try hasEmbeddedLicense(io, path));

    // The same bytes in the data fork are not a license.
    try writeUdif(io, path, &split, "<plist/>");
    try std.testing.expect(!try hasEmbeddedLicense(io, path));

    // A key cut short at the end of the region is not a key.
    try writeUdif(io, path, &data, license_key[0 .. license_key.len - 1]);
    try std.testing.expect(!try hasEmbeddedLicense(io, path));
}

test "hasEmbeddedLicense ignores a trailer that points outside the image" {
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const end = 64 + license_key.len;
    const data: [64]u8 = @splat(0);

    for ([_][2]u64{
        // Starts inside and ends one byte into the trailer.
        .{ 64, license_key.len + 1 },
        .{ end + 1, license_key.len },
        .{ std.math.maxInt(u64), license_key.len },
        .{ 64, std.math.maxInt(u64) },
    }) |row| {
        try writeUdif(io, path, &data, license_key);
        const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
        defer file.close(io);
        var raw: [16]u8 = undefined;
        std.mem.writeInt(u64, raw[0..8], row[0], .big);
        std.mem.writeInt(u64, raw[8..16], row[1], .big);
        try file.writePositionalAll(io, &raw, end + 216);
        std.testing.expect(!try hasEmbeddedLicense(io, path)) catch |e| {
            std.debug.print("offset {d} length {d}\n", .{ row[0], row[1] });
            return e;
        };
    }

    // Too short for a trailer, and a trailer without the magic.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "koly" });
    try std.testing.expect(!try hasEmbeddedLicense(io, path));
    const zeros: [1024]u8 = @splat(0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &zeros });
    try std.testing.expect(!try hasEmbeddedLicense(io, path));
}

test "maskEmbeddedLicense renames every key and nothing else" {
    // One key left behind is enough for hdiutil to prompt.
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const data = "head " ++ license_key ++ " tail";
    // Three keys, one of them across the end of the first read.
    var xml: [8300]u8 = @splat('.');
    @memcpy(xml[10..][0..license_key.len], license_key);
    @memcpy(xml[8190..][0..license_key.len], license_key);
    @memcpy(xml[8280..][0..license_key.len], license_key);
    try writeUdif(io, path, data, &xml);

    try maskEmbeddedLicense(io, path);

    const size = data.len + xml.len + 512;
    const got = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(got);
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    try std.testing.expectEqual(size, try file.readPositionalAll(io, got, 0));
    // The same key bytes in the data fork stay: only the XML region is read.
    try std.testing.expectEqualStrings(data, got[0..data.len]);
    var want = xml;
    for ([_]usize{ 10, 8190, 8280 }) |at| @memcpy(want[at..][0..license_key.len], license_key_masked);
    try std.testing.expectEqualSlices(u8, &want, got[data.len..][0..xml.len]);
    try std.testing.expect(!try hasEmbeddedLicense(io, path));

    // A second pass finds nothing to change.
    try maskEmbeddedLicense(io, path);
}

test "maskEmbeddedLicense masks a region that holds thousands of keys" {
    // The cost is one pass over the region, not one read and write per key.
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const keys = 4000;
    var xml: [license_key.len * keys]u8 = undefined;
    for (0..keys) |i| @memcpy(xml[i * license_key.len ..][0..license_key.len], license_key);
    try writeUdif(io, path, "data", &xml);
    try std.testing.expect(try hasEmbeddedLicense(io, path));
    try maskEmbeddedLicense(io, path);
    try std.testing.expect(!try hasEmbeddedLicense(io, path));
}

test "maskEmbeddedLicense leaves a file that is no disk image alone" {
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = license_key });
    try maskEmbeddedLicense(io, path);
    var buf: [license_key.len]u8 = undefined;
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    _ = try file.readPositionalAll(io, &buf, 0);
    try std.testing.expectEqualStrings(license_key, &buf);
}

test "maskEmbeddedLicense fails on a missing image instead of passing it on" {
    // A swallowed error here would attach the unmasked image and cancel the attach.
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    try std.testing.expectError(error.FileNotFound, maskEmbeddedLicense(std.testing.io, path));
}

test "copyWithoutLicense masks a read-only copy and keeps the source" {
    // The cache can hold an image with no write bit; the private copy must
    // still take the mask.
    const io = std.testing.io;
    var src_buf: [128]u8 = undefined;
    const src = try licenseTestPath(&src_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
    var dst_buf: [128]u8 = undefined;
    const dst = try licenseTestPath(&dst_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, dst) catch {};
    try writeUdif(io, src, "data", license_key);
    {
        const f = try std.Io.Dir.openFileAbsolute(io, src, .{});
        defer f.close(io);
        try f.setPermissions(io, std.Io.File.Permissions.fromMode(0o444));
    }

    try copyWithoutLicense(io, src, dst, null);

    try std.testing.expect(try hasEmbeddedLicense(io, src));
    try std.testing.expect(!try hasEmbeddedLicense(io, dst));
    // A planted destination is not written through.
    try std.testing.expectError(error.AlreadyExists, copyWithoutLicense(io, src, dst, null));
}

test "detachMount forces a volume that stays busy" {
    // The image copy is deleted next; an image that stays attached keeps its
    // blocks allocated until a reboot.
    FakeHdiutil.script(&.{}, "");
    FakeHdiutil.busy_detaches = 1;
    detachMount(std.testing.io, std.testing.allocator, fake_mount, FakeHdiutil);
    try std.testing.expectEqual(@as(usize, 2), FakeHdiutil.detaches);
    try std.testing.expectEqualStrings(fake_mount, FakeHdiutil.last_detach);

    FakeHdiutil.script(&.{}, "");
    detachMount(std.testing.io, std.testing.allocator, fake_mount, FakeHdiutil);
    try std.testing.expectEqual(@as(usize, 1), FakeHdiutil.detaches);
}

/// An installer over `<base>/prefix` for tests that need only its temp tree.
fn tempTreeInstaller(io: std.Io, a: std.mem.Allocator, base: []const u8) !CaskInstaller {
    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    return .{ .allocator = a, .io = io, .environ = .empty, .prefix = prefix, .cache_dir = unused_cache_dir, .db = undefined, .progress = null };
}

test "sweepStaleImages removes a killed run's copies and nothing else" {
    // A copy a killed run left can fill the disk, and nothing else deletes it.
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.print("/tmp/malt_cask_sweep_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) });
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    var installer = try tempTreeInstaller(io, a, base);

    const tmp = try a.print("{s}/tmp", .{installer.prefix});
    const keep = try a.print("{s}/keep", .{base});
    for ([_][]const u8{
        try a.print("{s}/cask_convert_a_0", .{tmp}),
        try a.print("{s}/cask_convert_b_0", .{tmp}),
        try a.print("{s}/cask_mount_a_0", .{tmp}),
        try a.print("{s}/other_0", .{tmp}),
        keep,
    }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
        if (std.mem.find(u8, dir, "cask_mount_") == null)
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/image.cdr", .{dir}), .data = "raw" });
    }
    // A planted link must not lead the delete out of the temp tree.
    try std.Io.Dir.symLinkAbsolute(io, keep, try a.print("{s}/cask_convert_link", .{tmp}), .{});

    installer.sweepStaleImages();

    for ([_][]const u8{ "cask_convert_a_0", "cask_convert_b_0", "cask_mount_a_0" }) |name|
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/{s}", .{ tmp, name }), .{}));
    try std.Io.Dir.accessAbsolute(io, try a.print("{s}/other_0/image.cdr", .{tmp}), .{});
    try std.Io.Dir.accessAbsolute(io, try a.print("{s}/image.cdr", .{keep}), .{});
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(io, try a.print("{s}/cask_convert_link", .{tmp}), &link_buf);

    // Every install clears them, also one that then fails.
    const again = try a.print("{s}/cask_convert_a_1", .{tmp});
    try std.Io.Dir.cwd().createDirPath(io, again);
    var cask = try parseCask(a,
        \\{"token":"sweeper","name":["Sweeper"],"version":"1.0","url":"https://example.invalid/s.dmg","sha256":"no_check","artifacts":[{"app":["S.app"]}]}
    );
    defer cask.deinit();
    installer.offline = true;
    if (installer.install(&cask)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, again, .{}));

    // A prefix with no temp tree has nothing to sweep.
    try std.Io.Dir.cwd().deleteTree(io, tmp);
    installer.sweepStaleImages();
}

/// Install a file that is not a disk image, so each attach fails at once.
/// Expect `want`, and expect no mount directory left under tmp.
fn expectBrokenDmgInstall(want: anyerror, put_back: bool) !void {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_bad_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const tmp = try a.print("{s}/tmp", .{prefix});
    const dmg_path = try a.print("{s}/broken.dmg", .{base});
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dmg_path, .data = "not a disk image" });

    var cask = try parseCask(a,
        \\{"token":"broken","name":["Broken"],"version":"1.0","url":"https://example.invalid/broken.dmg","sha256":"no_check","artifacts":[{"binary":["broken"]}]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
        // Any failed attach proves the cleanup; a busy service under parallel
        // runs must not add the production waits to this test.
        .attach_waits_ms = &.{},
        .put_back = put_back,
    };
    try std.testing.expectError(want, installer.installDmg(dmg_path, try a.print("{s}/Applications", .{base}), &cask));

    // Every failed install would add one more empty directory under tmp.
    var dir = try std.Io.Dir.openDirAbsolute(io, tmp, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    try std.testing.expect((try it.next(io)) == null);
}

test "installDmg leaves no mount directory behind when the attach fails" {
    try expectBrokenDmgInstall(error.InstallFailed, false);
}

test "installDmg stops at a Ctrl-C, but not when it puts a version back" {
    defer signals.setInterruptedForTest(false);
    signals.setInterruptedForTest(true);
    // A "failed" line would send the user to look for a fault.
    try expectBrokenDmgInstall(error.UserInterrupted, false);
    // The old version is already gone; a stopped put-back leaves none.
    try expectBrokenDmgInstall(error.InstallFailed, true);
}

test "installError keeps a Ctrl-C apart from an install failure" {
    try std.testing.expectEqual(CaskError.UserInterrupted, CaskInstaller.installError(error.UserInterrupted));
}

var dmg_test_seq: std.atomic.Value(u32) = .init(0);

test "installDmg installs a disk image that ships only a binary" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_bin_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const source_root = try a.print("{s}/source", .{base});
    const dmg_path = try a.print("{s}/vault.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    try std.Io.Dir.cwd().createDirPath(io, source_root);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    const exe = try a.print("{s}/vault", .{source_root});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "echo vault\n" });
    try child_mod.runOrFail(io, a, &.{ "/bin/chmod", "755", exe });
    try child_mod.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", source_root, "-volname", "VaultVol", dmg_path });

    var cask = try parseCask(a,
        \\{"token":"vault","name":["Vault"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["vault"],"target":"$HOMEBREW_PREFIX/bin/vault"}]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    _ = try installer.installDmg(dmg_path, app_dir, &cask);

    // The volume is unmounted on return, so the link must lead into the Caskroom copy.
    const copy = try a.print("{s}/Caskroom/vault/1.0/vault", .{prefix});
    try std.Io.Dir.cwd().access(io, copy, .{});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().readLink(io, try a.print("{s}/bin/vault", .{prefix}), &buf);
    try std.testing.expect(std.mem.endsWith(u8, buf[0..len], "Caskroom/vault/1.0/vault"));

    // A volume with neither a bundle nor a binary stanza still has nothing to place.
    var empty = try parseCask(a,
        \\{"token":"nothing","name":["Nothing"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"zap":[]}]}
    );
    defer empty.deinit();
    try std.testing.expectError(error.NothingToPlace, installer.installDmg(dmg_path, app_dir, &empty));

    // Pin: stanzas that name nothing under the Caskroom leave nothing to place
    // (this already held before the binary-only path existed).
    var appdir_only = try parseCask(a,
        \\{"token":"nope","name":["Nope"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["$APPDIR/Foo.app/x"],"target":"$HOMEBREW_PREFIX/bin/nope"}]}
    );
    defer appdir_only.deinit();
    try std.testing.expectError(error.NothingToPlace, installer.installDmg(dmg_path, app_dir, &appdir_only));

    // Only the prefix's own files are named: nothing on the volume to keep.
    var prefix_only = try parseCask(a,
        \\{"token":"pfx","name":["Pfx"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["$HOMEBREW_PREFIX/bin/other"]}]}
    );
    defer prefix_only.deinit();
    try std.testing.expectError(error.NothingToPlace, installer.installDmg(dmg_path, app_dir, &prefix_only));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/Caskroom/pfx", .{prefix}), .{}));

    // A link that fails after the copy takes the copy with it.
    var bad_link = try parseCask(a,
        \\{"token":"badlink","name":["Bad"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["vault/nothere"]}]}
    );
    defer bad_link.deinit();
    try std.testing.expectError(error.InstallFailed, installer.installDmg(dmg_path, app_dir, &bad_link));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/Caskroom/badlink", .{prefix}), .{}));

    // An unpinned image larger than the budget is refused before any copy.
    installer.unverified_zip_budget = 4;
    try std.testing.expectError(error.InstallFailed, installer.installDmg(dmg_path, app_dir, &cask));

    // A directory the walk cannot open does not end the count before the big file.
    const walk_root = try a.print("{s}/walk", .{base});
    const locked = try a.print("{s}/locked", .{walk_root});
    try std.Io.Dir.cwd().createDirPath(io, locked);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/big", .{walk_root}), .data = "0123456789" });
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "000", locked });
    defer child_mod.runOrFail(io, a, &.{ system_tools.chmod, "700", locked }) catch {};
    try std.testing.expect(!installer.volumeWithin(walk_root, 4));
    try std.testing.expect(installer.volumeWithin(walk_root, 4096));
}

const license_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0"><dict>
    \\<key>LPic</key><array><dict><key>Attributes</key><string>0x0000</string><key>ID</key><string>5000</string>
    \\<key>Name</key><string>English</string><key>Data</key><data>AAAAAQAAAAAAAA==</data></dict></array>
    \\<key>STR#</key><array><dict><key>Attributes</key><string>0x0000</string><key>ID</key><string>5000</string>
    \\<key>Name</key><string>English</string><key>Data</key><data>AAYHRW5nbGlzaAVBZ3JlZQhEaXNhZ3JlZQVQcmludARTYXZlBFRlc3Q=</data></dict></array>
    \\<key>TEXT</key><array><dict><key>Attributes</key><string>0x0000</string><key>ID</key><string>5000</string>
    \\<key>Name</key><string>English</string><key>Data</key><data>Rml4dHVyZSBhZ3JlZW1lbnQ=</data></dict></array>
    \\</dict></plist>
;

/// A real disk image that ships one binary and embeds a license.
fn writeLicensedVaultImage(io: std.Io, a: std.mem.Allocator, base: []const u8, prefix: []const u8, dmg_path: []const u8) !void {
    const source_root = try a.print("{s}/source", .{base});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    try std.Io.Dir.cwd().createDirPath(io, source_root);
    const exe = try a.print("{s}/vault", .{source_root});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "echo vault\n" });
    try child_mod.runOrFail(io, a, &.{ "/bin/chmod", "755", exe });
    try child_mod.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", source_root, "-volname", "VaultVol", dmg_path });
    const plist = try a.print("{s}/license.plist", .{base});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = plist, .data = license_plist });
    try child_mod.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "udifrez", dmg_path, "-xml", plist });
}

fn expectNoCaskScratch(io: std.Io, prefix: []const u8, a: std.mem.Allocator) !void {
    var dir = try std.Io.Dir.openDirAbsolute(io, try a.print("{s}/tmp", .{prefix}), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, "cask_"));
}

test "installDmg installs an unpinned licensed image without agreeing to its license" {
    // An unpinned cask reaches the same prompt as a pinned one; with no
    // terminal the attach would be cancelled.
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_lic_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const dmg_path = try a.print("{s}/vault.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try writeLicensedVaultImage(io, a, base, prefix, dmg_path);
    const before = try std.Io.Dir.cwd().readFileAlloc(io, dmg_path, a, .limited(16 * 1024 * 1024));

    var cask = try parseCask(a,
        \\{"token":"vault","name":["Vault"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["vault"],"target":"$HOMEBREW_PREFIX/bin/vault"}]}
    );
    defer cask.deinit();
    var installer = try tempTreeInstaller(io, a, base);
    installer.prefix = prefix;
    _ = try installer.installDmg(dmg_path, app_dir, &cask);

    try std.testing.expect(installer.license_skipped);
    try std.Io.Dir.cwd().access(io, try a.print("{s}/Caskroom/vault/1.0/vault", .{prefix}), .{});
    // The cached image is shared; only the private copy is masked.
    const after = try std.Io.Dir.cwd().readFileAlloc(io, dmg_path, a, .limited(16 * 1024 * 1024));
    try std.testing.expectEqualSlices(u8, before, after);
    try expectNoCaskScratch(io, prefix, a);
}

test "installDmg keeps the size budget for an unpinned licensed image, and leaves nothing behind" {
    // The copy has the bytes of the original, so the budget on the mounted
    // volume is the only bound and must still apply.
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_litb_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const dmg_path = try a.print("{s}/vault.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try writeLicensedVaultImage(io, a, base, prefix, dmg_path);

    var cask = try parseCask(a,
        \\{"token":"vault","name":["Vault"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["vault"],"target":"$HOMEBREW_PREFIX/bin/vault"}]}
    );
    defer cask.deinit();
    var installer = try tempTreeInstaller(io, a, base);
    installer.prefix = prefix;
    installer.unverified_zip_budget = 4;
    try std.testing.expectError(error.InstallFailed, installer.installDmg(dmg_path, app_dir, &cask));
    // The copy and the attach worked; only the budget refused the volume.
    try std.testing.expect(installer.license_skipped);
    try expectNoCaskScratch(io, prefix, a);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/Caskroom/vault", .{prefix}), .{}));
    // No image stays attached.
    const info = try child_mod.run(io, a, &.{ "/usr/bin/hdiutil", "info" });
    try std.testing.expect(std.mem.find(u8, info.stdout, base) == null);
}

test "copyFailure keeps a full disk apart from other copy failures" {
    try std.testing.expectEqual(error.NoSpace, copyFailure(error.NoSpace));
    try std.testing.expectEqual(error.NoSpace, copyFailure(error.NoSpaceLeft));
    try std.testing.expectEqual(error.NoSpace, copyFailure(error.DiskQuota));
    try std.testing.expectEqual(error.UserInterrupted, copyFailure(error.Stopped));
    try std.testing.expectEqual(error.InstallFailed, copyFailure(error.IoError));
    try std.testing.expectEqual(error.InstallFailed, copyFailure(error.PermissionDenied));
}

test "installDmg stops at Ctrl-C after the private copy, and leaves nothing behind" {
    // The copy runs in-process, so a large image is copied to the end unless
    // the flag is read; a rollback put-back must still finish.
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_litc_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const dmg_path = try a.print("{s}/vault.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try writeLicensedVaultImage(io, a, base, prefix, dmg_path);
    var cask = try parseCask(a,
        \\{"token":"vault","name":["Vault"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["vault"],"target":"$HOMEBREW_PREFIX/bin/vault"}]}
    );
    defer cask.deinit();
    const prior = signals.isInterrupted();
    defer signals.setInterruptedForTest(prior);

    signals.setInterruptedForTest(true);
    var installer = try tempTreeInstaller(io, a, base);
    installer.prefix = prefix;
    try std.testing.expectError(error.UserInterrupted, installer.installDmg(dmg_path, app_dir, &cask));
    try std.testing.expect(!installer.license_skipped);
    try expectNoCaskScratch(io, prefix, a);

    // A put-back repairs a failed upgrade, so Ctrl-C does not stop it.
    var put_back = try tempTreeInstaller(io, a, base);
    put_back.prefix = prefix;
    put_back.put_back = true;
    _ = try put_back.installDmg(dmg_path, app_dir, &cask);
    try std.testing.expect(put_back.license_skipped);
}

test "shortfallIfCopied sizes a licensed image against the free space, and spares what needs no copy" {
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = try licenseTestPath(&path_buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    // A hole makes the file larger than any disk without writing it.
    const hole: u64 = 1 << 50;
    {
        var trailer: [512]u8 = @splat(0);
        @memcpy(trailer[0..4], "koly");
        std.mem.writeInt(u64, trailer[216..224], hole, .big);
        std.mem.writeInt(u64, trailer[224..232], license_key.len, .big);
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writePositionalAll(io, license_key, hole);
        try file.writePositionalAll(io, &trailer, hole + license_key.len);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_short_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    var installer = try tempTreeInstaller(io, a, base);
    // A copy a killed run left holds disk that the free-space check would count as used.
    const stale = try a.print("{s}/tmp/cask_convert_stale", .{installer.prefix});
    try std.Io.Dir.cwd().createDirPath(io, stale);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/image.dmg", .{stale}), .data = "x" });
    const short = installer.shortfallIfCopied(path, "/tmp", true) orelse return error.TestExpectedShortfall;
    try std.testing.expect(short.needed > hole);
    try std.testing.expect(short.free < short.needed);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, stale, .{}));
    // A clone takes no new space, so it needs no check.
    try std.testing.expect(installer.shortfallIfCopied(path, "/tmp", false) == null);

    // An image with no license is attached as it is: no copy, no check.
    try writeUdif(io, path, "data", "<plist/>");
    try std.testing.expect(installer.shortfallIfCopied(path, "/tmp", true) == null);
}

test "installDmg keeps an installed app when a binary-only volume holds a stray bundle, and retries over a leftover copy" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_stray_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const source_root = try a.print("{s}/source", .{base});
    const dmg_path = try a.print("{s}/vault.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/Stray.app", .{source_root}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/Stray.app", .{app_dir}));
    const exe = try a.print("{s}/vault", .{source_root});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "echo vault\n" });
    try child_mod.runOrFail(io, a, &.{ "/bin/chmod", "755", exe });
    const installed_marker = try a.print("{s}/Stray.app/keep", .{app_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = installed_marker, .data = "x" });
    try child_mod.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", source_root, "-volname", "StrayVol", dmg_path });

    var cask = try parseCask(a,
        \\{"token":"vault","name":["Vault"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["vault"],"target":"$HOMEBREW_PREFIX/bin/vault"}]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    _ = try installer.installDmg(dmg_path, app_dir, &cask);
    // The stray bundle is not the cask's, so the installed one stays.
    try std.Io.Dir.cwd().access(io, installed_marker, .{});

    // A leftover Caskroom copy (a crash between copy and link) must not block a retry.
    try std.Io.Dir.cwd().deleteFile(io, try a.print("{s}/bin/vault", .{prefix}));
    _ = try installer.installDmg(dmg_path, app_dir, &cask);
    try std.Io.Dir.cwd().access(io, try a.print("{s}/bin/vault", .{prefix}), .{});

    // A copy a killed run left half-written is replaced, not trusted.
    const kept = try a.print("{s}/Caskroom/vault/1.0/vault", .{prefix});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = kept, .data = "x" });
    _ = try installer.installDmg(dmg_path, app_dir, &cask);
    var content: [64]u8 = undefined;
    const got = try std.Io.Dir.cwd().readFile(io, kept, &content);
    try std.testing.expectEqualStrings("echo vault\n", got);

    // Every stanza sits in a bundle the volume lacks: its stray bundle is not adopted.
    var other_app = try parseCask(a,
        \\{"token":"other","name":["Other"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[{"binary":["$APPDIR/Other.app/x"],"target":"$HOMEBREW_PREFIX/bin/other"}]}
    );
    defer other_app.deinit();
    try std.testing.expectError(error.NothingToPlace, installer.installDmg(dmg_path, app_dir, &other_app));
    try std.Io.Dir.cwd().access(io, installed_marker, .{});
}

test "installDmg on a restore keeps an installed app when the volume holds a stray bundle" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_restore_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const source_root = try a.print("{s}/source", .{base});
    const dmg_path = try a.print("{s}/vault.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/Stray.app", .{source_root}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/Stray.app", .{app_dir}));
    const installed_marker = try a.print("{s}/Stray.app/keep", .{app_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = installed_marker, .data = "x" });
    try child_mod.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", source_root, "-volname", "RestoreVol", dmg_path });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE casks (token TEXT, version TEXT, app_path TEXT, tap TEXT);");
    // The binary-only row shape: app_path sits under <prefix>/bin/.
    const row = try a.printSentinel("INSERT INTO casks(token,version,app_path) VALUES('vault','1.0','{s}/bin/vault');", .{prefix}, 0);
    try db.exec(row);

    // No bundle and no Caskroom binary: only the restore guard keeps the volume's stray bundle out.
    var cask = try parseCask(a,
        \\{"token":"vault","name":["Vault"],"version":"1.0","url":"https://example.invalid/vault.dmg","sha256":"no_check","artifacts":[]}
    );
    defer cask.deinit();
    var installer = CaskInstaller.init(io, .empty, a, &db, prefix, unused_cache_dir);
    installer.restoring = true;
    try std.testing.expectError(error.NothingToPlace, installer.installDmg(dmg_path, app_dir, &cask));
    try std.Io.Dir.cwd().access(io, installed_marker, .{});
}

test "promoteBundle refuses a bundle that is a symlink, and copies without group or other write" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_promote_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const stage = try a.print("{s}/stage", .{base});
    const app_dir = try a.print("{s}/apps", .{base});
    try std.Io.Dir.cwd().createDirPath(io, stage);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try std.Io.Dir.symLinkAbsolute(io, "/etc", try a.print("{s}/Evil.app", .{stage}), .{});
    const real = try a.print("{s}/Real.app/x", .{stage});
    try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(real).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = real, .data = "x" });
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "666", real });

    var cask = try parseCask(a,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.dmg","sha256":"no_check","artifacts":[]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = try a.printSentinel("{s}/prefix", .{base}, 0),
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    try std.testing.expectError(error.InstallFailed, installer.promoteBundle(stage, "Evil.app", app_dir, &cask, null));
    try std.Io.Dir.cwd().access(io, stage, .{});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/Evil.app", .{app_dir}), .{}));

    _ = try installer.promoteBundle(stage, "Real.app", app_dir, &cask, null);
    const st = try std.Io.Dir.cwd().statFile(io, try a.print("{s}/Real.app/x", .{app_dir}), .{});
    try std.testing.expectEqual(@as(u32, 0), @backingInt(st.permissions) & 0o022);
}

/// A scratch tree for `promoteBundle`: `stage/Real.app/x` is the new bundle.
const PlaceRig = struct {
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    base: [:0]const u8,

    fn init(tag: []const u8) !*PlaceRig {
        const r = try std.testing.allocator.create(PlaceRig);
        r.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        r.threaded = .init(std.heap.c_allocator, .{});
        const a = r.arena.allocator();
        r.base = try a.printSentinel("/tmp/malt_place_{s}_{d}_{d}", .{ tag, std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
        const io = r.threaded.io();
        std.Io.Dir.cwd().deleteTree(io, r.base) catch {};
        try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/stage/Real.app", .{r.base}));
        try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/apps", .{r.base}));
        try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/prefix/db", .{r.base}));
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/stage/Real.app/x", .{r.base}), .data = "new" });
        return r;
    }

    fn deinit(r: *PlaceRig) void {
        const io = r.threaded.io();
        // A read-only directory stops its own delete.
        child_mod.runOrFail(io, r.arena.allocator(), &.{ "/usr/bin/chflags", "-R", "nouchg", r.base }) catch {};
        child_mod.runOrFail(io, r.arena.allocator(), &.{ system_tools.chmod, "-R", "u+rwx", r.base }) catch {};
        std.Io.Dir.cwd().deleteTree(io, r.base) catch {};
        r.threaded.deinit();
        r.arena.deinit();
        std.testing.allocator.destroy(r);
    }

    fn path(r: *PlaceRig, comptime fmt: []const u8) []const u8 {
        return r.arena.allocator().print("{s}" ++ fmt, .{r.base}) catch @panic("OOM");
    }

    fn place(r: *PlaceRig) !void {
        var cask = try parseCask(r.arena.allocator(),
            \\{"token":"half","name":["Half"],"version":"1.0","url":"https://example.invalid/half.zip","sha256":"no_check","artifacts":[]}
        );
        defer cask.deinit();
        var installer: CaskInstaller = .{
            .allocator = r.arena.allocator(),
            .io = r.threaded.io(),
            .environ = .empty,
            .prefix = try r.arena.allocator().printSentinel("{s}/prefix", .{r.base}, 0),
            .cache_dir = unused_cache_dir,
            .db = undefined,
            .progress = null,
        };
        _ = try installer.promoteBundle(r.path("/stage"), "Real.app", r.path("/apps"), &cask, null);
    }

    fn remove(r: *PlaceRig, target: []const u8) void {
        var installer: CaskInstaller = .{
            .allocator = r.arena.allocator(),
            .io = r.threaded.io(),
            .environ = .empty,
            .prefix = r.arena.allocator().printSentinel("{s}/prefix", .{r.base}, 0) catch @panic("OOM"),
            .cache_dir = unused_cache_dir,
            .db = undefined,
            .progress = null,
        };
        installer.removeApp(target);
    }

    fn mode(r: *PlaceRig, target: []const u8) ![]const u8 {
        const report = try child_mod.run(r.threaded.io(), r.arena.allocator(), &.{ "/usr/bin/stat", "-f", "%Lp", target });
        return std.mem.trim(u8, report.stdout, " \n");
    }

    fn exists(r: *PlaceRig, p: []const u8) bool {
        return if (std.Io.Dir.accessAbsolute(r.threaded.io(), p, .{})) |_| true else |_| false;
    }
};

test "promoteBundle places over an old app that holds a read-only directory the new one lacks" {
    const r = try PlaceRig.init("ro_old");
    defer r.deinit();
    const io = r.threaded.io();
    // The old version shipped a read-only directory; its delete is refused, and main merges.
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app/old_ro"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Real.app/old_ro/f"), .data = "old" });
    try child_mod.runOrFail(io, r.arena.allocator(), &.{ system_tools.chmod, "555", r.path("/apps/Real.app/old_ro") });

    try r.place();
    try std.testing.expect(r.exists(r.path("/apps/Real.app/x")));
}

test "promoteBundle places into an app directory the user cannot write when the app itself is writable" {
    const r = try PlaceRig.init("ro_dir");
    defer r.deinit();
    const io = r.threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Real.app/old"), .data = "old" });
    try child_mod.runOrFail(io, r.arena.allocator(), &.{ system_tools.chmod, "555", r.path("/apps") });

    try r.place();
    try std.testing.expect(r.exists(r.path("/apps/Real.app/x")));
    try std.testing.expect(!r.exists(r.path("/apps/Real.app/old")));
}

/// Make the stage copy fail halfway: ditto copies the rest, then reports.
fn lockStageFile(r: *PlaceRig) !void {
    const locked = r.path("/stage/Real.app/locked");
    try std.Io.Dir.cwd().writeFile(r.threaded.io(), .{ .sub_path = locked, .data = "x" });
    try child_mod.runOrFail(r.threaded.io(), r.arena.allocator(), &.{ system_tools.chmod, "000", locked });
}

fn unlockStageFile(r: *PlaceRig) !void {
    try child_mod.runOrFail(r.threaded.io(), r.arena.allocator(), &.{ system_tools.chmod, "644", r.path("/stage/Real.app/locked") });
}

test "a failed copy over an old app with a read-only directory leaves no app, and the put-back is complete" {
    const r = try PlaceRig.init("fail_ro_old");
    defer r.deinit();
    const io = r.threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app/old_ro"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Real.app/old_ro/f"), .data = "old" });
    try child_mod.runOrFail(io, r.arena.allocator(), &.{ system_tools.chmod, "555", r.path("/apps/Real.app/old_ro") });
    try lockStageFile(r);

    try std.testing.expectError(error.InstallFailed, r.place());
    // Nothing of either version stays at the recorded path.
    try std.testing.expect(goneOrEmptyDir(io, r.path("/apps/Real.app")));

    try unlockStageFile(r);
    try r.place();
    try std.testing.expect(r.exists(r.path("/apps/Real.app/x")));
    try std.testing.expect(r.exists(r.path("/apps/Real.app/locked")));
    try std.testing.expect(!r.exists(r.path("/apps/Real.app/old_ro")));
}

test "a failed copy into a directory the user cannot write leaves an empty app, and the put-back works" {
    const r = try PlaceRig.init("fail_ro_dir");
    defer r.deinit();
    const io = r.threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Real.app/old"), .data = "old" });
    try child_mod.runOrFail(io, r.arena.allocator(), &.{ system_tools.chmod, "555", r.path("/apps") });
    try lockStageFile(r);

    try std.testing.expectError(error.InstallFailed, r.place());
    try std.testing.expect(goneOrEmptyDir(io, r.path("/apps/Real.app")));
    try std.testing.expect(!r.exists(r.path("/apps/Real.app/old")));

    try unlockStageFile(r);
    try r.place();
    try std.testing.expect(r.exists(r.path("/apps/Real.app/x")));
}

test "a first install that fails with an app already there can be retried" {
    const r = try PlaceRig.init("retry");
    defer r.deinit();
    const io = r.threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Real.app/stray"), .data = "old" });
    try lockStageFile(r);

    try std.testing.expectError(error.InstallFailed, r.place());
    try unlockStageFile(r);
    try r.place();
    try std.testing.expect(r.exists(r.path("/apps/Real.app/x")));
    try std.testing.expect(!r.exists(r.path("/apps/Real.app/stray")));
}

test "a failed copy deletes nothing more when part of the old app could not be deleted" {
    const r = try PlaceRig.init("fail_pinned");
    defer r.deinit();
    const io = r.threaded.io();
    const a = r.arena.allocator();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app"));
    const pinned = r.path("/apps/Real.app/pinned");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pinned, .data = "old" });
    // chmod cannot free a file with the user-immutable flag.
    try child_mod.runOrFail(io, a, &.{ "/usr/bin/chflags", "uchg", pinned });
    // Many entries, so a delete that stops at the pinned file still has taken some.
    for (0..12) |i| {
        const d = try a.print("{s}/stage/Real.app/d{d}", .{ r.base, i });
        try std.Io.Dir.cwd().createDirPath(io, d);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/x", .{d}), .data = "new" });
    }
    try lockStageFile(r);

    try std.testing.expectError(error.InstallFailed, r.place());
    try std.testing.expect(r.exists(pinned));
    // What the copy wrote before it failed stays, as it did before any cleanup.
    for (0..12) |i| try std.testing.expect(r.exists(try a.print("{s}/apps/Real.app/d{d}/x", .{ r.base, i })));
}

test "a failed copy of a new app that holds a read-only directory leaves nothing at the app path" {
    const r = try PlaceRig.init("fail_new_ro");
    defer r.deinit();
    const io = r.threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/stage/Real.app/ro"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/stage/Real.app/ro/f"), .data = "new" });
    try child_mod.runOrFail(io, r.arena.allocator(), &.{ system_tools.chmod, "555", r.path("/stage/Real.app/ro") });
    try lockStageFile(r);

    try std.testing.expectError(error.InstallFailed, r.place());
    // The partial copy keeps a read-only directory, which a plain delete cannot empty.
    try std.testing.expect(goneOrEmptyDir(io, r.path("/apps/Real.app")));
}

test "removeApp leaves the app directory when the path ends in a dot" {
    const r = try PlaceRig.init("dot");
    defer r.deinit();
    const io = r.threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Other.app"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Other.app/f"), .data = "keep" });
    r.remove(r.path("/apps/."));
    r.remove(r.path("/apps/Other.app/."));
    try std.testing.expect(r.exists(r.path("/apps/Other.app/f")));
    r.remove(r.path("/apps/Other.app"));
    try std.testing.expect(!r.exists(r.path("/apps/Other.app")));
}

test "removeApp changes no mode outside the bundle through a link inside it" {
    const r = try PlaceRig.init("chmod_links");
    defer r.deinit();
    const io = r.threaded.io();
    const a = r.arena.allocator();
    try std.Io.Dir.cwd().createDirPath(io, r.path("/outside/dir"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/outside/file"), .data = "x" });
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "444", r.path("/outside/file") });
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "500", r.path("/outside/dir") });
    // The read-only directory keeps its links, so the first delete stops and the chmod runs.
    try std.Io.Dir.cwd().createDirPath(io, r.path("/apps/Real.app/ro"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r.path("/apps/Real.app/ro/f"), .data = "x" });
    try std.Io.Dir.symLinkAbsolute(io, r.path("/outside/file"), r.path("/apps/Real.app/ro/link_file"), .{});
    try std.Io.Dir.symLinkAbsolute(io, r.path("/outside/dir"), r.path("/apps/Real.app/ro/link_dir"), .{});
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "555", r.path("/apps/Real.app/ro") });

    r.remove(r.path("/apps/Real.app"));
    try std.testing.expect(!r.exists(r.path("/apps/Real.app")));
    try std.testing.expectEqualStrings("444", try r.mode(r.path("/outside/file")));
    try std.testing.expectEqualStrings("500", try r.mode(r.path("/outside/dir")));
}

test "goneOrEmptyDir: missing and empty read as gone, a file or a filled directory does not" {
    const r = try PlaceRig.init("empty_dir");
    defer r.deinit();
    const io = r.threaded.io();
    try std.testing.expect(goneOrEmptyDir(io, r.path("/apps/none")));
    try std.testing.expect(goneOrEmptyDir(io, r.path("/apps")));
    try std.testing.expect(!goneOrEmptyDir(io, r.path("/stage/Real.app")));
    try std.testing.expect(!goneOrEmptyDir(io, r.path("/stage/Real.app/x")));
}

test "upgradeShortfall ignores a recorded image path that is empty or relative" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE cask_versions (token TEXT, version TEXT, url TEXT, sha256 TEXT, artifact_type TEXT, cache_path TEXT, nested_container TEXT);");
    var installer = CaskInstaller.init(std.testing.io, .empty, std.testing.allocator, &db, "/nonexistent/malt-short", "/nonexistent/malt-short/cache");
    // Only a damaged or edited database holds such a path; opening it would assert.
    inline for (.{ "", "rel/box.dmg" }) |bad| {
        try db.exec("DELETE FROM cask_versions;");
        try db.exec("INSERT INTO cask_versions(token,version,url,sha256,artifact_type,cache_path) VALUES('box','1.0','https://e.invalid/b.dmg','aa','dmg','" ++ bad ++ "');");
        try std.testing.expect(installer.upgradeShortfall("box", "1.0", "/nonexistent/incoming.dmg") == null);
    }
}

test "promoteBundle leaves no partial bundle when the copy fails halfway" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_partial_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    const stage = try a.print("{s}/stage", .{base});
    const app_dir = try a.print("{s}/apps", .{base});
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/Half.app", .{stage}));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/Half.app/ok", .{stage}), .data = "x" });
    const locked = try a.print("{s}/Half.app/locked", .{stage});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = locked, .data = "x" });
    // An unreadable file stops ditto after it has made the destination.
    try child_mod.runOrFail(io, a, &.{ system_tools.chmod, "000", locked });

    var cask = try parseCask(a,
        \\{"token":"half","name":["Half"],"version":"1.0","url":"https://example.invalid/half.zip","sha256":"no_check","artifacts":[]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = try a.printSentinel("{s}/prefix", .{base}, 0),
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    try std.testing.expectError(error.InstallFailed, installer.promoteBundle(stage, "Half.app", app_dir, &cask, null));
    // A leftover bundle would read as an intact install on the next run.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, try a.print("{s}/Half.app", .{app_dir}), .{}));
}

test "linkStanzas puts a replaced link back when a later stanza fails" {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = try a.printSentinel("/tmp/malt_cask_relink_{d}_{d}", .{ std.c.getpid(), dmg_test_seq.fetchAdd(1, .monotonic) }, 0);
    std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    const old = try a.print("{s}/Caskroom/pad/0.9/tool", .{prefix});
    const new_ver = try a.print("{s}/Caskroom/pad/1.0", .{prefix});
    try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(old).?);
    try std.Io.Dir.cwd().createDirPath(io, new_ver);
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/bin", .{prefix}));
    for ([_][]const u8{ old, try a.print("{s}/tool", .{new_ver}) }) |f| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = f, .data = "echo t\n" });
    }
    const link = try a.print("{s}/bin/tool", .{prefix});
    // Links hold resolved paths, which is how ownership is judged.
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const old_real = try a.dupe(u8, real_buf[0..try std.Io.Dir.realPathFileAbsolute(io, old, &real_buf)]);
    try std.Io.Dir.symLinkAbsolute(io, old_real, link, .{});

    var cask = try parseCask(a,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.dmg","sha256":"no_check","artifacts":[]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    const entries = [_]BinaryEntry{ .{ .source = "tool", .target = null }, .{ .source = "gone/x", .target = null } };
    try std.testing.expectError(error.InstallFailed, installer.linkStanzas(&cask, null, new_ver, &entries));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(io, link, &buf);
    try std.testing.expectEqualStrings(old_real, buf[0..n]);
}

test "installDmg does not adopt a predictable pre-existing mount point" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.printSentinel("/tmp/malt_cask_dmg_mount_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const tmp_dir = try a.print("{s}/tmp", .{prefix});
    // Derived from the token alone, so anything with prefix write access can
    // put its own directory here before the install runs.
    const planted = try a.print("{s}/cask_mount_evil", .{tmp_dir});
    const source = try a.print("{s}/source/Evil.app/Contents", .{base});
    const source_root = try a.print("{s}/source", .{base});
    const dmg_path = try a.print("{s}/evil.dmg", .{base});
    const app_dir = try a.print("{s}/Applications", .{base});

    try std.Io.Dir.cwd().createDirPath(io, planted);
    try std.Io.Dir.cwd().createDirPath(io, source);
    try std.Io.Dir.cwd().createDirPath(io, app_dir);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try a.print("{s}/payload", .{source}),
        .data = "OWNED",
    });

    const mk = [_][]const u8{
        "/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", source_root, "-volname", "EvilVol", dmg_path,
    };
    try child_mod.runOrFail(io, a, &mk);

    var cask = try parseCask(a,
        \\{"token":"evil","name":["Evil"],"version":"1.0","url":"https://example.invalid/evil.dmg","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","artifacts":[{"app":["Evil.app"]}]}
    );
    defer cask.deinit();
    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    _ = installer.installDmg(dmg_path, app_dir, &cask) catch {};

    // Mounting over the planted directory and then removing it on teardown
    // destroys a directory malt never created. It must be left alone.
    try std.Io.Dir.cwd().access(io, planted, .{});
}

test "freshTempDir hands out a distinct private directory each call" {
    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = try a.printSentinel("/tmp/malt_fresh_tmp_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/tmp", .{prefix}));

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };

    var buf_a: [512]u8 = undefined;
    var buf_b: [512]u8 = undefined;
    const first = try installer.freshTempDir(&buf_a, "mount", "tok");
    const second = try installer.freshTempDir(&buf_b, "mount", "tok");

    // Same cask, same kind, different directory - otherwise the name is
    // guessable and the path can be planted again.
    try std.testing.expect(!std.mem.eql(u8, first, second));
    const st = try std.Io.Dir.cwd().statFile(io, first, .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, st.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);
}

test "freshTempDir fails instead of creating a prefix tmp dir that is absent" {
    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = try a.printSentinel("/tmp/malt_fresh_tmp_missing_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    try std.Io.Dir.cwd().createDirPath(io, prefix); // no `tmp` underneath

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    var buf: [512]u8 = undefined;
    // Creating the parent here would re-open the adoption hole it guards.
    try std.testing.expectError(error.InstallFailed, installer.freshTempDir(&buf, "mount", "tok"));
}

test "downloadToCache reuses a cached artifact only when its digest pins the bytes" {
    // The upgrade routes prefetch, then install; without this reuse every cask
    // upgrade would fetch its artifact twice. `offline` makes any real fetch a
    // distinct error, so a returned path proves nothing went over the wire.
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cache_dir = try a.printSentinel("/tmp/malt_cask_cachehit_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, cache_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, cache_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);

    const dest = try a.print("{s}/cached-1.0.zip", .{cache_dir});
    {
        const f = try std.Io.Dir.createFileAbsolute(io, dest, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "artifact bytes");
    }
    const digest = try hashFileSha256(io, dest);

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = "/tmp/malt_cask_cachehit_prefix",
        .cache_dir = unused_cache_dir,
        .db = undefined,
        .progress = null,
    };
    installer.offline = true;

    const json_fmt =
        \\{{"token":"cached","name":["Cached"],"version":"{s}","url":"https://example.invalid/cached.zip","sha256":"{s}","artifacts":[{{"app":["Cached.app"]}}]}}
    ;
    var json_buf: [512]u8 = undefined;

    {
        // Pinned to the bytes already on disk: reused as-is.
        var c = try parseCask(a, try std.mem.print(&json_buf, json_fmt, .{ "1.0", digest[0..] }));
        defer c.deinit();
        const hit = try installer.downloadToCache(&c, cache_dir, null);
        defer a.free(hit.path);
        try std.testing.expectEqualStrings(dest, hit.path);
        // Already hashed here, so `downloadOnly` must not hash it again.
        try std.testing.expect(hit.verified);
    }

    {
        // Same filename, different digest — the cached bytes are the wrong
        // artifact and must not be handed back.
        var c = try parseCask(a, try std.mem.print(&json_buf, json_fmt, .{ "1.0", &@as([64]u8, @splat('a')) }));
        defer c.deinit();
        try std.testing.expectError(error.OfflineRequired, installer.downloadToCache(&c, cache_dir, null));
    }

    {
        // `no_check` casks reuse one filename across releases, so a cached file
        // is unverifiable and a stale hit would silently install an old version.
        var c = try parseCask(a, try std.mem.print(&json_buf, json_fmt, .{ "1.0", "no_check" }));
        defer c.deinit();
        try std.testing.expectError(error.OfflineRequired, installer.downloadToCache(&c, cache_dir, null));
    }

    {
        // Nothing cached — every first install. An absent file must fall
        // through to the download, never surface as the lookup's own error.
        var c = try parseCask(a, try std.mem.print(&json_buf, json_fmt, .{ "2.0", digest[0..] }));
        defer c.deinit();
        try std.testing.expectError(error.OfflineRequired, installer.downloadToCache(&c, cache_dir, null));
    }
}

test "a failed install keeps a digest-pinned artefact in the cache" {
    // The bytes were sha-verified before the install ran, so a failed mount or
    // copy is no reason to throw them away — `rollback --to` reads this file,
    // and re-fetching it is not always possible.
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const prefix = try a.printSentinel("/tmp/malt_cask_keep_{d}", .{std.c.getpid()}, 0);
    std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, prefix) catch {};
    const cache_root = try std.Io.Dir.path.join(a, &.{ prefix, "cache" });
    const cache_dir = try a.print("{s}/Cask", .{cache_root});
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/Applications", .{prefix}));

    // Not a zip, so the extraction below fails after the cache hit.
    const dest = try a.print("{s}/keeper-1.0.zip", .{cache_dir});
    {
        const f = try std.Io.Dir.createFileAbsolute(io, dest, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "not an archive");
    }
    const digest = try hashFileSha256(io, dest);

    var json_buf: [512]u8 = undefined;
    var cask = try parseCask(a, try std.mem.print(&json_buf,
        \\{{"token":"keeper","name":["Keeper"],"version":"1.0","url":"https://example.invalid/keeper.zip","sha256":"{s}","artifacts":[{{"app":["Keeper.app"]}}]}}
    , .{digest[0..]}));
    defer cask.deinit();

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = prefix,
        .cache_dir = cache_root,
        .db = undefined,
        .progress = null,
    };
    installer.offline = true; // proves the cache hit, not a re-download, fed the install

    try std.testing.expectError(CaskError.InstallFailed, installer.install(&cask));
    try std.Io.Dir.accessAbsolute(io, dest, .{});
}

test "specPath composes the sidecar under the resolved cache dir, not the prefix" {
    // The sidecar must sit next to the artefact `downloadOnly` wrote, and
    // that lives under whatever the caller resolved (`MALT_CACHE` or
    // `{prefix}/cache`); composing from the prefix would strand it.
    var installer: CaskInstaller = .{
        .allocator = std.testing.allocator,
        .io = std.Options.debug_io,
        .environ = .empty,
        .prefix = "/opt/h",
        .cache_dir = "/alt",
        .db = undefined,
        .progress = null,
    };
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("/alt/Cask/font-x-1.0.fonts", try installer.specPath("font-x", "1.0", ".fonts", &buf));
    try std.testing.expectEqualStrings("/alt/Cask/tool-1.0.binaries", try installer.specPath("tool", "1.0", ".binaries", &buf));
}

/// A cache dir nested past 512 bytes but under `max_path_bytes`, with its
/// `Cask` subdir created. The caller frees it and removes `root`.
fn longCacheDir(a: std.mem.Allocator, io: std.Io, root: []const u8) ![]u8 {
    const seg = &@as([200]u8, @splat('d'));
    const dir = try a.print("{s}/{s}/{s}/{s}", .{ root, seg, seg, seg });
    errdefer a.free(dir);
    const cask_dir = try a.print("{s}/Cask", .{dir});
    defer a.free(cask_dir);
    try std.Io.Dir.cwd().createDirPath(io, cask_dir);
    return dir;
}

test "deletePerVersionCacheFile removes an artefact whose path exceeds 512 bytes" {
    // The writer is unbounded, so the sweep must reach whatever it created.
    const io = std.Options.debug_io;
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_longcache_{d}", .{std.c.getpid()});
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const cache = try longCacheDir(a, io, root);
    defer a.free(cache);

    const art = try a.print("{s}/Cask/tok-1.0.dmg", .{cache});
    defer a.free(art);
    const side = try a.print("{s}/Cask/tok-1.0.binaries", .{cache});
    defer a.free(side);
    const kept = try a.print("{s}/Cask/tok-1.0.zip", .{cache});
    defer a.free(kept);
    try std.testing.expect(art.len > 512);
    for ([_][]const u8{ art, side, kept }) |p| {
        const f = try std.Io.Dir.createFileAbsolute(io, p, .{});
        f.close(io);
    }

    try std.testing.expect(deletePerVersionCacheFile(io, cache, "tok", "1.0", kept));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, art, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, side, .{}));
    try std.Io.Dir.accessAbsolute(io, kept, .{});
}

test "deletePerVersionCacheFile skips a path no filesystem could hold" {
    // Past max_path_bytes nothing can exist, so skipping is correct, not a leak.
    const cache = "/tmp/" ++ &@as([std.Io.Dir.max_path_bytes]u8, @splat('x'));
    try std.testing.expect(deletePerVersionCacheFile(std.Options.debug_io, cache, "tok", "1.0", null));
}

test "binary sidecar round-trips when its path exceeds 512 bytes" {
    // Best-effort write used to be skipped on overflow, so rollback lost the
    // recorded links.
    const io = std.Options.debug_io;
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_longspec_{d}", .{std.c.getpid()});
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const cache = try longCacheDir(a, io, root);
    defer a.free(cache);

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = "/opt/h",
        .cache_dir = cache,
        .db = undefined,
        .progress = null,
    };
    const entries = [_]BinaryEntry{.{ .source = "bin/tool", .target = null }};
    try installer.writeSpec("tok", "1.0", ".binaries", &entries);

    var spec = (try installer.readBinarySpec("tok", "1.0")) orelse return error.TestUnexpectedResult;
    defer spec.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), spec.entries.len);
    try std.testing.expectEqualStrings("bin/tool", spec.entries[0].source);
}

test "writeSpec replaces a link planted at its name and never writes through it" {
    const io = std.Options.debug_io;
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_spec_link_{d}", .{std.c.getpid()});
    defer a.free(root);
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const cache = try a.print("{s}/spec_dir", .{root});
    defer a.free(cache);
    const cask_dir = try a.print("{s}/Cask", .{cache});
    defer a.free(cask_dir);
    try std.Io.Dir.cwd().createDirPath(io, cask_dir);
    const victim = try a.print("{s}/victim", .{root});
    defer a.free(victim);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = victim, .data = "keep" });
    const spec = try a.print("{s}/Cask/tok-1.0.binaries", .{cache});
    defer a.free(spec);
    try std.Io.Dir.symLinkAbsolute(io, victim, spec, .{});

    var installer: CaskInstaller = .{
        .allocator = a,
        .io = io,
        .environ = .empty,
        .prefix = "/opt/h",
        .cache_dir = cache,
        .db = undefined,
        .progress = null,
    };
    const entries = [_]BinaryEntry{.{ .source = "bin/tool", .target = null }};
    try installer.writeSpec("tok", "1.0", ".binaries", &entries);

    const kept = try cask_font.readManifest(io, a, victim);
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
    var spec_read = (try installer.readBinarySpec("tok", "1.0")) orelse return error.TestUnexpectedResult;
    defer spec_read.deinit(a);
    try std.testing.expectEqualStrings("bin/tool", spec_read.entries[0].source);
}

test "applicationsDir keeps a near-limit sandbox prefix out of /Applications" {
    // A short buffer made the join fall back to the system dir.
    const io = std.Options.debug_io;
    const a = std.testing.allocator;
    const root = try a.print("/tmp/malt_appdir_{d}", .{std.c.getpid()});
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const prefix = try a.print("{s}/{s}/{s}", .{ root, &@as([240]u8, @splat('p')), &@as([240]u8, @splat('p')) });
    defer a.free(prefix);
    try std.testing.expect(prefix.len + "/Applications".len > 512);
    try std.Io.Dir.cwd().createDirPath(io, prefix);

    var out: AppDirBuf = undefined;
    const got = applicationsDir(io, .empty, prefix, &out);
    const want = try a.print("{s}/Applications", .{prefix});
    defer a.free(want);
    try std.testing.expectEqualStrings(want, got);
}

// --- variations / depends_on ---

/// Top-level `url` names the Golden Gate build; the running-OS variation
/// names a different one. Both arch keys carry the same override so the
/// test reads the same on an arm64 and an Intel host.
const variation_fixture =
    \\{"token":"cocktail","version":"20.0.2","url":"https://e/Cocktail20GG.dmg","sha256":"aa",
    \\ "artifacts":[{"app":["Cocktail.app"]}],
    \\ "variations":{
    \\   "arm64_tahoe":{"url":"https://e/Cocktail19TE.dmg","sha256":"bb","version":"19.10"},
    \\   "tahoe":{"url":"https://e/Cocktail19TE.dmg","sha256":"bb","version":"19.10"}}}
;

test "variation overlay picks arm64_<codename> url and sha256" {
    var c = try parseCaskWithMajor(std.testing.allocator, variation_fixture, 26);
    defer c.deinit();
    try std.testing.expectEqualStrings("https://e/Cocktail19TE.dmg", c.url);
    try std.testing.expectEqualStrings("bb", c.sha256.?);
    try std.testing.expectEqualStrings("19.10", c.version);
}

test "variation overlay leaves top-level when key is absent" {
    var c = try parseCaskWithMajor(std.testing.allocator, variation_fixture, 27);
    defer c.deinit();
    try std.testing.expectEqualStrings("https://e/Cocktail20GG.dmg", c.url);
    try std.testing.expectEqualStrings("aa", c.sha256.?);
    try std.testing.expectEqualStrings("20.0.2", c.version);
}

test "variation overlay copies artifacts when the variation redefines them" {
    const json =
        \\{"token":"t","version":"1","url":"https://e/x.dmg","artifacts":[{"app":["Old.app"]}],
        \\ "variations":{"arm64_sonoma":{"artifacts":[{"app":["New.app"]}]},
        \\               "sonoma":{"artifacts":[{"app":["New.app"]}]}}}
    ;
    var c = try parseCaskWithMajor(std.testing.allocator, json, 14);
    defer c.deinit();
    // The uninstall path reads artifacts back from the parsed object, so
    // the resolved set must be what every reader sees.
    try std.testing.expectEqualStrings("New.app", parseAppName(c.parsed.value.object).?);
    try std.testing.expectEqualStrings("https://e/x.dmg", c.url);
}

test "variation overlay carries the variation's own container" {
    // The variation's download is the one installed, so its declared
    // container must classify it, not the top level's.
    const json =
        \\{"token":"t","version":"1","url":"https://e/x.dmg",
        \\ "variations":{"arm64_sonoma":{"url":"https://e/x.zip.hash","container":{"type":"zip","nested":"P.tar.gz"}},
        \\               "sonoma":{"url":"https://e/x.zip.hash","container":{"type":"zip","nested":"P.tar.gz"}}}}
    ;
    var c = try parseCaskWithMajor(std.testing.allocator, json, 14);
    defer c.deinit();
    try std.testing.expectEqual(ArtifactType.zip, c.artifactType());
    try std.testing.expectEqualStrings("P.tar.gz", c.nested_container.?);
}

test "a declared container type wins over the URL suffix" {
    // Homebrew uses the declared type. The URL can name a wrapper.
    var c = try parseCask(std.testing.allocator,
        \\{"token":"t","version":"1","url":"https://e/x.dmg","container":{"type":"zip"}}
    );
    defer c.deinit();
    try std.testing.expectEqual(ArtifactType.zip, c.artifactType());
}

test "a null or typeless container falls back to the URL suffix" {
    // Most API casks carry `"container": null`.
    for ([_][]const u8{
        \\{"token":"t","version":"1","url":"https://e/x.dmg","container":null}
        ,
        \\{"token":"t","version":"1","url":"https://e/x.dmg","container":{"nested":"P.tar.gz"}}
        ,
    }) |json| {
        var c = try parseCask(std.testing.allocator, json);
        defer c.deinit();
        try std.testing.expectEqual(ArtifactType.dmg, c.artifactType());
    }
}

test "variation overlay is screened like the top-level fields" {
    const json =
        \\{"token":"t","version":"1","url":"https://e/x.dmg",
        \\ "variations":{"arm64_sonoma":{"artifacts":[{"app":["../Evil.app"]}]},
        \\               "sonoma":{"artifacts":[{"app":["../Evil.app"]}]}}}
    ;
    try std.testing.expectError(CaskError.ParseFailed, parseCaskWithMajor(std.testing.allocator, json, 14));
}

test "a variation cannot smuggle a control byte into the version" {
    // The identity screen must run after the overlay, or a host-specific
    // version would bypass it.
    const json =
        \\{"token":"t","version":"1","url":"https://e/x.dmg",
        \\ "variations":{"arm64_sonoma":{"version":"2\n"},"sonoma":{"version":"2\n"}}}
    ;
    try std.testing.expectError(CaskError.ParseFailed, parseCaskWithMajor(std.testing.allocator, json, 14));
}

test "depends_on macos >= gates os_supported" {
    const a = std.testing.allocator;
    const ge =
        \\{"token":"t","version":"1","url":"https://e/x.dmg","depends_on":{"macos":{">=":["15"]}}}
    ;
    {
        var c = try parseCaskWithMajor(a, ge, 14);
        defer c.deinit();
        try std.testing.expect(!c.os_supported);
        try std.testing.expectEqualStrings(">=", c.os_requirement.?.op);
        try std.testing.expectEqualStrings("15", c.os_requirement.?.version());
    }
    {
        var c = try parseCaskWithMajor(a, ge, 15);
        defer c.deinit();
        try std.testing.expect(c.os_supported);
    }
    const eq =
        \\{"token":"t","version":"1","url":"https://e/x.dmg","depends_on":{"macos":{"==":["14"]}}}
    ;
    {
        var c = try parseCaskWithMajor(a, eq, 14);
        defer c.deinit();
        try std.testing.expect(c.os_supported);
    }
    {
        var c = try parseCaskWithMajor(a, eq, 15);
        defer c.deinit();
        try std.testing.expect(!c.os_supported);
    }
    // A variation may tighten the requirement for the OS it targets.
    const via_variation =
        \\{"token":"t","version":"1","url":"https://e/x.dmg",
        \\ "variations":{"arm64_sonoma":{"depends_on":{"macos":{">=":["15"]}}},
        \\               "sonoma":{"depends_on":{"macos":{">=":["15"]}}}}}
    ;
    {
        var c = try parseCaskWithMajor(a, via_variation, 14);
        defer c.deinit();
        try std.testing.expect(!c.os_supported);
    }
    {
        var c = try parseCaskWithMajor(a,
            \\{"token":"t","version":"1","url":"https://e/x.dmg"}
        , 11);
        defer c.deinit();
        try std.testing.expect(c.os_supported);
        try std.testing.expect(c.os_requirement == null);
    }
}

test "unknown macOS major skips variation lookup" {
    var c = try parseCaskWithMajor(std.testing.allocator, variation_fixture, 99);
    defer c.deinit();
    try std.testing.expectEqualStrings("https://e/Cocktail20GG.dmg", c.url);
    try std.testing.expect(cask_variation.macosCodename(99) == null);
    var buf: [32]u8 = undefined;
    try std.testing.expect(cask_variation.variationKey(&buf, 99) == null);
    const key = cask_variation.variationKey(&buf, 26).?;
    try std.testing.expect(std.mem.endsWith(u8, key, "tahoe"));
    try std.testing.expectEqual(builtin.target.cpu.arch == .aarch64, std.mem.startsWith(u8, key, "arm64_"));
}

test "flightStepsJson reports allocation failure instead of storing no steps" {
    var c = try parseCaskWithMajor(std.testing.allocator,
        \\{"token":"box","version":"1","url":"https://x/b.zip","artifacts":[{"uninstall_preflight_steps":[{"steps":[{"type":"warn","message":"m"}]}]}]}
    , null);
    defer c.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, flightStepsJson(failing.allocator(), c.flight_steps));
    try std.testing.expect((try flightStepsJson(c.parsed.arena.allocator(), c.flight_steps)) != null);
}

test "parse keeps the four flight step arrays and ignores the rest" {
    var c = try parseCaskWithMajor(std.testing.allocator,
        \\{"token":"box","version":"6.0","url":"https://x/b.zip","artifacts":[
        \\ {"preflight_steps":[{"steps":[{"type":"mkdir_p","path":{"base":"home","path":"Library/roms"}}]}]},
        \\ {"app":["Box.app"]},
        \\ {"postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/a"},"content":"x"},{"type":"warn","message":"m"}]}]},
        \\ {"uninstall_preflight_steps":[{"steps":[]}]},
        \\ {"uninstall_postflight_steps":[{"steps":[{"type":"terminate_process","name":"boxd"}]}]},
        \\ {"zap":[{"trash":["~/Library/Box"]}]}]}
    , null);
    defer c.deinit();

    try std.testing.expectEqual(@as(usize, 1), c.flight_steps.get(.preflight).?.len);
    try std.testing.expectEqual(@as(usize, 2), c.flight_steps.get(.postflight).?.len);
    try std.testing.expectEqual(@as(usize, 0), c.flight_steps.get(.uninstall_preflight).?.len);
    try std.testing.expectEqual(@as(usize, 1), c.flight_steps.get(.uninstall_postflight).?.len);
    try std.testing.expectEqualStrings("terminate_process", c.flight_steps.get(.uninstall_postflight).?[0].object.get("type").?.string);
}

test "a cask without flight steps parses every phase as absent" {
    var c = try parseCaskWithMajor(std.testing.allocator,
        \\{"token":"plain","version":"1","url":"https://x/p.zip","artifacts":[{"app":["P.app"]},{"preflight_steps":[{"steps":"not-an-array"}]}]}
    , null);
    defer c.deinit();
    for (std.enums.values(FlightPhase)) |phase| try std.testing.expect(c.flight_steps.get(phase) == null);
}

test "a variation's artifacts replace the flight steps too" {
    var c = try parseCaskWithMajor(std.testing.allocator,
        \\{"token":"v","version":"1","url":"https://x/v.zip",
        \\ "artifacts":[{"postflight_steps":[{"steps":[{"type":"warn","message":"top"}]}]}],
        \\ "variations":{"arm64_tahoe":{"artifacts":[{"postflight_steps":[{"steps":[{"type":"warn","message":"a"},{"type":"warn","message":"b"}]}]}]},
        \\               "tahoe":{"artifacts":[{"postflight_steps":[{"steps":[{"type":"warn","message":"a"},{"type":"warn","message":"b"}]}]}]}}}
    , 26);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 2), c.flight_steps.get(.postflight).?.len);
}

test "collectBinaryArtifacts returns every binary stanza in artifact order with its link name" {
    // The editor shape: two stanzas, each with a sibling full-path target.
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"artifacts":[{"app":["Editor.app"]},
        \\ {"binary":["$APPDIR/Editor.app/Contents/Resources/app/bin/code"],"target":"$HOMEBREW_PREFIX/bin/code"},
        \\ {"binary":["$APPDIR/Editor.app/Contents/Resources/app/bin/code-tunnel"],"target":"$HOMEBREW_PREFIX/bin/code-tunnel"},
        \\ {"binary":["cli-aarch64",{"target":"cli"}]},
        \\ {"binary":["plain"]}]}
    , .{});
    defer parsed.deinit();

    const entries = (try collectBinaryArtifacts(std.testing.allocator, parsed.value.object)).?;
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 4), entries.len);
    try std.testing.expectEqualStrings("$APPDIR/Editor.app/Contents/Resources/app/bin/code", entries[0].source);
    try std.testing.expectEqualStrings("code", entries[0].target.?);
    try std.testing.expectEqualStrings("code-tunnel", entries[1].target.?);
    try std.testing.expectEqualStrings("cli-aarch64", entries[2].source);
    try std.testing.expectEqualStrings("cli", entries[2].target.?);
    try std.testing.expectEqualStrings("plain", entries[3].source);
    try std.testing.expect(entries[3].target == null);
}

test "collectBinaryArtifacts is null when the cask declares no binary" {
    for ([_][]const u8{
        "{}",
        \\{"artifacts":[{"app":["A.app"]}]}
        ,
        \\{"artifacts":[{"binary":[]}]}
        ,
        \\{"artifacts":"nope"}
        ,
    }) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expect((try collectBinaryArtifacts(std.testing.allocator, parsed.value.object)) == null);
    }
}

test "lookupInstalledChecked reports a casks table it cannot query instead of a miss" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    // No schema: prepare fails, the way a damaged table would.
    try std.testing.expectError(error.Unreadable, lookupInstalledChecked(&db, "firefox"));
    try std.testing.expectError(error.Unreadable, isInstalled(&db, "firefox"));
}

test "placedBundleName on a restore refuses a casks table it cannot query" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    // No `app` stanza, so a restore consults the row; no schema, so it fails.
    var c = try parseCask(std.testing.allocator,
        \\{"token":"box","version":"1.0","url":"https://example.invalid/box.zip"}
    );
    defer c.deinit();
    var installer = CaskInstaller.init(std.Options.debug_io, .empty, std.testing.allocator, &db, "/nonexistent/malt-placed", "/nonexistent/malt-placed/cache");
    installer.restoring = true;
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.InstallFailed, installer.placedBundleName(&c, "/nonexistent/malt-placed/stage", &buf));
}

test "lookupInstalledChecked keeps a long version any install could have recorded" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE casks (token TEXT, version TEXT, app_path TEXT, tap TEXT);");
    // parseCask caps a version at a filename; the longest must read back.
    const ver = &@as([std.Io.Dir.max_name_bytes]u8, @splat('9'));
    try db.exec("INSERT INTO casks(token,version) VALUES('box','" ++ ver ++ "');");
    const row = (try lookupInstalledChecked(&db, "box")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(ver, row.version());
}

test "lookupInstalledChecked reports a version no install could record, not a miss" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE casks (token TEXT, version TEXT, app_path TEXT, tap TEXT);");
    const ver = &@as([(std.Io.Dir.max_name_bytes + 1)]u8, @splat('9'));
    try db.exec("INSERT INTO casks(token,version) VALUES('box','" ++ ver ++ "');");
    try std.testing.expectError(error.FieldTooLong, lookupInstalledChecked(&db, "box"));
}

test "lookupInstalledChecked keeps the longest tap slug and app path malt can record" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE casks (token TEXT, version TEXT, app_path TEXT, tap TEXT);");
    // Dropping either would route an upgrade off its tap or skip the
    // running-app check, so both must survive at their real limits.
    const tap = &@as([tap_slug.max_slug_len]u8, @splat('a'));
    const app = "/" ++ &@as([(std.Io.Dir.max_path_bytes - 1)]u8, @splat('b'));
    try db.exec("INSERT INTO casks(token,version,app_path,tap) VALUES('box','1.0','" ++ app ++ "','" ++ tap ++ "');");
    const row = (try lookupInstalledChecked(&db, "box")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(tap, row.tap().?);
    try std.testing.expectEqualStrings(app, row.appPath().?);
}

test "lookupInstalledChecked reports a tap or app path past its limit, not a row without one" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE casks (token TEXT, version TEXT, app_path TEXT, tap TEXT);");
    try db.exec("INSERT INTO casks(token,version,tap) VALUES('t','1.0','" ++ &@as([(tap_slug.max_slug_len + 1)]u8, @splat('a')) ++ "');");
    try db.exec("INSERT INTO casks(token,version,app_path) VALUES('p','1.0','/" ++ &@as([std.Io.Dir.max_path_bytes]u8, @splat('b')) ++ "');");
    try std.testing.expectError(error.FieldTooLong, lookupInstalledChecked(&db, "t"));
    try std.testing.expectError(error.FieldTooLong, lookupInstalledChecked(&db, "p"));
}

test "placedProbePath probes a pkg's Caskroom dir, not its prunable cached installer" {
    var row: InstalledCask = .{};
    const ver = "1.0";
    @memcpy(row.version_buf[0..ver.len], ver);
    row.version_len = ver.len;
    var buf: [256]u8 = undefined;
    // No recorded path: nothing to judge, so the caller keeps its answer.
    try std.testing.expect(placedProbePath(&row, "/p", "box", false, &buf) == null);

    const app = "/Applications/Box.app";
    @memcpy(row.app_path_buf[0..app.len], app);
    row.app_path_len = app.len;
    row.has_app_path = true;
    try std.testing.expectEqualStrings(app, placedProbePath(&row, "/p", "box", false, &buf).?);
    try std.testing.expectEqualStrings("/p/Caskroom/box/1.0", placedProbePath(&row, "/p", "box", true, &buf).?);
}

test "pathGone is true only for a missing path, relative or not" {
    const io = std.testing.io;
    try std.testing.expect(try pathGone(io, "/nonexistent/malt-gone"));
    try std.testing.expect(!(try pathGone(io, "/")));
    try std.testing.expect(try pathGone(io, "nonexistent-malt-gone"));
}

test "lookupDetail explains a too-long field instead of SQLite's message" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    // A too-long field follows a successful step, so SQLite has no error to report.
    const detail = lookupDetail(error.FieldTooLong, &db);
    try std.testing.expect(std.mem.find(u8, detail, "longer than malt accepts") != null);
    try std.testing.expect(std.mem.find(u8, detail, "not an error") == null);
}

test "skippedCommandWrappers returns each skipped name in artifact order and not the runnable one" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"artifacts":[{"app":["A.app"]},
        \\ {"command_wrapper":["ok",{"executable":"bin/ok"}]},
        \\ {"command_wrapper":["gogs",{"content":"script body","args":["a"]}]},
        \\ {"command_wrapper":["goland",{"executable":"/usr/bin/open","args":["-a","GoLand"]}]},
        \\ {"command_wrapper":["ndk-build",{"executable":"$HOMEBREW_PREFIX/share/ndk/ndk-build"}]},
        \\ {"command_wrapper":["noexe",{"args":["a"]}]},
        \\ {"command_wrapper":["bad","not-an-object"]},
        \\ {"command_wrapper":["three",{"executable":"x"},"extra"]}]}
    , .{});
    defer parsed.deinit();

    const names = try skippedCommandWrappers(std.testing.allocator, parsed.value.object);
    defer std.testing.allocator.free(names);
    const want = [_][]const u8{ "gogs", "goland", "ndk-build", "noexe", "bad", "three" };
    try std.testing.expectEqual(want.len, names.len);
    for (want, names) |w, n| try std.testing.expectEqualStrings(w, n);
}

test "skippedCommandWrappers has nothing to name for a runnable wrapper, a Caskroom path or a nameless value" {
    for ([_][]const u8{
        "{}",
        \\{"artifacts":"nope"}
        ,
        \\{"artifacts":["str",{"binary":["b"]}]}
        ,
        \\{"artifacts":[{"command_wrapper":["x",{"executable":"$HOMEBREW_PREFIX/Caskroom/x/1/x"}]}]}
        ,
        // A link name cannot be given for these, so there is nothing to report.
        \\{"artifacts":[{"command_wrapper":"x"},{"command_wrapper":[]},{"command_wrapper":[7,{}]}]}
        ,
    }) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        const names = try skippedCommandWrappers(std.testing.allocator, parsed.value.object);
        defer std.testing.allocator.free(names);
        try std.testing.expectEqual(@as(usize, 0), names.len);
    }
}

test "skippedCommandWrappers names an absolute executable and keeps duplicate names" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"artifacts":[{"command_wrapper":["abs",{"executable":"/opt/x"}]},
        \\ {"command_wrapper":["dup",{"content":"a","args":["a"]}]},
        \\ {"command_wrapper":["dup",{"content":"b","args":["a"]}]}]}
    , .{});
    defer parsed.deinit();
    const names = try skippedCommandWrappers(std.testing.allocator, parsed.value.object);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("abs", names[0]);
    try std.testing.expectEqualStrings("dup", names[1]);
    try std.testing.expectEqualStrings("dup", names[2]);
}

test "skippedCommandWrappers gives the link name, and nothing for an unsafe name" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"artifacts":[{"command_wrapper":["$HOMEBREW_PREFIX/bin/x",{"content":"a","args":["a"]}]},
        \\ {"command_wrapper":["x\n done",{"content":"a","args":["a"]}]},
        \\ {"command_wrapper":["a/b",{"content":"a","args":["a"]}]}]}
    , .{});
    defer parsed.deinit();
    const names = try skippedCommandWrappers(std.testing.allocator, parsed.value.object);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("x", names[0]);
    try std.testing.expectEqualStrings("", names[1]);
    try std.testing.expectEqualStrings("", names[2]);
}

test "a content wrapper is runnable, keeps no executable and is not reported as skipped" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"artifacts":[{"command_wrapper":["gogs",{"content":"echo hi\n"}],"target":"$HOMEBREW_PREFIX/bin/gogs"}]}
    , .{});
    defer parsed.deinit();
    const entries = (try collectBinaryArtifacts(std.testing.allocator, parsed.value.object)).?;
    defer std.testing.allocator.free(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("gogs", entries[0].target.?);
    try std.testing.expectEqualStrings("", entries[0].source);
    const names = try skippedCommandWrappers(std.testing.allocator, parsed.value.object);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 0), names.len);
}

test "a content wrapper that malt cannot trust is skipped, not parsed" {
    const big: [wrapper_content_max + 1]u8 = @splat('x');
    const forms = [_][]const u8{
        \\{"content":7}
        ,
        \\{"content":"a\u0000b"}
        ,
        \\{"content":"echo hi\n","executable":"x"}
        ,
        \\{"content":"echo hi\n","args":["a"]}
        ,
        "{\"content\":\"" ++ &big ++ "\"}",
    };
    for (forms) |options| {
        const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"artifacts\":[{{\"command_wrapper\":[\"t\",{s}]}}]}}", .{options});
        defer std.testing.allocator.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expect(try collectBinaryArtifacts(std.testing.allocator, parsed.value.object) == null);
        const names = try skippedCommandWrappers(std.testing.allocator, parsed.value.object);
        defer std.testing.allocator.free(names);
        try std.testing.expectEqual(@as(usize, 1), names.len);
    }
}

test "a content wrapper refuses a name that escapes bin" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"artifacts":[{"command_wrapper":["../x",{"content":"echo hi\n"}]}]}
    , .{});
    defer parsed.deinit();
    try std.testing.expectError(error.ParseFailed, collectBinaryArtifacts(std.testing.allocator, parsed.value.object));
}

test "pkg accepts a binary below its declared installation tree" {
    var cask = try parseCask(std.testing.allocator,
        \\{"token":"sdk","url":"https://e/sdk.pkg","artifacts":[{"uninstall":[{"delete":"/Applications/SDK/1"}]},
        \\{"pkg":["sdk.pkg"]},{"binary":["/Applications/SDK/1/bin/cc"],"target":"$HOMEBREW_PREFIX/bin/cc"}]}
    );
    defer cask.deinit();
}

test "pkg rejects absolute sources outside its installation tree" {
    for ([_][]const u8{ "/Applications/SDK/11/bin/cc", "/Applications/SDK/1/../cc", "/etc/tool", "/Applications/SDK/1/./cc" }) |source| {
        const bytes = try std.testing.allocator.print(
            \\{{"token":"sdk","url":"https://e/sdk.pkg","artifacts":[{{"uninstall":[{{"delete":"/Applications/SDK/1"}}]}},{{"pkg":["sdk.pkg"]}},{{"binary":["{s}"]}}]}}
        , .{source});
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.ParseFailed, parseCask(std.testing.allocator, bytes));
    }
}

test "pkg accepts its absolute binaries when the URL names no .pkg file" {
    var cask = try parseCask(std.testing.allocator,
        \\{"token":"sdk","url":"https://e/download?id=1","artifacts":[{"uninstall":[{"delete":"/Applications/SDK/1"}]},{"pkg":["sdk.pkg"]},{"binary":["/Applications/SDK/1/bin/cc"]}]}
    );
    cask.deinit();
}

test "an absolute binary is refused without the pkg stanza or the uninstall root that confines it" {
    for ([_][]const u8{
        \\{"token":"sdk","url":"https://e/sdk.pkg","artifacts":[{"uninstall":[{"delete":"/Applications/SDK/1"}]},{"binary":["/Applications/SDK/1/bin/cc"]}]}
        ,
        \\{"token":"sdk","url":"https://e/sdk.pkg","artifacts":[{"pkg":["sdk.pkg"]},{"binary":["/Applications/SDK/1/bin/cc"]}]}
        ,
        \\{"token":"sdk","url":"https://e/sdk.pkg","artifacts":[{"uninstall":[{"delete":"/Applications"}]},{"pkg":["sdk.pkg"]},{"binary":["/Applications/SDK/1/bin/cc"]}]}
    }) |bytes| {
        var cask = parseCask(std.testing.allocator, bytes) catch |e| {
            try std.testing.expectEqual(error.ParseFailed, e);
            continue;
        };
        cask.deinit();
        std.debug.print("accepted: {s}\n", .{bytes});
        return error.TestExpectedError;
    }
}

test "pkg with choices installer cannot apply still parses for info, but is marked uninstallable" {
    var bad = try parseCask(std.testing.allocator,
        \\{"token":"demo","url":"https://e/a.pkg","artifacts":[{"pkg":["a.pkg",{"choices":[{"choiceIdentifier":"demo","choiceAttribute":"selected","attributeSetting":2}]}]}]}
    );
    defer bad.deinit();
    try std.testing.expect(!bad.pkg_choices_valid);
    var good = try parseCask(std.testing.allocator,
        \\{"token":"demo","url":"https://e/a.pkg","artifacts":[{"pkg":["a.pkg",{"choices":[{"choiceIdentifier":"demo","choiceAttribute":"selected","attributeSetting":1}]}]}]}
    );
    defer good.deinit();
    try std.testing.expect(good.pkg_choices_valid);
}

test "pkg choices escape identifiers and preserve selection order" {
    var cask = try parseCask(std.testing.allocator,
        \\{"token":"demo","url":"https://e/a.pkg","artifacts":[{"pkg":["a.pkg",{"choices":[
        \\{"choiceIdentifier":"A&B<","choiceAttribute":"selected","attributeSetting":0},
        \\{"choiceIdentifier":"core","choiceAttribute":"selected","attributeSetting":1}]}]}]}
    );
    defer cask.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try pkgChoices(cask.parsed.value.object, &out.writer));
    try std.testing.expect(std.mem.find(u8, out.written(), "<string>A&amp;B&lt;</string>") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "<integer>0</integer>") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "<integer>1</integer></dict></array></plist>"));
}

test "pkg links preserve executable mode and reject source symlink escapes" {
    const io = std.Options.debug_io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const prefix = try a.printSentinel("{s}/prefix", .{base}, 0);
    const room = try a.print("{s}/Caskroom/sdk/1", .{prefix});
    const root = try a.print("{s}/payload", .{base});
    const tool = try a.print("{s}/tool", .{root});
    try std.Io.Dir.cwd().createDirPath(io, room);
    try std.Io.Dir.cwd().createDirPath(io, root);
    const file = try std.Io.Dir.createFileAbsolute(io, tool, .{});
    defer file.close(io);
    try file.setPermissions(io, std.Io.File.Permissions.fromMode(0o555));
    var installer = CaskInstaller.init(io, .empty, a, undefined, prefix, unused_cache_dir);
    const link = try installer.linkPkgBinary("sdk", room, root, tool, "cli");
    try std.testing.expectEqualStrings(tool, try std.Io.Dir.realPathFileAbsoluteAlloc(io, link, a));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o555), (try file.stat(io)).permissions.toMode() & 0o777);
    try std.testing.expect(installer.binEntryOwner("sdk", null, link) == .owned);
    const escape = try a.print("{s}/escape", .{root});
    try std.Io.Dir.symLinkAbsolute(io, "/bin/ls", escape, .{});
    try std.testing.expectError(error.AccessDenied, installer.linkPkgBinary("sdk", room, root, escape, "foreign"));
}

test "Git subtree casks resolve a branch subdirectory without probing the repository as HTTP" {
    var cask = try parseCask(std.testing.allocator,
        \\{"token":"assets","url":"https://example.org/assets.git","url_specs":{"branch":"release/1","only_path":"type/files"}}
    );
    defer cask.deinit();
    try std.testing.expectEqual(ArtifactType.tar_gz, cask.artifactType());
    try std.testing.expectEqualStrings("type/files", cask.git_subtree.?.path);
    try std.testing.expectEqualStrings("release/1", cask.git_subtree.?.branch);
}

test "Git subtree casks refuse unsafe paths, option-like refs and conflicting revisions" {
    for ([_][]const u8{
        \\{"branch":"main","only_path":"../outside"}
        ,
        \\{"branch":"main","only_path":"/absolute"}
        ,
        \\{"branch":"--upload-pack","only_path":"dir"}
        ,
        \\{"branch":"main","only_path":"dir","revision":"abc"}
        ,
    }) |spec| {
        const json = try std.testing.allocator.print(
            \\{{"token":"assets","url":"https://example.org/assets.git","url_specs":{s}}}
        , .{spec});
        defer std.testing.allocator.free(json);
        try std.testing.expectError(error.ParseFailed, parseCask(std.testing.allocator, json));
    }
}

test "Git subtree specs refuse each shape git could read as another ref, path or option" {
    // One row per guard; each url_specs reaches git's argv or the archive tree.
    for ([_][]const u8{
        \\{"url":"https://e/a.git","url_specs":{"branch":"main","only_path":"dir/./x"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"branch":"main","only_path":"dir","tag":"v1"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"only_path":"dir"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"branch":"main~1","only_path":"dir"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"branch":"ma in","only_path":"dir"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"branch":"-x","only_path":"dir"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"branch":"main","only_path":"di\u0001r"}}
        ,
        \\{"url":"https://e/a\u0001.git","url_specs":{"branch":"main","only_path":"dir"}}
        ,
        \\{"url":"http://e/a.git","url_specs":{"branch":"main","only_path":"dir"}}
        ,
        \\{"url":"https://e/a.git","url_specs":{"branch":"main","only_path":7}}
        ,
    }) |shape| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, shape, .{});
        defer parsed.deinit();
        const url = parsed.value.object.get("url").?.string;
        if (GitSubtree.parse(parsed.value.object, url)) |_| {
            std.debug.print("accepted: {s}\n", .{shape});
            return error.TestExpectedError;
        } else |e| try std.testing.expectEqual(error.ParseFailed, e);
    }
}

test "Git subtree specs keep every branch character git allows, and ignore a non-git URL" {
    const ok = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"url_specs":{"branch":"rel-1.2_rc/x","only_path":"a/b"}}
    , .{});
    defer ok.deinit();
    const g = (try GitSubtree.parse(ok.value.object, "https://e/a.git")).?;
    try std.testing.expectEqualStrings("rel-1.2_rc/x", g.branch);
    try std.testing.expectEqualStrings("a/b", g.path);
    // A plain archive URL with only_path is an ordinary download, not git.
    try std.testing.expect(try GitSubtree.parse(ok.value.object, "https://e/a.tar.gz") == null);
    const no_path = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"url_specs":{"branch":"main"}}
    , .{});
    defer no_path.deinit();
    try std.testing.expect(try GitSubtree.parse(no_path.value.object, "https://e/a.git") == null);
}

test "pkg choices refuse each malformed setting, never falling back to installer defaults" {
    for ([_][]const u8{
        \\"x"
        ,
        \\["x"]
        ,
        \\[{"choiceAttribute":"selected","attributeSetting":1}]
        ,
        \\[{"choiceIdentifier":"a","attributeSetting":1}]
        ,
        \\[{"choiceIdentifier":"a","choiceAttribute":"selected"}]
        ,
        \\[{"choiceIdentifier":"","choiceAttribute":"selected","attributeSetting":1}]
        ,
        \\[{"choiceIdentifier":"a\u0001","choiceAttribute":"selected","attributeSetting":1}]
        ,
        \\[{"choiceIdentifier":"a","choiceAttribute":"visible","attributeSetting":1}]
        ,
        \\[{"choiceIdentifier":"a","choiceAttribute":"selected","attributeSetting":true}]
        ,
        \\[{"choiceIdentifier":"a","choiceAttribute":"selected","attributeSetting":-1}]
        ,
    }) |choices| {
        const json = try std.testing.allocator.print(
            \\{{"artifacts":[{{"pkg":["a.pkg",{{"choices":{s}}}]}}]}}
        , .{choices});
        defer std.testing.allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        if (pkgChoices(parsed.value.object, null)) |_| {
            std.debug.print("accepted: {s}\n", .{choices});
            return error.TestExpectedError;
        } else |e| try std.testing.expectEqual(error.ParseFailed, e);
    }
}

test "pkg with null, empty or no choices runs installer without a choices file" {
    for ([_][]const u8{
        \\{"artifacts":[{"pkg":["a.pkg",{"choices":null}]}]}
        ,
        \\{"artifacts":[{"pkg":["a.pkg",{"choices":[]}]}]}
        ,
        \\{"artifacts":[{"pkg":["a.pkg",{"allow_untrusted":true}]}]}
        ,
        \\{"artifacts":[{"pkg":["a.pkg"]}]}
        ,
    }) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expect(!try pkgChoices(parsed.value.object, null));
    }
}

test "Git subtree casks require HTTPS even with a declared digest" {
    try std.testing.expectError(error.ParseFailed, parseCask(std.testing.allocator,
        \\{"token":"test","url":"file:///tmp/assets.git","url_specs":{"branch":"main","only_path":"files"},
        \\"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
    ));
}

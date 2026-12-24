const std = @import("std");

const sqlite = @import("../db/sqlite.zig");
const client_mod = @import("../net/client.zig");
const forge = @import("forge.zig");
const tap_slug = @import("../tap_slug.zig");

/// Re-exported so every tap-facing caller folds a slug the same way.
pub const canonicalTapSlug = tap_slug.canonicalTapSlug;
pub const max_slug_len = tap_slug.max_slug_len;

pub const TapInfo = struct {
    name: []const u8,
    url: []const u8,
    /// 40-char lowercase hex commit SHA the tap was pinned to. Null
    /// for rows carried over from pre-pin schema or for additions that
    /// couldn't resolve a remote commit at tap time.
    commit_sha: ?[]const u8 = null,
    /// Forge host the tap resolves against. Defaults to github.com so
    /// pre-host rows and synthetic test fixtures stay valid.
    host: []const u8 = "github.com",
};

pub const TapError = error{
    /// Catch-all for causes we could not classify (5xx, unknown status, etc.).
    ResolveFailed,
    InvalidSha,
    /// GitHub answered 404 — the resolved `(owner, repo)` does not name
    /// a real repo. Triggers the `--repo` remediation hint in `describeResolveError`.
    NotFound,
    /// GitHub answered 403 — public cap is 60/hr per IP.
    RateLimited,
    /// `/commits/HEAD` returned 200 but the body did not contain a valid SHA.
    MalformedJson,
    /// Network layer failure before a status could be read.
    NetworkError,
    /// The forge token overflowed the auth-header buffer. A loud config
    /// error, kept distinct from NetworkError so the user is told to check
    /// the token, not their connection.
    AuthTokenTooLong,
    /// Offline mode refused the lookup before any dial.
    OfflineRequired,
    OutOfMemory,
};

/// Map a non-200 GitHub response status onto the narrowest `TapError` tag
/// we can name. Callers use the tag to pick the user-facing message —
/// see `src/cli/install/local.zig` and `src/cli/tap.zig`.
pub fn classifyResolveStatus(status: u16) TapError {
    return switch (status) {
        403 => TapError.RateLimited,
        404 => TapError.NotFound,
        else => TapError.ResolveFailed,
    };
}

/// Short remediation hint for each `TapError` variant, naming the tap's
/// own forge and host so a GitLab/Codeberg failure never reports GitHub
/// hosts or the wrong token env var. Keeping the strings here (not at the
/// call site) means every resolve site stays in sync, and unit tests can
/// pin every tag without touching the network or the UI layer. `buf` holds
/// the formatted non-github message; it must be ≥ 512 B (a DNS host is
/// ≤ 253 B, every template < 256 B), so `bufPrint` cannot overflow.
pub fn describeResolveError(buf: []u8, err: TapError, forge_kind: forge.Forge, host: []const u8) []const u8 {
    return switch (forge_kind) {
        .github => githubResolveError(err),
        .gitlab => forgeResolveError(buf, err, "GitLab", "MALT_GITLAB_TOKEN", host),
        .gitea => forgeResolveError(buf, err, "Gitea", "MALT_GITEA_TOKEN", host),
        .gogs => forgeResolveError(buf, err, "Gogs", "MALT_GITEA_TOKEN", host),
    };
}

/// GitHub's resolve hints — fixed hosts, so no `host`/`buf` threading.
fn githubResolveError(err: TapError) []const u8 {
    return switch (err) {
        error.RateLimited => "GitHub API rate limit reached. Set MALT_GITHUB_TOKEN to an authorized GitHub token to lift the 60/hr anonymous cap.",
        // `--repo` is a `mt tap` flag; this hint is shared with `mt install`,
        // where the escape hatch is to register the tap first.
        error.NotFound => "GitHub returned 404 for the tap repo. If the repo lives at github.com/<user>/<exact-name> instead of github.com/<user>/homebrew-<repo>, register it with `mt tap <user>/<repo> --repo <user>/<exact-name>` first.",
        error.NetworkError => "Network failure while reaching api.github.com — check connectivity and retry.",
        error.AuthTokenTooLong => "MALT_GITHUB_TOKEN is too long to fit the auth request buffer — verify the token value.",
        error.MalformedJson => "Unexpected response shape from GitHub — rerun with --debug and attach the log when filing an issue.",
        error.InvalidSha => "GitHub returned a commit SHA that failed validation (not 40-char lowercase hex).",
        error.ResolveFailed => "GitHub returned an unexpected status while resolving HEAD — retry, or set MALT_GITHUB_TOKEN if this persists.",
        error.OfflineRequired => offline_resolve_hint,
        error.OutOfMemory => "Out of memory while resolving HEAD commit.",
    };
}

pub const offline_resolve_hint = "offline mode is on and the tap's commit lookup needs the network - rerun without --offline / MALT_OFFLINE.";

/// Resolve hints for a non-github forge, naming its instance `host` and
/// per-forge `token_var`. `bufPrint` writes into the caller's `buf`
/// (≥ 512 B); host is registration-validated to ≤ 253 B and every template
/// is < 256 B, so the format cannot overflow — same sizing contract as
/// `forge.encodeProjectPath`'s `catch unreachable`. `NetworkError` keeps the
/// literal "Network failure" the regression skip-guards key on.
fn forgeResolveError(
    buf: []u8,
    err: TapError,
    name: []const u8,
    token_var: []const u8,
    host: []const u8,
) []const u8 {
    return switch (err) {
        error.RateLimited => std.mem.print(buf, "{s} API rate limit reached at {s}. Set {s} to an authorized token to lift the anonymous cap.", .{ name, host, token_var }) catch unreachable,
        // No homebrew-/--repo hint: that synthesis is github-only.
        error.NotFound => std.mem.print(buf, "{s} returned 404 for the tap repo at {s}. Verify the owner/repo, or set {s} if the repo is private.", .{ name, host, token_var }) catch unreachable,
        error.NetworkError => std.mem.print(buf, "Network failure while reaching {s} — check connectivity and retry.", .{host}) catch unreachable,
        error.AuthTokenTooLong => std.mem.print(buf, "The {s} token in {s} is too long to fit the auth request buffer.", .{ name, token_var }) catch unreachable,
        error.MalformedJson => std.mem.print(buf, "Unexpected response shape from {s} ({s}) — rerun with --debug and attach the log when filing an issue.", .{ name, host }) catch unreachable,
        error.InvalidSha => std.mem.print(buf, "{s} ({s}) returned a commit SHA that failed validation (not 40-char lowercase hex).", .{ name, host }) catch unreachable,
        error.ResolveFailed => std.mem.print(buf, "{s} ({s}) returned an unexpected status while resolving HEAD — retry, or set {s} if this persists.", .{ name, host, token_var }) catch unreachable,
        error.OfflineRequired => offline_resolve_hint,
        error.OutOfMemory => "Out of memory while resolving HEAD commit.",
    };
}

// ── describeResolveError (forge-aware) ──────────────────────────────
// A GitLab/Codeberg tap must report its own host and token env var, not
// GitHub's. github stays byte-identical; the regression skip-guards key
// on "Network failure", so every forge's NetworkError keeps that phrase.

test "describeResolveError github: NetworkError stays byte-identical (host ignored)" {
    var buf: [512]u8 = undefined;
    // github hosts are fixed, so a different `host` arg must not leak in.
    const msg = describeResolveError(&buf, error.NetworkError, .github, "github.com");
    try std.testing.expectEqualStrings(
        "Network failure while reaching api.github.com — check connectivity and retry.",
        msg,
    );
}

test "describeResolveError gitlab: RateLimited names the host and MALT_GITLAB_TOKEN" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.RateLimited, .gitlab, "gitlab.com");
    try std.testing.expect(std.mem.find(u8, msg, "gitlab.com") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITLAB_TOKEN") != null);
    // No GitHub host or token leaking onto a GitLab tap.
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITHUB_TOKEN") == null);
    try std.testing.expect(std.mem.find(u8, msg, "github.com") == null);
}

test "describeResolveError gitlab: NetworkError names the instance host, not api.github.com" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.NetworkError, .gitlab, "gitlab.gnome.org");
    try std.testing.expect(std.mem.find(u8, msg, "gitlab.gnome.org") != null);
    try std.testing.expect(std.mem.find(u8, msg, "api.github.com") == null);
    // The skip-guard regex in scripts/regressions/*.sh keys on this phrase.
    try std.testing.expect(std.mem.find(u8, msg, "Network failure") != null);
}

test "describeResolveError github: NotFound points --repo at the command that accepts it" {
    // The hint is shared with `mt install`, which has no --repo flag, so a
    // bare "rerun with --repo" would be unactionable for half its callers.
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.NotFound, .github, "github.com");
    try std.testing.expect(std.mem.find(u8, msg, "mt tap <user>/<repo> --repo") != null);
    try std.testing.expect(std.mem.find(u8, msg, "rerun with --repo") == null);
}

test "describeResolveError gitlab: NotFound drops the github-only homebrew-/--repo hint" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.NotFound, .gitlab, "gitlab.com");
    try std.testing.expect(std.mem.find(u8, msg, "gitlab.com") != null);
    // The homebrew-<repo> synthesis is github-only; it must not appear here.
    try std.testing.expect(std.mem.find(u8, msg, "homebrew-") == null);
    try std.testing.expect(std.mem.find(u8, msg, "--repo") == null);
}

test "describeResolveError gitea: RateLimited names the host and MALT_GITEA_TOKEN" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.RateLimited, .gitea, "codeberg.org");
    try std.testing.expect(std.mem.find(u8, msg, "codeberg.org") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITEA_TOKEN") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITHUB_TOKEN") == null);
}

test "describeResolveError gitea: a self-hosted Forgejo host is named" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.MalformedJson, .gitea, "git.example.org");
    try std.testing.expect(std.mem.find(u8, msg, "git.example.org") != null);
}

test "describeResolveError github: AuthTokenTooLong names the token, not the network" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.AuthTokenTooLong, .github, "github.com");
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITHUB_TOKEN") != null);
    try std.testing.expect(std.mem.find(u8, msg, "too long") != null);
    // Must not be misreported as a connectivity failure.
    try std.testing.expect(std.mem.find(u8, msg, "Network failure") == null);
}

test "describeResolveError gitlab: AuthTokenTooLong names the forge's own token var" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.AuthTokenTooLong, .gitlab, "gitlab.com");
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITLAB_TOKEN") != null);
    try std.testing.expect(std.mem.find(u8, msg, "too long") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITHUB_TOKEN") == null);
}

test "describeResolveError gogs: names the instance host and the shared MALT_GITEA_TOKEN" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.RateLimited, .gogs, "git.example.org");
    try std.testing.expect(std.mem.find(u8, msg, "git.example.org") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITEA_TOKEN") != null);
    // Gogs reuses the Gitea family token; no separate var leaks in.
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GOGS_TOKEN") == null);
}

test "describeResolveError gitlab: ResolveFailed (the 5xx catch-all) names host and token" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.ResolveFailed, .gitlab, "gitlab.gnome.org");
    try std.testing.expect(std.mem.find(u8, msg, "gitlab.gnome.org") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITLAB_TOKEN") != null);
    try std.testing.expect(std.mem.find(u8, msg, "MALT_GITHUB_TOKEN") == null);
}

test "describeResolveError gitlab: InvalidSha names the instance host" {
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.InvalidSha, .gitlab, "gitlab.com");
    try std.testing.expect(std.mem.find(u8, msg, "gitlab.com") != null);
    try std.testing.expect(std.mem.find(u8, msg, "GitLab") != null);
}

test "describeResolveError github: ignores a non-canonical host (fixed-host literals win)" {
    // The github arm's hosts are fixed; a stray host arg must never leak into
    // the message — it keeps the api.github.com literal verbatim.
    var buf: [512]u8 = undefined;
    const msg = describeResolveError(&buf, error.NetworkError, .github, "evil.example.com");
    try std.testing.expectEqualStrings(
        "Network failure while reaching api.github.com — check connectivity and retry.",
        msg,
    );
}

/// Materialise `taps.url` from `(host, owner, repo)` into a caller buffer
/// through the forge seam, so the browse-URL shape lives in one place.
/// `buf` must hold ≥160 bytes (19 prefix + 2·64 component cap + 1 slash).
fn writeRepoUrl(buf: []u8, forge_kind: forge.Forge, host: []const u8, owner: []const u8, repo: []const u8) sqlite.SqliteError![]const u8 {
    return forge.repoBrowseUrl(buf, forge_kind, host, owner, repo) catch
        sqlite.SqliteError.ExecFailed;
}

/// GitHub-default `add` — the overwhelming majority of taps. Delegates to
/// `addWithHost` so the 5-arg call sites stay untouched; host is sticky
/// on conflict, so a re-add never clobbers a non-github row's forge.
pub fn add(
    db: *sqlite.Database,
    name: []const u8,
    owner: []const u8,
    repo: []const u8,
    commit_sha: ?[]const u8,
) sqlite.SqliteError!void {
    return addWithHost(db, name, owner, repo, "github.com", commit_sha);
}

/// Register a tap row carrying its forge `host`, letting host
/// classification pick the provider. The `mt tap --host` / `--url`
/// path uses this when the host alone resolves the forge.
pub fn addWithHost(
    db: *sqlite.Database,
    name: []const u8,
    owner: []const u8,
    repo: []const u8,
    host: []const u8,
    commit_sha: ?[]const u8,
) sqlite.SqliteError!void {
    return addWithForge(db, name, owner, repo, host, null, commit_sha);
}

/// Register a tap row, optionally pinning its forge explicitly. A
/// non-null `forge_hint` is the only way to resolve a custom-domain
/// instance whose host can't reveal its provider; null defers to host
/// classification (the common case). The hint is persisted so resolution
/// is stable across runs.
pub fn addWithForge(
    db: *sqlite.Database,
    name: []const u8,
    owner: []const u8,
    repo: []const u8,
    host: []const u8,
    forge_hint: ?forge.Forge,
    commit_sha: ?[]const u8,
) sqlite.SqliteError!void {
    // Owner/repo/host/forge are sticky on conflict — the rebind verb is the
    // only sanctioned mutator. commit_sha is sticky unless a fresh one is
    // passed (refresh goes through `updateCommit`/`updateHead`).
    const forge_kind = forge_hint orelse forge.fromHost(host);
    var url_buf: [256]u8 = undefined;
    const derived_url = try writeRepoUrl(&url_buf, forge_kind, host, owner, repo);

    var stmt = try db.prepare(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo, host, forge) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        \\ON CONFLICT(name) DO UPDATE SET
        \\    commit_sha = COALESCE(excluded.commit_sha, taps.commit_sha);
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    try stmt.bindText(2, derived_url);
    if (commit_sha) |s| {
        try stmt.bindText(3, s);
    } else {
        try stmt.bindNull(3);
    }
    try stmt.bindText(4, owner);
    try stmt.bindText(5, repo);
    try stmt.bindText(6, host);
    // NULL forge means "classify by host" — only an explicit hint persists.
    if (forge_hint) |f| {
        try stmt.bindText(7, @tagName(f));
    } else {
        try stmt.bindNull(7);
    }
    _ = try stmt.step();
}

/// Rebind an existing tap row to a new `(owner, repo)` pair. Clears the
/// commit SHA and ETag because the moved repo has its own HEAD — keeping
/// the old pin would freeze the row at a SHA that doesn't exist on the
/// new repo. The CLI `--force` path is the only sanctioned caller; the
/// default refuse-without-`--force` policy lives at the CLI layer.
pub fn rebind(
    db: *sqlite.Database,
    name: []const u8,
    owner: []const u8,
    repo: []const u8,
) sqlite.SqliteError!void {
    var url_buf: [256]u8 = undefined;
    // Rebind is a GitHub-only verb today (`mt tap --repo`); the row's host
    // is left untouched by the UPDATE below, so deriving the browse URL
    // against github.com matches the row that stays.
    const derived_url = try writeRepoUrl(&url_buf, .github, "github.com", owner, repo);

    var stmt = try db.prepare(
        \\UPDATE taps SET
        \\    github_owner = ?1,
        \\    github_repo  = ?2,
        \\    url          = ?3,
        \\    commit_sha   = NULL,
        \\    head_etag    = NULL
        \\WHERE name = ?4;
    );
    defer stmt.finalize();
    try stmt.bindText(1, owner);
    try stmt.bindText(2, repo);
    try stmt.bindText(3, derived_url);
    try stmt.bindText(4, name);
    _ = try stmt.step();
}

/// Returns false when no tap of that name is registered.
pub fn remove(db: *sqlite.Database, name: []const u8) sqlite.SqliteError!bool {
    var stmt = try db.prepare("DELETE FROM taps WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Whether a tap row exists under exactly `name`; callers fold spellings first.
pub fn isRegistered(db: *sqlite.Database, name: []const u8) sqlite.SqliteError!bool {
    var stmt = try db.prepare("SELECT 1 FROM taps WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    return stmt.step();
}

/// Formulae, then casks, installed from `name`; one entry per package.
/// Free with `freeNames`.
pub fn installedFrom(allocator: std.mem.Allocator, db: *sqlite.Database, name: []const u8) ![][]u8 {
    // NOCASE: rows written before canonical tap labels may differ in case.
    var stmt = try db.prepare(
        \\SELECT name FROM (SELECT DISTINCT name, 0 AS k FROM kegs WHERE tap = ?1 COLLATE NOCASE
        \\  UNION ALL SELECT token, 1 FROM casks WHERE tap = ?1 COLLATE NOCASE)
        \\ORDER BY k, name;
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    while (try stmt.step()) {
        const raw = stmt.columnText(0) orelse continue;
        const owned = try allocator.dupe(u8, std.mem.sliceTo(raw, 0));
        errdefer allocator.free(owned);
        try names.append(allocator, owned);
    }
    return names.toOwnedSlice(allocator);
}

pub fn freeNames(allocator: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| allocator.free(n);
    allocator.free(names);
}

/// Replace the stored commit SHA for an existing tap. A missing row is a
/// silent no-op, so callers check `isRegistered` first.
pub fn updateCommit(db: *sqlite.Database, name: []const u8, commit_sha: []const u8) !void {
    try validateCommitSha(commit_sha);
    var stmt = try db.prepare(
        "UPDATE taps SET commit_sha = ?1 WHERE name = ?2;",
    );
    defer stmt.finalize();
    try stmt.bindText(1, commit_sha);
    try stmt.bindText(2, name);
    _ = try stmt.step();
}

pub fn getCommitSha(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    name: []const u8,
) !?[]const u8 {
    var stmt = try db.prepare("SELECT commit_sha FROM taps WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    if (!(try stmt.step())) return null;
    const raw = stmt.columnText(0) orelse return null;
    const trimmed = std.mem.sliceTo(raw, 0);
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

/// Read the cached `head_etag` for a tap, or null when never seen or
/// stamped empty. Caller owns the returned slice. Sibling of
/// `getCommitSha`; the two columns travel together at every call site.
pub fn getHeadEtag(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    name: []const u8,
) !?[]const u8 {
    var stmt = try db.prepare("SELECT head_etag FROM taps WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    if (!(try stmt.step())) return null;
    const raw = stmt.columnText(0) orelse return null;
    const trimmed = std.mem.sliceTo(raw, 0);
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

/// Atomic write of both `commit_sha` and `head_etag` for an existing
/// tap row. Order matters: the etag is paired with the sha that owns
/// it, so a partial failure cannot leave the DB pointing at the old
/// sha with a fresh etag (which would freeze the tap at the stale sha
/// until manual refresh). `etag` may be null when the server omitted
/// the header — the row's etag is then cleared so the next resolve
/// falls back to an unconditional GET.
pub fn updateHead(
    db: *sqlite.Database,
    name: []const u8,
    commit_sha: []const u8,
    etag: ?[]const u8,
) !void {
    try validateCommitSha(commit_sha);
    var stmt = try db.prepare(
        "UPDATE taps SET commit_sha = ?1, head_etag = ?2 WHERE name = ?3;",
    );
    defer stmt.finalize();
    try stmt.bindText(1, commit_sha);
    if (etag) |e| {
        try stmt.bindText(2, e);
    } else {
        try stmt.bindNull(2);
    }
    try stmt.bindText(3, name);
    _ = try stmt.step();
}

/// Drop both pin columns of an existing tap row. `updateHead` cannot
/// express "back to unpinned" (its sha is validated, non-optional), and
/// `remove` would also drop owner/repo/host; this is the only way to
/// rewind a row that had no pin before an upgrade bumped it.
pub fn clearHead(db: *sqlite.Database, name: []const u8) !void {
    var stmt = try db.prepare(
        "UPDATE taps SET commit_sha = NULL, head_etag = NULL WHERE name = ?1;",
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    _ = try stmt.step();
}

pub fn list(allocator: std.mem.Allocator, db: *sqlite.Database) ![]TapInfo {
    var taps: std.ArrayList(TapInfo) = .empty;
    // ArrayList.deinit doesn't reach row sub-allocations; walk them too.
    errdefer {
        for (taps.items) |t| freeTapInfoFields(allocator, t);
        taps.deinit(allocator);
    }

    // Project `url` from (github_owner, github_repo, host) so the listing
    // can't disagree with the actual fetch target.
    var stmt = try db.prepare("SELECT name, github_owner, github_repo, commit_sha, host, forge FROM taps;");
    defer stmt.finalize();

    while (try stmt.step()) {
        const n = stmt.columnText(0) orelse continue;
        const o = stmt.columnText(1) orelse continue;
        const r = stmt.columnText(2) orelse continue;
        // host is NOT NULL DEFAULT 'github.com'; the orelse only guards
        // the impossible NULL so the row still projects.
        const host = std.mem.sliceTo(stmt.columnText(4) orelse "github.com", 0);
        // forge is nullable — NULL means classify by host.
        const forge_stored: ?[]const u8 = if (stmt.columnText(5)) |f| std.mem.sliceTo(f, 0) else null;

        const name_owned = try allocator.dupe(u8, std.mem.sliceTo(n, 0));
        errdefer allocator.free(name_owned);
        const host_owned = try allocator.dupe(u8, host);
        errdefer allocator.free(host_owned);
        const url_owned = try forge.allocRepoBrowseUrl(
            allocator,
            effectiveForge(forge_stored, host),
            host,
            std.mem.sliceTo(o, 0),
            std.mem.sliceTo(r, 0),
        );
        errdefer allocator.free(url_owned);
        const sha_owned: ?[]const u8 = if (stmt.columnText(3)) |s| blk: {
            const trimmed = std.mem.sliceTo(s, 0);
            if (trimmed.len == 0) break :blk null;
            break :blk try allocator.dupe(u8, trimmed);
        } else null;
        errdefer if (sha_owned) |sha| allocator.free(sha);

        try taps.append(allocator, .{
            .name = name_owned,
            .url = url_owned,
            .commit_sha = sha_owned,
            .host = host_owned,
        });
    }

    return taps.toOwnedSlice(allocator);
}

fn freeTapInfoFields(allocator: std.mem.Allocator, info: TapInfo) void {
    allocator.free(info.name);
    allocator.free(info.url);
    if (info.commit_sha) |sha| allocator.free(sha);
    allocator.free(info.host);
}

/// Resolve a tap formula — builds the full tap formula name.
pub fn resolveFormula(allocator: std.mem.Allocator, user: []const u8, repo: []const u8, formula: []const u8) ![]const u8 {
    return allocator.print("{s}/{s}/{s}", .{ user, repo, formula });
}

/// The URL triple every tap fetch site needs. Re-exported from the
/// forge seam, which owns the host-shaped layout; `tap` keeps the
/// row/SQLite logic that decides the `(owner, repo)` fed into it.
pub const TapBaseUrls = forge.TapBaseUrls;

/// Owner+repo+host read off a tap row. `host` feeds `forge.fromHost`
/// so resolution targets the forge the row was registered on. Caller
/// owns all three slices.
pub const TapPair = struct {
    owner: []const u8,
    repo: []const u8,
    host: []const u8,
    /// The forge a row resolves against. Defaults to `.github` for the
    /// registration-input pairs the CLI builds (they feed the forge in
    /// separately); the row-read paths set the effective forge.
    forge: forge.Forge = .github,

    pub fn deinit(self: TapPair, allocator: std.mem.Allocator) void {
        allocator.free(self.owner);
        allocator.free(self.repo);
        allocator.free(self.host);
    }
};

/// Resolve the forge a tap row should use. An explicit `--forge` hint
/// (the `forge` column) wins — it's the only way to classify a custom
/// domain whose host can't reveal its provider (a corporate GitLab at
/// e.g. code.acme.com). A NULL/empty/unknown value defers to host
/// classification, so every pre-hint row resolves byte-for-byte as before.
pub fn effectiveForge(stored: ?[]const u8, host: []const u8) forge.Forge {
    if (stored) |s| {
        if (std.meta.stringToEnum(forge.Forge, std.mem.sliceTo(s, 0))) |f| return f;
    }
    return forge.fromHost(host);
}

/// Read `(github_owner, github_repo)` for `slug`, or null when the row
/// doesn't exist yet (cold path during `mt tap` registration).
pub fn getOwnerRepo(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    slug: []const u8,
) !?TapPair {
    var stmt = try db.prepare(
        "SELECT github_owner, github_repo, host, forge FROM taps WHERE name = ?1;",
    );
    defer stmt.finalize();
    try stmt.bindText(1, slug);
    if (!(try stmt.step())) return null;
    const owner_raw = stmt.columnText(0) orelse return null;
    const repo_raw = stmt.columnText(1) orelse return null;
    // host is NOT NULL DEFAULT 'github.com'; the orelse only guards the
    // impossible NULL so a forge is never lost on read.
    const host_trim = std.mem.sliceTo(stmt.columnText(2) orelse "github.com", 0);
    // forge is nullable — NULL means classify by host.
    const forge_stored: ?[]const u8 = if (stmt.columnText(3)) |f| std.mem.sliceTo(f, 0) else null;
    const owner_trim = std.mem.sliceTo(owner_raw, 0);
    const repo_trim = std.mem.sliceTo(repo_raw, 0);
    if (owner_trim.len == 0 or repo_trim.len == 0) return null;

    const owner_owned = try allocator.dupe(u8, owner_trim);
    errdefer allocator.free(owner_owned);
    const repo_owned = try allocator.dupe(u8, repo_trim);
    errdefer allocator.free(repo_owned);
    const host_owned = try allocator.dupe(u8, host_trim);
    return .{
        .owner = owner_owned,
        .repo = repo_owned,
        .host = host_owned,
        .forge = effectiveForge(forge_stored, host_trim),
    };
}

/// Single point where the slug-derived default `(user, "homebrew-" || repo)`
/// is synthesised — the cold path during initial `mt tap` registration,
/// before the row is written. Future fetch sites that need a pair MUST
/// route through here so the prefix synthesis can never drift across
/// helpers. `slug` must be a validated `user/repo` form.
pub fn effectiveOwnerRepo(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    slug: []const u8,
    host: []const u8,
) !TapPair {
    if (try getOwnerRepo(allocator, db, slug)) |pair| return pair;
    // Cold path predates any stored row. The `homebrew-<repo>` synthesis is
    // a GitHub-community convention — it does not hold on other forges, so
    // a non-github registration must name its repo explicitly.
    if (!std.mem.eql(u8, host, "github.com")) return error.ExplicitRepoRequired;
    // Synthesize from the canonical identity, not the typed spelling: an
    // input that already carries `homebrew-` would otherwise be addressed
    // as `homebrew-homebrew-<repo>`, which no tap repo answers to.
    var canon_buf: [160]u8 = undefined;
    const canon = tap_slug.canonicalTapSlug(&canon_buf, slug) orelse return error.ExplicitRepoRequired;
    const slash = std.mem.findScalar(u8, canon, '/').?;
    const user = canon[0..slash];
    const repo_part = canon[slash + 1 ..];
    const owner_owned = try allocator.dupe(u8, user);
    errdefer allocator.free(owner_owned);
    var repo_buf: [192]u8 = undefined;
    const repo_synth = tap_slug.synthRepo(&repo_buf, repo_part) orelse return error.ExplicitRepoRequired;
    const repo_owned = try allocator.dupe(u8, repo_synth);
    errdefer allocator.free(repo_owned);
    const host_owned = try allocator.dupe(u8, "github.com");
    return .{ .owner = owner_owned, .repo = repo_owned, .host = host_owned };
}

/// Build every URL needed to talk to a tap repo. Reads the row's
/// `(github_owner, github_repo)` when present and falls back to the
/// slug-derived default through `effectiveOwnerRepo` — the single seam
/// where the `homebrew-<repo>` synthesis lives. `slug` must be a
/// validated `user/repo` form.
pub fn resolveTapBaseUrls(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    slug: []const u8,
) !TapBaseUrls {
    // The cold-path hint is github.com: this helper is only reached on the
    // resolve/refresh path, which non-github taps skip until their forge
    // arm lands. When a row exists its persisted host wins anyway.
    const pair = try effectiveOwnerRepo(allocator, db, slug, "github.com");
    defer pair.deinit(allocator);
    // The row's effective forge (an explicit `--forge` hint, else host
    // classification) selects the provider; github.com rows are unchanged.
    return forge.buildBaseUrls(allocator, pair.forge, pair.host, pair.owner, pair.repo);
}

// ── resolveFromConditional: response → HeadResolution conversion ────
//
// `resolveHeadCommit` defers all classification to this pure helper so
// every shape GitHub can return (200+etag, 200 no-etag, 304, 404, 403,
// 5xx) is testable without spinning an HTTP transport.

fn makeConditional(
    status: u16,
    not_modified: bool,
    body: []const u8,
    etag: ?[]const u8,
) !client_mod.ConditionalResponse {
    return .{
        .status = status,
        .not_modified = not_modified,
        .body = try std.testing.allocator.dupe(u8, body),
        .etag = if (etag) |e| try std.testing.allocator.dupe(u8, e) else null,
        .allocator = std.testing.allocator,
    };
}

test "resolveFromConditional: routes the body through the row's forge parser" {
    // The forge selects the HEAD parser; a github row reads GitHub's `"sha"`.
    // A future non-github arm reuses this seam — same wiring, different parse.
    var resp = try makeConditional(
        200,
        false,
        "{\"sha\":\"0123456789abcdef0123456789abcdef01234567\"}",
        null,
    );
    defer resp.deinit();
    var res = try resolveFromConditional(std.testing.allocator, .github, resp);
    defer res.deinit();
    try std.testing.expectEqualStrings(
        "0123456789abcdef0123456789abcdef01234567",
        res.sha.?,
    );
}

test "resolveFromConditional: 200 with body+etag yields sha and persists etag" {
    var resp = try makeConditional(
        200,
        false,
        "{\"sha\":\"0123456789abcdef0123456789abcdef01234567\",\"commit\":{}}",
        "W/\"deadbeef\"",
    );
    defer resp.deinit();

    var res = try resolveFromConditional(std.testing.allocator, .github, resp);
    defer res.deinit();
    try std.testing.expect(!res.not_modified);
    try std.testing.expectEqualStrings(
        "0123456789abcdef0123456789abcdef01234567",
        res.sha.?,
    );
    try std.testing.expectEqualStrings("W/\"deadbeef\"", res.etag.?);
}

test "resolveFromConditional: 200 without etag still yields sha (etag stays null)" {
    var resp = try makeConditional(
        200,
        false,
        "{\"sha\":\"0123456789abcdef0123456789abcdef01234567\"}",
        null,
    );
    defer resp.deinit();

    var res = try resolveFromConditional(std.testing.allocator, .github, resp);
    defer res.deinit();
    try std.testing.expect(!res.not_modified);
    try std.testing.expect(res.sha != null);
    try std.testing.expectEqual(@as(?[]const u8, null), res.etag);
}

test "resolveFromConditional: 304 yields not_modified=true, sha=null, etag preserved" {
    var resp = try makeConditional(304, true, "", "W/\"deadbeef\"");
    defer resp.deinit();

    var res = try resolveFromConditional(std.testing.allocator, .github, resp);
    defer res.deinit();
    try std.testing.expect(res.not_modified);
    try std.testing.expectEqual(@as(?[]const u8, null), res.sha);
    try std.testing.expectEqualStrings("W/\"deadbeef\"", res.etag.?);
}

test "resolveFromConditional: 304 without ETag header — caller falls back to cached" {
    // GitHub always sends ETag on 304, but a stripping reverse proxy in
    // front of `api.github.com` could violate that — degrade gracefully.
    var resp = try makeConditional(304, true, "", null);
    defer resp.deinit();

    var res = try resolveFromConditional(std.testing.allocator, .github, resp);
    defer res.deinit();
    try std.testing.expect(res.not_modified);
    try std.testing.expectEqual(@as(?[]const u8, null), res.etag);
}

test "resolveFromConditional: 404 classifies as NotFound" {
    var resp = try makeConditional(404, false, "{\"message\":\"Not Found\"}", null);
    defer resp.deinit();
    try std.testing.expectError(
        TapError.NotFound,
        resolveFromConditional(std.testing.allocator, .github, resp),
    );
}

test "resolveFromConditional: 403 classifies as RateLimited" {
    var resp = try makeConditional(403, false, "{\"message\":\"API rate limit exceeded\"}", null);
    defer resp.deinit();
    try std.testing.expectError(
        TapError.RateLimited,
        resolveFromConditional(std.testing.allocator, .github, resp),
    );
}

test "resolveFromConditional: 5xx classifies as ResolveFailed" {
    var resp = try makeConditional(502, false, "<html>bad gateway</html>", null);
    defer resp.deinit();
    try std.testing.expectError(
        TapError.ResolveFailed,
        resolveFromConditional(std.testing.allocator, .github, resp),
    );
}

test "resolveFromConditional: 200 with malformed JSON classifies as MalformedJson" {
    var resp = try makeConditional(200, false, "{\"sha\":\"too-short\"}", null);
    defer resp.deinit();
    try std.testing.expectError(
        TapError.MalformedJson,
        resolveFromConditional(std.testing.allocator, .github, resp),
    );
}

test "HeadResolution.deinit: tolerates partial sets (sha-only, etag-only, both null)" {
    var sha_only: HeadResolution = .{
        .sha = try std.testing.allocator.dupe(u8, "abc"),
        .etag = null,
        .not_modified = false,
        .allocator = std.testing.allocator,
    };
    sha_only.deinit();

    var etag_only: HeadResolution = .{
        .sha = null,
        .etag = try std.testing.allocator.dupe(u8, "W/\"x\""),
        .not_modified = true,
        .allocator = std.testing.allocator,
    };
    etag_only.deinit();

    var both_null: HeadResolution = .{
        .sha = null,
        .etag = null,
        .not_modified = true,
        .allocator = std.testing.allocator,
    };
    both_null.deinit();
}

// ── getHeadEtag / updateHead: per-tap etag persistence ─────────────

test "getHeadEtag returns null on a fresh row (no etag stamped yet)" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);
    const et = try getHeadEtag(std.testing.allocator, &db, "user/repo");
    try std.testing.expectEqual(@as(?[]const u8, null), et);
}

test "updateHead persists sha + etag atomically; getHeadEtag round-trips" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);

    const sha = "0123456789abcdef0123456789abcdef01234567";
    try updateHead(&db, "user/repo", sha, "W/\"feed\"");

    const stored_sha = (try getCommitSha(std.testing.allocator, &db, "user/repo")).?;
    defer std.testing.allocator.free(stored_sha);
    try std.testing.expectEqualStrings(sha, stored_sha);

    const stored_et = (try getHeadEtag(std.testing.allocator, &db, "user/repo")).?;
    defer std.testing.allocator.free(stored_et);
    try std.testing.expectEqualStrings("W/\"feed\"", stored_et);
}

test "updateHead with null etag clears the column (server omitted ETag)" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);

    const sha = "0123456789abcdef0123456789abcdef01234567";
    try updateHead(&db, "user/repo", sha, "W/\"feed\"");
    try updateHead(&db, "user/repo", sha, null);

    const et = try getHeadEtag(std.testing.allocator, &db, "user/repo");
    try std.testing.expectEqual(@as(?[]const u8, null), et);
}

test "clearHead drops both pin columns so the next resolve starts unpinned" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);
    try updateHead(&db, "user/repo", "0123456789abcdef0123456789abcdef01234567", "W/\"feed\"");

    try clearHead(&db, "user/repo");

    try std.testing.expectEqual(@as(?[]const u8, null), try getCommitSha(std.testing.allocator, &db, "user/repo"));
    try std.testing.expectEqual(@as(?[]const u8, null), try getHeadEtag(std.testing.allocator, &db, "user/repo"));
}

test "clearHead keeps the row itself (owner/repo survive, unlike remove)" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", "0123456789abcdef0123456789abcdef01234567");

    try clearHead(&db, "user/repo");

    const pair = try effectiveOwnerRepo(std.testing.allocator, &db, "user/repo", "github.com");
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("user", pair.owner);
    try std.testing.expectEqualStrings("homebrew-repo", pair.repo);
}

test "updateHead can move commit_sha backwards where add cannot" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    const old_sha = "0123456789abcdef0123456789abcdef01234567";
    const new_sha = "abcdef0123456789abcdef0123456789abcdef01";
    try add(&db, "user/repo", "user", "homebrew-repo", new_sha);

    // add() is COALESCE-sticky: a null sha never rewinds the pin.
    try add(&db, "user/repo", "user", "homebrew-repo", null);
    const after_add = (try getCommitSha(std.testing.allocator, &db, "user/repo")).?;
    defer std.testing.allocator.free(after_add);
    try std.testing.expectEqualStrings(new_sha, after_add);

    try updateHead(&db, "user/repo", old_sha, null);
    const after_update = (try getCommitSha(std.testing.allocator, &db, "user/repo")).?;
    defer std.testing.allocator.free(after_update);
    try std.testing.expectEqualStrings(old_sha, after_update);
}

test "getHeadEtag returns null for a tap name that was never added" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    const et = try getHeadEtag(std.testing.allocator, &db, "ghost/tap");
    try std.testing.expectEqual(@as(?[]const u8, null), et);
}

test "updateHead is a silent no-op on a missing row (mirrors updateCommit)" {
    // SQLite UPDATE against a missing row affects zero rows without
    // raising — same semantics as `updateCommit`. Documented here so
    // callers don't expect a `NotFound`-style error.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    try updateHead(&db, "ghost/tap", "0123456789abcdef0123456789abcdef01234567", "W/\"x\"");
    const et = try getHeadEtag(std.testing.allocator, &db, "ghost/tap");
    try std.testing.expectEqual(@as(?[]const u8, null), et);
}

test "updateHead rejects an invalid SHA before touching the row" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);
    try updateHead(&db, "user/repo", "0123456789abcdef0123456789abcdef01234567", "W/\"feed\"");

    // Validator runs first — DB stays at the prior value.
    try std.testing.expectError(TapError.InvalidSha, updateHead(&db, "user/repo", "not-a-sha", "W/\"new\""));

    const et = (try getHeadEtag(std.testing.allocator, &db, "user/repo")).?;
    defer std.testing.allocator.free(et);
    try std.testing.expectEqualStrings("W/\"feed\"", et);
}

test "resolveTapBaseUrls falls back to slug-derived defaults when no row exists" {
    // Cold path during initial `mt tap` registration — the row hasn't
    // been written yet, so the helper synthesises the `homebrew-<repo>`
    // default from the slug so the HEAD resolve can find the row's
    // first commit before we persist it.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    const urls = try resolveTapBaseUrls(std.testing.allocator, &db, "aeroxy/tap");
    defer urls.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "https://api.github.com/repos/aeroxy/homebrew-tap/commits/HEAD",
        urls.api_head_url,
    );
    try std.testing.expectEqualStrings(
        "https://github.com/aeroxy/homebrew-tap",
        urls.repo_url,
    );
    try std.testing.expectEqualStrings(
        "https://raw.githubusercontent.com/aeroxy/homebrew-tap",
        urls.raw_base,
    );
}

test "resolveTapBaseUrls reads (owner, repo) from the row when present" {
    // The structural-enforcement claim: once the row exists, the helper
    // reads the stored pair and *never* re-synthesises the `homebrew-`
    // prefix. A custom-repo row produces URLs that hit the user's
    // exact GitHub identifier.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo)
        \\VALUES ('aeroxy/ast-outline',
        \\        'https://github.com/aeroxy/ast-outline',
        \\        NULL, 'aeroxy', 'ast-outline');
    );

    const urls = try resolveTapBaseUrls(std.testing.allocator, &db, "aeroxy/ast-outline");
    defer urls.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "https://api.github.com/repos/aeroxy/ast-outline/commits/HEAD",
        urls.api_head_url,
    );
    try std.testing.expectEqualStrings(
        "https://github.com/aeroxy/ast-outline",
        urls.repo_url,
    );
    try std.testing.expectEqualStrings(
        "https://raw.githubusercontent.com/aeroxy/ast-outline",
        urls.raw_base,
    );
}

test "resolveTapBaseUrls reads the stored prefixed pair byte-for-byte" {
    // A default-prefixed row read through the helper produces the same
    // URLs the cold path would have synthesised — the helper must not
    // re-derive the prefix when the row already carries it.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo)
        \\VALUES ('user-1/some.v2',
        \\        'https://github.com/user-1/homebrew-some.v2',
        \\        NULL, 'user-1', 'homebrew-some.v2');
    );

    const urls = try resolveTapBaseUrls(std.testing.allocator, &db, "user-1/some.v2");
    defer urls.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "https://api.github.com/repos/user-1/homebrew-some.v2/commits/HEAD",
        urls.api_head_url,
    );
}

test "addWithHost persists the row's forge host" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithHost(&db, "grp/tap", "grp", "tap", "gitlab.com", null);

    const pair = (try getOwnerRepo(std.testing.allocator, &db, "grp/tap")).?;
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gitlab.com", pair.host);
    try std.testing.expectEqualStrings("grp", pair.owner);
    try std.testing.expectEqualStrings("tap", pair.repo);
}

test "add defaults the host to github.com (delegates to addWithHost)" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);

    const pair = (try getOwnerRepo(std.testing.allocator, &db, "user/repo")).?;
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("github.com", pair.host);
}

test "list surfaces each row's forge host" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);
    try addWithHost(&db, "grp/tap", "grp", "tap", "gitlab.com", null);

    const taps = try list(std.testing.allocator, &db);
    defer {
        for (taps) |t| freeTapInfoFields(std.testing.allocator, t);
        std.testing.allocator.free(taps);
    }
    try std.testing.expectEqual(@as(usize, 2), taps.len);
    for (taps) |t| {
        if (std.mem.eql(u8, t.name, "grp/tap")) {
            try std.testing.expectEqualStrings("gitlab.com", t.host);
        } else {
            try std.testing.expectEqualStrings("github.com", t.host);
        }
    }
}

test "getOwnerRepo reads the row's host, defaulting to github.com" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try add(&db, "user/repo", "user", "homebrew-repo", null);

    const pair = (try getOwnerRepo(std.testing.allocator, &db, "user/repo")).?;
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("github.com", pair.host);
}

test "getOwnerRepo reads a non-default host written to the row" {
    // Until the host-registration UX lands, a non-github host can only
    // reach the row via a direct write — exercise the read path now so
    // the persisted host is provably surfaced ahead of the forge arms.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo, host)
        \\VALUES ('grp/tap', 'https://gitlab.com/grp/tap', NULL, 'grp', 'tap', 'gitlab.com');
    );

    const pair = (try getOwnerRepo(std.testing.allocator, &db, "grp/tap")).?;
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gitlab.com", pair.host);
    try std.testing.expectEqualStrings("grp", pair.owner);
    try std.testing.expectEqualStrings("tap", pair.repo);
}

test "effectiveOwnerRepo cold path synthesizes homebrew- for github.com" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    const pair = try effectiveOwnerRepo(std.testing.allocator, &db, "aeroxy/tap", "github.com");
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("github.com", pair.host);
    try std.testing.expectEqualStrings("aeroxy", pair.owner);
    try std.testing.expectEqualStrings("homebrew-tap", pair.repo);
}

test "effectiveOwnerRepo synthesizes from the canonical slug, never a doubled prefix" {
    // A slug that already carries `homebrew-` used to become
    // `homebrew-homebrew-<repo>`, which 404s on every real tap.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    const pair = try effectiveOwnerRepo(std.testing.allocator, &db, "Aeroxy/Homebrew-Tap", "github.com");
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("aeroxy", pair.owner);
    try std.testing.expectEqualStrings("homebrew-tap", pair.repo);
}

test "effectiveOwnerRepo re-prefixes a linuxbrew- slug as homebrew-, like brew" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    const pair = try effectiveOwnerRepo(std.testing.allocator, &db, "aeroxy/linuxbrew-tap", "github.com");
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("homebrew-tap", pair.repo);
}

test "effectiveOwnerRepo refuses to synthesize a repo for non-github hosts" {
    // The `homebrew-<repo>` convention is GitHub-community-specific; on
    // other forges there is no safe default repo to guess, so the cold
    // path must demand an explicit repo rather than mis-resolve.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    try std.testing.expectError(
        error.ExplicitRepoRequired,
        effectiveOwnerRepo(std.testing.allocator, &db, "grp/tap", "gitlab.com"),
    );
}

test "effectiveOwnerRepo rejects a slugless name instead of panicking" {
    // The cold path splits `canonicalTapSlug`'s buffer, not the caller's
    // slug, so a name with no `/` fails typed rather than tripping an
    // `unreachable` on the split.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    // `canon_buf` is deliberately smaller than `tap_slug.max_slug_len`, so an
    // over-long slug must degrade to the same typed error, never truncate.
    const long = &@as([100]u8, @splat('a')) ++ "/" ++ &@as([100]u8, @splat('b'));
    for ([_][]const u8{ "noslash", "", long }) |slug| {
        try std.testing.expectError(
            error.ExplicitRepoRequired,
            effectiveOwnerRepo(std.testing.allocator, &db, slug, "github.com"),
        );
    }
}

test "effectiveOwnerRepo reads the stored row regardless of the host hint" {
    // Once a row exists its persisted host wins; the hint only governs
    // the cold-path synthesis decision.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithHost(&db, "grp/tap", "grp", "tap", "gitlab.com", null);

    const pair = try effectiveOwnerRepo(std.testing.allocator, &db, "grp/tap", "github.com");
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gitlab.com", pair.host);
    try std.testing.expectEqualStrings("grp", pair.owner);
    try std.testing.expectEqualStrings("tap", pair.repo);
}

test "resolveTapBaseUrls routes the row's host through the forge seam" {
    // The host is read and handed to `forge.fromHost`: a gitlab.com row
    // resolves to GitLab's v4 commits URL (URL-encoded project path) and
    // the instance-host browse URL. Owner/repo come through verbatim
    // (no `homebrew-` synthesis).
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo, host)
        \\VALUES ('grp/tap', 'https://gitlab.com/grp/tap', NULL, 'grp', 'tap', 'gitlab.com');
    );

    const urls = try resolveTapBaseUrls(std.testing.allocator, &db, "grp/tap");
    defer urls.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "https://gitlab.com/api/v4/projects/grp%2Ftap/repository/commits/HEAD",
        urls.api_head_url,
    );
    try std.testing.expectEqualStrings("https://gitlab.com/grp/tap", urls.repo_url);
}

test "effectiveForge: an explicit forge hint overrides host classification" {
    // A corporate GitLab on a custom domain can't be sniffed from its
    // host, so the stored hint is the only signal and must win.
    try std.testing.expectEqual(forge.Forge.gitlab, effectiveForge("gitlab", "code.acme.com"));
}

test "effectiveForge: a null hint falls back to host classification" {
    try std.testing.expectEqual(forge.Forge.gitlab, effectiveForge(null, "gitlab.com"));
    try std.testing.expectEqual(forge.Forge.github, effectiveForge(null, "github.com"));
}

test "effectiveForge: an unrecognised stored value falls back to the host" {
    try std.testing.expectEqual(forge.Forge.github, effectiveForge("bogus", "github.com"));
}

test "addWithForge resolves a custom-domain instance through the hinted forge" {
    // The whole point of `--forge`: code.acme.com isn't named gitlab.*,
    // so only the persisted hint makes it resolve as GitLab.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    try addWithForge(&db, "acme/tap", "acme", "tap", "code.acme.com", .gitlab, null);

    const urls = try resolveTapBaseUrls(std.testing.allocator, &db, "acme/tap");
    defer urls.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "https://code.acme.com/api/v4/projects/acme%2Ftap/repository/commits/HEAD",
        urls.api_head_url,
    );
    try std.testing.expectEqualStrings("https://code.acme.com/acme/tap", urls.repo_url);
    try std.testing.expectEqualStrings("https://code.acme.com/acme/tap/-/raw", urls.raw_base);
}

test "addWithForge stamps the browse URL through the hinted forge" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);

    try addWithForge(&db, "acme/tap", "acme", "tap", "code.acme.com", .gitlab, null);

    const taps = try list(std.testing.allocator, &db);
    defer {
        for (taps) |t| freeTapInfoFields(std.testing.allocator, t);
        std.testing.allocator.free(taps);
    }
    try std.testing.expectEqual(@as(usize, 1), taps.len);
    try std.testing.expectEqualStrings("https://code.acme.com/acme/tap", taps[0].url);
}

test "getOwnerRepo carries the row's effective forge" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithForge(&db, "acme/tap", "acme", "tap", "code.acme.com", .gitlab, null);

    const pair = (try getOwnerRepo(std.testing.allocator, &db, "acme/tap")).?;
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqual(forge.Forge.gitlab, pair.forge);
}

/// Build the `commits/<sha>` URL sibling of `api_head_url`. Routes
/// through the same `effectiveOwnerRepo` seam the HEAD path uses — a
/// 200 here proves the SHA is reachable against the exact repo
/// subsequent installs will fetch from. The row's effective forge picks
/// the endpoint, so a non-github tap pins against its own forge.
pub fn resolveCommitUrl(
    allocator: std.mem.Allocator,
    db: *sqlite.Database,
    slug: []const u8,
    sha: []const u8,
) ![]const u8 {
    const pair = try effectiveOwnerRepo(allocator, db, slug, "github.com");
    defer pair.deinit(allocator);
    return forge.commitUrl(allocator, pair.forge, pair.host, pair.owner, pair.repo, sha);
}

test "resolveCommitUrl falls back to slug-derived default when no row exists" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const url = try resolveCommitUrl(std.testing.allocator, &db, "user/repo", sha);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://api.github.com/repos/user/homebrew-repo/commits/" ++ sha,
        url,
    );
}

test "resolveCommitUrl reads (owner, repo) from the row when present" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo)
        \\VALUES ('aeroxy/ast-outline',
        \\        'https://github.com/aeroxy/ast-outline',
        \\        NULL, 'aeroxy', 'ast-outline');
    );
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const url = try resolveCommitUrl(std.testing.allocator, &db, "aeroxy/ast-outline", sha);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://api.github.com/repos/aeroxy/ast-outline/commits/" ++ sha,
        url,
    );
}

test "resolveCommitUrl builds the gitlab v4 commits/<sha> URL for a gitlab row" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithForge(&db, "grp/tap", "grp", "tap", "gitlab.com", .gitlab, null);
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const url = try resolveCommitUrl(std.testing.allocator, &db, "grp/tap", sha);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://gitlab.com/api/v4/projects/grp%2Ftap/repository/commits/" ++ sha,
        url,
    );
}

test "resolveCommitUrl builds the gitea v1 commits/<sha> URL for a gitea row" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithForge(&db, "grp/tap", "grp", "tap", "codeberg.org", .gitea, null);
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const url = try resolveCommitUrl(std.testing.allocator, &db, "grp/tap", sha);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://codeberg.org/api/v1/repos/grp/tap/git/commits/" ++ sha,
        url,
    );
}

test "resolveCommitUrl builds the bare gogs commits/<sha> URL for a gogs row" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    // Gogs is not name-detectable, so the row carries an explicit --forge hint.
    try addWithForge(&db, "team/tap", "team", "tap", "git.example.org", .gogs, null);
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const url = try resolveCommitUrl(std.testing.allocator, &db, "team/tap", sha);
    defer std.testing.allocator.free(url);
    // Bare commits/<sha> — no git/ infix, unlike the gitea row above.
    try std.testing.expectEqualStrings(
        "https://git.example.org/api/v1/repos/team/tap/commits/" ++ sha,
        url,
    );
}

test "resolveCommitUrl honours a self-hosted gitlab row's host and forge hint" {
    // The host (code.acme.com) can't reveal the provider; only the stored
    // `--forge gitlab` hint routes the pin to the v4 endpoint, on that host.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithForge(&db, "acme/tap", "acme", "tap", "code.acme.com", .gitlab, null);
    const sha = "0123456789abcdef0123456789abcdef01234567";

    const url = try resolveCommitUrl(std.testing.allocator, &db, "acme/tap", sha);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://code.acme.com/api/v4/projects/acme%2Ftap/repository/commits/" ++ sha,
        url,
    );
}

test "pinning a non-github tap lands the sha without resetting its host or forge" {
    // Pinning now reaches a successful `add` for non-github taps (it used to
    // 404 at GitHub). The add must keep host/forge sticky — only commit_sha
    // advances — or the row would silently resolve against github next time.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try addWithForge(&db, "grp/tap", "grp", "tap", "gitlab.com", .gitlab, null);
    const sha = "0123456789abcdef0123456789abcdef01234567";

    try add(&db, "grp/tap", "grp", "tap", sha);

    const stored = (try getCommitSha(std.testing.allocator, &db, "grp/tap")).?;
    defer std.testing.allocator.free(stored);
    try std.testing.expectEqualStrings(sha, stored);

    const pair = (try getOwnerRepo(std.testing.allocator, &db, "grp/tap")).?;
    defer pair.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("gitlab.com", pair.host);
    try std.testing.expectEqual(forge.Forge.gitlab, pair.forge);
}

test "resolveTapBaseUrls preserves repo names containing hyphens and digits via the row" {
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    const schema = @import("../db/schema.zig");
    try schema.initSchema(&db);
    try db.exec(
        \\INSERT INTO taps (name, url, commit_sha, github_owner, github_repo)
        \\VALUES ('user-1/some-tap.v2',
        \\        'https://github.com/user-1/homebrew-some-tap.v2',
        \\        NULL, 'user-1', 'homebrew-some-tap.v2');
    );

    const urls = try resolveTapBaseUrls(std.testing.allocator, &db, "user-1/some-tap.v2");
    defer urls.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "https://api.github.com/repos/user-1/homebrew-some-tap.v2/commits/HEAD",
        urls.api_head_url,
    );
    try std.testing.expectEqualStrings(
        "https://github.com/user-1/homebrew-some-tap.v2",
        urls.repo_url,
    );
    try std.testing.expectEqualStrings(
        "https://raw.githubusercontent.com/user-1/homebrew-some-tap.v2",
        urls.raw_base,
    );
}

/// A 40-char lowercase hex commit SHA — matches git's printable form.
pub fn validateCommitSha(sha: []const u8) TapError!void {
    if (sha.len != 40) return TapError.InvalidSha;
    for (sha) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return TapError.InvalidSha,
    };
}

/// HEAD-resolve outcome. `sha` is set on a fresh body (200) and null
/// on 304 — the caller's cached sha is still authoritative in that
/// case. `etag`, when set, is GitHub's current ETag for `/commits/HEAD`;
/// callers persist it via `tap_mod.updateHead` so the next round can
/// short-circuit again. A null `etag` means the server omitted the
/// header (rare but legal); the caller's previously cached etag, if any,
/// stays valid.
pub const HeadResolution = struct {
    sha: ?[]const u8,
    etag: ?[]const u8,
    not_modified: bool,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *HeadResolution) void {
        if (self.sha) |s| self.allocator.free(s);
        if (self.etag) |e| self.allocator.free(e);
    }
};

/// Convert a forge's `/commits/HEAD` `ConditionalResponse` into a
/// `HeadResolution`; `forge_kind` selects the body parser. Pure: takes
/// ownership of `resp.etag` only when the
/// status is convertible; otherwise reports the classified `TapError`
/// (`resp.deinit` still frees both body and etag in the error path).
pub fn resolveFromConditional(
    allocator: std.mem.Allocator,
    forge_kind: forge.Forge,
    resp: client_mod.ConditionalResponse,
) TapError!HeadResolution {
    if (resp.not_modified) {
        // 304: keep cached SHA, only the ETag may have rotated.
        const etag_owned: ?[]const u8 = if (resp.etag) |e|
            allocator.dupe(u8, e) catch return TapError.OutOfMemory
        else
            null;
        return .{
            .sha = null,
            .etag = etag_owned,
            .not_modified = true,
            .allocator = allocator,
        };
    }

    if (resp.status != 200) return classifyResolveStatus(resp.status);

    const sha = forge.parseHeadSha(forge_kind, resp.body) orelse return TapError.MalformedJson;
    const sha_owned = allocator.dupe(u8, sha) catch return TapError.OutOfMemory;
    errdefer allocator.free(sha_owned);

    const etag_owned: ?[]const u8 = if (resp.etag) |e|
        allocator.dupe(u8, e) catch return TapError.OutOfMemory
    else
        null;

    return .{
        .sha = sha_owned,
        .etag = etag_owned,
        .not_modified = false,
        .allocator = allocator,
    };
}

/// Ask the forge for the current HEAD commit of a tap's repo, sending
/// `If-None-Match` when `cached_etag` is set so a stable tap costs
/// zero rate-limit tokens. `forge_kind` selects the auth header and HEAD
/// parser. Returns a `HeadResolution` so callers can distinguish
/// "fresh sha" from "304: cached sha is still good".
///
/// `api_head_url` must come from `resolveTapBaseUrls` — that single seam
/// owns the `homebrew-<repo>` synthesis. A bare-args overload that
/// re-synthesised the URL inline is exactly the refresh-regression mode
/// we structurally prevent by routing every fetch site through the helper.
pub fn resolveHeadCommit(
    io: std.Io,
    environ: std.process.Environ,
    allocator: std.mem.Allocator,
    offline: bool,
    forge_kind: forge.Forge,
    api_head_url: []const u8,
    cached_etag: ?[]const u8,
) TapError!HeadResolution {
    var http = client_mod.HttpClient.init(io, environ, allocator);
    defer http.deinit();
    http.offline = offline;

    // The forge's own token (e.g. MALT_GITHUB_TOKEN) is attached per
    // request; falling through to `extra=&.{}` lets net/client's
    // HOMEBREW_GITHUB_API_TOKEN auto-inject still apply for github hosts.
    // 304s don't spend the rate-limit quota either way.
    // Generous fixed cap so realistic long tokens (fine-grained / GitHub-App
    // PATs) fit; overflow is a loud, token-specific error, never a silent
    // anonymous request.
    var auth_buf: [8 * 1024]u8 = undefined;
    var resp = if (forge.authHeader(forge_kind, environ, &auth_buf) catch return TapError.AuthTokenTooLong) |header| blk: {
        const headers = [_]std.http.Header{header};
        break :blk http.getConditional(api_head_url, cached_etag, &headers) catch |e| return headFetchError(e);
    } else http.getConditional(api_head_url, cached_etag, &.{}) catch |e| return headFetchError(e);
    defer resp.deinit();

    return resolveFromConditional(allocator, forge_kind, resp);
}

fn headFetchError(e: anyerror) TapError {
    return if (e == error.OfflineRequired) TapError.OfflineRequired else TapError.NetworkError;
}

/// Fetch a tap's raw `.rb`, attaching the forge's raw-auth header when it
/// needs one. Auth rides this explicit per-request path so a private
/// forge whose raw lives on the instance host (e.g. GitLab `PRIVATE-TOKEN`)
/// is reached without leaning on `net/client`'s host-substring auto-inject.
/// GitHub's raw CDN needs none, so its fetch is byte-identical to a plain
/// GET. Caller owns the returned `Response`.
pub fn getRawFile(
    http: *client_mod.HttpClient,
    environ: std.process.Environ,
    forge_kind: forge.Forge,
    rb_url: []const u8,
) !client_mod.Response {
    var response = try requestRawFile(http, environ, forge_kind, rb_url);
    if (response.status != 404) return response;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sharded = forge.shardedCaskUrl(&buf, rb_url) orelse return response;
    response.deinit();
    return requestRawFile(http, environ, forge_kind, sharded);
}

fn requestRawFile(http: *client_mod.HttpClient, environ: std.process.Environ, forge_kind: forge.Forge, rb_url: []const u8) !client_mod.Response {
    // Generous fixed cap so realistic long tokens fit; overflow propagates
    // as a loud error rather than a silent anonymous fetch.
    var auth_buf: [8 * 1024]u8 = undefined;
    if (try forge.rawAuthHeader(forge_kind, environ, &auth_buf)) |header| {
        const headers = [_]std.http.Header{header};
        // Formula source, not an artifact: nothing downstream hashes it, and
        // it carries a credential.
        return http.getWithHeaders(rb_url, &headers, null, .transport_only);
    }
    return http.get(rb_url);
}

/// Outcome of probing a tap `.rb` across candidate layouts.
pub const RawFetch = union(enum) {
    /// The first layout that answered HTTP 200. Caller owns it and must
    /// `deinit()` after reading `.body`.
    found: client_mod.Response,
    /// No layout answered 200; carries the last layout's status (usually
    /// 404). A transport failure surfaces as the error union instead, so the
    /// caller can tell "no such file" from "couldn't reach the forge".
    /// Only a 404 from every layout proves a move is possible. A later
    /// 404 cannot turn a failed or forbidden request into a missing recipe.
    not_found: struct { status: u16, all_missing: bool = false },
};

/// Where a tap keg's `.rb` may live, in the order the install resolver
/// probes them. `Casks/` is a keg layout too: a tarball cask with no `app`
/// stanza (goreleaser's `homebrew_casks` output) is installed as a keg, and
/// the audit must read the same file install did.
pub const keg_rb_subtrees: []const forge.RawKind = &.{ .formula, .cask, .formula_lower, .formula_root };

/// A keg installed from `Casks/` (`mt install --cask`) is re-read only from
/// there: the formula-first order would switch it to a same-named formula.
/// A formula-side keg is re-read from the formula layouts only, for the same
/// reason in the other direction.
pub fn kegRbSubtrees(side: KegRbSide) []const forge.RawKind {
    return switch (side) {
        .cask => &.{.cask},
        // Casks/ last: a same-named cask never shadows the formula, yet a tap
        // that moved the recipe to Casks/ still resolves.
        .formula => &.{ .formula, .formula_lower, .formula_root, .cask },
        .unknown => keg_rb_subtrees,
    };
}

/// Which side of a tap a keg was installed from, read from `kegs.tap_rb_subtree`.
/// `unknown` is a row from before the column existed (or a value this build
/// does not know): it keeps the formula-first lookup it always had.
pub const KegRbSide = enum {
    unknown,
    formula,
    cask,

    pub fn fromSubtree(text: ?[]const u8) KegRbSide {
        const kind = std.meta.stringToEnum(forge.RawKind, text orelse return .unknown) orelse return .unknown;
        return switch (kind) {
            .cask => .cask,
            .formula, .formula_lower, .formula_root => .formula,
        };
    }
};

/// Per-run memory of raw hosts whose first keg already exhausted the retry
/// budget, so every later keg behind the same host fails at once. Keyed on
/// the host: two taps on one instance share its fate. Only the first keg per
/// dead host pays (one budget on a transport error, one per layout on a
/// transient status); a worker already mid-retry when a sibling trips
/// finishes on its own. A full table degrades to today's walk.
pub const TrippedHosts = struct {
    /// Replayed verbatim so the caller's failure reason matches the first keg's.
    pub const Trip = union(enum) { err: anyerror, status: u16 };
    const max_host = 256;
    const Entry = struct { host: [max_host]u8, len: usize, trip: Trip };

    mutex: std.Io.Mutex = .init,
    entries: [4]Entry = undefined,
    len: usize = 0,

    /// Only `host[:port]` dials; the owner/repo path is per tap.
    fn hostOf(raw_base: []const u8) []const u8 {
        const start = if (std.mem.find(u8, raw_base, "://")) |i| i + 3 else 0;
        const rest = raw_base[start..];
        return rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    }

    /// Caller holds the mutex.
    fn lookup(self: *TrippedHosts, host: []const u8) ?*Entry {
        for (self.entries[0..self.len]) |*e| {
            if (std.mem.eql(u8, e.host[0..e.len], host)) return e;
        }
        return null;
    }

    pub fn find(self: *TrippedHosts, io: std.Io, raw_base: []const u8) ?Trip {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.lookup(hostOf(raw_base))) |e| e.trip else null;
    }

    pub fn record(self: *TrippedHosts, io: std.Io, raw_base: []const u8, trip: Trip) void {
        const host = hostOf(raw_base);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.lookup(host) != null or self.len == self.entries.len or host.len > max_host) return;
        const e = &self.entries[self.len];
        @memcpy(e.host[0..host.len], host);
        e.len = host.len;
        e.trip = trip;
        self.len += 1;
    }
};

/// Fetch a tap package's `.rb` by trying each `subtree` layout at `sha` in
/// order; the first HTTP 200 wins. The "try the next layout" decision keys
/// only on HTTP status, so the Ruby parse stays in the caller — keeping this
/// leaf UI-agnostic and shared by both the outdated audit and the upgrade
/// dry-run (a shared home avoids an `upgrade → outdated` command edge).
/// `tripped` (optional) short-circuits a host that already failed this run.
pub fn fetchRawFile(
    http: *client_mod.HttpClient,
    environ: std.process.Environ,
    forge_kind: forge.Forge,
    raw_base: []const u8,
    sha: []const u8,
    name: []const u8,
    subtrees: []const forge.RawKind,
    tripped: ?*TrippedHosts,
) !RawFetch {
    if (tripped) |t| if (t.find(http.io, raw_base)) |trip| return switch (trip) {
        .err => |e| e,
        .status => |s| .{ .not_found = .{ .status = s } },
    };
    var last_status: u16 = 0;
    var all_missing = subtrees.len != 0;
    var host_answered = false;
    for (subtrees) |subtree| {
        var rb_url_buf: [512]u8 = undefined;
        const rb_url = forge.rawFileUrl(&rb_url_buf, forge_kind, raw_base, sha, subtree, name) catch {
            all_missing = false;
            continue;
        };

        var rb_resp = getRawFile(http, environ, forge_kind, rb_url) catch |e| {
            // Cancel and offline are the caller's choice, not the host's fault.
            if (tripped) |t| if (e != error.Canceled and e != error.OfflineRequired) t.record(http.io, raw_base, .{ .err = e });
            return e;
        };
        if (rb_resp.status == 200) return .{ .found = rb_resp };
        last_status = rb_resp.status;
        if (last_status != 404) all_missing = false;
        // A 4xx is a real answer: the host is up, this layout just lacks the file.
        const transient = if (client_mod.classifyStatus(rb_resp.status)) |c| client_mod.isTransientError(c) else false;
        if (!transient) host_answered = true;
        rb_resp.deinit();
    }
    // Every layout exhausted a 5xx / 429 budget: the host is sick, not the
    // recipe missing, and the next keg would pay the same again.
    if (tripped) |t| if (last_status != 0 and !host_answered) t.record(http.io, raw_base, .{ .status = last_status });
    return .{ .not_found = .{ .status = last_status, .all_missing = all_missing } };
}

// Connects to a test listener and hangs up without a request, so a serve loop
// parked in `accept` returns. Closing the listener from under the thread is a
// use-after-close panic whenever it has not re-entered `accept` yet.
fn knockListener(io: std.Io, listener: *const std.Io.net.Server) void {
    const stream = listener.socket.address.connect(io, .{ .mode = .stream }) catch return;
    stream.close(io);
}

// Serves `status` for the first `misses` requests, then 200 with `body` — so a
// test can exercise the layout fallback (404 → 404 → 200) or an all-miss run.
// A connection carrying no request ends the loop (`knockListener`).
const RawFileTestServer = struct {
    io: std.Io,
    listener: *std.Io.net.Server,
    body: []const u8,
    miss_status: std.http.Status,
    misses: usize,
    seen: std.atomic.Value(usize),
    /// When set, request `n` answers `statuses[n]` (the last one repeats)
    /// instead of the miss/hit split above - for mixed-status walks.
    statuses: []const std.http.Status = &.{},

    fn serve(self: *RawFileTestServer) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var wbuf: [16 * 1024]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var writer = stream.writer(self.io, &wbuf);
            var srv = std.http.Server.init(&reader.interface, &writer.interface);
            var req = srv.receiveHead() catch return;
            const n = self.seen.fetchAdd(1, .monotonic);
            if (self.statuses.len > 0) {
                const st = self.statuses[@min(n, self.statuses.len - 1)];
                req.respond("", .{ .status = st, .keep_alive = false }) catch return;
            } else if (n < self.misses) {
                // The socket closes after this response; say so, or a retry
                // reuses the pooled connection and reads EOF instead of the status.
                req.respond("", .{ .status = self.miss_status, .keep_alive = false }) catch return;
            } else {
                req.respond(self.body, .{ .status = .ok }) catch return;
            }
        }
    }
};

test "fetchRawFile returns the first 200 across layouts" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // First layout (Formula/) 404s; the root layout serves.
    var srv = RawFileTestServer{ .io = io, .listener = &listener, .body = "ok-body", .miss_status = .not_found, .misses = 1, .seen = std.atomic.Value(usize).init(0) };
    const thread = try std.Thread.spawn(.{}, RawFileTestServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    var fetch = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{ .formula, .formula_root }, null);
    knockListener(io, &listener);
    thread.join();
    listener.deinit(io);

    switch (fetch) {
        .found => |*resp| {
            defer resp.deinit();
            try std.testing.expectEqualStrings("ok-body", resp.body);
        },
        .not_found => return error.TestUnexpectedResult,
    }
}

test "keg_rb_subtrees reads a lowercase formula dir before the root layout" {
    const idx = struct {
        fn of(k: forge.RawKind) ?usize {
            for (keg_rb_subtrees, 0..) |s, i| if (s == k) return i;
            return null;
        }
    };
    try std.testing.expect(idx.of(.formula_lower).? > idx.of(.formula).?);
    try std.testing.expect(idx.of(.formula_lower).? < idx.of(.formula_root).?);
}

test "fetchRawFile reports not_found when no layout hits" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();

    // Both layouts 404 (misses exceeds the subtree count).
    var srv = RawFileTestServer{ .io = io, .listener = &listener, .body = "", .miss_status = .not_found, .misses = 8, .seen = std.atomic.Value(usize).init(0) };
    const thread = try std.Thread.spawn(.{}, RawFileTestServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    const fetch = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{ .formula, .formula_root }, null);
    knockListener(io, &listener);
    thread.join();
    listener.deinit(io);

    try std.testing.expectEqual(@as(u16, 404), fetch.not_found.status);
}

test "fetchRawFile surfaces a transport failure as an error, not not_found" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Claim a port, then release it so the connect is refused — a transport
    // failure must reach the caller as the error union, distinct from a
    // not_found (which means the forge answered, just not 200).
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    listener.deinit(io);

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    if (fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{.formula}, null)) |_| {
        return error.TestExpectedTransportError; // a refused connect must not read as not_found
    } else |_| {}
}

/// Test fixture. Accepts and immediately drops every connection: a retriable
/// transport failure with a countable dial, unlike a refused connect.
pub const DropServer = struct {
    io: std.Io,
    listener: *std.Io.net.Server,
    accepts: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn serve(self: *DropServer) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            if (self.stopping.load(.acquire)) return;
            // Count before the close the client is waiting on, or `stop` can
            // land between them and the last real dial goes unrecorded.
            _ = self.accepts.fetchAdd(1, .monotonic);
        }
    }

    /// Ends `serve` with a knock that is not counted.
    pub fn stop(self: *DropServer) void {
        self.stopping.store(true, .release);
        knockListener(self.io, self.listener);
    }
};

test "fetchRawFile trips a raw host after one exhausted transport budget" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var srv = DropServer{ .io = io, .listener = &listener };
    const thread = try std.Thread.spawn(.{}, DropServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();
    http.retry_backoff_ms = &.{ 1, 1, 1 };

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tripped = TrippedHosts{};

    const first = fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg1", &.{.formula}, &tripped);
    const second = fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg2", &.{.formula}, &tripped);
    srv.stop();
    thread.join();
    listener.deinit(io);

    // The first keg pays every attempt of one budget; the second pays none
    // and replays the same failure.
    try std.testing.expectEqual(http.retry_backoff_ms.len + 1, srv.accepts.load(.monotonic));
    try std.testing.expectError(error.RequestFailed, first);
    try std.testing.expectError(error.RequestFailed, second);
}

test "fetchRawFile trips a raw host after an exhausted transient status" {
    for ([_]std.http.Status{ .service_unavailable, .too_many_requests }) |status| {
        var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try addr.listen(io, .{ .reuse_address = true });
        const port = listener.socket.address.getPort();
        var srv = RawFileTestServer{ .io = io, .listener = &listener, .body = "", .miss_status = status, .misses = 64, .seen = std.atomic.Value(usize).init(0) };
        const thread = try std.Thread.spawn(.{}, RawFileTestServer.serve, .{&srv});

        var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
        var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
        defer http.deinit();
        http.retry_backoff_ms = &.{ 1, 1, 1 };

        var base_buf: [64]u8 = undefined;
        const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});
        var tripped = TrippedHosts{};

        // Four layouts: the first keg walks every one (a budget each), the
        // second keg pays none.
        const first = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg1", keg_rb_subtrees, &tripped);
        const second = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg2", keg_rb_subtrees, &tripped);
        knockListener(io, &listener);
        thread.join();
        listener.deinit(io);

        // The replay keeps naming the status so the caller's message is unchanged.
        try std.testing.expectEqual(@as(u16, @backingInt(status)), first.not_found.status);
        try std.testing.expectEqual(@as(u16, @backingInt(status)), second.not_found.status);
        try std.testing.expectEqual(keg_rb_subtrees.len * (http.retry_backoff_ms.len + 1), srv.seen.load(.monotonic));
    }
}

test "fetchRawFile does not trip when a later layout answers 404: the host is up" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    // Layout one exhausts a 503 budget (four attempts), layout two says 404.
    const seq = [_]std.http.Status{ .service_unavailable, .service_unavailable, .service_unavailable, .service_unavailable, .not_found };
    var srv = RawFileTestServer{ .io = io, .listener = &listener, .body = "", .miss_status = .not_found, .misses = 0, .seen = std.atomic.Value(usize).init(0), .statuses = &seq };
    const thread = try std.Thread.spawn(.{}, RawFileTestServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();
    http.retry_backoff_ms = &.{ 1, 1, 1 };

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tripped = TrippedHosts{};

    const subtrees: []const forge.RawKind = &.{ .formula, .formula_root };
    const first = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg1", subtrees, &tripped);
    const second = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg2", subtrees, &tripped);
    knockListener(io, &listener);
    thread.join();
    listener.deinit(io);

    try std.testing.expectEqual(@as(u16, 404), first.not_found.status);
    try std.testing.expectEqual(@as(usize, 0), tripped.len);
    try std.testing.expect(!first.not_found.all_missing);
    // The second keg reached the server for both layouts (404, 404).
    try std.testing.expect(second.not_found.all_missing);
    try std.testing.expectEqual(@as(u16, 404), second.not_found.status);
    try std.testing.expectEqual(seq.len + subtrees.len, srv.seen.load(.monotonic));
}

test "fetchRawFile does not trip on 404: the next keg may exist" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var srv = RawFileTestServer{ .io = io, .listener = &listener, .body = "", .miss_status = .not_found, .misses = 8, .seen = std.atomic.Value(usize).init(0) };
    const thread = try std.Thread.spawn(.{}, RawFileTestServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tripped = TrippedHosts{};

    const subtrees: []const forge.RawKind = &.{ .formula, .formula_root };
    const first = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg1", subtrees, &tripped);
    const second = try fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg2", subtrees, &tripped);
    knockListener(io, &listener);
    thread.join();
    listener.deinit(io);

    try std.testing.expectEqual(@as(u16, 404), first.not_found.status);
    try std.testing.expectEqual(@as(u16, 404), second.not_found.status);
    // Both kegs reached the server for every layout.
    try std.testing.expectEqual(2 * subtrees.len, srv.seen.load(.monotonic));
}

test "fetchRawFile does not trip on offline mode: the host was never dialled" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();
    http.offline = true;
    var tripped = TrippedHosts{};

    try std.testing.expectError(error.OfflineRequired, fetchRawFile(&http, std.process.Environ.empty, .github, "http://127.0.0.1:1", "deadbeef", "pkg", &.{.formula}, &tripped));
    try std.testing.expectEqual(@as(usize, 0), tripped.len);
}

test "fetchRawFile does not trip on Ctrl-C: the user stopped the walk, the host did not" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    const port = listener.socket.address.getPort();
    var srv = DropServer{ .io = io, .listener = &listener };
    const thread = try std.Thread.spawn(.{}, DropServer.serve, .{&srv});

    var inner: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    var http = client_mod.HttpClient.initWith(&inner, io, std.process.Environ.empty, std.testing.allocator);
    defer http.deinit();
    http.retry_backoff_ms = &.{ 1, 1, 1 };
    // The first dial fails; the backoff before the second sees the cancel.
    http.cancel = &struct {
        fn f() bool {
            return true;
        }
    }.f;

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});
    var tripped = TrippedHosts{};

    const r = fetchRawFile(&http, std.process.Environ.empty, .github, raw_base, "deadbeef", "pkg", &.{.formula}, &tripped);
    srv.stop();
    thread.join();
    listener.deinit(io);

    try std.testing.expectError(error.Canceled, r);
    try std.testing.expectEqual(@as(usize, 0), tripped.len);
}

test "TrippedHosts dedups a host recorded by several workers at once" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tripped = TrippedHosts{};
    const io = threaded.io();

    const Worker = struct {
        fn run(t: *TrippedHosts, io_: std.Io) void {
            t.record(io_, "http://127.0.0.1:1/a/tap/raw", .{ .err = error.ConnectionRefused });
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &tripped, io });
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 1), tripped.len);
}

test "TrippedHosts keys on the host so two taps on one instance share the fate" {
    var tripped = TrippedHosts{};
    const io = std.Options.debug_io;
    tripped.record(io, "https://git.example.org/acme/tap/raw", .{ .err = error.ConnectionRefused });

    try std.testing.expectEqual(TrippedHosts.Trip{ .err = error.ConnectionRefused }, tripped.find(io, "https://git.example.org/other/tap/raw"));
    try std.testing.expectEqual(@as(?TrippedHosts.Trip, null), tripped.find(io, "https://git.example.org:8443/acme/tap/raw"));
    try std.testing.expectEqual(@as(?TrippedHosts.Trip, null), tripped.find(io, "https://git.example.net/acme/tap/raw"));
}

test "TrippedHosts full table records nothing more and dedups a repeat host" {
    var tripped = TrippedHosts{};
    const io = std.Options.debug_io;
    tripped.record(io, "http://a", .{ .err = error.ConnectionRefused });
    tripped.record(io, "http://a", .{ .status = 503 });
    try std.testing.expectEqual(@as(usize, 1), tripped.len);
    try std.testing.expectEqual(TrippedHosts.Trip{ .err = error.ConnectionRefused }, tripped.find(io, "http://a"));

    tripped.record(io, "http://b", .{ .status = 503 });
    tripped.record(io, "http://c", .{ .status = 503 });
    tripped.record(io, "http://d", .{ .status = 503 });
    tripped.record(io, "http://e", .{ .status = 503 });
    try std.testing.expectEqual(tripped.entries.len, tripped.len);
    try std.testing.expectEqual(@as(?TrippedHosts.Trip, null), tripped.find(io, "http://e"));
}

test "TrippedHosts skips a host longer than its buffer rather than truncating it" {
    var tripped = TrippedHosts{};
    const io = std.Options.debug_io;
    const long = "http://" ++ (&@as([(TrippedHosts.max_host + 1)]u8, @splat('h'))) ++ "/tap/raw";
    tripped.record(io, long, .{ .status = 503 });
    try std.testing.expectEqual(@as(usize, 0), tripped.len);
    try std.testing.expectEqual(@as(?TrippedHosts.Trip, null), tripped.find(io, long));
}

test "kegRbSubtrees keeps a Casks/ keg on Casks/ and reads Casks/ last for a formula keg" {
    try std.testing.expectEqualSlices(forge.RawKind, &.{.cask}, kegRbSubtrees(.cask));
    try std.testing.expectEqualSlices(forge.RawKind, &.{ .formula, .formula_lower, .formula_root, .cask }, kegRbSubtrees(.formula));
    // A row from before the column existed keeps the formula-first order.
    try std.testing.expectEqualSlices(forge.RawKind, keg_rb_subtrees, kegRbSubtrees(.unknown));
}

test "KegRbSide.fromSubtree folds every recorded subtree to its side" {
    try std.testing.expectEqual(KegRbSide.unknown, KegRbSide.fromSubtree(null));
    try std.testing.expectEqual(KegRbSide.unknown, KegRbSide.fromSubtree(""));
    try std.testing.expectEqual(KegRbSide.unknown, KegRbSide.fromSubtree("from-a-newer-malt"));
    try std.testing.expectEqual(KegRbSide.cask, KegRbSide.fromSubtree("cask"));
    for ([_][]const u8{ "formula", "formula_lower", "formula_root" }) |s| {
        try std.testing.expectEqual(KegRbSide.formula, KegRbSide.fromSubtree(s));
    }
}

test "resolveHeadCommit refuses in offline mode before dialling the forge" {
    // Port 1 would fail as NetworkError; OfflineRequired proves no dial happened.
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    try std.testing.expectError(
        TapError.OfflineRequired,
        resolveHeadCommit(threaded.io(), std.process.Environ.empty, std.testing.allocator, true, .github, "http://127.0.0.1:1/commits/HEAD", null),
    );
}

test "describeResolveError names offline mode, not the network, for every forge" {
    var buf: [512]u8 = undefined;
    inline for (.{ forge.Forge.github, .gitlab, .gitea, .gogs }) |f| {
        const msg = describeResolveError(&buf, TapError.OfflineRequired, f, "git.example.com");
        try std.testing.expect(std.mem.find(u8, msg, "offline mode") != null);
    }
}

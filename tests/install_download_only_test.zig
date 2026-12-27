//! malt — `mt install --download-only` integration tests.
//!
//! Pins the new exit point in the install pipeline:
//!   - bottle bytes land in `<prefix>/store/<sha>/...`
//!   - Cellar and the `kegs` table stay untouched
//!   - `--ndjson` emits `download_started` / `download_complete` events
//!   - argv refuses the ambiguous `--only-dependencies` combo
//!   - human stdout prints the resolved bottle paths
//!
//! Bottle bytes are seeded into the store before `install.execute` runs
//! so the test stays offline — the warm-store branch inside
//! `installKegFromBottle` is the production code-path the download-only
//! exit point reuses for the "already cached" case.

const std = @import("std");
const malt = @import("malt");
const test_io = @import("test_io");
const testing = std.testing;
const install = malt.install;
const install_record = malt.install_record;

const c = test_io.c;

fn setupPrefix(suffix: []const u8) ![:0]u8 {
    const base = try test_io.uniqueTempPath(testing.allocator, "install_dlonly", suffix);
    defer testing.allocator.free(base);
    const path = try testing.allocator.dupeSentinel(u8, base, 0);
    test_io.deleteTreeAbsolute(std.Options.debug_io, path) catch {};
    try test_io.cwd().createDirPath(std.Options.debug_io, path);
    inline for (.{ "store", "Cellar", "cache", "db" }) |sub| {
        const dir = try testing.allocator.print("{s}/{s}", .{ path, sub });
        defer testing.allocator.free(dir);
        try test_io.cwd().createDirPath(std.Options.debug_io, dir);
    }
    _ = c.setenv("MALT_PREFIX", path.ptr, 1);
    return path;
}

fn seedFormulaCache(prefix: []const u8, name: []const u8, json: []const u8) !void {
    const cache_api = try testing.allocator.print("{s}/cache/api", .{prefix});
    defer testing.allocator.free(cache_api);
    try test_io.cwd().createDirPath(std.Options.debug_io, cache_api);
    const path = try testing.allocator.print("{s}/formula_{s}.json", .{ cache_api, name });
    defer testing.allocator.free(path);
    const f = try test_io.cwd().createFile(std.Options.debug_io, path, .{});
    defer f.close(std.Options.debug_io);
    try f.writeStreamingAll(std.Options.debug_io, json);
}

// Seed `<prefix>/store/<sha>/...` so `installKegFromBottle` takes the warm
// path and never reaches the network. The same layout an offline-cached
// run would produce.
fn seedStoreBottle(prefix: []const u8, sha: []const u8, name: []const u8, version: []const u8) !void {
    const inner = try testing.allocator.print(
        "{s}/store/{s}/{s}/{s}",
        .{ prefix, sha, name, version },
    );
    defer testing.allocator.free(inner);
    try test_io.cwd().createDirPath(std.Options.debug_io, inner);
    const readme = try testing.allocator.print("{s}/README", .{inner});
    defer testing.allocator.free(readme);
    const f = try test_io.cwd().createFile(std.Options.debug_io, readme, .{});
    defer f.close(std.Options.debug_io);
    try f.writeStreamingAll(std.Options.debug_io, "download-only fixture\n");
}

fn warmFormulaJson(allocator: std.mem.Allocator, name: []const u8, sha: []const u8) ![]const u8 {
    // `"all"` platform key wins on every host arch — keeps these tests
    // arch-independent and avoids encoding the macOS codename list twice.
    return allocator.print(
        \\{{
        \\  "name": "{s}",
        \\  "full_name": "{s}",
        \\  "tap": "homebrew/core",
        \\  "desc": "",
        \\  "homepage": "",
        \\  "versions": {{"stable": "1.0"}},
        \\  "revision": 0,
        \\  "dependencies": [],
        \\  "keg_only": false,
        \\  "post_install_defined": false,
        \\  "oldnames": [],
        \\  "bottle": {{"stable": {{"files": {{"all": {{"cellar": ":any", "url": "https://ghcr.io/v2/homebrew/core/{s}/blobs/sha256:{s}", "sha256": "{s}"}}}}}}}}
        \\}}
    ,
        .{ name, name, name, sha, sha },
    );
}

fn kegRowCount(prefix: []const u8) !i64 {
    const db_path = try testing.allocator.printSentinel(
        "{s}/db/malt.db",
        .{prefix},
        0,
    );
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    var stmt = try db.prepare("SELECT COUNT(*) FROM kegs;");
    defer stmt.finalize();
    _ = try stmt.step();
    return stmt.columnInt(0);
}

fn pathExists(path: []const u8) bool {
    test_io.accessAbsolute(std.Options.debug_io, path, .{}) catch return false;
    return true;
}

// Real `Threaded` io to spawn `tar` — `std.Options.debug_io`'s failing
// allocator can't back a child spawn. Used to mint a source-tree fixture.
fn runTar(argv: []const []const u8) !void {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{ .environ = malt.app_ctx.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore });
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) return error.TarFailed,
        else => return error.TarFailed,
    }
}

/// Seed `<prefix>/cache/Tap/<sha>.bin` with `body` so `materializeRubyFormula`
/// takes the warm-cache branch and never touches the network.
fn seedRawBinaryCache(prefix: []const u8, sha: []const u8, body: []const u8) ![]const u8 {
    var parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent = try std.mem.print(&parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, parent);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try malt.tap_cache.cachePath(&path_buf, parent, sha, ".bin");
    const f = try test_io.cwd().createFile(std.Options.debug_io, path, .{});
    defer f.close(std.Options.debug_io);
    try f.writeStreamingAll(std.Options.debug_io, body);
    return testing.allocator.dupe(u8, path);
}

/// Minimal body that passes the Mach-O magic sniff. The install path only
/// reads the magic, so a header-shaped stub stands in for a release asset.
const macho_stub = blk: {
    var bytes: [64]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], std.macho.MH_MAGIC_64, .little);
    bytes[8] = 0xAB; // tail marker: proves the copy is byte-for-byte
    break :blk bytes;
};

test "execute refuses --download-only combined with --only-dependencies" {
    // The two flags are semantically ambiguous: one says "don't touch the
    // requested package", the other says "don't materialise anything".
    // Document the refusal up front rather than silently picking a winner.
    // The check must run before any infra setup so the test does not need
    // to seed a cache or stub the network.
    const prefix = try setupPrefix("ambig");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try testing.expectError(
        error.Aborted,
        install.execute(
            &ctx,
            arena.allocator(),
            &.{ "--download-only", "--only-dependencies", "alpha" },
        ),
    );
}

test "--download-only --ndjson emits download_started + download_complete around the fetch" {
    // Pin the event shape new consumers (CI pipelines, Docker layer
    // builders) get from the warm-cache path. The events must bracket
    // every per-job fetch — no fan-out, no dropped events, and
    // download_complete carries "ok" for the warm-store skip.
    const prefix = try setupPrefix("nd");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("cd".*)));
    try seedStoreBottle(prefix, sha, "ndpkg", "1.0");
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const json = try warmFormulaJson(arena_json.allocator(), "ndpkg", sha);
    try seedFormulaCache(prefix, "ndpkg", json);

    const prior = malt.output.isNdjson();
    malt.output.setNdjson(true);
    defer malt.output.setNdjson(prior);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStdoutCapture(testing.allocator, &captured);
    defer malt.output.endStdoutCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try install.execute(&ctx, arena.allocator(), &.{ "--download-only", "--quiet", "ndpkg" });

    // Exactly one started + one complete for the single requested package.
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, captured.items, "\"event\":\"download_started\",\"name\":\"ndpkg\""),
    );
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, captured.items, "\"event\":\"download_complete\",\"name\":\"ndpkg\",\"status\":\"ok\""),
    );
}

test "--download-only prints the resolved bottle path under the prefix store" {
    // The visible signal a user gets when warming a cache: the absolute
    // `<prefix>/store/<sha>` path of each downloaded bottle. Without this
    // line the command would look like a silent no-op against the user's
    // expectation of "fetched X to disk".
    const prefix = try setupPrefix("paths");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("ef".*)));
    try seedStoreBottle(prefix, sha, "pathpkg", "1.0");
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const json = try warmFormulaJson(arena_json.allocator(), "pathpkg", sha);
    try seedFormulaCache(prefix, "pathpkg", json);

    // Quiet is process-global and other tests leave it set; reset so the
    // success line reaches our capture.
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try install.execute(&ctx, arena.allocator(), &.{ "--download-only", "pathpkg" });

    const expected = try testing.allocator.print(
        "pathpkg 1.0 downloaded to {s}/store/{s}",
        .{ prefix, sha },
    );
    defer testing.allocator.free(expected);
    try testing.expect(std.mem.find(u8, captured.items, expected) != null);
}

test "--download-only --dry-run prints the plan and never touches the store" {
    // dry-run takes precedence — the plan header still fires, no
    // download_started/complete events are emitted, and the bottle path
    // line is not printed. Locks in the precedence so a future refactor
    // can't accidentally make --download-only swallow --dry-run.
    const prefix = try setupPrefix("dr");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("aa".*)));
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const json = try warmFormulaJson(arena_json.allocator(), "dr", sha);
    try seedFormulaCache(prefix, "dr", json);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try install.execute(&ctx, arena.allocator(), &.{ "--download-only", "--dry-run", "dr" });

    try testing.expect(std.mem.find(u8, captured.items, "would install") != null);
    try testing.expect(std.mem.find(u8, captured.items, "downloaded to") == null);

    // Nothing seeded the store, and dry-run skipped the fetch, so the
    // SHA directory must still be absent.
    const store_dir = try testing.allocator.print("{s}/store/{s}", .{ prefix, sha });
    defer testing.allocator.free(store_dir);
    try testing.expect(!pathExists(store_dir));
}

test "--download-only with multiple packages prints one resolved path per package" {
    // Two leaf formulas exercise the loop in the download-only short-circuit
    // and pin the per-package emit order: success lines must appear for
    // every requested name, not just the first.
    const prefix = try setupPrefix("multi");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha_a = std.mem.asBytes(&@as([32][2]u8, @splat("11".*)));
    const sha_b = std.mem.asBytes(&@as([32][2]u8, @splat("22".*)));
    try seedStoreBottle(prefix, sha_a, "alpha", "1.0");
    try seedStoreBottle(prefix, sha_b, "beta", "1.0");
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const a_json = try warmFormulaJson(arena_json.allocator(), "alpha", sha_a);
    const b_json = try warmFormulaJson(arena_json.allocator(), "beta", sha_b);
    try seedFormulaCache(prefix, "alpha", a_json);
    try seedFormulaCache(prefix, "beta", b_json);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try install.execute(&ctx, arena.allocator(), &.{ "--download-only", "alpha", "beta" });

    const want_a = try testing.allocator.print("alpha 1.0 downloaded to {s}/store/{s}", .{ prefix, sha_a });
    defer testing.allocator.free(want_a);
    const want_b = try testing.allocator.print("beta 1.0 downloaded to {s}/store/{s}", .{ prefix, sha_b });
    defer testing.allocator.free(want_b);
    try testing.expect(std.mem.find(u8, captured.items, want_a) != null);
    try testing.expect(std.mem.find(u8, captured.items, want_b) != null);
}

test "--download-only with one cached + one 404 package exits PartialFailure" {
    // Mixed --download-only: alpha is cache-warm + store-seeded so the
    // pool short-circuits to success; zzbad is .404 so the dispatch loop
    // counts the miss. Pre-fix the download-only early return ignored
    // `failed_count` and exited 0 with a printed "Cask 'zzbad' not found"
    // — the very antipattern T-049 was supposed to close.
    const prefix = try setupPrefix("dlmix");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha_a = std.mem.asBytes(&@as([32][2]u8, @splat("33".*)));
    try seedStoreBottle(prefix, sha_a, "alpha", "1.0");
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const a_json = try warmFormulaJson(arena_json.allocator(), "alpha", sha_a);
    try seedFormulaCache(prefix, "alpha", a_json);

    const cache_api = try testing.allocator.print("{s}/cache/api", .{prefix});
    defer testing.allocator.free(cache_api);
    inline for (.{ "formula_zzbad.404", "cask_zzbad.404" }) |name| {
        const p = try testing.allocator.print("{s}/{s}", .{ cache_api, name });
        defer testing.allocator.free(p);
        const f = try test_io.createFileAbsolute(std.Options.debug_io, p, .{ .truncate = true });
        f.close(std.Options.debug_io);
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try testing.expectError(
        install_record.InstallError.PartialFailure,
        install.execute(&ctx, arena.allocator(), &.{ "--download-only", "--quiet", "alpha", "zzbad" }),
    );
}

test "--download-only --cask is plumbed into the cask path and threads the flag" {
    // The argv parser must accept `--download-only` alongside `--cask`,
    // and the per-package dispatcher must route the request through
    // `installCask` (which honours the flag). Anchor via the cached-API
    // already-installed branch: a seeded `casks` row would normally
    // trigger the "already installed" short-circuit on the regular path,
    // but `--download-only` deliberately bypasses that gate so warmed
    // caches can be refreshed ahead of an upgrade. We assert the bypass
    // by capturing that no "already installed" line is printed even
    // though the row exists — and the run still terminates with a
    // cask-fetch error: a cached 404 marker answers the lookup, so the
    // test sends no request and a network fault cannot change the message.
    const base = try test_io.uniqueTempPath(testing.allocator, "install_dlonly", "cask_bypass");
    defer testing.allocator.free(base);
    const prefix_z = try testing.allocator.dupeSentinel(u8, base, 0);
    defer testing.allocator.free(prefix_z);
    test_io.deleteTreeAbsolute(std.Options.debug_io, prefix_z) catch {};
    try test_io.cwd().createDirPath(std.Options.debug_io, prefix_z);
    _ = c.setenv("MALT_PREFIX", prefix_z.ptr, 1);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix_z) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    // Seed a `casks` row for the same token so the normal `isInstalled`
    // gate would short-circuit. `--download-only` must skip the gate.
    const db_dir = try testing.allocator.print("{s}/db", .{prefix_z});
    defer testing.allocator.free(db_dir);
    try test_io.cwd().createDirPath(std.Options.debug_io, db_dir);
    const db_path = try testing.allocator.printSentinel("{s}/malt.db", .{db_dir}, 0);
    defer testing.allocator.free(db_path);
    {
        var db = try malt.sqlite.Database.open(db_path);
        defer db.close();
        try malt.schema.initSchema(&db);
        var stmt = try db.prepare(
            \\INSERT INTO casks (token, name, version, url, sha256, app_path)
            \\VALUES (?, ?, ?, ?, ?, ?);
        );
        defer stmt.finalize();
        try stmt.bindText(1, "ghost-cask");
        try stmt.bindText(2, "ghost-cask");
        try stmt.bindText(3, "1.0");
        try stmt.bindText(4, "https://example.test/ghost.dmg");
        try stmt.bindText(5, &@as([64]u8, @splat('0')));
        try stmt.bindText(6, "/Applications/Ghost.app");
        _ = try stmt.step();
    }
    {
        const cache_api = try testing.allocator.print("{s}/cache/api", .{prefix_z});
        defer testing.allocator.free(cache_api);
        try test_io.cwd().createDirPath(std.Options.debug_io, cache_api);
        const marker = try testing.allocator.print("{s}/cask_ghost-cask.404", .{cache_api});
        defer testing.allocator.free(marker);
        const f = try test_io.createFileAbsolute(std.Options.debug_io, marker, .{ .truncate = true });
        f.close(std.Options.debug_io);
    }

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    // `--cask` + an unresolvable token → `fetchCask` errors. The
    // important assertion is that we DIDN'T short-circuit on the seeded
    // already-installed row — i.e., `--download-only` rerouted the flow
    // through the download path. The cask-dispatch failure now counts
    // into `failed_count`, so the single-package run exits with
    // PartialFailure.
    try testing.expectError(
        install_record.InstallError.PartialFailure,
        install.execute(&ctx, arena.allocator(), &.{ "--download-only", "--cask", "ghost-cask" }),
    );

    try testing.expect(std.mem.find(u8, captured.items, "ghost-cask is already installed") == null);
    try testing.expect(std.mem.find(u8, captured.items, "Cask 'ghost-cask' not found") != null);
}

test "--download-only on tap formula with warm tap cache prints path + skips Cellar" {
    // Pin the new tap exit point: when `<prefix>/cache/Tap/<sha>.<ext>`
    // already holds the archive, `materializeRubyFormula` must short-
    // circuit before the HTTP fetch, print the resolved cache path, and
    // leave the Cellar + kegs untouched. The URL is deliberately a
    // non-resolvable host so a regression that drops the cache-hit
    // branch would surface as a network failure instead of a silent
    // pass.
    const prefix = try setupPrefix("tap_warm");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("ee".*)));

    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);

    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".tar.gz");
    {
        const f = try test_io.cwd().createFile(std.Options.debug_io, cache_path, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "warm-tap-archive-fixture\n");
    }

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel(
        "{s}/db/malt.db",
        .{prefix},
        0,
    );
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "tappkg",
        .full_name = "user/repo/tappkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-tap-test.invalid/tappkg-1.0.tar.gz",
        .sha256 = sha,
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        true, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    const want = try testing.allocator.print(
        "tappkg 1.0 downloaded to {s}",
        .{cache_path},
    );
    defer testing.allocator.free(want);
    try testing.expect(std.mem.find(u8, captured.items, want) != null);

    const cellar = try testing.allocator.print("{s}/Cellar/tappkg", .{prefix});
    defer testing.allocator.free(cellar);
    try testing.expect(!pathExists(cellar));

    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "--download-only --force on tap formula with warm cache is a no-op refresh" {
    // `--force` semantics for a regular install pre-wipe the Cellar
    // dir; for `--download-only` there's no Cellar to wipe, and the
    // cache filename is the SHA so a "force" cannot mean refetch the
    // same bytes. Pin that the combination prints the cache path,
    // leaves the cache file intact, and never touches Cellar or kegs.
    const prefix = try setupPrefix("tap_force");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("22".*)));

    var cache_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_dir = try std.mem.print(&cache_dir_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_dir);

    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_dir, sha, ".tar.gz");
    {
        const f = try test_io.cwd().createFile(std.Options.debug_io, cache_path, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "force-tap-fixture\n");
    }

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel(
        "{s}/db/malt.db",
        .{prefix},
        0,
    );
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "forcetap",
        .full_name = "user/repo/forcetap",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-tap-test.invalid/forcetap-1.0.tar.gz",
        .sha256 = sha,
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        true, // force
        true, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    // Cache file untouched.
    try test_io.accessAbsolute(std.Options.debug_io, cache_path, .{});

    // Cellar untouched.
    const cellar = try testing.allocator.print("{s}/Cellar/forcetap", .{prefix});
    defer testing.allocator.free(cellar);
    try testing.expect(!pathExists(cellar));

    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "--download-only --ndjson on tap formula emits download_started + complete around fetch" {
    // Pin the ndjson event vocabulary for the tap path so CI pipelines
    // can rely on the same `download_started` / `download_complete`
    // bracket they see on the bottle + cask paths. Warm-cache fixture
    // keeps the test offline; the events fire either way.
    const prefix = try setupPrefix("tap_nd");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("11".*)));

    var cache_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_dir = try std.mem.print(&cache_dir_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_dir);

    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_dir, sha, ".tar.gz");
    {
        const f = try test_io.cwd().createFile(std.Options.debug_io, cache_path, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "ndjson-tap-fixture\n");
    }

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel(
        "{s}/db/malt.db",
        .{prefix},
        0,
    );
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const prior_nd = malt.output.isNdjson();
    malt.output.setNdjson(true);
    defer malt.output.setNdjson(prior_nd);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStdoutCapture(testing.allocator, &captured);
    defer malt.output.endStdoutCapture();

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "ndtap",
        .full_name = "user/repo/ndtap",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-tap-test.invalid/ndtap-1.0.tar.gz",
        .sha256 = sha,
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        true, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, captured.items, "\"event\":\"download_started\",\"name\":\"ndtap\""),
    );
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, captured.items, "\"event\":\"download_complete\",\"name\":\"ndtap\",\"status\":\"ok\""),
    );
}

test "--download-only populates the store and skips Cellar + kegs" {
    // Pre-seed the store so the warm-path branch inside the install pool
    // skips the network entirely. The new exit point must short-circuit
    // before `materializeWithCellar`, leaving Cellar empty and the kegs
    // table at zero rows — that is the property a follow-up real install
    // can rely on when consuming the warmed bytes.
    const prefix = try setupPrefix("warm");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("ab".*))); // 64-char hex placeholder
    try seedStoreBottle(prefix, sha, "warmpkg", "1.0");
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const json = try warmFormulaJson(arena_json.allocator(), "warmpkg", sha);
    try seedFormulaCache(prefix, "warmpkg", json);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try install.execute(&ctx, arena.allocator(), &.{ "--download-only", "--quiet", "warmpkg" });

    const cellar = try testing.allocator.print("{s}/Cellar/warmpkg/1.0", .{prefix});
    defer testing.allocator.free(cellar);
    try testing.expect(!pathExists(cellar));

    const store_dir = try testing.allocator.print("{s}/store/{s}", .{ prefix, sha });
    defer testing.allocator.free(store_dir);
    try testing.expect(pathExists(store_dir));

    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "materializeRubyFormula refuses a source archive that yields no linkable artifact, unwinding the keg" {
    // A source-built formula ships a tree with no prebuilt binary: after
    // extraction the promote walk lifts nothing and bin/ stays empty.
    // materialise must refuse with BuildFromSourceUnsupported and unwind —
    // no keg row, no leftover Cellar/<name>/<version>. Pre-fix this linked
    // an empty bin/, recorded the keg, and printed `installed`.
    //
    // The detection is on the extracted result, not a textual `def install`
    // check: a prebuilt formula carries `def install` too, so the warm-tap
    // sibling test above (which lands a binary) proves the happy path still
    // records — together they pin "refuse only when no binary was produced".
    const prefix = try setupPrefix("srcbackstop");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("cd".*)));

    // Build a real source-tree tarball (a file NOT named after the
    // formula) and seed it at the sha-keyed cache path so materialise
    // takes the warm-cache branch and never hits the network.
    const work = try testing.allocator.print("{s}/srcwork", .{prefix});
    defer testing.allocator.free(work);
    {
        const payload_dir = try testing.allocator.print("{s}/payload", .{work});
        defer testing.allocator.free(payload_dir);
        try test_io.cwd().createDirPath(std.Options.debug_io, payload_dir);
    }
    {
        const readme = try testing.allocator.print("{s}/payload/readme.txt", .{work});
        defer testing.allocator.free(readme);
        const f = try test_io.cwd().createFile(std.Options.debug_io, readme, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "source, no binary\n");
    }

    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".tar.gz");
    try runTar(&.{ "tar", "czf", cache_path, "-C", work, "payload" });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel(
        "{s}/db/malt.db",
        .{prefix},
        0,
    );
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "srcpkg",
        .full_name = "user/repo/srcpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-srcbuild-test.invalid/srcpkg-1.0.tar.gz",
        .sha256 = sha,
    };

    try testing.expectError(install_record.InstallError.BuildFromSourceUnsupported, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    ));

    // Keg unwound: the version dir is gone and no keg row was written.
    const keg_ver = try testing.allocator.print("{s}/Cellar/srcpkg/1.0", .{prefix});
    defer testing.allocator.free(keg_ver);
    try testing.expect(!pathExists(keg_ver));
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

/// Run a tap formula with the given dependencies. `file` is the only payload. A file with the formula name is a prebuilt. Any other name
/// makes it a source tree.
/// Offline, so the dependency lookup never dials.
fn materializeWithDeps(prefix: []const u8, sha: []const u8, file: []const u8, deps: []const []const u8, mode: Mode) !void {
    return materializeNamed("deppkg", prefix, sha, file, deps, mode, malt.install_sink.terminal);
}

const Mode = enum { install, force, download_only };

/// Fails one rename out of the aside copy into the Cellar.
var unpark_fault: enum { off, armed, fired } = .off;
var inner_rename: *const fn (?*anyopaque, std.Io.Dir, []const u8, std.Io.Dir, []const u8) std.Io.Dir.RenameError!void = undefined;

fn faultyRename(userdata: ?*anyopaque, old_dir: std.Io.Dir, old: []const u8, new_dir: std.Io.Dir, new: []const u8) std.Io.Dir.RenameError!void {
    const unpark = std.mem.find(u8, old, "/keg-aside.") != null and std.mem.find(u8, new, "/Cellar/") != null;
    if (unpark_fault == .armed and unpark) {
        unpark_fault = .fired;
        return error.AccessDenied;
    }
    return inner_rename(userdata, old_dir, old, new_dir, new);
}

fn materializeNamed(name: []const u8, prefix: []const u8, sha: []const u8, file: []const u8, deps: []const []const u8, mode: Mode, sink: malt.install_sink.OutputSink) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const work = try allocator.print("{s}/work-{s}", .{ prefix, sha[0..2] });
    try test_io.cwd().createDirPath(std.Options.debug_io, try allocator.print("{s}/payload", .{work}));
    {
        const f = try test_io.cwd().createFile(std.Options.debug_io, try allocator.print("{s}/payload/{s}", .{ work, file }), .{});
        defer f.close(std.Options.debug_io);
        // The payload differs for each sha, so a test can tell two kegs apart.
        try f.writeStreamingAll(std.Options.debug_io, try allocator.print("#!{s}\n", .{sha[0..2]}));
    }
    const cache_dir = try allocator.print("{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_dir);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_dir, sha, ".tar.gz");
    try runTar(&.{ "tar", "czf", cache_path, "-C", work, "payload" });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var vtable = threaded.io().vtable.*;
    inner_rename = vtable.dirRename;
    vtable.dirRename = faultyRename;
    const io: std.Io = .{ .userdata = threaded.io().userdata, .vtable = &vtable };
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = .empty, .offline = true };
    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    var db = try malt.sqlite.Database.open(try allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0));
    defer db.close();
    try malt.schema.initSchema(&db);
    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    try malt.install_local.materializeRubyFormula(&ctx, allocator, .{
        .name = name,
        .full_name = try allocator.print("user/repo/{s}", .{name}),
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-deporder-test.invalid/deppkg-1.0.tar.gz",
        .sha256 = sha,
        .dependencies = deps,
    }, &http, &db, &linker, prefix, cache_dir, false, mode == .force, mode == .download_only, null, sink);
}

const missing_dep: []const []const u8 = &.{"malt-no-such-dep"};

test "a source archive is refused before its dependencies are looked up" {
    const prefix = try setupPrefix("srcdep");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e1".*)));
    try testing.expectError(
        install_record.InstallError.BuildFromSourceUnsupported,
        materializeWithDeps(prefix, sha, "readme.txt", missing_dep, .install),
    );
    const keg_dir = try testing.allocator.print("{s}/Cellar/deppkg", .{prefix});
    defer testing.allocator.free(keg_dir);
    try testing.expect(!pathExists(keg_dir));
}

test "a failed dependency takes back the extracted keg" {
    const prefix = try setupPrefix("depfail");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e2".*)));
    try testing.expectError(
        install_record.InstallError.DependencyFailed,
        materializeWithDeps(prefix, sha, "deppkg", missing_dep, .install),
    );
    const keg_dir = try testing.allocator.print("{s}/Cellar/deppkg", .{prefix});
    defer testing.allocator.free(keg_dir);
    try testing.expect(!pathExists(keg_dir));
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "--force with a failed dependency keeps the prior keg, link and row" {
    const prefix = try setupPrefix("depforce");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const first = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, first, "deppkg", &.{}, .install);

    const second = std.mem.asBytes(&@as([32][2]u8, @splat("e4".*)));
    try testing.expectError(
        install_record.InstallError.DependencyFailed,
        materializeWithDeps(prefix, second, "deppkg", missing_dep, .force),
    );

    // Reading through the link proves both it and the keg it names survived.
    const linked = try testing.allocator.print("{s}/bin/deppkg", .{prefix});
    defer testing.allocator.free(linked);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("#!e3\n", try test_io.cwd().readFile(std.Options.debug_io, linked, &buf));
    try testing.expectEqual(@as(i64, 1), try kegRowCount(prefix));
    // Empty, so the staged tree went too.
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_dir);
    try std.Io.Dir.deleteDirAbsolute(std.Options.debug_io, tmp_dir);
}

test "--download-only does not install the declared dependencies" {
    const prefix = try setupPrefix("dlonlydep");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e5".*)));
    try materializeWithDeps(prefix, sha, "deppkg", missing_dep, .download_only);
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

/// Sets every directory under `path` (and `path`) to 0755. A walk, not a list
/// of known paths: a missed read-only directory would leak under /tmp.
fn makeTreeWritable(path: []const u8) void {
    var dir = test_io.openDirAbsolute(std.Options.debug_io, path, .{}) catch return;
    const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    handle.setPermissions(std.Options.debug_io, std.Io.File.Permissions.fromMode(0o755)) catch {};
    dir.close(std.Options.debug_io);

    var it_dir = test_io.openDirAbsolute(std.Options.debug_io, path, .{ .iterate = true }) catch return;
    defer it_dir.close(std.Options.debug_io);
    var it = it_dir.iterate();
    while (it.next(std.Options.debug_io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const child = std.mem.print(&buf, "{s}/{s}", .{ path, entry.name }) catch continue;
        makeTreeWritable(child);
    }
}

test "materializeRubyFormula refuses an archive whose shipped marker it cannot remove, naming the marker" {
    // A read-only `.malt-unrelocated/` with a child inside the wrapper cannot
    // be deleted. Moving it to the keg root would let the archive set malt's
    // verdict, so the install stops. The "builds from source" text would blame
    // the wrong thing here.
    if (std.c.geteuid() == 0) return error.SkipZigTest; // root ignores the mode
    const prefix = try setupPrefix("stuckmarker");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    // Runs before the delete above: a 0555 tree cannot be removed.
    defer makeTreeWritable(prefix);

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)));
    const work = try testing.allocator.print("{s}/stuckwork", .{prefix});
    defer testing.allocator.free(work);
    const wrapper = try testing.allocator.print("{s}/tool-1.0", .{work});
    defer testing.allocator.free(wrapper);
    {
        const bin = try testing.allocator.print("{s}/bin", .{wrapper});
        defer testing.allocator.free(bin);
        try test_io.cwd().createDirPath(std.Options.debug_io, bin);
        const marker = try testing.allocator.print("{s}/.malt-unrelocated", .{wrapper});
        defer testing.allocator.free(marker);
        try test_io.cwd().createDirPath(std.Options.debug_io, marker);
        const files = [_][]const u8{ "bin/tool", ".malt-unrelocated/child" };
        for (files) |rel| {
            const path = try testing.allocator.print("{s}/{s}", .{ wrapper, rel });
            defer testing.allocator.free(path);
            const f = try test_io.cwd().createFile(std.Options.debug_io, path, .{});
            defer f.close(std.Options.debug_io);
            try f.writeStreamingAll(std.Options.debug_io, "x\n");
        }
        var marker_dir = try test_io.openDirAbsolute(std.Options.debug_io, marker, .{});
        defer marker_dir.close(std.Options.debug_io);
        const marker_handle: std.Io.File = .{ .handle = marker_dir.handle, .flags = .{ .nonblocking = false } };
        marker_handle.setPermissions(std.Options.debug_io, std.Io.File.Permissions.fromMode(0o555)) catch return error.SkipZigTest;
    }

    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".zip");
    // `unzip` keeps the archived mode of a directory; the tar extractors do not.
    try runTar(&.{ "tar", "--format", "zip", "-cf", cache_path, "-C", work, "tool-1.0" });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "stuckpkg",
        .full_name = "user/repo/stuckpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-stuck-test.invalid/stuckpkg-1.0.zip",
        .sha256 = sha,
    };

    try testing.expectError(install_record.InstallError.CellarFailed, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    ));

    try testing.expect(std.mem.find(u8, captured.items, ".malt-unrelocated") != null);
    try testing.expect(std.mem.find(u8, captured.items, "builds from source") == null);
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

/// Install a tarball holding one root executable for a formula named `mddog`,
/// with `source` as the formula body.
/// `sha_seed` gives each test its own cache entry. `file` is the executable in
/// the archive, with `extra_file` beside it when set; `binary_name` stands in
/// for a cask's `binary` line.
fn installMddArchive(prefix: []const u8, sha_seed: *const [2]u8, file: []const u8, extra_file: ?[]const u8, source: []const u8, binary_name: ?[]const u8) !void {
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat(sha_seed.*)));

    const work = try testing.allocator.print("{s}/binwork", .{prefix});
    defer testing.allocator.free(work);
    const payload = try testing.allocator.print("{s}/payload", .{work});
    defer testing.allocator.free(payload);
    try test_io.cwd().createDirPath(std.Options.debug_io, payload);
    const mdd = try testing.allocator.print("{s}/{s}", .{ payload, file });
    defer testing.allocator.free(mdd);
    {
        const f = try test_io.cwd().createFile(std.Options.debug_io, mdd, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "#!/bin/sh\necho mdd-ok\n");
    }

    if (extra_file) |extra| {
        const extra_path = try testing.allocator.print("{s}/{s}", .{ payload, extra });
        defer testing.allocator.free(extra_path);
        const f = try test_io.cwd().createFile(std.Options.debug_io, extra_path, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "#!/bin/sh\necho extra\n");
    }

    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".tar.gz");
    if (extra_file) |extra| {
        try runTar(&.{ "tar", "czf", cache_path, "-C", payload, file, extra });
    } else {
        try runTar(&.{ "tar", "czf", cache_path, "-C", payload, file });
    }

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);
    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "mddog",
        .full_name = "user/repo/mddog",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-binname-test.invalid/mdd.tar.gz",
        .sha256 = sha,
        .source = source,
        .binary_name = binary_name,
    };
    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.silent,
    );
}

test "materializeRubyFormula promotes the file bin.install names when it is not the formula name" {
    const prefix = try setupPrefix("binnamed");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "a1", "mdd", null, "def install\n  bin.install \"mdd\"\nend\n", null);

    const bin = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mdd", .{prefix});
    defer testing.allocator.free(bin);
    try test_io.accessAbsolute(std.Options.debug_io, bin, .{ .execute = true });
    try testing.expectEqual(@as(i64, 1), try kegRowCount(prefix));
}

test "materializeRubyFormula installs under the bin.install rename" {
    const prefix = try setupPrefix("binrename");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "b2", "mdd", null, "def install\n  bin.install \"mdd\" => \"mddog\"\nend\n", null);

    const bin = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mddog", .{prefix});
    defer testing.allocator.free(bin);
    try test_io.accessAbsolute(std.Options.debug_io, bin, .{ .execute = true });
}

test "materializeRubyFormula refuses an unsafe bin.install rename and records nothing" {
    const prefix = try setupPrefix("binbad");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try testing.expectError(
        install_record.InstallError.FormulaNotFound,
        installMddArchive(prefix, "c3", "mdd", null, "def install\n  bin.install \"mdd\" => \"../evil\"\nend\n", null),
    );
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "materializeRubyFormula still refuses when the bin.install file is absent from the archive" {
    const prefix = try setupPrefix("binmiss");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try testing.expectError(
        install_record.InstallError.BuildFromSourceUnsupported,
        installMddArchive(prefix, "d4", "mdd", null, "def install\n  system \"make\"\n  bin.install \"other\"\nend\n", null),
    );
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "materializeRubyFormula falls back to the formula name when bin.install names another file" {
    // A formula may list a helper first; the archive file named after the
    // formula must still install, as it did before bin.install was read.
    const prefix = try setupPrefix("binfallback");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "e5", "mddog", null, "def install\n  bin.install \"helper\"\n  bin.install \"mddog\"\nend\n", null);

    const bin = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mddog", .{prefix});
    defer testing.allocator.free(bin);
    try test_io.accessAbsolute(std.Options.debug_io, bin, .{ .execute = true });
}

test "materializeRubyFormula keeps the formula-named binary when bin.install names a helper first" {
    // Both files ship. The helper must not hide the binary the formula is
    // named after: it installed before bin.install was read.
    const prefix = try setupPrefix("binboth");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "a7", "helper", "mddog", "def install\n  bin.install \"helper\"\n  bin.install \"mddog\"\nend\n", null);

    for ([_][]const u8{ "helper", "mddog" }) |name| {
        const bin = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/{s}", .{ prefix, name });
        defer testing.allocator.free(bin);
        try test_io.accessAbsolute(std.Options.debug_io, bin, .{ .execute = true });
    }
}

test "materializeRubyFormula does not link the formula-named file once bin.install renames it away" {
    const prefix = try setupPrefix("binaway");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "b8", "mddog", null, "def install\n  bin.install \"mddog\" => \"mdr\"\nend\n", null);

    const renamed = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mdr", .{prefix});
    defer testing.allocator.free(renamed);
    try test_io.accessAbsolute(std.Options.debug_io, renamed, .{ .execute = true });
    const old = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mddog", .{prefix});
    defer testing.allocator.free(old);
    try testing.expectError(error.FileNotFound, test_io.accessAbsolute(std.Options.debug_io, old, .{}));
}

test "materializeRubyFormula installs the formula-named file when the renamed source is absent" {
    // An arm-only source renamed to the formula name, on an archive that
    // ships the formula-named file only.
    const prefix = try setupPrefix("binarm");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "b9", "mddog", null, "def install\n  bin.install \"mddog-arm64\" => \"mddog\"\nend\n", null);

    const bin = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mddog", .{prefix});
    defer testing.allocator.free(bin);
    try test_io.accessAbsolute(std.Options.debug_io, bin, .{ .execute = true });
}

test "materializeRubyFormula prefers the cask binary name over bin.install" {
    const prefix = try setupPrefix("binprefer");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    try installMddArchive(prefix, "f6", "mdd", null, "def install\n  bin.install \"other\" => \"renamed\"\nend\n", "mdd");

    const bin = try testing.allocator.print("{s}/Cellar/mddog/1.0/bin/mdd", .{prefix});
    defer testing.allocator.free(bin);
    try test_io.accessAbsolute(std.Options.debug_io, bin, .{ .execute = true });
}

test "materializeRubyFormula installs a lib-only keg that ships no binary" {
    // A prebuilt formula may ship only libs/headers (no bin/). The refusal
    // gate is "no linkable artifact at all", not "no binary" — so a keg
    // whose archive is keg-shaped (top-level lib/) installs and links,
    // keeping malt usable for non-CLI tap formulas. Distinguishes from the
    // source-tree case above, whose files nest under a wrapper dir and
    // never land at a keg prefix.
    const prefix = try setupPrefix("libonly");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("ef".*)));

    // Keg-shaped archive: a top-level lib/ with one file, no binary.
    const work = try testing.allocator.print("{s}/libwork", .{prefix});
    defer testing.allocator.free(work);
    {
        const lib_dir = try testing.allocator.print("{s}/lib", .{work});
        defer testing.allocator.free(lib_dir);
        try test_io.cwd().createDirPath(std.Options.debug_io, lib_dir);
        const dylib = try testing.allocator.print("{s}/libfoo.dylib", .{lib_dir});
        defer testing.allocator.free(dylib);
        const f = try test_io.cwd().createFile(std.Options.debug_io, dylib, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "prebuilt lib\n");
    }

    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".tar.gz");
    try runTar(&.{ "tar", "czf", cache_path, "-C", work, "lib" });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "libpkg",
        .full_name = "user/repo/libpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-libonly-test.invalid/libpkg-1.0.tar.gz",
        .sha256 = sha,
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    // Recorded and linked: a keg row exists and lib/libfoo.dylib is linked
    // into the prefix.
    try testing.expectEqual(@as(i64, 1), try kegRowCount(prefix));
    const link = try testing.allocator.print("{s}/lib/libfoo.dylib", .{prefix});
    defer testing.allocator.free(link);
    try testing.expect(pathExists(link));
}

test "--download-only reports a Ctrl-C as an interruption" {
    // The download-only branch returns before the shared interrupt check, so
    // without its own poll a cancelled batch never said it was interrupted -
    // it just listed per-formula download failures. The arm value lets
    // resolution finish and flips the flag around the pool; anything in 3..5
    // lands in that window, so 4 tolerates a poll site moving by one.
    const prefix = try setupPrefix("dlint");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("44".*)));
    try seedStoreBottle(prefix, sha, "intpkg", "1.0");
    var arena_json = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_json.deinit();
    const json = try warmFormulaJson(arena_json.allocator(), "intpkg", sha);
    try seedFormulaCache(prefix, "intpkg", json);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    malt.signals.armInterruptAfterForTest(4);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };
    install.execute(&ctx, arena.allocator(), &.{ "--download-only", "intpkg" }) catch {};

    try testing.expect(std.mem.find(u8, captured.items, "Interrupted") != null);
    // Paired half of the same flag: a cancelled job must not also be listed
    // as a download failure.
    try testing.expect(std.mem.find(u8, captured.items, "Download failed for") == null);
}

test "materializeRubyFormula installs a tap formula whose url is an uncompressed binary" {
    // GoReleaser-style taps publish a bare release asset — no archive suffix
    // at all. The suffix gate used to refuse these before fetching a byte, so
    // a whole class of single-file taps was uninstallable. The asset must land
    // at bin/<name> renamed (its own basename never matches) and byte-for-byte
    // (any edit voids the adhoc signature an arm64 binary needs to run).
    const prefix = try setupPrefix("rawbin");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("1a".*)));
    const cache_path = try seedRawBinaryCache(prefix, sha, &macho_stub);
    defer testing.allocator.free(cache_path);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    // `.invalid` host: any regression back to the fetch path surfaces as a
    // network error instead of silently passing.
    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "rawpkg",
        .full_name = "user/repo/rawpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-rawbin-test.invalid/releases/download/v1.0/rawpkg-darwin-arm64",
        .sha256 = sha,
        // A raw asset keeps the formula name, whatever `bin.install` says.
        .source = "bin.install \"rawpkg-darwin-arm64\" => \"other\"",
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    const dest = try testing.allocator.print("{s}/Cellar/rawpkg/1.0/bin/rawpkg", .{prefix});
    defer testing.allocator.free(dest);
    try testing.expect(pathExists(dest));

    const st = try test_io.cwd().statFile(std.Options.debug_io, dest, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), st.permissions.toMode() & 0o777);

    const got = try test_io.cwd().readFileAlloc(std.Options.debug_io, dest, testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, &macho_stub, got);

    // Recorded and linked like any other keg.
    try testing.expectEqual(@as(i64, 1), try kegRowCount(prefix));
    const link = try testing.allocator.print("{s}/bin/rawpkg", .{prefix});
    defer testing.allocator.free(link);
    try testing.expect(pathExists(link));
}

test "materializeRubyFormula honours binary_name when staging an uncompressed binary" {
    // The raw path is what makes `bin.install <asset> => <name>` work: the
    // destination name comes from the DSL, never from the asset's basename.
    const prefix = try setupPrefix("rawbinname");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("2b".*)));
    const cache_path = try seedRawBinaryCache(prefix, sha, &macho_stub);
    defer testing.allocator.free(cache_path);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "rawtoken",
        .full_name = "user/repo/rawtoken",
        .tap_label = "user/repo",
        .version = "2.0",
        .url = "https://malt-rawbin-test.invalid/releases/download/v2.0/rawtoken-linux-amd64",
        .sha256 = sha,
        .binary_name = "rawtool",
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    const dest = try testing.allocator.print("{s}/Cellar/rawtoken/2.0/bin/rawtool", .{prefix});
    defer testing.allocator.free(dest);
    try testing.expect(pathExists(dest));

    const wrong = try testing.allocator.print("{s}/Cellar/rawtoken/2.0/bin/rawtoken", .{prefix});
    defer testing.allocator.free(wrong);
    try testing.expect(!pathExists(wrong));
}

test "materializeRubyFormula refuses a compressed body arriving on the raw-binary path" {
    // The fallback is a sniff, not a blanket accept: an unrecognised suffix
    // hiding a gzip/bzip2/xz body must still be refused, and must not leave a
    // keg behind.
    const prefix = try setupPrefix("rawbinbz");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("3c".*)));
    const cache_path = try seedRawBinaryCache(prefix, sha, "BZh91AY&SY");
    defer testing.allocator.free(cache_path);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "bzpkg",
        .full_name = "user/repo/bzpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-rawbin-test.invalid/releases/download/v1.0/bzpkg-darwin-arm64",
        .sha256 = sha,
    };

    try testing.expectError(install_record.InstallError.DownloadFailed, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    ));

    const keg = try testing.allocator.print("{s}/Cellar/bzpkg", .{prefix});
    defer testing.allocator.free(keg);
    try testing.expect(!pathExists(keg));
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "materializeRubyFormula truncated body on the raw-binary path is refused" {
    // A body shorter than the 4-byte magic must not read out of bounds or
    // fall through to accept.
    const prefix = try setupPrefix("rawbintrunc");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("4d".*)));
    const cache_path = try seedRawBinaryCache(prefix, sha, "\xcf");
    defer testing.allocator.free(cache_path);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "truncpkg",
        .full_name = "user/repo/truncpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-rawbin-test.invalid/releases/download/v1.0/truncpkg-darwin-arm64",
        .sha256 = sha,
    };

    try testing.expectError(install_record.InstallError.DownloadFailed, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    ));
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "materializeRubyFormula records the declared dependencies of a tap formula" {
    // Tap formulas name their deps in the `.rb`, not the API. Without these
    // rows `mt cleanup` reads the libraries this keg links against as
    // orphans and reaps them out from under it.
    const prefix = try setupPrefix("rawbindeps");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("5e".*)));
    const cache_path = try seedRawBinaryCache(prefix, sha, &macho_stub);
    defer testing.allocator.free(cache_path);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    // Pre-seed the deps as installed kegs so the install step is a no-op and
    // the test stays offline; the rows are what this pins.
    for ([_][]const u8{ "flac", "libogg" }) |dep| {
        const dep_cellar = try testing.allocator.print("{s}/Cellar/{s}/1.0", .{ prefix, dep });
        defer testing.allocator.free(dep_cellar);
        try test_io.cwd().createDirPath(std.Options.debug_io, dep_cellar);
        _ = malt.install_record.recordKegFields(&db, .{
            .name = dep,
            .full_name = dep,
            .version = "1.0",
            .revision = 0,
            .tap = "homebrew/core",
            .store_sha256 = std.mem.asBytes(&@as([32][2]u8, @splat("00".*))),
            .cellar_path = dep_cellar,
            .install_reason = "dependency",
            .bin_isolated = false,
            .dependencies = &.{},
        }, .{}) catch return error.SeedFailed;
    }

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "deppkg",
        .full_name = "user/repo/deppkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-rawbin-test.invalid/releases/download/v1.0/deppkg-darwin-arm64",
        .sha256 = sha,
        .dependencies = &.{ "flac", "libogg" },
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    var stmt = try db.prepare(
        \\SELECT COUNT(*) FROM dependencies d
        \\JOIN kegs k ON k.id = d.keg_id
        \\WHERE k.name = 'deppkg' AND d.dep_type = 'runtime';
    );
    defer stmt.finalize();
    _ = try stmt.step();
    try testing.expectEqual(@as(i64, 2), stmt.columnInt(0));
}

test "materializeRubyFormula --dry-run names the dependencies it would pull in" {
    // The plan is only useful if it shows the deps: a tap formula can drag in
    // several core kegs the user never named.
    const prefix = try setupPrefix("rawbindepdry");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "drypkg",
        .full_name = "user/repo/drypkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-rawbin-test.invalid/releases/download/v1.0/drypkg-darwin-arm64",
        .sha256 = std.mem.asBytes(&@as([32][2]u8, @splat("6f".*))),
        .dependencies = &.{"libvorbis"},
    };

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        true, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    try testing.expect(std.mem.find(u8, captured.items, "libvorbis") != null);
    // A plan must stay a plan: nothing recorded.
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "materializeRubyFormula stamps an extracted tap archive as relocated, not exempt" {
    // A tap tarball's binary is linked against its author's prefix exactly
    // like a bare asset is, so the archive path relocates too. The stamp is
    // the observable: `n/a` would exempt the keg from every future relocation
    // fix, which is how a broken keg used to survive reinstall forever.
    const prefix = try setupPrefix("tarreloc");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("7a".*)));

    // Keg-shaped archive: top-level bin/ holding the formula's binary.
    const work = try testing.allocator.print("{s}/tarwork", .{prefix});
    defer testing.allocator.free(work);
    {
        const bin_dir = try testing.allocator.print("{s}/bin", .{work});
        defer testing.allocator.free(bin_dir);
        try test_io.cwd().createDirPath(std.Options.debug_io, bin_dir);
        const tool = try testing.allocator.print("{s}/tarpkg", .{bin_dir});
        defer testing.allocator.free(tool);
        const f = try test_io.cwd().createFile(std.Options.debug_io, tool, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, &macho_stub);
    }

    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".tar.gz");
    try runTar(&.{ "tar", "czf", cache_path, "-C", work, "bin" });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "tarpkg",
        .full_name = "user/repo/tarpkg",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = "https://malt-tarreloc-test.invalid/tarpkg-1.0.tar.gz",
        .sha256 = sha,
    };

    try malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        false, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    );

    const keg = try testing.allocator.print("{s}/Cellar/tarpkg/1.0", .{prefix});
    defer testing.allocator.free(keg);
    const stamp = malt.cellar.readRelocStamp(ctx.io, keg).?;
    try testing.expectEqual(
        malt.cellar.RelocStamp{ .version = malt.relocated_store.RELOC_LOGIC_VERSION },
        stamp,
    );
}

/// Seed `<prefix>/cache/Cask/<token>-<version>.pkg` and return its sha256, so a
/// digest-pinned prefetch takes the warm-cache branch and never hits the network.
fn seedCaskPkgCache(prefix: []const u8, token: []const u8, version: []const u8, body: []const u8) ![64]u8 {
    const dir = try testing.allocator.print("{s}/cache/Cask", .{prefix});
    defer testing.allocator.free(dir);
    try test_io.cwd().createDirPath(std.Options.debug_io, dir);

    const path = try testing.allocator.print("{s}/{s}-{s}.pkg", .{ dir, token, version });
    defer testing.allocator.free(path);
    const f = try test_io.cwd().createFile(std.Options.debug_io, path, .{});
    defer f.close(std.Options.debug_io);
    try f.writeStreamingAll(std.Options.debug_io, body);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = std.mem.print(&hex, "{x}", .{&digest}) catch unreachable;
    return hex;
}

test "a tap PKG cask upgrade refuses before its prefetch fills the slot" {
    // The upgrade route's prefetch pass runs before `installer.uninstall`, so a
    // PKG cask must face the sudo confirmation there. Off a TTY that refusal is
    // unconditional, which is exactly the state `zig build test` runs in — the
    // slot must stay empty so the caller aborts with the old version untouched.
    const prefix = try setupPrefix("pkgconfirm");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    // Warm cache: pre-fix this pass would succeed and fill the slot, so the
    // failure below is the missing confirmation and not a network error.
    const sha = try seedCaskPkgCache(prefix, "pkgcask", "2.0", "pkg fixture\n");

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "pkgcask",
        .full_name = "user/repo/pkgcask",
        .tap_label = "user/repo",
        .version = "2.0",
        .url = "https://malt-pkgcask-test.invalid/releases/download/v2.0/pkgcask.pkg",
        .sha256 = &sha,
    };

    var slot: ?[]const u8 = null;
    defer if (slot) |p| allocator.free(p);

    try testing.expectError(install_record.InstallError.CaskNotFound, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        true, // force
        true, // download_only — the upgrade route's prefetch pass
        &slot,
        malt.install_sink.progress_only,
    ));
    try testing.expect(slot == null);
}

test "a tap ZIP cask upgrade refuses a wildcard version before its prefetch" {
    // The install would refuse `<token>-2.[0].zip` once the upgrade had
    // removed the old version. Offline, a prefetch that reaches the fetch
    // fails as a download instead.
    const prefix = try setupPrefix("zip_wildcard");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true, .allow_unpinned = true };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);

    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "zipcask",
        .full_name = "user/repo/zipcask",
        .tap_label = "user/repo",
        .version = "2.[0]",
        .url = "https://malt-zipcask-test.invalid/releases/zipcask.zip",
        .sha256 = "",
        .checksum_opted_out = true,
        .app_name = "Zip.app",
    };

    var slot: ?[]const u8 = null;
    defer if (slot) |p| allocator.free(p);

    try testing.expectError(install_record.InstallError.CaskNotFound, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        true, // force
        true, // download_only — the upgrade route's prefetch pass
        &slot,
        malt.install_sink.progress_only,
    ));
    try testing.expect(slot == null);
}

test "--download-only on a tap app cask refuses a bin entry the cask cannot take over" {
    // The upgrade's prefetch pass runs this before it removes the installed
    // version, so a link conflict must surface here, while that version is
    // still whole, and before any bytes are fetched.
    const prefix = try setupPrefix("tap_cask_conflict");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    // A formula owns the name the cask's `binary` would take.
    const formula_bin = try testing.allocator.print("{s}/Cellar/zed/1.0/bin/zed", .{prefix});
    defer testing.allocator.free(formula_bin);
    try test_io.cwd().createDirPath(std.Options.debug_io, test_io.path.dirname(formula_bin).?);
    {
        const f = try test_io.cwd().createFile(std.Options.debug_io, formula_bin, .{});
        f.close(std.Options.debug_io);
    }
    const link = try testing.allocator.print("{s}/bin/zed", .{prefix});
    defer testing.allocator.free(link);
    try test_io.cwd().createDirPath(std.Options.debug_io, test_io.path.dirname(link).?);
    try std.Io.Dir.symLinkAbsolute(std.Options.debug_io, formula_bin, link, .{});

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);
    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    // A host that never resolves: reaching the fetch would fail differently.
    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "zed",
        .full_name = "zed-industries/zed/zed",
        .tap_label = "zed-industries/zed",
        .version = "0.1.0",
        .url = "https://malt-tap-test.invalid/Zed.zip",
        .sha256 = std.mem.asBytes(&@as([32][2]u8, @splat("ee".*))),
        .app_name = "Zed.app",
        .binary_name = "$APPDIR/Zed.app/Contents/MacOS/cli",
        .binary_target = "zed",
    };
    try testing.expectError(error.LinkFailed, malt.install_local.materializeRubyFormula(
        &ctx,
        allocator,
        resolved,
        &http,
        &db,
        &linker,
        prefix,
        try allocator.print("{s}/cache", .{prefix}),
        false, // dry_run
        false, // force
        true, // download_only
        null, // prefetch_slot
        malt.install_sink.terminal,
    ));
    try testing.expect(std.mem.find(u8, captured.items, "is not this cask's link") != null);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(std.Options.debug_io, link, &buf);
    try testing.expectEqualStrings(formula_bin, buf[0..n]);
}

/// Drives `materializeRubyFormula` for an opted-out recipe with a throwaway
/// prefix and an offline client, so any fetch fails fast instead of leaving.
fn materializeOptedOut(suffix: []const u8, url: []const u8, allow_unpinned: bool, seed_empty_key: bool, download_only: bool) !struct { err: ?anyerror, stderr: []u8 } {
    const prefix = try setupPrefix(suffix);
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    var cache_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_dir = try std.mem.print(&cache_dir_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_dir);
    if (seed_empty_key) {
        // The slot a digest-less recipe would name if it ever consulted the
        // SHA-keyed cache: trusting it would install unrelated bytes.
        var p_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const p = try malt.tap_cache.cachePath(&p_buf, cache_dir, "", ".tar.gz");
        const f = try test_io.cwd().createFile(std.Options.debug_io, p, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "stale-bytes\n");
    }

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true, .allow_unpinned = allow_unpinned };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    http.offline = true;

    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);
    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    defer malt.output.setQuiet(prior_quiet);
    var captured: std.ArrayList(u8) = .empty;
    errdefer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "nocheck",
        .full_name = "user/repo/nocheck",
        .tap_label = "user/repo",
        .version = "1.0",
        .url = url,
        .sha256 = "",
        .checksum_opted_out = true,
    };
    var err: ?anyerror = null;
    malt.install_local.materializeRubyFormula(&ctx, allocator, resolved, &http, &db, &linker, prefix, cache_dir, false, false, download_only, null, malt.install_sink.terminal) catch |e| {
        err = e;
    };
    malt.output.endStderrCapture();
    return .{ .err = err, .stderr = try captured.toOwnedSlice(testing.allocator) };
}

test "an opted-out tap recipe never installs from a warm cache entry" {
    const r = try materializeOptedOut("nocheck_cache", "https://malt-tap-test.invalid/nocheck-1.0.tar.gz", true, true, false);
    defer testing.allocator.free(r.stderr);
    // Offline, so the only way to succeed would be the seeded slot.
    try testing.expectEqual(@as(?anyerror, install_record.InstallError.DownloadFailed), r.err);
    // It went to the network rather than trusting the seeded slot.
    try testing.expect(std.mem.find(u8, r.stderr, "Failed to download nocheck") != null);
}

test "an opted-out tap recipe is refused without the run's --allow-unpinned" {
    const r = try materializeOptedOut("nocheck_noflag", "https://malt-tap-test.invalid/nocheck-1.0.tar.gz", false, false, false);
    defer testing.allocator.free(r.stderr);
    try testing.expectEqual(@as(?anyerror, install_record.InstallError.UnpinnedChecksum), r.err);
    try testing.expect(std.mem.find(u8, r.stderr, "sha256 :no_check") != null);
}

test "an opted-out tap .pkg is refused even under --allow-unpinned" {
    const r = try materializeOptedOut("nocheck_pkg", "https://malt-tap-test.invalid/nocheck-1.0.pkg", true, false, false);
    defer testing.allocator.free(r.stderr);
    try testing.expectEqual(@as(?anyerror, install_record.InstallError.UnpinnedChecksum), r.err);
    try testing.expect(std.mem.find(u8, r.stderr, "unpinned .pkg") != null);
}

test "--download-only refuses an opted-out tap formula whose cache no install would read" {
    const r = try materializeOptedOut("nocheck_dlonly", "https://malt-tap-test.invalid/nocheck-1.0.tar.gz", true, false, true);
    defer testing.allocator.free(r.stderr);
    try testing.expectEqual(@as(?anyerror, install_record.InstallError.UnpinnedChecksum), r.err);
    try testing.expect(std.mem.find(u8, r.stderr, "--download-only") != null);
}

/// `--force` over an installed `latest` keg with a warm archive whose
/// payload is `payload_file`. Returns the materialise result; the prefix is
/// left for the caller to inspect and delete.
fn reinstallLatestOver(prefix: []const u8, payload_file: []const u8) !void {
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("ab".*)));
    const work = try testing.allocator.print("{s}/work", .{prefix});
    defer testing.allocator.free(work);
    {
        const dir = try testing.allocator.print("{s}/payload", .{work});
        defer testing.allocator.free(dir);
        try test_io.cwd().createDirPath(std.Options.debug_io, dir);
        const file = try testing.allocator.print("{s}/{s}", .{ dir, payload_file });
        defer testing.allocator.free(file);
        const f = try test_io.cwd().createFile(std.Options.debug_io, file, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "new\n");
    }
    var cache_parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_parent = try std.mem.print(&cache_parent_buf, "{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_parent);
    var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_parent, sha, ".tar.gz");
    try runTar(&.{ "tar", "czf", cache_path, "-C", work, "payload" });

    // The working keg a `version :latest` upgrade reinstalls over in place.
    {
        const old_bin = try testing.allocator.print("{s}/Cellar/nightly/latest/bin", .{prefix});
        defer testing.allocator.free(old_bin);
        try test_io.cwd().createDirPath(std.Options.debug_io, old_bin);
        const old = try testing.allocator.print("{s}/nightly", .{old_bin});
        defer testing.allocator.free(old);
        const f = try test_io.cwd().createFile(std.Options.debug_io, old, .{});
        defer f.close(std.Options.debug_io);
        try f.writeStreamingAll(std.Options.debug_io, "old\n");
    }

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var http = malt.client.HttpClient.init(ctx.io, ctx.environ, allocator);
    defer http.deinit();
    const db_path = try testing.allocator.printSentinel("{s}/db/malt.db", .{prefix}, 0);
    defer testing.allocator.free(db_path);
    var db = try malt.sqlite.Database.open(db_path);
    defer db.close();
    try malt.schema.initSchema(&db);
    var linker = malt.linker.Linker.init(ctx.io, allocator, &db, prefix);

    const resolved: malt.install_local.ResolvedRubyFormula = .{
        .name = "nightly",
        .full_name = "user/repo/nightly",
        .tap_label = "user/repo",
        .version = "latest",
        .url = "https://malt-reinstall-test.invalid/nightly.tar.gz",
        .sha256 = sha,
    };
    return malt.install_local.materializeRubyFormula(&ctx, allocator, resolved, &http, &db, &linker, prefix, cache_parent, false, true, false, null, malt.install_sink.terminal);
}

fn readKegBin(prefix: []const u8, buf: []u8) ![]const u8 {
    const p = try testing.allocator.print("{s}/Cellar/nightly/latest/bin/nightly", .{prefix});
    defer testing.allocator.free(p);
    return std.Io.Dir.cwd().readFile(std.Options.debug_io, p, buf);
}

test "a failed same-version --force reinstall keeps the working keg" {
    const prefix = try setupPrefix("reinstall_keep");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    // A source tree: the backstop refuses it after the old keg would be gone.
    try testing.expectError(install_record.InstallError.BuildFromSourceUnsupported, reinstallLatestOver(prefix, "readme.txt"));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try readKegBin(prefix, &buf));
}

test "a successful same-version --force reinstall replaces the keg and leaves nothing aside" {
    const prefix = try setupPrefix("reinstall_swap");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    try reinstallLatestOver(prefix, "nightly");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try readKegBin(prefix, &buf));
    // The parked copy is dropped once the new keg commits.
    const tmp = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp);
    var dir = std.Io.Dir.openDirAbsolute(std.Options.debug_io, tmp, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    defer dir.close(std.Options.debug_io);
    var it = dir.iterate();
    while (try it.next(std.Options.debug_io)) |e| try testing.expect(!std.mem.startsWith(u8, e.name, "keg-aside"));
}

/// Looks at the prefix at the moment the dependency install starts.
const MidInstall = struct {
    prefix: []const u8,
    seen: bool = false,
    /// Act as a Ctrl-C that arrives now.
    interrupt: bool = false,
    plant: ?[]const u8 = null,
    /// Make the Cellar read-only, so the keg's package dir cannot come back.
    seal: bool = false,
    keg_present: bool = false,
    linked: [5]u8 = @splat(0),

    fn info(ptr: ?*anyopaque, msg: []const u8) void {
        const self: *MidInstall = @ptrCast(@alignCast(ptr.?));
        if (!std.mem.startsWith(u8, msg, "Installing 1 dependency")) return;
        self.seen = true;
        // Stands in for a dependency's post_install `symlink` step.
        if (self.plant) |target| {
            var at: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const pkg_dir = std.mem.print(&at, "{s}/Cellar/deppkg", .{self.prefix}) catch return;
            // The package dir is still there, empty, when the old keg did not come back.
            test_io.cwd().deleteDir(std.Options.debug_io, pkg_dir) catch {};
            test_io.cwd().symLink(std.Options.debug_io, target, pkg_dir, .{}) catch return;
        }
        if (self.seal) {
            var at: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const cellar = std.mem.print(&at, "{s}/Cellar", .{self.prefix}) catch return;
            setDirMode(cellar, 0o555) catch return;
        }
        if (self.interrupt) malt.signals.setInterruptedForTest(true);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const keg = std.mem.print(&buf, "{s}/Cellar/deppkg/1.0", .{self.prefix}) catch return;
        self.keg_present = pathExists(keg);
        const link = std.mem.print(&buf, "{s}/bin/deppkg", .{self.prefix}) catch return;
        const f = test_io.openFileAbsolute(std.Options.debug_io, link, .{}) catch return;
        defer f.close(std.Options.debug_io);
        _ = f.readPositionalAll(std.Options.debug_io, &self.linked, 0) catch return;
    }

    fn sink(self: *MidInstall) malt.install_sink.OutputSink {
        var s = malt.install_sink.terminal;
        s.ctx = self;
        s.writeInfo = info;
        return s;
    }
};

test "the keg stays out of the Cellar while its dependencies install" {
    const prefix = try setupPrefix("depstage");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    var probe: MidInstall = .{ .prefix = prefix };
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e6".*)));
    try testing.expectError(
        install_record.InstallError.DependencyFailed,
        materializeNamed("deppkg", prefix, sha, "deppkg", missing_dep, .install, probe.sink()),
    );
    try testing.expect(probe.seen);
    // A kill here must not leave a keg that reads as installed.
    try testing.expect(!probe.keg_present);
}

test "--force keeps the old keg in place while dependencies install" {
    const prefix = try setupPrefix("depstageforce");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, old_sha, "deppkg", &.{}, .install);

    var probe: MidInstall = .{ .prefix = prefix };
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e4".*)));
    try testing.expectError(
        install_record.InstallError.DependencyFailed,
        materializeNamed("deppkg", prefix, sha, "deppkg", missing_dep, .force, probe.sink()),
    );
    try testing.expect(probe.keg_present);
    try testing.expectEqualStrings("#!e3\n", &probe.linked);
}

test "a formula is linked after its dependency install succeeds" {
    const prefix = try setupPrefix("depok");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("a1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e7".*)));
    try materializeWithDeps(prefix, sha, "deppkg", &.{"leaf"}, .install);

    const link = try testing.allocator.print("{s}/bin/deppkg", .{prefix});
    defer testing.allocator.free(link);
    try testing.expect(pathExists(link));
    try testing.expectEqual(@as(i64, 2), try kegRowCount(prefix));
}

fn expectEmptyDir(path: []const u8) !void {
    var dir = try std.Io.Dir.openDirAbsolute(std.Options.debug_io, path, .{ .iterate = true });
    defer dir.close(std.Options.debug_io);
    var it = dir.iterate();
    try testing.expect(try it.next(std.Options.debug_io) == null);
}

test "a package dir linked during the dependency install does not take the keg out" {
    const prefix = try setupPrefix("deplink");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("a1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);

    const outside = try testing.allocator.print("{s}/outside", .{prefix});
    defer testing.allocator.free(outside);
    try test_io.cwd().createDirPath(std.Options.debug_io, outside);

    var probe: MidInstall = .{ .prefix = prefix, .plant = outside };
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e8".*)));
    try testing.expectError(
        install_record.InstallError.CellarFailed,
        materializeNamed("deppkg", prefix, sha, "deppkg", &.{"leaf"}, .install, probe.sink()),
    );
    try testing.expect(probe.seen);
    try expectEmptyDir(outside);
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_dir);
    try expectEmptyDir(tmp_dir);
}

/// Old keg, then a `--force` reinstall whose dependency install succeeds.
fn forceReinstallWithDep(prefix: []const u8) !void {
    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("a1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);
    const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, old_sha, "deppkg", &.{}, .install);
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e4".*)));
    try materializeWithDeps(prefix, sha, "deppkg", &.{"leaf"}, .force);

    const linked = try testing.allocator.print("{s}/bin/deppkg", .{prefix});
    defer testing.allocator.free(linked);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("#!e4\n", try test_io.cwd().readFile(std.Options.debug_io, linked, &buf));
    try testing.expectEqual(@as(i64, 2), try kegRowCount(prefix));
}

test "--force replaces the keg after its dependencies install" {
    const prefix = try setupPrefix("depforceok");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    try forceReinstallWithDep(prefix);
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_dir);
    try expectEmptyDir(tmp_dir);
}

fn setDirMode(path: []const u8, mode: u16) !void {
    var dir = try test_io.openDirAbsolute(std.Options.debug_io, path, .{});
    defer dir.close(std.Options.debug_io);
    const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try handle.setPermissions(std.Options.debug_io, std.Io.File.Permissions.fromMode(mode));
}

test "--force stops before the prune when it cannot move the old keg aside" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // root ignores the mode
    const prefix = try setupPrefix("depnopark");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer makeTreeWritable(prefix);
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("f1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);
    const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, old_sha, "deppkg", &.{}, .install);
    const keg = try testing.allocator.print("{s}/Cellar/deppkg/1.0", .{prefix});
    defer testing.allocator.free(keg);
    // Only dirs at the root, so a prune reaches the payload in any walk order.
    {
        var d = try test_io.openDirAbsolute(std.Options.debug_io, keg, .{ .iterate = true });
        defer d.close(std.Options.debug_io);
        var it = d.iterate();
        while (try it.next(std.Options.debug_io)) |e| {
            if (e.kind != .directory) try d.deleteFile(std.Options.debug_io, e.name);
        }
    }
    // A read-only dir cannot be renamed, but its subdirs can still be emptied.
    try setDirMode(keg, 0o555);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var probe: MidInstall = .{ .prefix = prefix };
    const new_sha = std.mem.asBytes(&@as([32][2]u8, @splat("ea".*)));
    try testing.expectError(
        install_record.InstallError.CellarFailed,
        materializeNamed("deppkg", prefix, new_sha, "deppkg", &.{"leaf"}, .force, probe.sink()),
    );
    const payload = try testing.allocator.print("{s}/bin/deppkg", .{keg});
    defer testing.allocator.free(payload);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("#!e3\n", try test_io.cwd().readFile(std.Options.debug_io, payload, &buf));
    try testing.expect(!probe.seen);
    try testing.expect(std.mem.find(u8, captured.items, "Failed to move deppkg out of the Cellar") != null);
    try testing.expectEqual(@as(i64, 2), try kegRowCount(prefix));
}

test "--force keeps the aside copy when it cannot put the old keg back" {
    const prefix = try setupPrefix("depunpark");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, old_sha, "deppkg", &.{}, .install);

    unpark_fault = .armed;
    defer unpark_fault = .off;
    const new_sha = std.mem.asBytes(&@as([32][2]u8, @splat("ea".*)));
    try testing.expectError(
        install_record.InstallError.DependencyFailed,
        materializeWithDeps(prefix, new_sha, "deppkg", missing_dep, .force),
    );
    try testing.expectEqual(.fired, unpark_fault);
    // The failure path tries again, so the old keg comes back.
    const payload = try testing.allocator.print("{s}/Cellar/deppkg/1.0/bin/deppkg", .{prefix});
    defer testing.allocator.free(payload);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("#!e3\n", try test_io.cwd().readFile(std.Options.debug_io, payload, &buf));
    try testing.expectEqual(@as(i64, 1), try kegRowCount(prefix));
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_dir);
    try expectEmptyDir(tmp_dir);
}

test "--force installs the new keg when the old one could not be put back" {
    const prefix = try setupPrefix("depunparkok");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("f1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);
    const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, old_sha, "deppkg", &.{}, .install);

    unpark_fault = .armed;
    defer unpark_fault = .off;
    const new_sha = std.mem.asBytes(&@as([32][2]u8, @splat("ea".*)));
    try materializeWithDeps(prefix, new_sha, "deppkg", &.{"leaf"}, .force);
    try testing.expectEqual(.fired, unpark_fault);
    const payload = try testing.allocator.print("{s}/Cellar/deppkg/1.0/bin/deppkg", .{prefix});
    defer testing.allocator.free(payload);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("#!ea\n", try test_io.cwd().readFile(std.Options.debug_io, payload, &buf));
    // A lost pointer to the aside copy would strand it here.
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_dir);
    try expectEmptyDir(tmp_dir);
}

test "a held aside copy is not put back through a linked package dir" {
    const prefix = try setupPrefix("depunparklink");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("f1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);
    const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
    try materializeWithDeps(prefix, old_sha, "deppkg", &.{}, .install);

    const outside = try testing.allocator.print("{s}/outside", .{prefix});
    defer testing.allocator.free(outside);
    const version_dir = try testing.allocator.print("{s}/1.0", .{outside});
    defer testing.allocator.free(version_dir);
    try test_io.cwd().createDirPath(std.Options.debug_io, version_dir);
    const keep = try testing.allocator.print("{s}/keep", .{version_dir});
    defer testing.allocator.free(keep);
    (try test_io.cwd().createFile(std.Options.debug_io, keep, .{})).close(std.Options.debug_io);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    unpark_fault = .armed;
    defer unpark_fault = .off;
    var probe: MidInstall = .{ .prefix = prefix, .plant = outside };
    const new_sha = std.mem.asBytes(&@as([32][2]u8, @splat("ea".*)));
    try testing.expectError(
        install_record.InstallError.CellarFailed,
        materializeNamed("deppkg", prefix, new_sha, "deppkg", &.{"leaf"}, .force, probe.sink()),
    );
    try testing.expectEqual(.fired, unpark_fault);
    try testing.expect(pathExists(keep));
    // The only copy of the old keg: say where it is.
    try testing.expect(std.mem.find(u8, captured.items, "/tmp/keg-aside.") != null);
}

test "a name too long to stage is refused with a message" {
    const prefix = try setupPrefix("longname");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    const name: [295]u8 = @splat('n');
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("f2".*)));
    try testing.expectError(
        install_record.InstallError.CellarFailed,
        materializeNamed(&name, prefix, sha, "deppkg", &.{}, .install, malt.install_sink.terminal),
    );
    try testing.expect(std.mem.find(u8, captured.items, "is too long") != null);
}

test "a package dir that cannot come back after the dependencies is reported" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // root ignores the mode
    const prefix = try setupPrefix("depsealed");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer makeTreeWritable(prefix);
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("f1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var probe: MidInstall = .{ .prefix = prefix, .seal = true };
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("f3".*)));
    try testing.expectError(
        install_record.InstallError.CellarFailed,
        materializeNamed("deppkg", prefix, sha, "deppkg", &.{"leaf"}, .install, probe.sink()),
    );
    try testing.expect(probe.seen);
    try testing.expect(std.mem.find(u8, captured.items, "Failed to recreate the Cellar entry for deppkg") != null);
    try testing.expectEqual(@as(i64, 1), try kegRowCount(prefix));
}

test "without staging, a package dir linked by the dependency install is refused" {
    const prefix = try setupPrefix("depnostage");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const leaf_sha = std.mem.asBytes(&@as([32][2]u8, @splat("f1".*)));
    try materializeNamed("leaf", prefix, leaf_sha, "leaf", &.{}, .install, malt.install_sink.terminal);
    // A file in place of `tmp` means nothing can wait there.
    const tmp_path = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_path);
    try test_io.deleteTreeAbsolute(std.Options.debug_io, tmp_path);
    (try test_io.cwd().createFile(std.Options.debug_io, tmp_path, .{})).close(std.Options.debug_io);
    const outside = try testing.allocator.print("{s}/outside", .{prefix});
    defer testing.allocator.free(outside);
    try test_io.cwd().createDirPath(std.Options.debug_io, outside);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var probe: MidInstall = .{ .prefix = prefix, .plant = outside };
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("f4".*)));
    try testing.expectError(
        install_record.InstallError.CellarFailed,
        materializeNamed("deppkg", prefix, sha, "deppkg", &.{"leaf"}, .install, probe.sink()),
    );
    try testing.expect(probe.seen);
    try testing.expect(std.mem.find(u8, captured.items, "Cellar entry for deppkg") != null);
    try expectEmptyDir(outside);
}

/// The other test binaries share the disk image service, so one attach can
/// fail, and a failed attach can leave the volume mounted.
fn attachImage(image: []const u8, mountpoint: []const u8) !void {
    var attempt: u6 = 0;
    while (true) : (attempt += 1) {
        runTar(&.{ "hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", mountpoint, image }) catch |e| {
            // Nothing is mounted as a rule, so one try is enough here.
            runTar(&.{ "hdiutil", "detach", "-quiet", "-force", mountpoint }) catch {};
            if (attempt == 4) return e;
            try std.Options.debug_io.sleep(.fromMilliseconds(@as(i64, 250) << attempt), .awake);
            continue;
        };
        return;
    }
}

/// A busy service refuses a detach too, and a volume left mounted outlives the run.
fn detachImage(mountpoint: []const u8) void {
    var attempt: u6 = 0;
    while (attempt < 5) : (attempt += 1) {
        runTar(&.{ "hdiutil", "detach", "-quiet", "-force", mountpoint }) catch {
            std.Options.debug_io.sleep(.fromMilliseconds(@as(i64, 250) << attempt), .awake) catch return;
            continue;
        };
        return;
    }
    std.debug.print("could not detach {s}\n", .{mountpoint});
}

/// Mounts `image` on `<prefix>/tmp`. The caller detaches before it deletes the prefix.
fn mountTmp(image: []const u8, prefix: []const u8) ![]const u8 {
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    errdefer testing.allocator.free(tmp_dir);
    try test_io.cwd().createDirPath(std.Options.debug_io, tmp_dir);
    try attachImage(image, tmp_dir);
    return tmp_dir;
}

test "dependencies install when <prefix>/tmp is on another volume" {
    const prefix = try setupPrefix("depvolume");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    const image = try testing.allocator.print("{s}/tmp.dmg", .{prefix});
    defer testing.allocator.free(image);
    // runTar runs any argv; a mounted image is the only real EXDEV.
    try runTar(&.{ "hdiutil", "create", "-quiet", "-size", "16m", "-fs", "HFS+", image });

    {
        const tmp_dir = try mountTmp(image, prefix);
        defer testing.allocator.free(tmp_dir);
        defer detachImage(tmp_dir);
        try forceReinstallWithDep(prefix);
    }

    // The keg cannot wait in tmp, so the dependencies go first.
    {
        const fresh = try setupPrefix("depvolumefail");
        defer testing.allocator.free(fresh);
        defer test_io.deleteTreeAbsolute(std.Options.debug_io, fresh) catch {};
        const tmp_dir = try mountTmp(image, fresh);
        defer testing.allocator.free(tmp_dir);
        defer detachImage(tmp_dir);

        var probe: MidInstall = .{ .prefix = fresh };
        const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e9".*)));
        try testing.expectError(
            install_record.InstallError.DependencyFailed,
            materializeNamed("deppkg", fresh, sha, "deppkg", missing_dep, .install, probe.sink()),
        );
        try testing.expect(probe.seen);
        // A kill here must not leave a keg that reads as installed.
        try testing.expect(!probe.keg_present);
        const keg_dir = try testing.allocator.print("{s}/Cellar/deppkg", .{fresh});
        defer testing.allocator.free(keg_dir);
        try testing.expect(!pathExists(keg_dir));

        // --force must not give up the working keg before the dependencies are in.
        const old_sha = std.mem.asBytes(&@as([32][2]u8, @splat("e3".*)));
        try materializeWithDeps(fresh, old_sha, "deppkg", &.{}, .install);
        const new_sha = std.mem.asBytes(&@as([32][2]u8, @splat("ea".*)));
        try testing.expectError(
            install_record.InstallError.DependencyFailed,
            materializeWithDeps(fresh, new_sha, "deppkg", missing_dep, .force),
        );
        const linked = try testing.allocator.print("{s}/bin/deppkg", .{fresh});
        defer testing.allocator.free(linked);
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("#!e3\n", try test_io.cwd().readFile(std.Options.debug_io, linked, &buf));
        try testing.expectEqual(@as(i64, 1), try kegRowCount(fresh));
    }

    const looped = try setupPrefix("depvolumecycle");
    defer testing.allocator.free(looped);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, looped) catch {};
    const tmp_dir = try mountTmp(image, looped);
    defer testing.allocator.free(tmp_dir);
    defer detachImage(tmp_dir);
    // These recipes name each other by path, so they pass without the fix too.
    // Bare names need a sibling fetch, which has no offline seam.
    try expectCycleRefused(looped);
}

/// Two recipes that depend on each other: refused, with no keg left.
fn expectCycleRefused(prefix: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const cache_dir = try allocator.print("{s}/cache", .{prefix});
    try malt.tap_cache.ensureCacheDir(std.Options.debug_io, cache_dir);
    const shas = [_]*const [64]u8{ std.mem.asBytes(&@as([32][2]u8, @splat("c1".*))), std.mem.asBytes(&@as([32][2]u8, @splat("c2".*))) };
    for ([_][2][]const u8{ .{ "cyca", "cycb" }, .{ "cycb", "cyca" } }, shas) |pair, sha| {
        const name, const dep = pair;
        const rb = try test_io.cwd().createFile(std.Options.debug_io, try allocator.print("{s}/{s}.rb", .{ prefix, name }), .{});
        defer rb.close(std.Options.debug_io);
        try rb.writeStreamingAll(std.Options.debug_io, try allocator.print(
            \\class Cyc < Formula
            \\  version "1.0"
            \\  url "https://malt-cycle-test.invalid/{s}-1.0.tar.gz"
            \\  sha256 "{s}"
            \\  depends_on "{s}/{s}.rb"
            \\end
            \\
        , .{ name, sha, prefix, dep }));

        const work = try allocator.print("{s}/work-{s}", .{ prefix, name });
        try test_io.cwd().createDirPath(std.Options.debug_io, try allocator.print("{s}/payload", .{work}));
        (try test_io.cwd().createFile(std.Options.debug_io, try allocator.print("{s}/payload/{s}", .{ work, name }), .{})).close(std.Options.debug_io);
        var cache_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cache_path = try malt.tap_cache.cachePath(&cache_path_buf, cache_dir, sha, ".tar.gz");
        try runTar(&.{ "tar", "czf", cache_path, "-C", work, "payload" });
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    try testing.expectError(
        install_record.InstallError.PartialFailure,
        install.execute(&ctx, allocator, &.{try allocator.print("{s}/cyca.rb", .{prefix})}),
    );
    try testing.expect(std.mem.find(u8, captured.items, "Dependency cycle") != null);
    for ([_][]const u8{ "cyca", "cycb" }) |name| {
        try testing.expect(!pathExists(try allocator.print("{s}/Cellar/{s}/1.0", .{ prefix, name })));
    }
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

test "a dependency cycle is refused and leaves no keg" {
    const prefix = try setupPrefix("cycle");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");

    try expectCycleRefused(prefix);
}

test "Ctrl-C during the dependency install takes back the extracted keg" {
    const prefix = try setupPrefix("depint");
    defer testing.allocator.free(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    defer _ = c.unsetenv("MALT_PREFIX");
    defer malt.signals.setInterruptedForTest(false);

    var probe: MidInstall = .{ .prefix = prefix, .interrupt = true };
    const sha = std.mem.asBytes(&@as([32][2]u8, @splat("e5".*)));
    try testing.expectError(
        install_record.InstallError.UserInterrupted,
        materializeNamed("deppkg", prefix, sha, "deppkg", missing_dep, .install, probe.sink()),
    );
    try testing.expect(probe.seen);
    const keg_dir = try testing.allocator.print("{s}/Cellar/deppkg", .{prefix});
    defer testing.allocator.free(keg_dir);
    try testing.expect(!pathExists(keg_dir));
    // Empty, so the staged tree went too.
    const tmp_dir = try testing.allocator.print("{s}/tmp", .{prefix});
    defer testing.allocator.free(tmp_dir);
    try std.Io.Dir.deleteDirAbsolute(std.Options.debug_io, tmp_dir);
    try testing.expectEqual(@as(i64, 0), try kegRowCount(prefix));
}

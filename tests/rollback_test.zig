//! malt — rollback command tests
//! Integration tests for rollback require a full install cycle.
//! Unit tests here cover the DB query logic and the error-exit-code contract
//! (every user-facing failure must return `error.Aborted`, not a silent `void`;
//! a Ctrl-C returns `error.UserInterrupted`).

const std = @import("std");
const malt = @import("malt");
const test_io = @import("test_io");
const testing = std.testing;
const sqlite = @import("malt").sqlite;
const schema = @import("malt").schema;
const rollback = @import("malt").cli_rollback;
const lock = @import("malt").lock;

const c = test_io.c;

fn setPrefix(v: [:0]const u8) void {
    _ = c.setenv("MALT_PREFIX", v.ptr, 1);
}
fn unsetPrefix() void {
    _ = c.unsetenv("MALT_PREFIX");
}

/// Per-process sandbox prefix. A shared `/tmp` path races with a concurrent
/// `zig build test` (or the ReleaseSafe regression harness) and fails the
/// WAL-mode open; keying on the pid keeps each runner isolated.
fn rbPrefix(buf: []u8, comptime name: []const u8) [:0]const u8 {
    return std.mem.printSentinel(buf, "/tmp/malt_rb_{d}_" ++ name, .{std.c.getpid()}, 0) catch unreachable;
}

/// Create a sandboxed malt prefix with an initialized empty DB. Caller must
/// `deleteTreeAbsolute` on the returned path.
fn makeSandbox(path: [:0]const u8) !void {
    test_io.deleteTreeAbsolute(std.Options.debug_io, path) catch {};
    try test_io.makeDirAbsolute(std.Options.debug_io, path);

    var db_sub_buf: [512]u8 = undefined;
    const db_sub = try std.mem.print(&db_sub_buf, "{s}/db", .{path});
    try test_io.makeDirAbsolute(std.Options.debug_io, db_sub);

    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{path}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    try schema.initSchema(&db);
}

test "schema creates kegs table with expected columns" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "test");
    test_io.makeDirAbsolute(std.Options.debug_io, prefix) catch {};
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    var db_buf: [96]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_buf, "{s}/rb.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    try schema.initSchema(&db);

    // Insert a keg and verify it can be queried
    try db.exec("INSERT INTO kegs (name, full_name, version, revision, tap, store_sha256, cellar_path, install_reason) VALUES ('wget', 'wget', '1.24', 0, 'homebrew/core', 'abc', '/tmp/cellar', 'direct');");

    var stmt = try db.prepare("SELECT name, version FROM kegs WHERE name = 'wget';");
    defer stmt.finalize();
    const has_row = try stmt.step();
    try testing.expect(has_row);

    const name = stmt.columnText(0) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("wget", std.mem.sliceTo(name, 0));
}

test "rollback returns error.Aborted when no package name given" {
    // Even without a prefix, the usage check fires first and must error.
    const err = rollback.execute(&malt.app_ctx.debug_ctx, testing.allocator, &.{});
    try testing.expectError(error.Aborted, err);
}

test "rollback returns error.Aborted for package not installed" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "notinstalled");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    setPrefix(prefix);
    defer unsetPrefix();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const args = [_][]const u8{"nonexistent-pkg"};
    const err = rollback.execute(&ctx, testing.allocator, &args);
    try testing.expectError(error.Aborted, err);
}

test "rollback returns error.Aborted when no previous version exists in store" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "nostore");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    // Record an installed keg but deliberately omit the store/ directory so
    // the store-scan path fails with "Cannot read store directory".
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    try db.exec("INSERT INTO kegs (name, full_name, version, revision, tap, store_sha256, cellar_path, install_reason) VALUES ('wget', 'wget', '1.24', 0, 'homebrew/core', 'deadbeef', '/tmp/none', 'direct');");
    db.close();

    setPrefix(prefix);
    defer unsetPrefix();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const args = [_][]const u8{"wget"};
    const err = rollback.execute(&ctx, testing.allocator, &args);
    try testing.expectError(error.Aborted, err);
}

test "rollback distinguishes a cask token from a truly missing package" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_diag");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    // Seed a cask row only — no matching keg. Pre-fix, the kegs-only
    // check claimed the cask was "not installed", which lied: it IS
    // installed, just not as a formula. This test pins the corrected
    // diagnostic so the lie doesn't quietly come back.
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    try db.exec(
        \\INSERT INTO casks (token, name, version, url, sha256)
        \\VALUES ('flux-markdown', 'flux-markdown', '1.32.427',
        \\        'https://example.invalid/flux.dmg', 'aa');
    );
    db.close();

    setPrefix(prefix);
    defer unsetPrefix();

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer malt.output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const err = rollback.execute(&ctx, testing.allocator, &.{"flux-markdown"});
    try testing.expectError(error.Aborted, err);

    // The corrected diagnostic names the cask shape and steers the user
    // away from the "package is missing" mental model.
    try testing.expect(std.mem.find(u8, stderr_buf.items, "cask") != null);
    try testing.expect(std.mem.find(u8, stderr_buf.items, "is not installed") == null);
}

test "schema version table exists" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "sv_test");
    test_io.makeDirAbsolute(std.Options.debug_io, prefix) catch {};
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    var db_buf: [96]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_buf, "{s}/sv.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    try schema.initSchema(&db);

    var stmt = try db.prepare("SELECT version FROM schema_version LIMIT 1;");
    defer stmt.finalize();
    const has_row = try stmt.step();
    try testing.expect(has_row);
}

// --- `--list` / `--to` integration ----------------------------------------

const output = malt.output;

/// Insert a current-keg row for `name` at `version` into the sandbox DB
/// so `execute` clears its "package not installed" guard.
fn insertCurrentKeg(prefix: [:0]const u8, name: []const u8, version: []const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var stmt = try db.prepare(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path, install_reason)
        \\VALUES (?1, ?1, ?2, 0, 'cur-sha', '/cellar/x', 'direct');
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    try stmt.bindText(2, version);
    _ = try stmt.step();
}

// One distinct 64-hex key per store entry: the store names its entries with
// the bottle sha, and the materialize path refuses anything else.
const sha_older = std.mem.asBytes(&@as([32][2]u8, @splat("1a".*)));
const sha_newer = std.mem.asBytes(&@as([32][2]u8, @splat("2b".*)));
const sha_installed = std.mem.asBytes(&@as([32][2]u8, @splat("3c".*)));
const sha_current = std.mem.asBytes(&@as([32][2]u8, @splat("4d".*)));
const sha_previous = std.mem.asBytes(&@as([32][2]u8, @splat("5e".*)));

/// Seed a store entry tree `<prefix>/store/<sha>/<name>/<pkg_version>/` and
/// optionally sleep afterwards so two seeds get distinct mtimes on
/// second-resolution filesystems.
fn seedStoreEntry(
    prefix: [:0]const u8,
    sha: []const u8,
    name: []const u8,
    pkg_version: []const u8,
    delay_ms_after: u64,
) !void {
    const io = std.Options.debug_io;
    var buf: [512]u8 = undefined;
    const dir = try std.mem.print(&buf, "{s}/store/{s}/{s}/{s}", .{ prefix, sha, name, pkg_version });
    try test_io.cwd().createDirPath(io, dir);

    var f_buf: [600]u8 = undefined;
    const file_path = try std.mem.print(&f_buf, "{s}/INSTALL_RECEIPT.json", .{dir});
    const f = try test_io.createFileAbsolute(io, file_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, "{}");

    if (delay_ms_after > 0) {
        test_io.sleepNanos(io, delay_ms_after * std.time.ns_per_ms);
    }
}

test "rollback --list prints every store entry available for the package" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "list_happy");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try insertCurrentKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_older, "wget", "1.20", 1100);
    try seedStoreEntry(prefix, sha_newer, "wget", "1.21", 1100);
    try seedStoreEntry(prefix, sha_installed, "wget", "1.22", 0); // current — must be excluded

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{ "--list", "wget" });

    const out = stdout_buf.items;
    try testing.expect(std.mem.find(u8, out, "wget") != null);
    try testing.expect(std.mem.find(u8, out, "1.20") != null);
    try testing.expect(std.mem.find(u8, out, "1.21") != null);
    // Current version is excluded from the listing.
    try testing.expect(std.mem.find(u8, out, "1.22") == null);

    // Newest entry (sha_newer/1.21) precedes the older one (sha_older/1.20).
    const v21 = std.mem.find(u8, out, "1.21").?;
    const v20 = std.mem.find(u8, out, "1.20").?;
    try testing.expect(v21 < v20);
}

test "rollback --list --json emits the documented JSON shape" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "list_json");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try insertCurrentKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_older, "wget", "1.20", 1100);
    try seedStoreEntry(prefix, sha_newer, "wget", "1.21", 0);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    const prior = output.isJson();
    defer output.setMode(if (prior) .json else .human);
    output.setMode(.json);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{ "--list", "wget" });

    // Parseable JSON with the documented shape.
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        std.mem.trimEnd(u8, stdout_buf.items, "\n"),
        .{},
    );
    defer parsed.deinit();

    try testing.expectEqualStrings("wget", parsed.value.object.get("name").?.string);
    const arr = parsed.value.object.get("entries").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
    // Sorted newest-first.
    try testing.expectEqualStrings("1.21", arr.items[0].object.get("version").?.string);
    try testing.expectEqualStrings("1.20", arr.items[1].object.get("version").?.string);
    // mtime is an integer (unix seconds), not a string.
    try testing.expect(arr.items[0].object.get("mtime").? == .integer);
}

test "rollback --to <current_version> is a clean no-op, not a confusing refusal" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "to_current");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try insertCurrentKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_older, "wget", "1.20", 1100);
    try seedStoreEntry(prefix, sha_current, "wget", "1.22", 0);

    setPrefix(prefix);
    defer unsetPrefix();

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    // Asking to roll back to the version we're already on must succeed
    // (no mutation, no Aborted) so users can re-run the same command
    // idempotently inside scripts.
    try rollback.execute(&ctx, testing.allocator, &.{ "--to", "1.22", "wget" });

    // The "not in the store" refusal must NOT fire — that line is what we
    // explicitly do not want surfacing in this case.
    try testing.expect(std.mem.find(u8, stderr_buf.items, "is not in the store") == null);
}

test "rollback --to <version> refuses with the listing when the version is absent" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "to_missing");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try insertCurrentKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_older, "wget", "1.20", 1100);
    try seedStoreEntry(prefix, sha_newer, "wget", "1.21", 0);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const err = rollback.execute(&ctx, testing.allocator, &.{ "--to", "9.9.9", "wget" });
    try testing.expectError(error.Aborted, err);

    const out = stdout_buf.items;
    // The refusal must surface the actual available versions so the user can pick one.
    try testing.expect(std.mem.find(u8, out, "1.20") != null);
    try testing.expect(std.mem.find(u8, out, "1.21") != null);
}

// --- cask `--list` / `--to` integration ---------------------------------

test "rollback reports a casks table it cannot read instead of not installed" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_unreadable");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCask(prefix, "flux-markdown", "1.32.427");
    var db_path_buf: [512]u8 = undefined;
    try test_io.corruptTable(try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0), "casks");

    setPrefix(prefix);
    defer unsetPrefix();
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer malt.output.endStderrCapture();

    const ctx: malt.app_ctx.AppCtx = .{ .io = std.Options.debug_io, .environ = .empty };
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"flux-markdown"}));
    try testing.expect(std.mem.find(u8, stderr_buf.items, "is not installed") == null);
    try testing.expect(std.mem.find(u8, stderr_buf.items, "package database") != null);
}

fn seedCask(prefix: [:0]const u8, token: []const u8, version: []const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    var stmt = try db.prepare(
        \\INSERT INTO casks (token, name, version, url, sha256)
        \\VALUES (?1, ?1, ?2, 'https://example.invalid/x.dmg', 'aa');
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    _ = try stmt.step();
}

fn seedCaskVersion(prefix: [:0]const u8, token: []const u8, version: []const u8, installed_at: []const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    var stmt = try db.prepare(
        \\INSERT INTO cask_versions (token, version, url, sha256, artifact_type, installed_at)
        \\VALUES (?1, ?2, 'https://example.invalid/x.dmg', 'aa', 'dmg', ?3);
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    try stmt.bindText(3, installed_at);
    _ = try stmt.step();
}

test "rollback <cask> --list lists every retained cask version" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_list_happy");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try seedCask(prefix, "flux-markdown", "1.32.427");
    try seedCaskVersion(prefix, "flux-markdown", "1.30.0", "2026-01-01T00:00:00");
    try seedCaskVersion(prefix, "flux-markdown", "1.31.0", "2026-02-01T00:00:00");
    try seedCaskVersion(prefix, "flux-markdown", "1.32.427", "2026-03-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{ "flux-markdown", "--list" });

    const out = stdout_buf.items;
    try testing.expect(std.mem.find(u8, out, "1.30.0") != null);
    try testing.expect(std.mem.find(u8, out, "1.31.0") != null);
    try testing.expect(std.mem.find(u8, out, "1.32.427") == null);

    const p31 = std.mem.find(u8, out, "1.31.0").?;
    const p30 = std.mem.find(u8, out, "1.30.0").?;
    try testing.expect(p31 < p30);
}

test "rollback <cask> --to <missing> refuses with the cask listing" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_to_missing");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try seedCask(prefix, "flux-markdown", "1.32.427");
    try seedCaskVersion(prefix, "flux-markdown", "1.30.0", "2026-01-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const err = rollback.execute(&ctx, testing.allocator, &.{ "--to", "9.9.9", "flux-markdown" });
    try testing.expectError(error.Aborted, err);

    // Listing must accompany the refusal so the user knows which versions exist.
    try testing.expect(std.mem.find(u8, stdout_buf.items, "1.30.0") != null);
}

test "rollback <cask> --to <current> is an idempotent no-op" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_to_current");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try seedCask(prefix, "flux-markdown", "1.32.427");
    try seedCaskVersion(prefix, "flux-markdown", "1.32.427", "2026-03-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    // Asking to roll back to the version already installed must succeed
    // without engaging the install pipeline.
    try rollback.execute(&ctx, testing.allocator, &.{ "flux-markdown", "--to", "1.32.427" });
}

/// A cask row at `version` whose recorded `app_path` is `app_path`, plus the
/// history row of that same version (`artifact_type`), the state a failed
/// upgrade leaves when its put-back also fails.
fn seedCaskPlaced(prefix: [:0]const u8, token: []const u8, version: []const u8, app_path: []const u8, artifact_type: []const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    var stmt = try db.prepare(
        \\INSERT INTO casks (token, name, version, url, sha256, app_path)
        \\VALUES (?1, ?1, ?2, 'https://example.invalid/x.zip', 'aa', ?3);
    );
    defer stmt.finalize();
    try stmt.bindText(1, token);
    try stmt.bindText(2, version);
    try stmt.bindText(3, app_path);
    _ = try stmt.step();
    var hist = try db.prepare(
        \\INSERT INTO cask_versions (token, version, url, sha256, artifact_type, installed_at)
        \\VALUES (?1, ?2, 'https://example.invalid/x.zip', 'aa', ?3, '2026-03-01T00:00:00');
    );
    defer hist.finalize();
    try hist.bindText(1, token);
    try hist.bindText(2, version);
    try hist.bindText(3, artifact_type);
    _ = try hist.step();
}

test "rollback <cask> --to <current> with the app gone restores instead of answering already-at" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_to_current_lost");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "1.0", "/nonexistent/malt-lost/Test.app", "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // No cached archive and no network: the restore must fail loudly. Exit 0
    // here is the false success the printed remedy used to give.
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "already at") == null);
    try testing.expect(std.mem.find(u8, err_buf.items, "Restoring box 1.0") != null);
}

test "rollback <cask> with the app gone and no other version restores the current one" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_bare_lost");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "1.0", "/nonexistent/malt-lost/Test.app", "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // Not "No previous version found": the lost current version is the target.
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"box"}));
    try testing.expect(std.mem.find(u8, err_buf.items, "Restoring box 1.0") != null);
}

test "rollback <cask> with the app gone keeps today's pick when an older version exists" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_bare_lost_older");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "2.0", "/nonexistent/malt-lost/Test.app", "zip");
    try seedCaskVersion(prefix, "box", "1.0", "2026-01-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // The help promises "the most recent previous entry".
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"box"}));
    try testing.expect(std.mem.find(u8, err_buf.items, "Rolling back box: 2.0 -> 1.0") != null);
}

test "rollback <cask> --list leaves the current version out even when its app is gone" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_list_lost");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "2.0", "/nonexistent/malt-lost/Test.app", "zip");
    try seedCaskVersion(prefix, "box", "1.0", "2026-01-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();
    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    try rollback.execute(&ctx, testing.allocator, &.{ "box", "--list" });
    try testing.expect(std.mem.find(u8, stdout_buf.items, "2.0") == null);
}

fn execSql(prefix: [:0]const u8, sql: [:0]const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    try db.exec(sql);
}

/// Rollback prints its decision before it waits for the lock, so a first
/// line means the decision is made. Only the length is read: the other
/// thread owns the bytes.
fn waitForFirstLine(io: std.Io, buf: *std.ArrayList(u8)) !void {
    var waited: usize = 0;
    while (@atomicLoad(usize, &buf.items.len, .acquire) == 0) : (waited += 1) {
        if (waited > 500) return error.RollbackNeverStarted;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "rollback to an older version refuses when an upgrade moved the row while it waited for the lock" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_lock_race_plain");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "2.0", "/nonexistent/malt-lost/Test.app", "zip");
    try seedCaskVersion(prefix, "box", "1.0", "2026-01-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = .empty, .offline = true };

    var lock_buf: [128]u8 = undefined;
    const lock_path = try std.mem.print(&lock_buf, "{s}/db/malt.lock", .{prefix});
    var held = try lock.LockFile.acquire(io, lock_path, 1000);
    const Runner = struct {
        fn run(cx: *const malt.app_ctx.AppCtx, out: *?anyerror) void {
            rollback.execute(cx, testing.allocator, &.{ "box", "--to", "1.0" }) catch |e| {
                out.* = e;
                return;
            };
            out.* = null;
        }
    };
    var result: ?anyerror = error.StillRunning;
    const t = try std.Thread.spawn(.{}, Runner.run, .{ &ctx, &result });
    try waitForFirstLine(io, &err_buf);
    // 3.0 lands while rollback waits; going back to 1.0 would erase it.
    try execSql(prefix, "UPDATE casks SET version = '3.0';");
    held.release(io);
    t.join();

    try testing.expectEqual(@as(?anyerror, error.Aborted), result);
    try testing.expect(std.mem.find(u8, err_buf.items, "changed while waiting for the lock") != null);
}

test "rollback <cask> --to <current> restores when a failed copy left an empty app directory" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_empty_app");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    var app_buf: [128]u8 = undefined;
    const app = try std.mem.print(&app_buf, "{s}/Test.app", .{prefix});
    try test_io.cwd().createDirPath(std.Options.debug_io, app);
    try seedCaskPlaced(prefix, "box", "1.0", app, "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // A delete that cannot remove the directory itself leaves it empty: no install.
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "Restoring box 1.0") != null);
    try testing.expect(std.mem.find(u8, err_buf.items, "already at") == null);
}

test "rollback <cask> --to <current> keeps the no-op for a binary-only cask whose link is in place" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_binary_present");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    var target_buf: [128]u8 = undefined;
    const target = try std.mem.print(&target_buf, "{s}/tool-real", .{prefix});
    try test_io.cwd().writeFile(std.Options.debug_io, .{ .sub_path = target, .data = "x" });
    var link_buf: [128]u8 = undefined;
    const link = try std.mem.print(&link_buf, "{s}/tool", .{prefix});
    try test_io.cwd().symLink(std.Options.debug_io, target, link, .{});
    try seedCaskPlaced(prefix, "bin", "1.0", link, "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // A failed 2.0 app copy followed by a put-back leaves exactly this state.
    try rollback.execute(&ctx, testing.allocator, &.{ "bin", "--to", "1.0" });
    try testing.expect(std.mem.find(u8, err_buf.items, "already at 1.0") != null);
}

test "rollback refuses a restore when an upgrade moved the row while it waited for the lock" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_lock_race");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "1.0", "/nonexistent/malt-lost/Test.app", "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = .empty, .offline = true };

    // Hold the lock as the upgrade does; rollback decides to restore, then waits.
    var lock_buf: [128]u8 = undefined;
    const lock_path = try std.mem.print(&lock_buf, "{s}/db/malt.lock", .{prefix});
    var held = try lock.LockFile.acquire(io, lock_path, 1000);
    const Runner = struct {
        fn run(cx: *const malt.app_ctx.AppCtx, out: *?anyerror) void {
            rollback.execute(cx, testing.allocator, &.{ "box", "--to", "1.0" }) catch |e| {
                out.* = e;
                return;
            };
            out.* = null;
        }
    };
    var result: ?anyerror = error.StillRunning;
    const t = try std.Thread.spawn(.{}, Runner.run, .{ &ctx, &result });
    try waitForFirstLine(io, &err_buf);
    // The upgrade commits 2.0, then lets go.
    try execSql(prefix, "UPDATE casks SET version = '2.0';");
    held.release(io);
    t.join();

    try testing.expectEqual(@as(?anyerror, error.Aborted), result);
    try testing.expect(std.mem.find(u8, err_buf.items, "changed while waiting for the lock") != null);
}

test "rollback refuses an unpinned tap pkg even with --allow-unpinned" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_unpinned_pkg");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "pk", "1.0", "/nonexistent/malt-lost/pk.pkg", "pkg");
    try execSql(prefix, "UPDATE casks SET tap = 'u/r'; UPDATE cask_versions SET sha256 = 'no_check';");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // Root would run an installer that only TLS protects, as `mt install` already refuses.
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{ "pk", "--to", "1.0", "--allow-unpinned" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "does not run it as root") != null);
}

test "rollback <cask> --to <current> with the app gone and no history row says so" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_lost_no_history");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "1.0", "/nonexistent/malt-lost/Test.app", "zip");
    try execSql(prefix, "DELETE FROM cask_versions;");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // The reason, not a reinstall failure that hides it.
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "box 1.0 is not in the cask history") != null);
}

test "rollback <cask> --to <current> on a pkg whose history row has no type is still the no-op" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_pkg_untyped");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    // An old backfill wrote the history row without an artifact type.
    try seedCaskPlaced(prefix, "pkgbox", "1.0", "/nonexistent/malt-lost/pkgbox-1.0.pkg", "pkg");
    try execSql(prefix, "UPDATE cask_versions SET artifact_type = NULL;");
    var receipt_buf: [128]u8 = undefined;
    const receipt = try std.mem.print(&receipt_buf, "{s}/Caskroom/pkgbox/1.0", .{prefix});
    try test_io.cwd().createDirPath(std.Options.debug_io, receipt);

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    try rollback.execute(&ctx, testing.allocator, &.{ "pkgbox", "--to", "1.0" });
    try testing.expect(std.mem.find(u8, err_buf.items, "already at 1.0") != null);
}

test "restoreStillNeeded is false once the version moved or the files are back" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_still_needed");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    var app_buf: [128]u8 = undefined;
    const app = try std.mem.print(&app_buf, "{s}/Test.app", .{prefix});
    try seedCaskPlaced(prefix, "box", "1.0", app, "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();
    const io = std.Options.debug_io;

    try testing.expect(try rollback.restoreStillNeeded(io, testing.allocator, &db, "box", "1.0"));
    // An upgrade committed while rollback waited for the lock.
    try db.exec("UPDATE casks SET version = '2.0';");
    try testing.expect(!try rollback.restoreStillNeeded(io, testing.allocator, &db, "box", "1.0"));
    // The app came back (another rollback or a manual copy).
    var file_buf: [160]u8 = undefined;
    const app_file = try std.mem.print(&file_buf, "{s}/inside", .{app});
    try db.exec("UPDATE casks SET version = '1.0';");
    try test_io.cwd().createDirPath(io, app);
    try test_io.cwd().writeFile(io, .{ .sub_path = app_file, .data = "x" });
    try testing.expect(!try rollback.restoreStillNeeded(io, testing.allocator, &db, "box", "1.0"));
}

test "rollback <cask> --list --to <current> keeps the no-op even when the app is gone" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_list_to_lost");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCaskPlaced(prefix, "box", "1.0", "/nonexistent/malt-lost/Test.app", "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // A read-only listing must never start a restore.
    try rollback.execute(&ctx, testing.allocator, &.{ "box", "--list", "--to", "1.0" });
    try testing.expect(std.mem.find(u8, err_buf.items, "already at 1.0") != null);
    try testing.expect(std.mem.find(u8, err_buf.items, "Restoring") == null);
}

test "rollback <cask> --to <current> restores a binary-only cask whose link is gone" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_binary_lost");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    // A binary-only cask records its link under <prefix>/bin as `app_path`.
    var link_buf: [128]u8 = undefined;
    const link = try std.mem.print(&link_buf, "{s}/bin/box", .{prefix});
    try seedCaskPlaced(prefix, "box", "1.0", link, "zip");

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "Restoring box 1.0") != null);
}

test "rollback <cask> --to <current> on a pkg with a pruned cache is still the no-op" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_pkg_pruned");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    // A pkg records its cached file as app_path; a cache prune removes it.
    try seedCaskPlaced(prefix, "pkgbox", "1.0", "/nonexistent/malt-lost/pkgbox-1.0.pkg", "pkg");
    var receipt_buf: [128]u8 = undefined;
    const receipt = try std.mem.print(&receipt_buf, "{s}/Caskroom/pkgbox/1.0", .{prefix});
    try test_io.cwd().createDirPath(std.Options.debug_io, receipt);

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // A sudo prompt for a healthy install would be the regression.
    try rollback.execute(&ctx, testing.allocator, &.{ "pkgbox", "--to", "1.0" });
    try testing.expect(std.mem.find(u8, err_buf.items, "already at 1.0") != null);
}

test "rollback <cask> --to <current> refuses when the app path cannot be read" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_unreadable");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    var dir_buf: [128]u8 = undefined;
    const locked = try std.mem.printSentinel(&dir_buf, "{s}/locked", .{prefix}, 0);
    try test_io.makeDirAbsolute(std.Options.debug_io, locked);
    var app_buf: [160]u8 = undefined;
    const app = try std.mem.print(&app_buf, "{s}/Test.app", .{locked});
    try seedCaskPlaced(prefix, "box", "1.0", app, "zip");
    // Search permission off: access() answers AccessDenied, not FileNotFound.
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(locked.ptr, 0));
    defer _ = std.c.chmod(locked.ptr, 0o755);

    setPrefix(prefix);
    defer unsetPrefix();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &err_buf);
    defer output.endStderrCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty, .offline = true };

    // "already at" here would be the same false success as a lost app.
    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "already at") == null);
}

test "rollback <cask> --to <ver> dry-run announces without engaging install" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_dryrun");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try seedCask(prefix, "flux-markdown", "1.32.427");
    try seedCaskVersion(prefix, "flux-markdown", "1.30.0", "2026-01-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    // Dry-run must short-circuit before reinstall — proven by an invalid
    // URL not breaking the call (the real reinstall would error here).
    try rollback.execute(&ctx, testing.allocator, &.{ "--dry-run", "flux-markdown", "--to", "1.30.0" });
}

test "rollback <cask> (no flag) lands on the newest non-current entry" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_default");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try seedCask(prefix, "flux-markdown", "1.32.427");
    try seedCaskVersion(prefix, "flux-markdown", "1.30.0", "2026-01-01T00:00:00");
    try seedCaskVersion(prefix, "flux-markdown", "1.31.0", "2026-02-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    // Default rollback (no --to) must engage the reinstall path; the
    // seeded URL is unreachable so the call surfaces error.Aborted.
    // The contract under test is that dispatch picks 1.31.0 (newest
    // non-current), not that the network round-trips.
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    const err = rollback.execute(&ctx, testing.allocator, &.{"flux-markdown"});
    try testing.expectError(error.Aborted, err);
    try testing.expect(std.mem.find(u8, stderr_buf.items, "1.31.0") != null);
}

test "rollback <cask> with empty history refuses with a useful diagnostic" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_empty");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try seedCask(prefix, "flux-markdown", "1.32.427");
    // Only the current version exists in history.
    try seedCaskVersion(prefix, "flux-markdown", "1.32.427", "2026-03-01T00:00:00");

    setPrefix(prefix);
    defer unsetPrefix();

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const err = rollback.execute(&ctx, testing.allocator, &.{"flux-markdown"});
    try testing.expectError(error.Aborted, err);

    // The user must be told *why* there's nothing to roll back to.
    try testing.expect(std.mem.find(u8, stderr_buf.items, "No previous version") != null);
    try testing.expect(std.mem.find(u8, stderr_buf.items, "1.32.427") != null);
}

// --- failed-rollback safety -----------------------------------------------

/// Seed a fully installed keg: Cellar tree, a linked `bin/` symlink, and the
/// matching `kegs` + `links` rows. Enough for `execute` to have something
/// real to destroy if the rollback isn't ordered correctly.
fn installKeg(prefix: [:0]const u8, name: []const u8, pkg_version: []const u8) !void {
    return installKegIsolated(prefix, name, pkg_version, false);
}

fn installKegIsolated(prefix: [:0]const u8, name: []const u8, pkg_version: []const u8, bin_isolated: bool) !void {
    return installKegAs(prefix, name, pkg_version, bin_isolated, "direct");
}

fn installKegAs(
    prefix: [:0]const u8,
    name: []const u8,
    pkg_version: []const u8,
    bin_isolated: bool,
    install_reason: []const u8,
) !void {
    const io = std.Options.debug_io;

    var keg_buf: [512]u8 = undefined;
    const keg_bin = try std.mem.print(&keg_buf, "{s}/Cellar/{s}/{s}/bin", .{ prefix, name, pkg_version });
    try test_io.cwd().createDirPath(io, keg_bin);

    var exe_buf: [600]u8 = undefined;
    const exe = try std.mem.print(&exe_buf, "{s}/{s}", .{ keg_bin, name });
    {
        const f = try test_io.createFileAbsolute(io, exe, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\n");
    }

    var bin_dir_buf: [512]u8 = undefined;
    const bin_dir = try std.mem.print(&bin_dir_buf, "{s}/bin", .{prefix});
    try test_io.cwd().createDirPath(io, bin_dir);

    var link_buf: [600]u8 = undefined;
    const link = try std.mem.print(&link_buf, "{s}/{s}", .{ bin_dir, name });
    try test_io.symLinkAbsolute(io, exe, link, .{});

    var cellar_buf: [512]u8 = undefined;
    const cellar_path = try std.mem.print(&cellar_buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, pkg_version });

    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    {
        var stmt = try db.prepare(
            \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path, install_reason, bin_isolated)
            \\VALUES (?1, ?1, ?2, 0, 'cur-sha', ?3, ?5, ?4);
        );
        defer stmt.finalize();
        try stmt.bindText(1, name);
        try stmt.bindText(2, pkg_version);
        try stmt.bindText(3, cellar_path);
        try stmt.bindInt(4, @intFromBool(bin_isolated));
        try stmt.bindText(5, install_reason);
        _ = try stmt.step();
    }
    {
        var stmt = try db.prepare(
            "INSERT INTO links (keg_id, link_path, target) VALUES (last_insert_rowid(), ?1, ?2);",
        );
        defer stmt.finalize();
        try stmt.bindText(1, link);
        try stmt.bindText(2, exe);
        _ = try stmt.step();
    }
}

/// Deny all access to a store keg dir so `materializeWithCellar` fails the
/// way a corrupt or unreadable store entry does, without deleting it (the
/// entry has to stay discoverable by `collectEntries`).
fn denyAccess(prefix: [:0]const u8, sha: []const u8, name: []const u8, pkg_version: []const u8, mode: c_uint) void {
    var buf: [512]u8 = undefined;
    const dir = std.mem.printSentinel(&buf, "{s}/store/{s}/{s}/{s}", .{ prefix, sha, name, pkg_version }, 0) catch return;
    _ = std.c.chmod(dir.ptr, @intCast(mode));
}

fn installedVersion(prefix: [:0]const u8, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var stmt = try db.prepare("SELECT version FROM kegs WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    if (!(try stmt.step())) return allocator.dupe(u8, "");
    const v = stmt.columnText(0) orelse return allocator.dupe(u8, "");
    return allocator.dupe(u8, std.mem.sliceTo(v, 0));
}

// The failure this pins: rollback used to unlink and delete the current keg
// before the fallible materialize, so a bad store entry left the machine with
// no working version and a DB row pointing at nothing.
test "a rollback that cannot materialize leaves the current version installed" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // chmod 000 doesn't bite root

    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "materialize_fail");
    try makeSandbox(prefix);
    defer {
        denyAccess(prefix, sha_previous, "wget", "1.20", 0o755);
        test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    }

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    denyAccess(prefix, sha_previous, "wget", "1.20", 0o000);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"wget"}));

    const io = std.Options.debug_io;
    var buf: [512]u8 = undefined;

    const cellar = try std.mem.print(&buf, "{s}/Cellar/wget/1.22", .{prefix});
    try test_io.accessAbsolute(io, cellar, .{});

    var buf2: [512]u8 = undefined;
    const link = try std.mem.print(&buf2, "{s}/bin/wget", .{prefix});
    try test_io.accessAbsolute(io, link, .{});

    const ver = try installedVersion(prefix, testing.allocator, "wget");
    defer testing.allocator.free(ver);
    try testing.expectEqualStrings("1.22", ver);
}

fn kegFlag(prefix: [:0]const u8, name: []const u8, column: []const u8) !bool {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var sql_buf: [128]u8 = undefined;
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT {s} FROM kegs WHERE name = ?1;", .{column}, 0);
    var stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, name);
    if (!(try stmt.step())) return error.TestUnexpectedResult;
    return stmt.columnBool(0);
}

// Pins the whole happy path plus the columns the row swap has to carry:
// a bin-isolated, held keg must come back bin-isolated and still held.
test "a completed rollback preserves bin isolation and the hold" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "carry_flags");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKegIsolated(prefix, "wget", "1.22", true);
    {
        var db_path_buf: [512]u8 = undefined;
        const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try db.exec("UPDATE kegs SET pinned = 1 WHERE name = 'wget';");
    }
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});

    const ver = try installedVersion(prefix, testing.allocator, "wget");
    defer testing.allocator.free(ver);
    try testing.expectEqualStrings("1.20", ver);

    try testing.expect(try kegFlag(prefix, "wget", "bin_isolated"));
    try testing.expect(try kegFlag(prefix, "wget", "pinned"));

    // The version we rolled away from is gone from disk only after the swap.
    const io = std.Options.debug_io;
    var buf: [512]u8 = undefined;
    const old_cellar = try std.mem.print(&buf, "{s}/Cellar/wget/1.22", .{prefix});
    try testing.expectError(error.FileNotFound, test_io.accessAbsolute(io, old_cellar, .{}));

    // Dependents resolve through opt/, so it has to follow the rollback.
    var opt_buf: [512]u8 = undefined;
    const opt_link = try std.mem.print(&opt_buf, "{s}/opt/wget", .{prefix});
    var target_buf: [512]u8 = undefined;
    const opt_target = try test_io.readLinkAbsolute(io, opt_link, &target_buf);
    try testing.expect(std.mem.endsWith(u8, opt_target, "/Cellar/wget/1.20"));
}

fn kegInstallReason(prefix: [:0]const u8, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var stmt = try db.prepare("SELECT install_reason FROM kegs WHERE name = ?1;");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    if (!(try stmt.step())) return error.TestUnexpectedResult;
    const r = stmt.columnText(0) orelse return error.TestUnexpectedResult;
    return allocator.dupe(u8, std.mem.sliceTo(r, 0));
}

test "a completed rollback saves a relocated snapshot when the entry holds a cellar tag" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "tag_snapshot");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    var entry_buf: [512]u8 = undefined;
    const entry = try std.mem.print(&entry_buf, "{s}/store/{s}", .{ prefix, sha_previous });
    // A tag of neither host default length. Without it rollback guesses the
    // build prefix and saves no relocated snapshot.
    try malt.cellar_tag.write(std.Options.debug_io, entry, sha_previous, "/opt/malt-brew/Cellar");

    setPrefix(prefix);
    defer unsetPrefix();
    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});
    try testing.expect(malt.relocated_store.has(std.Options.debug_io, prefix, sha_previous));
}

test "a completed rollback saves no snapshot for an entry with no tag file" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "no_tag_snapshot");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);

    setPrefix(prefix);
    defer unsetPrefix();
    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});
    try testing.expect(!malt.relocated_store.has(std.Options.debug_io, prefix, sha_previous));
}

// A keg pulled in as a dependency stays reclaimable after a rollback:
// relabelling it 'direct' would make autoremove skip it forever.
test "rolling back a dependency keeps it marked as a dependency" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "carry_reason");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKegAs(prefix, "pcre2", "10.45", false, "dependency");
    try seedStoreEntry(prefix, sha_previous, "pcre2", "10.44", 0);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"pcre2"});

    const reason = try kegInstallReason(prefix, testing.allocator, "pcre2");
    defer testing.allocator.free(reason);
    try testing.expectEqualStrings("dependency", reason);
}

fn depNames(prefix: [:0]const u8, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var stmt = try db.prepare(
        \\SELECT d.dep_name FROM dependencies d
        \\JOIN kegs k ON k.id = d.keg_id WHERE k.name = ?1 ORDER BY d.dep_name;
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (try stmt.step()) {
        const n = stmt.columnText(0) orelse continue;
        if (out.items.len > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, std.mem.sliceTo(n, 0));
    }
    return out.toOwnedSlice(allocator);
}

fn addDep(prefix: [:0]const u8, name: []const u8, dep: []const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var stmt = try db.prepare(
        "INSERT INTO dependencies (keg_id, dep_name) SELECT id, ?2 FROM kegs WHERE name = ?1;",
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    try stmt.bindText(2, dep);
    _ = try stmt.step();
}

// Without this the rolled-back keg has no recorded dependencies, and the
// next cleanup reclaims the packages it still links against.
test "a completed rollback keeps the keg's dependency edges" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "carry_deps");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try addDep(prefix, "wget", "openssl@3");
    try addDep(prefix, "wget", "libidn2");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});

    const deps = try depNames(prefix, testing.allocator, "wget");
    defer testing.allocator.free(deps);
    try testing.expectEqualStrings("libidn2,openssl@3", deps);
}

/// Park a decoy keg row on the version we are about to roll back to, so the
/// swap's INSERT trips `UNIQUE(name, version, revision)` after `unlink` has
/// already torn the current version's symlinks down.
fn seedColliding(prefix: [:0]const u8, name: []const u8, version: []const u8) !void {
    var db_path_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
    var db = try sqlite.Database.open(db_path);
    defer db.close();

    var stmt = try db.prepare(
        \\INSERT INTO kegs (name, full_name, version, revision, store_sha256, cellar_path, installed_at)
        \\VALUES (?1, ?1, ?2, 0, 'sha-decoy', '/c/decoy', '1970-01-01 00:00:00');
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    try stmt.bindText(2, version);
    _ = try stmt.step();
}

// The restore half of the fix: once `unlink` has run, a failing swap has to
// put the current version's symlinks back and drop the half-installed target.
test "a rollback that fails mid-swap restores the current version's links" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "swap_fail");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    try seedColliding(prefix, "wget", "1.20");

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"wget"}));

    const io = std.Options.debug_io;

    // The symlink `unlink` removed is back on disk...
    var link_buf: [512]u8 = undefined;
    const link = try std.mem.print(&link_buf, "{s}/bin/wget", .{prefix});
    try test_io.accessAbsolute(io, link, .{});

    // ...and so is its DB row, courtesy of the transaction rollback.
    {
        var db_path_buf: [512]u8 = undefined;
        const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        var stmt = try db.prepare("SELECT COUNT(*) FROM links WHERE link_path = ?1;");
        defer stmt.finalize();
        try stmt.bindText(1, link);
        _ = try stmt.step();
        try testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
    }

    // The current version's Cellar tree was never touched...
    var cur_buf: [512]u8 = undefined;
    const cur_cellar = try std.mem.print(&cur_buf, "{s}/Cellar/wget/1.22", .{prefix});
    try test_io.accessAbsolute(io, cur_cellar, .{});

    // ...and the half-installed target was cleaned up.
    var new_buf: [512]u8 = undefined;
    const new_cellar = try std.mem.print(&new_buf, "{s}/Cellar/wget/1.20", .{prefix});
    try testing.expectError(error.FileNotFound, test_io.accessAbsolute(io, new_cellar, .{}));
}

/// Keeps malt.lock until it holds the DB write lock, then hands malt.lock
/// over: `execute` gets through schema init and its pre-lock reads, and
/// meets a refused BEGIN only once the target is materialized.
const WriteLockSquatter = struct {
    db_path: [:0]const u8,
    lk: lock.LockFile,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *WriteLockSquatter) void {
        const io = std.Options.debug_io;
        // `execute` only needs a moment to open the DB and init the schema;
        // taking the write lock earlier would fail it there instead. The
        // margin is generous on purpose: a starved runner must not turn
        // this into a false regression.
        std.Io.sleep(io, .fromNanoseconds(1000 * std.time.ns_per_ms), .awake) catch {};
        var writer = sqlite.Database.open(self.db_path) catch return;
        defer writer.close();
        writer.beginTransaction() catch return;
        defer writer.rollback();
        self.lk.release(io);
        while (!self.done.load(.acquire)) {
            std.Io.sleep(io, .fromNanoseconds(10 * std.time.ns_per_ms), .awake) catch {};
        }
    }
};

test "a rollback that cannot open its DB transaction says why and drops the materialized target" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "txn_fail");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);

    var db_path_buf: [512]u8 = undefined;
    var lock_path_buf: [512]u8 = undefined;
    var squatter: WriteLockSquatter = .{
        .db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0),
        .lk = try lock.LockFile.acquire(std.Options.debug_io, try std.mem.print(&lock_path_buf, "{s}/db/malt.lock", .{prefix}), 1000),
    };
    const thread = try std.Thread.spawn(.{}, WriteLockSquatter.run, .{&squatter});
    defer {
        squatter.done.store(true, .release);
        thread.join();
    }

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"wget"}));

    // Precondition first: if the squatter won the write lock before schema
    // init, the run never reached the transaction and the test, not the
    // product, needs a wider margin.
    try testing.expect(std.mem.find(u8, stderr_buf.items, "Failed to initialize database schema") == null);
    // A silent non-zero exit gives the user nothing to act on.
    try testing.expect(std.mem.find(u8, stderr_buf.items, "Could not begin DB transaction for wget") != null);

    const io = std.Options.debug_io;

    // The target was materialized before the transaction and must not be
    // left behind as a Cellar dir no row points at...
    var new_buf: [512]u8 = undefined;
    const new_cellar = try std.mem.print(&new_buf, "{s}/Cellar/wget/1.20", .{prefix});
    try testing.expectError(error.FileNotFound, test_io.accessAbsolute(io, new_cellar, .{}));

    // ...while the current version is untouched.
    var cur_buf: [512]u8 = undefined;
    const cur_cellar = try std.mem.print(&cur_buf, "{s}/Cellar/wget/1.22", .{prefix});
    try test_io.accessAbsolute(io, cur_cellar, .{});
    const ver = try installedVersion(prefix, testing.allocator, "wget");
    defer testing.allocator.free(ver);
    try testing.expectEqualStrings("1.22", ver);
}

/// Make a keg dir's contents un-unlinkable so `cellar.remove` fails without
/// affecting anything else in the prefix.
fn freezeKegDir(prefix: [:0]const u8, name: []const u8, pkg_version: []const u8, mode: c_uint) void {
    var buf: [512]u8 = undefined;
    const bin = std.mem.printSentinel(&buf, "{s}/Cellar/{s}/{s}/bin", .{ prefix, name, pkg_version }, 0) catch return;
    _ = std.c.chmod(bin.ptr, @intCast(mode));
    var buf2: [512]u8 = undefined;
    const dir = std.mem.printSentinel(&buf2, "{s}/Cellar/{s}/{s}", .{ prefix, name, pkg_version }, 0) catch return;
    _ = std.c.chmod(dir.ptr, @intCast(mode));
}

// Sweeping the replaced version is housekeeping, not part of the swap: if it
// fails the user still has a working, correctly recorded package and only
// garbage is left behind.
test "a rollback still succeeds when the old cellar dir cannot be removed" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // chmod doesn't deny root

    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "stuck_cellar");
    try makeSandbox(prefix);
    defer {
        freezeKegDir(prefix, "wget", "1.22", 0o755);
        test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    }

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    freezeKegDir(prefix, "wget", "1.22", 0o500);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});

    // The rollback itself landed...
    const ver = try installedVersion(prefix, testing.allocator, "wget");
    defer testing.allocator.free(ver);
    try testing.expectEqualStrings("1.20", ver);

    const io = std.Options.debug_io;
    var buf: [512]u8 = undefined;
    const new_cellar = try std.mem.print(&buf, "{s}/Cellar/wget/1.20", .{prefix});
    try test_io.accessAbsolute(io, new_cellar, .{});

    // ...the stale dir is all that is left behind...
    const old_cellar = try std.mem.print(&buf, "{s}/Cellar/wget/1.22", .{prefix});
    try test_io.accessAbsolute(io, old_cellar, .{});

    // ...and the user was told about it.
    try testing.expect(std.mem.find(u8, stderr_buf.items, "Could not remove cellar entry") != null);
}

// --- outdated snapshot invalidation -----------------------------------------

/// A fresh "nothing outdated" snapshot at the path `mt outdated` serves from.
fn seedFreshSnapshot(prefix: [:0]const u8) !void {
    const io = std.Options.debug_io;
    var dir_buf: [512]u8 = undefined;
    const dir = try std.mem.print(&dir_buf, "{s}/cache", .{prefix});
    try test_io.cwd().createDirPath(io, dir);
    var path_buf: [600]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/outdated.json", .{dir});
    const f = try test_io.createFileAbsolute(io, path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, "{\"version\":2,\"generated_at_ms\":9999999999999,\"formulas\":[],\"casks\":[]}");
}

fn readSnapshotBytes(prefix: [:0]const u8, allocator: std.mem.Allocator) ![]u8 {
    var path_buf: [600]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/cache/outdated.json", .{prefix});
    return test_io.readFileAbsoluteAlloc(std.Options.debug_io, allocator, path, 4096);
}

// `mt outdated` and the TUI badge serve a present, fresh snapshot as-is. A
// downgraded keg was current when the file was warmed, so it has no entry a
// prune could drop; with nothing fresh in the API cache to say what current
// is, the only honest snapshot after a rollback is no snapshot.
test "a completed rollback drops the outdated snapshot when the API cache is cold; a dry-run leaves it alone" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "snapshot_drop");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    try seedFreshSnapshot(prefix);

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const before = try readSnapshotBytes(prefix, testing.allocator);
    defer testing.allocator.free(before);

    try rollback.execute(&ctx, testing.allocator, &.{ "--dry-run", "wget" });
    const after_dry = try readSnapshotBytes(prefix, testing.allocator);
    defer testing.allocator.free(after_dry);
    try testing.expectEqualStrings(before, after_dry);

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});
    const ver = try installedVersion(prefix, testing.allocator, "wget");
    defer testing.allocator.free(ver);
    try testing.expectEqualStrings("1.20", ver);
    var path_buf: [600]u8 = undefined;
    const snap = try std.mem.print(&path_buf, "{s}/cache/outdated.json", .{prefix});
    try testing.expectError(error.FileNotFound, test_io.accessAbsolute(std.Options.debug_io, snap, .{}));
}

/// A fresh cached formula document, as `mt update` or a recent audit leaves it.
fn seedCachedFormula(prefix: [:0]const u8, name: []const u8, body: []const u8) !void {
    const io = std.Options.debug_io;
    var dir_buf: [512]u8 = undefined;
    const dir = try std.mem.print(&dir_buf, "{s}/cache/api", .{prefix});
    try test_io.cwd().createDirPath(io, dir);
    var path_buf: [600]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/formula_{s}.json", .{ dir, name });
    const f = try test_io.createFileAbsolute(io, path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, body);
}

// When the API cache can still say what current is, the snapshot can
// describe the rolled-back keg itself; dropping the file would make every
// other keg re-audit to learn one entry.
test "a completed rollback keeps the outdated snapshot and lists the rolled-back keg" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "snapshot_upsert");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    try seedFreshSnapshot(prefix);
    try seedCachedFormula(prefix, "wget", "{\"name\":\"wget\",\"versions\":{\"stable\":\"1.22\"},\"revision\":0}");

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});

    var dir_buf: [512]u8 = undefined;
    const cache_dir = try std.mem.print(&dir_buf, "{s}/cache", .{prefix});
    const snap = malt.cli_outdated.readSnapshot(std.Options.debug_io, testing.allocator, cache_dir) orelse return error.SnapshotDropped;
    defer malt.cli_outdated.freeSnapshot(testing.allocator, snap);
    try testing.expectEqual(@as(i64, 9999999999999), snap.generated_at_ms);
    try testing.expectEqual(@as(usize, 1), snap.formulas.len);
    try testing.expectEqualStrings("wget", snap.formulas[0].name);
    try testing.expectEqualStrings("1.20", snap.formulas[0].installed);
    try testing.expectEqualStrings("1.22", snap.formulas[0].latest);
}

// The audit compares a tap package against its tap HEAD, never the core API,
// so a same-named core document must not stand in for it.
test "a completed rollback of a tap keg ignores a same-named core formula and drops the snapshot" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "snapshot_tap_keg");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    {
        var db_path_buf: [512]u8 = undefined;
        const db_path = try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0);
        var db = try sqlite.Database.open(db_path);
        defer db.close();
        try db.exec("UPDATE kegs SET tap = 'user/repo' WHERE name = 'wget';");
    }
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    try seedFreshSnapshot(prefix);
    try seedCachedFormula(prefix, "wget", "{\"name\":\"wget\",\"versions\":{\"stable\":\"1.22\"},\"revision\":0}");

    setPrefix(prefix);
    defer unsetPrefix();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    output.beginStdoutCapture(testing.allocator, &stdout_buf);
    defer output.endStdoutCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});

    var path_buf: [600]u8 = undefined;
    const snap = try std.mem.print(&path_buf, "{s}/cache/outdated.json", .{prefix});
    try testing.expectError(error.FileNotFound, test_io.accessAbsolute(std.Options.debug_io, snap, .{}));
}

// The cache is outside the lock's contract: a rollback that changed nothing
// must not cost the user a valid snapshot.
test "an aborted rollback leaves the outdated snapshot untouched" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // chmod 000 doesn't bite root

    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "snapshot_kept");
    try makeSandbox(prefix);
    defer {
        denyAccess(prefix, sha_previous, "wget", "1.20", 0o755);
        test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    }

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);
    denyAccess(prefix, sha_previous, "wget", "1.20", 0o000);
    try seedFreshSnapshot(prefix);

    setPrefix(prefix);
    defer unsetPrefix();

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    const before = try readSnapshotBytes(prefix, testing.allocator);
    defer testing.allocator.free(before);

    try testing.expectError(error.Aborted, rollback.execute(&ctx, testing.allocator, &.{"wget"}));

    const after = try readSnapshotBytes(prefix, testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

// A cache path the readers would refuse is nothing to invalidate: the
// rollback already committed, so it must finish and say so rather than
// die on a best-effort cleanup.
test "a completed rollback survives a malformed MALT_CACHE" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "bad_cache");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};

    try installKeg(prefix, "wget", "1.22");
    try seedStoreEntry(prefix, sha_previous, "wget", "1.20", 0);

    setPrefix(prefix);
    defer unsetPrefix();
    _ = c.setenv("MALT_CACHE", "relative/cache", 1);
    defer _ = c.unsetenv("MALT_CACHE");

    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    output.beginStderrCapture(testing.allocator, &stderr_buf);
    defer output.endStderrCapture();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = .empty };

    try rollback.execute(&ctx, testing.allocator, &.{"wget"});

    const ver = try installedVersion(prefix, testing.allocator, "wget");
    defer testing.allocator.free(ver);
    try testing.expectEqualStrings("1.20", ver);
    try testing.expect(std.mem.find(u8, stderr_buf.items, "rolled back to 1.20") != null);
}

// --- a name installed as both a formula and a cask ------------------------

/// `box` as a keg at 1.22 with 1.20 retained in the store, and as a cask at
/// 3.0 with 2.0 in its history, so each side's listing is recognisable.
fn seedSharedName(prefix: [:0]const u8) !void {
    try insertCurrentKeg(prefix, "box", "1.22");
    try seedStoreEntry(prefix, sha_older, "box", "1.20", 0);
    try seedCask(prefix, "box", "3.0");
    try seedCaskVersion(prefix, "box", "2.0", "2026-01-01T00:00:00");
    try seedCaskVersion(prefix, "box", "3.0", "2026-02-01T00:00:00");
}

const SharedRun = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,

    fn deinit(self: *SharedRun) void {
        self.stdout.deinit(testing.allocator);
        self.stderr.deinit(testing.allocator);
    }

    fn run(self: *SharedRun, args: []const []const u8) !void {
        const prior_quiet = output.isQuiet();
        defer output.setQuiet(prior_quiet);
        output.setQuiet(false);
        output.beginStdoutCapture(testing.allocator, &self.stdout);
        defer output.endStdoutCapture();
        output.beginStderrCapture(testing.allocator, &self.stderr);
        defer output.endStderrCapture();
        const ctx: malt.app_ctx.AppCtx = .{ .io = std.Options.debug_io, .environ = .empty };
        return rollback.execute(&ctx, testing.allocator, args);
    }

    fn saw(self: *const SharedRun, comptime stream: enum { stdout, stderr }, needle: []const u8) bool {
        const hay = if (stream == .stdout) self.stdout.items else self.stderr.items;
        return std.mem.find(u8, hay, needle) != null;
    }
};

const notice = "Treating box as a formula";

test "rollback --cask on a name shared with a formula reaches the cask's history" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "shared_cask_list");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedSharedName(prefix);
    setPrefix(prefix);
    defer unsetPrefix();

    var r: SharedRun = .{};
    defer r.deinit();
    try r.run(&.{ "--cask", "--list", "box" });

    try testing.expect(r.saw(.stdout, "2.0"));
    try testing.expect(!r.saw(.stdout, "1.20"));
    try testing.expect(!r.saw(.stderr, notice));
}

test "rollback --casks --list --json on a shared name emits the cask listing as JSON" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "shared_cask_json");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedSharedName(prefix);
    setPrefix(prefix);
    defer unsetPrefix();

    const prior = output.isJson();
    defer output.setMode(if (prior) .json else .human);
    output.setMode(.json);

    var r: SharedRun = .{};
    defer r.deinit();
    try r.run(&.{ "box", "--list", "--casks" });

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r.stdout.items, .{});
    defer parsed.deinit();
    try testing.expect(r.saw(.stdout, "\"2.0\""));
    try testing.expect(!r.saw(.stdout, "1.20"));
}

test "a bare rollback on a shared name lists the formula and says so" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "shared_bare");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedSharedName(prefix);
    setPrefix(prefix);
    defer unsetPrefix();

    var r: SharedRun = .{};
    defer r.deinit();
    try r.run(&.{ "--list", "box" });

    try testing.expect(r.saw(.stdout, "1.20"));
    try testing.expect(!r.saw(.stdout, "2.0"));
    try testing.expect(r.saw(.stderr, notice));
}

test "rollback --formulae on a shared name lists the formula without the notice" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "shared_formula");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedSharedName(prefix);
    setPrefix(prefix);
    defer unsetPrefix();

    var r: SharedRun = .{};
    defer r.deinit();
    try r.run(&.{ "--formulae", "--list", "box" });

    try testing.expect(r.saw(.stdout, "1.20"));
    try testing.expect(!r.saw(.stderr, notice));
}

test "rollback --formula on a cask-only name is not installed instead of rolling back the cask" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "formula_on_cask");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedCask(prefix, "box", "3.0");
    try seedCaskVersion(prefix, "box", "2.0", "2026-01-01T00:00:00");
    setPrefix(prefix);
    defer unsetPrefix();

    var r: SharedRun = .{};
    defer r.deinit();
    try testing.expectError(error.Aborted, r.run(&.{ "--formula", "--list", "box" }));

    try testing.expect(r.saw(.stderr, "box is not installed as a formula"));
    try testing.expect(!r.saw(.stdout, "2.0"));
}

test "rollback --cask on a formula-only name is not installed instead of rolling back the formula" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "cask_on_formula");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try insertCurrentKeg(prefix, "box", "1.22");
    try seedStoreEntry(prefix, sha_older, "box", "1.20", 0);
    setPrefix(prefix);
    defer unsetPrefix();

    var r: SharedRun = .{};
    defer r.deinit();
    try testing.expectError(error.Aborted, r.run(&.{ "--cask", "--list", "box" }));

    try testing.expect(r.saw(.stderr, "box is not installed as a cask"));
    try testing.expect(!r.saw(.stdout, "1.20"));
}

test "rollback refuses --cask with --formula ahead of the usage check, as brew does" {
    var r: SharedRun = .{};
    defer r.deinit();
    try testing.expectError(error.Aborted, r.run(&.{ "--cask", "--formula", "box" }));
    try testing.expectError(error.Aborted, r.run(&.{ "--formula", "--cask" }));

    try testing.expect(r.saw(.stderr, "Options --formula and --cask are mutually exclusive"));
    try testing.expect(!r.saw(.stderr, "Usage"));
}

test "rollback's usage line names the kind flags, not just --help" {
    var r: SharedRun = .{};
    defer r.deinit();
    try testing.expectError(error.Aborted, r.run(&.{"--cask"}));

    try testing.expect(r.saw(.stderr, "Usage: mt rollback <package> [--cask | --formula]"));
}

test "a bare rollback still reaches the formula when the casks table cannot be read" {
    var pbuf: [64]u8 = undefined;
    const prefix = rbPrefix(&pbuf, "shared_casks_unreadable");
    try makeSandbox(prefix);
    defer test_io.deleteTreeAbsolute(std.Options.debug_io, prefix) catch {};
    try seedSharedName(prefix);
    var db_path_buf: [512]u8 = undefined;
    try test_io.corruptTable(try std.mem.printSentinel(&db_path_buf, "{s}/db/malt.db", .{prefix}, 0), "casks");
    setPrefix(prefix);
    defer unsetPrefix();

    var r: SharedRun = .{};
    defer r.deinit();
    try r.run(&.{ "--list", "box" });

    try testing.expect(r.saw(.stdout, "1.20"));
    try testing.expect(!r.saw(.stderr, notice));
}

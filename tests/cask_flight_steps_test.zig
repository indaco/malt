//! malt — cask flight steps integration
//! Drives the declared `*_steps` phases through the installer seams a real
//! install crosses: preflight before the `.app` is placed, postflight after
//! the DB row exists, uninstall steps read back from that row. Avoids ditto
//! and the network by feeding a pre-populated extract dir.

const std = @import("std");
const testing = std.testing;
const malt = @import("malt");
const test_io = @import("test_io");
const cask = malt.cask;
const sqlite = malt.sqlite;
const schema = malt.schema;

/// Scratch tree under a process-unique base; `home` sits beside the prefix
/// so a step escaping `$HOME/Library` is observable.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,
    home: [:0]const u8,
    environ: std.process.Environ,

    fn init(tag: []const u8) !Fixture {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const base = try a.dupeSentinel(u8, try test_io.uniqueTempPath(a, "flight", tag), 0);
        const home = try a.printSentinel("{s}_home", .{base}, 0);
        for ([_][]const u8{ base, home }) |dir| {
            test_io.deleteTreeAbsolute(std.Options.debug_io, dir) catch {};
            try test_io.cwd().createDirPath(std.Options.debug_io, dir);
        }
        try test_io.cwd().createDirPath(std.Options.debug_io, try a.print("{s}/Library", .{home}));
        const kv = try a.printSentinel("HOME={s}", .{home}, 0);
        const block = try a.allocSentinel(?[*:0]const u8, 1, null);
        block[0] = kv.ptr;
        return .{ .arena = arena, .base = base, .home = home, .environ = .{ .block = .{ .slice = block } } };
    }

    fn p(self: *Fixture, sub: []const u8) [:0]const u8 {
        return self.arena.allocator().printSentinel("{s}/{s}", .{ self.base, sub }, 0) catch @panic("OOM");
    }

    fn h(self: *Fixture, sub: []const u8) []const u8 {
        return self.arena.allocator().print("{s}/{s}", .{ self.home, sub }) catch @panic("OOM");
    }

    fn deinit(self: *Fixture) void {
        test_io.deleteTreeAbsolute(std.Options.debug_io, self.base) catch {};
        test_io.deleteTreeAbsolute(std.Options.debug_io, self.home) catch {};
        self.arena.deinit();
    }
};

fn putFile(io: std.Io, path: []const u8, body: []const u8) !void {
    if (test_io.path.dirname(path)) |dir| try test_io.cwd().createDirPath(io, dir);
    const f = try test_io.createFileAbsolute(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, body);
}

fn exists(io: std.Io, path: []const u8) bool {
    return if (std.Io.Dir.accessAbsolute(io, path, .{})) |_| true else |_| false;
}

/// Counts the human lines a phase reports, by level.
const Capture = struct {
    warns: usize = 0,
    errs: usize = 0,

    fn sink(self: *Capture) malt.install_sink.OutputSink {
        return .{ .ctx = self, .writeInfo = swallow, .writeWarn = warn, .writeSuccess = swallow, .writeErr = err, .show_progress = false };
    }
    fn warn(ctx: ?*anyopaque, _: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        self.warns += 1;
    }
    fn err(ctx: ?*anyopaque, _: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(ctx.?));
        self.errs += 1;
    }
    fn swallow(_: ?*anyopaque, _: []const u8) void {}
};

/// The link itself, not what it points at: `exists` follows it.
fn linkExists(io: std.Io, path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return if (std.Io.Dir.readLinkAbsolute(io, path, &buf)) |_| true else |_| false;
}

const box_json =
    \\{"token":"box","name":["Box"],"version":"6.0","url":"https://example.invalid/box.zip","sha256":"no_check",
    \\ "artifacts":[
    \\  {"preflight_steps":[{"steps":[{"type":"mkdir_p","path":{"base":"home","path":"Library/Application Support/box/roms"}}]}]},
    \\  {"app":["Box.app"]},
    \\  {"postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/box.conf"},"content":"v={{version.major}}"}]}]},
    \\  {"uninstall_postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/box.gone"},"content":"{{token}}"}]}]}]}
;

test "preflight runs before the app is placed and postflight after the row is written" {
    var fx = try Fixture.init("phases");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();

    const extract = fx.p("extract");
    try putFile(io, fx.p("extract/Box.app/Contents/MacOS/box"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("Applications"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    const app_path = try installer.placeExtracted(extract, fx.p("Applications"), &c);
    defer testing.allocator.free(app_path);
    try testing.expect(exists(io, fx.h("Library/Application Support/box/roms")));
    try testing.expect(exists(io, fx.p("Applications/Box.app/Contents/MacOS/box")));
    // Postflight has not run yet: the row does not exist.
    try testing.expect(!exists(io, fx.h("Library/box.conf")));

    try cask.recordInstall(&db, &c, app_path, null);
    var stored = (try cask.readFlightSteps(&db, testing.allocator, "box")) orelse return error.TestUnexpectedResult;
    defer stored.deinit();
    try testing.expect(stored.get(.preflight) != null);
    try testing.expect(stored.get(.postflight) != null);
    try testing.expect(stored.get(.uninstall_preflight) == null);
    try testing.expectEqual(@as(usize, 1), stored.get(.uninstall_postflight).?.len);

    try testing.expect(installer.runFlight("box", "6.0", c.flight_steps.get(.postflight).?, null));
    const conf = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.h("Library/box.conf"), 64);
    defer testing.allocator.free(conf);
    try testing.expectEqualStrings("v=6", conf);
    try testing.expect(!flog.hasErrors());
}

test "an install that fails before staging reports no preflight" {
    // The caller routes the preflight only when it ran: a cask that declares
    // one but never downloaded has no phase to report, and an empty log
    // would read as a completed one.
    var fx = try Fixture.init("no_preflight");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };
    installer.offline = true;

    try testing.expectError(error.DownloadFailed, installer.install(&c));
    try testing.expect(!installer.preflight_ran);
    try testing.expect(!exists(io, fx.h("Library/Application Support/box/roms")));
}

test "uninstall postflight runs from the stored row and its effect is visible" {
    var fx = try Fixture.init("uninstall");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();
    const app_path = fx.p("Applications/Box.app");
    try test_io.cwd().createDirPath(io, app_path);
    try cask.recordInstall(&db, &c, app_path, null);

    var stored = (try cask.readFlightSteps(&db, testing.allocator, "box")) orelse return error.TestUnexpectedResult;
    defer stored.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try installer.uninstall("box");
    try testing.expect(!try cask.isInstalled(&db, "box"));
    try testing.expect(installer.runFlight("box", "6.0", stored.get(.uninstall_postflight).?, null));
    const gone = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.h("Library/box.gone"), 64);
    defer testing.allocator.free(gone);
    try testing.expectEqualStrings("box", gone);
}

test "uninstall of a row whose app path names the app directory keeps the other apps" {
    var fx = try Fixture.init("uninstall_dot");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("Applications/Other.app/Contents/x"), "keep");
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();
    // Rows an older version could record for a name that reaches the app directory.
    for ([_][]const u8{ "Applications/.", "Applications/", "Applications/..", "Applications/Other.app/.." }) |recorded| {
        try cask.recordInstall(&db, &c, fx.p(recorded), null);
        var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
        try installer.uninstall("box");
        try testing.expect(!try cask.isInstalled(&db, "box"));
        try testing.expect(exists(io, fx.p("Applications/Other.app/Contents/x")));
    }
}

test "a preflight that escapes its confinement aborts before the app is placed" {
    var fx = try Fixture.init("abort");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"evil","name":["Evil"],"version":"1","url":"https://example.invalid/evil.zip","sha256":"no_check",
        \\ "artifacts":[{"preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":".ssh/config"},"content":"Host *"}]}]},{"app":["Evil.app"]}]}
    , null);
    defer c.deinit();

    const extract = fx.p("extract");
    try putFile(io, fx.p("extract/Evil.app/Contents/MacOS/evil"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("Applications"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try testing.expectError(cask.CaskError.PreflightFailed, installer.placeExtracted(extract, fx.p("Applications"), &c));
    try testing.expect(flog.hasFatal());
    try testing.expect(!exists(io, fx.h(".ssh/config")));
    try testing.expect(!exists(io, fx.p("Applications/Evil.app")));
    try testing.expect(!exists(io, fx.p("Caskroom/evil")));
    try testing.expect(!try cask.isInstalled(&db, "evil"));
}

/// Point the CLI at the fixture prefix; the DB, lock and cache live there.
fn enterPrefix(fx: *Fixture) !void {
    for ([_][]const u8{ "db", "cache/api", "Applications" }) |sub| try test_io.cwd().createDirPath(std.Options.debug_io, fx.p(sub));
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
}

test "uninstall aborts before removing anything when the stored preflight fails" {
    var fx = try Fixture.init("cli_uninstall_abort");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const app_path = fx.p("Applications/Evil.app");
    try test_io.cwd().createDirPath(io, app_path);
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"evil","name":["Evil"],"version":"1","url":"https://example.invalid/evil.zip","sha256":"no_check",
            \\ "artifacts":[{"app":["Evil.app"]},
            \\  {"uninstall_preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":".ssh/config"},"content":"Host *"}]}]}]}
        , null);
        defer c.deinit();
        try cask.recordInstall(&db, &c, app_path, null);
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ };
    try testing.expectError(error.Aborted, malt.cli_uninstall.execute(&ctx, arena.allocator(), &.{"evil"}));

    try testing.expect(std.mem.find(u8, captured.items, "uninstall preflight steps failed for evil") != null);
    try testing.expect(exists(io, app_path));
    try testing.expect(!exists(io, fx.h(".ssh/config")));
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try testing.expect(try cask.isInstalled(&db, "evil"));
}

test "uninstall --force removes the cask past a stored preflight that cannot pass" {
    // The steps are frozen at install time: a preflight that fails forever
    // would otherwise wedge the cask with no CLI way out.
    var fx = try Fixture.init("cli_uninstall_force");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const app_path = fx.p("Applications/Stuck.app");
    try test_io.cwd().createDirPath(io, app_path);
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"stuck","name":["Stuck"],"version":"1","url":"https://example.invalid/stuck.zip","sha256":"no_check",
            \\ "artifacts":[{"app":["Stuck.app"]},
            \\  {"uninstall_preflight_steps":[{"steps":[{"type":"run","command":{"base":"staged_path","path":"uninstall.sh"}}]}]}]}
        , null);
        defer c.deinit();
        try cask.recordInstall(&db, &c, app_path, null);
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ };
    try testing.expectError(error.Aborted, malt.cli_uninstall.execute(&ctx, arena.allocator(), &.{"stuck"}));
    try testing.expect(exists(io, app_path));

    try malt.cli_uninstall.execute(&ctx, arena.allocator(), &.{ "stuck", "--force" });
    try testing.expect(std.mem.find(u8, captured.items, "--force: removing stuck") != null);
    try testing.expect(!exists(io, app_path));
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try testing.expect(!try cask.isInstalled(&db, "stuck"));
}

/// A digest-pinned zip of `Box.app` at `<cache>/Cask/box-<ver>.zip`; the
/// installer reuses it without a network round trip.
fn seedBoxZip(io: std.Io, fx: *Fixture, version: []const u8) ![]const u8 {
    const a = fx.arena.allocator();
    const src = try a.print("src-{s}/Box.app", .{version});
    try putFile(io, fx.p(try a.print("{s}/Contents/MacOS/box", .{src})), version);
    const zip = fx.p(try a.print("cache/Cask/box-{s}.zip", .{version}));
    try runTar(&.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", fx.p(src), zip });
    const digest = try cask.hashFileSha256(io, zip);
    return try a.dupe(u8, &digest);
}

test "an upgrade whose incoming preflight fails puts the old version back" {
    // The old bundle is gone by the time the new preflight runs, and SQLite
    // cannot roll a directory back, so the upgrade reinstalls it from history.
    var fx = try Fixture.init("cli_upgrade_restore");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));

    const sha1 = try seedBoxZip(io, &fx, "1.0");
    const sha2 = try seedBoxZip(io, &fx, "2.0");
    const app_path = fx.p("Applications/Box.app");
    try putFile(io, fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, try a.print(
            \\{{"token":"box","name":["Box"],"version":"1.0","url":"https://example.invalid/box-1.0.zip","sha256":"{s}","artifacts":[{{"app":["Box.app"]}}]}}
        , .{sha1}), null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, app_path, null);
        try cask.recordCaskVersion(&db, "box", "1.0", c1.url, c1.sha256, "zip", fx.p("cache/Cask/box-1.0.zip"));
    }
    // The API answer for the new version: its preflight escapes confinement.
    try putFile(io, fx.p("cache/api/cask_box.json"), try a.print(
        \\{{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.zip","sha256":"{s}",
        \\ "artifacts":[{{"preflight_steps":[{{"steps":[{{"type":"write","path":{{"base":"home","path":".ssh/config"}},"content":"x"}}]}}]}},{{"app":["Box.app"]}}]}}
    , .{sha2}));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try testing.expectError(error.Aborted, malt.upgrade.execute(&ctx, arena.allocator(), &.{ "--cask", "box" }));

    try testing.expect(std.mem.find(u8, captured.items, "preflight steps failed for box") != null);
    try testing.expect(std.mem.find(u8, captured.items, "box 1.0 is back in place") != null);
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Box.app/Contents/MacOS/box"), 16);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("1.0", body);
    try testing.expect(!exists(io, fx.h(".ssh/config")));
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    const info = (try cask.lookupInstalledChecked(&db, "box")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1.0", info.version());
}

test "install --dry-run lists the phases and names the steps malt refuses" {
    var fx = try Fixture.init("cli_dry_run");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();

    // Cached cask JSON is all the dry run needs; offline keeps it honest.
    try putFile(threaded.io(), fx.p("cache/api/cask_plan.json"),
        \\{"token":"plan","name":["Plan"],"version":"2.1","url":"https://example.invalid/plan.zip","sha256":"no_check",
        \\ "artifacts":[{"preflight_steps":[{"steps":[{"type":"mkdir_p","path":{"base":"home","path":"Library/plan"}}]}]},{"app":["Plan.app"]},
        \\  {"postflight_steps":[{"steps":[{"type":"run","command":{"path":"/bin/echo"},"sudo":true},{"type":"terminate_process","name":"p","match":"full"},{"type":"run","command":{"path":"/bin/echo"},"network_access":true},
        \\   {"type":"run","command":{"base":"home","path":"Library/plan/hook"}}]}]}]}
    );
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = threaded.io(), .environ = fx.environ, .offline = true };
    try malt.install.execute(&ctx, arena.allocator(), &.{ "--cask", "--dry-run", "plan" });

    try testing.expect(std.mem.find(u8, captured.items, "would run 1 preflight step(s) for plan") != null);
    try testing.expect(std.mem.find(u8, captured.items, "would run 4 postflight step(s) for plan") != null);
    try testing.expect(std.mem.find(u8, captured.items, "unsupported step: run with sudo") != null);
    try testing.expect(std.mem.find(u8, captured.items, "unsupported step: run with network_access") != null);
    // A full-path match is honoured now, so the plan no longer flags it.
    try testing.expect(std.mem.find(u8, captured.items, "terminate_process") == null);
    // The plan lints against the real HOME, as the install will resolve it.
    try testing.expect(std.mem.find(u8, captured.items, "run command base home") == null);
    try testing.expect(!exists(threaded.io(), fx.h("Library/plan")));
}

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

test "a tarball preflight that fails leaves no Caskroom dir behind" {
    // The tarball stage IS the Caskroom version dir, so unlike zip and dmg
    // there is no scratch dir whose defer cleans it up.
    var fx = try Fixture.init("tar_abort");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/tool"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const tgz = fx.p("cache/Cask/tarcask-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "tool" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"tarcask","name":["Tar"],"version":"1","url":"https://example.invalid/t.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":".ssh/config"},"content":"x"}]}]},{"binary":["tool"]}]}
    , null);
    defer c.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try testing.expectError(cask.CaskError.PreflightFailed, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Caskroom/tarcask")));
    try testing.expect(!exists(io, fx.p("bin/tool")));
    try testing.expect(!try cask.isInstalled(&db, "tarcask"));
}

test "a tarball that yields neither a binary nor an app leaves no Caskroom dir behind" {
    // Same stage-is-the-Caskroom shape as the preflight case above, but the
    // failure comes after extraction: a rollback of a version whose stanzas
    // are not on record, or a payload without the promised executable.
    var fx = try Fixture.init("tar_no_artifact");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/README"), "no executable here");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const tgz = fx.p("cache/Cask/tarcask-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "README" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"tarcask","name":["Tar"],"version":"1","url":"https://example.invalid/t.tar.gz","sha256":"no_check"}
    , null);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    try testing.expectError(cask.CaskError.NothingToPlace, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Caskroom/tarcask")));
}

test "a tarball app cask whose declared binary is missing leaves no Caskroom dir behind" {
    // The tarball stage is the Caskroom version dir and stays after the
    // bundle is promoted, so a link failure one frame up must reclaim it.
    var fx = try Fixture.init("tar_appdir_partial");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/Editor.app/Contents/MacOS/editor"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const tgz = fx.p("cache/Cask/editor-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Editor.app" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]},{"binary":["$APPDIR/Editor.app/Contents/MacOS/missing"],"target":"missing"}]}
    , null);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    try testing.expectError(cask.CaskError.InstallFailed, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Applications/Editor.app")));
    try testing.expect(!exists(io, fx.p("Caskroom/editor")));
}

/// Installs a tarball whose app is `Link/Editor.app`, with `Applications/Link`
/// made a link first by `link`. Returns the install result.
/// A tarball cask whose preflight is `steps_json`; `outside` holds what a
/// write or delete through a linked token directory would reach.
fn installTarballWithSteps(tag: []const u8, steps_json: []const u8, link_first: bool, plant_tool: bool) !void {
    var fx = try Fixture.init(tag);
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();

    try putFile(io, fx.p("src/tool"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Caskroom"));
    try putFile(io, fx.p("outside/1/keep"), "keep");
    // The binary the install then finds through the link.
    if (plant_tool) try putFile(io, fx.p("outside/1/tool"), "bin");
    if (link_first) try std.Io.Dir.symLinkAbsolute(io, fx.p("outside"), fx.p("Caskroom/tarcask"), .{});
    const tgz = fx.p("cache/Cask/tarcask-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "tool" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    const body = try std.mem.replaceOwned(u8, a, steps_json, "OUTSIDE", fx.p("outside"));
    var c = try cask.parseCaskWithMajor(testing.allocator, try a.print(
        \\{{"token":"tarcask","name":["Tar"],"version":"1","url":"https://example.invalid/t.tar.gz","sha256":"no_check",
        \\ "artifacts":[{{"preflight_steps":[{{"steps":{s}}}]}},{{"binary":["tool"]}}]}}
    , .{body}), null);
    defer c.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try testing.expect(std.meta.isError(installer.install(&c)));
    // Nothing was written into the linked place, and nothing there was removed.
    try testing.expect(exists(io, fx.p("outside/1/keep")));
    try testing.expect(!exists(io, fx.p("outside/1/.malt-links")));
    try testing.expect(plant_tool or !exists(io, fx.p("outside/1/tool")));
}

test "a tarball install refuses a Caskroom token directory that is a link" {
    try installTarballWithSteps("tar_token_link", "[]", true, false);
}

test "a failed tarball preflight that turned the Caskroom token directory into a link deletes nothing through it" {
    try installTarballWithSteps("tar_token_link_cleanup",
        \\[{"type":"move","source":{"path":"{{HOMEBREW_PREFIX}}/Caskroom/tarcask"},"target":{"path":"{{HOMEBREW_PREFIX}}/tmp/moved"}},
        \\ {"type":"symlink","source":{"path":"OUTSIDE"},"target":{"path":"{{HOMEBREW_PREFIX}}/Caskroom/tarcask"}},
        \\ {"type":"write","path":{"base":"home","path":".ssh/config"},"content":"x"}]
    , false, false);
}

test "a tarball install whose preflight turned the Caskroom token directory into a link records nothing through it" {
    try installTarballWithSteps("tar_token_link_record",
        \\[{"type":"move","source":{"path":"{{HOMEBREW_PREFIX}}/Caskroom/tarcask"},"target":{"path":"{{HOMEBREW_PREFIX}}/tmp/moved"}},
        \\ {"type":"symlink","source":{"path":"OUTSIDE"},"target":{"path":"{{HOMEBREW_PREFIX}}/Caskroom/tarcask"}}]
    , false, true);
}

test "a tarball install whose preflight turned the Caskroom version directory into a link writes nothing through it" {
    var fx = try Fixture.init("tar_version_link");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();

    try putFile(io, fx.p("src/Docs/n"), "n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    try putFile(io, fx.p("outside/keep"), "keep");
    const tgz = fx.p("cache/Cask/tarcask-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Docs" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    const json = try std.mem.replaceOwned(u8, a,
        \\{"token":"tarcask","name":["Tar"],"version":"1","url":"https://example.invalid/t.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"preflight_steps":[{"steps":[
        \\  {"type":"remove","recursive":true,"paths":[{"path":"{{HOMEBREW_PREFIX}}/Caskroom/tarcask/1"}]},
        \\  {"type":"symlink","source":{"path":"OUTSIDE"},"target":{"path":"{{HOMEBREW_PREFIX}}/Caskroom/tarcask/1"}}]}]},{"app":["Docs"]}]}
    , "OUTSIDE", fx.p("outside"));
    var c = try cask.parseCaskWithMajor(testing.allocator, json, null);
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try testing.expectError(cask.CaskError.PreflightFailed, installer.install(&c));
    try testing.expect(exists(io, fx.p("outside/keep")));
    try testing.expect(!exists(io, fx.p("outside/Docs")));
    try testing.expect(!exists(io, fx.p("Applications/Docs")));
}

test "uninstall with another app directory leaves an app whose parent is now a link" {
    var fx = try Fixture.init("uninstall_other_dir");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    // Installed under another app directory; its `Sub` was later swapped for a link.
    try putFile(io, fx.p("outside/Docs/n"), "keep");
    try test_io.cwd().createDirPath(io, fx.p("Other"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside"), fx.p("Other/Sub"), .{});
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"box","name":["Box"],"version":"1","url":"https://example.invalid/b.zip","sha256":"no_check","artifacts":[{"app":["Sub/Docs"]}]}
    , null);
    defer c.deinit();
    try cask.recordInstall(&db, &c, fx.p("Other/Sub/Docs"), null);
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));

    try installer.uninstall("box");
    try testing.expect(exists(io, fx.p("outside/Docs/n")));
    try testing.expect(installer.leftInPlace() != null);
}

fn installTarballUnderLink(tag: []const u8, comptime link_target_rel: []const u8) !void {
    var fx = try Fixture.init(tag);
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/Link/Editor.app/Contents/MacOS/editor"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    // What a delete through the link would remove.
    try putFile(io, fx.p("outside/Editor.app/keep"), "keep");
    try putFile(io, fx.p("Editor.app/keep"), "keep");
    if (link_target_rel.len == 0) {
        try std.Io.Dir.symLinkAbsolute(io, fx.p("outside"), fx.p("Applications/Link"), .{});
    } else {
        try test_io.cwd().symLink(io, link_target_rel, fx.p("Applications/Link"), .{});
    }
    const tgz = fx.p("cache/Cask/editor-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Link" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Link/Editor.app"]}]}
    , null);
    defer c.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    try testing.expectError(cask.CaskError.AppThroughLink, installer.install(&c));
    try testing.expect(exists(io, fx.p("outside/Editor.app/keep")));
    try testing.expect(exists(io, fx.p("Editor.app/keep")));
}

test "a tarball install through a parent link out of the app directory is refused and touches nothing outside" {
    try installTarballUnderLink("tar_link_out", "");
}

test "a tarball install through a parent link to .. is refused and touches nothing above the app directory" {
    try installTarballUnderLink("tar_link_up", "..");
}

test "a tarball install whose app name names the app directory leaves the other apps" {
    var fx = try Fixture.init("tar_dot_name");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Other.app/keep"), "keep");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const tgz = fx.p("cache/Cask/editor-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Editor.app" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]}]}
    , null);
    defer c.deinit();
    // Parsing refuses this name; the install must not rely on that alone.
    const app_entry = &c.parsed.value.object.getPtr("artifacts").?.array.items[0].object.getPtr("app").?.array.items[0];
    app_entry.* = .{ .string = "." };
    // An arena: this made-up name leaves the installer's own bookkeeping unfinished.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, arena.allocator(), &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    _ = installer.install(&c) catch {};
    try testing.expect(exists(io, fx.p("Applications/Other.app/keep")));
}

/// Lets the fixture delete a tree that holds a read-only directory.
fn makeTreeWritable(io: std.Io, fx: *Fixture) void {
    malt.child.runOrFail(io, fx.arena.allocator(), &.{ "/bin/chmod", "-R", "u+rwx", fx.base }) catch {};
}

test "an upgrade whose new app would land through a link is refused while the old version is whole" {
    var fx = try Fixture.init("api_upgrade_link");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try seedBoxToBrokenDmg(io, &fx);
    // 2.0 names its app under a directory the user made a link to another place.
    const json_path = fx.p("cache/api/cask_box.json");
    const json = try test_io.readFileAbsoluteAlloc(io, a, json_path, 1 << 16);
    try putFile(io, json_path, try std.mem.replaceOwned(u8, a, json, "\"Box.app\"", "\"Sub/Box.app\""));
    try putFile(io, fx.p("outside/Sub-target/keep"), "keep");
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside/Sub-target"), fx.p("Applications/Sub"), .{});

    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    // The message names the link and says what was left alone.
    try testing.expect(std.mem.find(u8, captured.items, "Applications/Sub is a link") != null);
    try testing.expect(std.mem.find(u8, captured.items, "installed version is left in place") != null);
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
    try testing.expect(exists(io, fx.p("outside/Sub-target/keep")));
}

test "a refused API upgrade runs none of the outgoing version's uninstall steps" {
    var fx = try Fixture.init("api_upgrade_link_steps");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try seedBoxToBrokenDmg(io, &fx);
    {
        // The installed 1.0 stored a step that leaves a mark when it runs.
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        var c1 = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"box","name":["Box"],"version":"1.0","url":"https://example.invalid/box-1.0.zip","sha256":"no_check",
            \\ "artifacts":[{"app":["Box.app"]},
            \\  {"uninstall_preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/ran.mark"},"content":"x"}]}]}]}
        , null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, fx.p("Applications/Box.app"), null);
        // Without the stored step the test would pass for any ordering.
        var stored = (try cask.readFlightSteps(&db, testing.allocator, "box")) orelse return error.TestUnexpectedResult;
        defer stored.deinit();
        try testing.expectEqual(@as(usize, 1), stored.get(.uninstall_preflight).?.len);
    }
    const json_path = fx.p("cache/api/cask_box.json");
    const json = try test_io.readFileAbsoluteAlloc(io, a, json_path, 1 << 16);
    try putFile(io, json_path, try std.mem.replaceOwned(u8, a, json, "\"Box.app\"", "\"Sub/Box.app\""));
    try putFile(io, fx.p("outside/Sub-target/keep"), "keep");
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside/Sub-target"), fx.p("Applications/Sub"), .{});

    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    try testing.expect(std.mem.find(u8, captured.items, "installed version is left in place") != null);
    try testing.expect(!exists(io, fx.h("Library/ran.mark")));
}

const plain_nested_rb =
    \\cask "plain" do
    \\  version "2.0"
    \\  sha256 "{s}"
    \\  url "https://example.invalid/plain-2.0.zip"
    \\  app "Sub/Plain.app"
    \\end
;

test "a tap upgrade whose new app would land through a link is refused while the old version is whole" {
    const rig = try TapUpgradeRig.init("tap_upgrade_link", plain_nested_rb, "Sub/Plain.app");
    defer rig.deinit();
    const fx = &rig.fx;
    const io = rig.io();
    try enterPrefix(fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    try putFile(io, fx.p("outside/Sub-target/keep"), "keep");
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside/Sub-target"), fx.p("Applications/Sub"), .{});

    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "plain", &captured));
    try testing.expect(std.mem.find(u8, captured.items, "Applications/Sub is a link") != null);
    try testing.expect(std.mem.find(u8, captured.items, "installed version is left in place") != null);
    try testing.expect(exists(io, fx.p("Applications/Plain.app/Contents/MacOS/bin")));
    try testing.expect(exists(io, fx.p("outside/Sub-target/keep")));
}

test "uninstall leaves an app whose parent became a link and says so" {
    var fx = try Fixture.init("uninstall_parent_link");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("outside/Deep.app/Contents/keep"), "keep");
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside"), fx.p("Applications/Sub"), .{});
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
        defer c.deinit();
        try cask.recordInstall(&db, &c, fx.p("Applications/Sub/Deep.app"), null);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try malt.cli_uninstall.execute(&ctx, arena.allocator(), &.{ "--cask", "box" });

    try testing.expect(exists(io, fx.p("outside/Deep.app/Contents/keep")));
    try testing.expect(std.mem.find(u8, captured.items, "Left ") != null);
    try testing.expect(std.mem.find(u8, captured.items, "Sub/Deep.app in place") != null);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try testing.expect(!try cask.isInstalled(&db, "box"));
}

test "install, check and uninstall work when the app directory itself is a link" {
    var fx = try Fixture.init("appdir_is_link");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/Editor.app/Contents/MacOS/editor"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("elsewhere/apps"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("elsewhere/apps"), fx.p("Applications"), .{});
    const tgz = fx.p("cache/Cask/editor-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Editor.app" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]}]}
    , null);
    defer c.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    try installer.checkLinkConflicts(&c);
    const app = try installer.install(&c);
    defer testing.allocator.free(app);
    try cask.recordInstall(&db, &c, app, null);
    try testing.expect(exists(io, fx.p("elsewhere/apps/Editor.app/Contents/MacOS/editor")));
    try installer.uninstall("editor");
    try testing.expect(installer.leftInPlace() == null);
    try testing.expect(!exists(io, fx.p("elsewhere/apps/Editor.app")));
}

test "a link at the last component that cannot be removed is not written through (tarball)" {
    var fx = try Fixture.init("tar_last_link");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    defer makeTreeWritable(io, &fx);

    try putFile(io, fx.p("src/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("outside/keep"), "keep");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside"), fx.p("Applications/Editor.app"), .{});
    // A directory the user cannot write keeps the link from being deleted.
    try malt.child.runOrFail(io, fx.arena.allocator(), &.{ "/bin/chmod", "555", fx.p("Applications") });
    const tgz = fx.p("cache/Cask/editor-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Editor.app" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]}]}
    , null);
    defer c.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    try testing.expectError(cask.CaskError.InstallFailed, installer.install(&c));
    try testing.expect(!exists(io, fx.p("outside/Contents")));
    try testing.expect(exists(io, fx.p("outside/keep")));
}

test "a tarball install whose app name names the app directory leaves the other apps when a link then fails" {
    var fx = try Fixture.init("tar_dot_name_link_fail");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Other.app/keep"), "keep");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const tgz = fx.p("cache/Cask/editor-1.tar.gz");
    try runTar(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Editor.app" });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]},{"binary":["$APPDIR/Editor.app/Contents/MacOS/missing"],"target":"missing"}]}
    , null);
    defer c.deinit();
    // Parsing refuses this name; the install must not rely on that alone.
    const app_entry = &c.parsed.value.object.getPtr("artifacts").?.array.items[0].object.getPtr("app").?.array.items[0];
    app_entry.* = .{ .string = "." };
    // An arena: this made-up name leaves the installer's own bookkeeping unfinished.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, arena.allocator(), &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    _ = installer.install(&c) catch {};
    try testing.expect(exists(io, fx.p("Applications/Other.app/keep")));
}

test "a zip binary link that fails after the app copy leaves no file of the new version in the app path" {
    var fx = try Fixture.init("tar_link_fail_ro");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    defer makeTreeWritable(io, &fx);

    try putFile(io, fx.p("src/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("src/Editor.app/Contents/ro/data"), "locked");
    try malt.child.runOrFail(io, fx.arena.allocator(), &.{ "/bin/chmod", "555", fx.p("src/Editor.app/Contents/ro") });
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const tgz = fx.p("cache/Cask/editor-1.zip");
    try malt.child.runOrFail(io, fx.arena.allocator(), &.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", fx.p("src/Editor.app"), tgz });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1","url":"https://example.invalid/e.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]},{"binary":["$APPDIR/Editor.app/Contents/MacOS/missing"],"target":"missing"}]}
    , null);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    try testing.expectError(cask.CaskError.InstallFailed, installer.install(&c));
    // A read-only directory in the new bundle must not keep its files.
    try testing.expect(!exists(io, fx.p("Applications/Editor.app/Contents/ro/data")));
}

test "uninstall removes an app that holds a read-only directory" {
    var fx = try Fixture.init("uninstall_ro");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    defer makeTreeWritable(io, &fx);

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();
    const app_path = fx.p("Applications/Box.app");
    try putFile(io, fx.p("Applications/Box.app/Contents/ro/data"), "locked");
    try malt.child.runOrFail(io, fx.arena.allocator(), &.{ "/bin/chmod", "555", fx.p("Applications/Box.app/Contents/ro") });
    try cask.recordInstall(&db, &c, app_path, null);

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.uninstall("box");
    try testing.expect(!exists(io, app_path));
}

test "a cask that declares a preflight cannot install through a path with no flight sink" {
    // Every installer site must wire the sink; a silent pass here would let
    // upgrade or a tap install skip the gate the cask declared.
    var fx = try Fixture.init("no_sink");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();
    try putFile(io, fx.p("extract/Box.app/Contents/MacOS/box"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("Applications"));

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(cask.CaskError.PreflightFailed, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    try testing.expect(!exists(io, fx.p("Applications/Box.app")));
}

test "uninstall warns about a corrupt stored row and still removes the cask" {
    var fx = try Fixture.init("cli_uninstall_corrupt");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const app_path = fx.p("Applications/Bent.app");
    try test_io.cwd().createDirPath(io, app_path);
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"bent","name":["Bent"],"version":"1","url":"https://example.invalid/b.zip","artifacts":[{"app":["Bent.app"]}]}
        , null);
        defer c.deinit();
        try cask.recordInstall(&db, &c, app_path, null);
        try db.exec("UPDATE casks SET flight_steps = '{\"uninstall_preflight_steps\": [' WHERE token = 'bent';");
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer malt.output.endStderrCapture();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ };
    try malt.cli_uninstall.execute(&ctx, arena.allocator(), &.{"bent"});

    try testing.expect(std.mem.find(u8, captured.items, "could not read the flight steps stored for bent") != null);
    try testing.expect(!exists(io, app_path));
}

test "a flight phase outcome reaches --ndjson consumers as a post_install event" {
    var flog = malt.dsl.FallbackLog.init(testing.allocator);
    defer flog.deinit();
    flog.log(.{ .formula = "box", .reason = .sandbox_violation, .detail = "/etc/x", .loc = null });

    const prior = malt.output.isNdjson();
    malt.output.setNdjson(true);
    defer malt.output.setNdjson(prior);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    malt.output.beginStdoutCapture(testing.allocator, &out);
    defer malt.output.endStdoutCapture();
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &err);
    defer malt.output.endStderrCapture();

    try testing.expect(!malt.install_post_install.routeFlightOutcome(testing.allocator, &flog, "box", .uninstall_postflight, malt.install_sink.terminal));
    // The phase key is what tells one upgrade's several events apart.
    try testing.expect(std.mem.find(u8, out.items, "\"event\":\"post_install\",\"name\":\"box\",\"phase\":\"uninstall_postflight\",\"status\":\"fatal\"") != null);
    try testing.expect(std.mem.find(u8, out.items, "\"detail\":\"/etc/x\"") != null);
}

test "a rollback keeps the stored flight steps across its row swap" {
    // The synthetic cask a rollback installs declares nothing, and the
    // target version's own steps are not on record, so the row must carry
    // over what the current install stored or the later uninstall runs none.
    var fx = try Fixture.init("rollback");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    try putFile(io, fx.p("src/Box.app/Contents/MacOS/box"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/box-6.0.zip");
    try runTar(&.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", fx.p("src/Box.app"), zip });

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    // 6.0 installs and records its history row; the casks row then moves
    // on to a newer version, as an upgrade does.
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try cask.recordInstall(&db, &c, app_path, null);
    try db.exec("UPDATE casks SET version = '7.0' WHERE token = 'box';");

    // rollback's own installer has no sink: the stored steps are recorded,
    // never run, or a cask with a preflight could not be rolled back.
    installer.flight = null;
    try installer.reinstallFromHistory("box", "6.0");

    const info = (try cask.lookupInstalledChecked(&db, "box")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("6.0", info.version());
    var stored = (try cask.readFlightSteps(&db, testing.allocator, "box")) orelse return error.TestUnexpectedResult;
    defer stored.deinit();
    try testing.expectEqual(@as(usize, 1), stored.get(.uninstall_postflight).?.len);
}

test "a phase whose context cannot be built is reported as a failure, not an empty success" {
    var fx = try Fixture.init("ctx_oom");
    defer fx.deinit();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var installer = cask.CaskInstaller.init(std.Options.debug_io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = failing.allocator() };
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();

    try testing.expect(!installer.runFlight("box", "6.0", c.flight_steps.get(.preflight).?, null));
    try testing.expect(flog.hasFatal());
}

test "a preflight step that cannot write aborts the install before the app is placed" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // root ignores the mode
    var fx = try Fixture.init("pre_eacces");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();
    try putFile(io, fx.p("extract/Box.app/Contents/MacOS/box"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("Applications"));

    // A read-only $HOME/Library: the ROM dir the preflight makes cannot land.
    const lib = try fx.arena.allocator().printSentinel("{s}/Library", .{fx.home}, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(lib, 0o555));
    defer _ = std.c.chmod(lib, 0o755);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try testing.expectError(error.PreflightFailed, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    try testing.expect(flog.hasFatal());
    try testing.expect(!exists(io, fx.p("Applications/Box.app")));
}

test "a postflight step that cannot write fails the phase instead of passing its gate" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx = try Fixture.init("post_eacces");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var c = try cask.parseCaskWithMajor(testing.allocator, box_json, null);
    defer c.deinit();

    const lib = try fx.arena.allocator().printSentinel("{s}/Library", .{fx.home}, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(lib, 0o555));
    defer _ = std.c.chmod(lib, 0o755);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    try testing.expect(!installer.runFlight("box", "6.0", c.flight_steps.get(.postflight).?, null));
    try testing.expect(flog.hasFatal());
    try testing.expect(!exists(io, fx.h("Library/box.conf")));
}

test "an uninstall link that cannot be removed fails the uninstall phase" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx = try Fixture.init("uninst_eacces");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"box","name":["Box"],"version":"6.0","url":"https://example.invalid/box.zip","sha256":"no_check",
        \\ "artifacts":[{"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"libbox.dylib"},
        \\   "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libbox.dylib"},"uninstall":true}]}]}]}
    , null);
    defer c.deinit();

    // The link the postflight placed, in a directory that no longer lets it go.
    try test_io.cwd().createDirPath(io, fx.p("lib"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/box/6.0/libbox.dylib"), fx.p("lib/libbox.dylib"), .{});
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(fx.p("lib"), 0o555));
    defer _ = std.c.chmod(fx.p("lib"), 0o755);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flog = cask.FlightLog.init(testing.allocator);
    defer flog.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = .{ .log = &flog, .allocator = arena.allocator() };

    installer.runFlightUninstall("box", "6.0", c.flight_steps.get(.postflight).?);
    try testing.expect(flog.hasFatal());
    try testing.expect(linkExists(io, fx.p("lib/libbox.dylib")));
}

test "cask uninstall still clears postflight links after a preflight link will not go" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var fx = try Fixture.init("uninst_phases");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"box","name":["Box"],"version":"6.0","url":"https://example.invalid/box.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Box.app"]},
        \\  {"preflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"liba.dylib"},
        \\   "target":{"path":"{{HOMEBREW_PREFIX}}/lib/ro/liba.dylib"},"uninstall":true}]}]},
        \\  {"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"libb.dylib"},
        \\   "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libb.dylib"},"uninstall":true}]}]}]}
    , null);
    defer c.deinit();
    try cask.recordInstall(&db, &c, fx.p("Applications/Box.app"), null);
    var stored = (try cask.readFlightSteps(&db, testing.allocator, "box")) orelse return error.TestUnexpectedResult;
    defer stored.deinit();

    // Both links as the install left them; the preflight one can no longer go.
    try test_io.cwd().createDirPath(io, fx.p("lib/ro"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/box/6.0/liba.dylib"), fx.p("lib/ro/liba.dylib"), .{});
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/box/6.0/libb.dylib"), fx.p("lib/libb.dylib"), .{});
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(fx.p("lib/ro"), 0o555));
    defer _ = std.c.chmod(fx.p("lib/ro"), 0o755);

    var flight = malt.install_post_install.Flight.init(testing.allocator);
    defer flight.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.flight = flight.sink();

    var lines: Capture = .{};
    flight.runUninstallMode(&installer, "box", "6.0", &stored, lines.sink());
    try testing.expect(flight.log.hasFatal());
    try testing.expect(linkExists(io, fx.p("lib/ro/liba.dylib")));
    try testing.expect(!linkExists(io, fx.p("lib/libb.dylib")));
    // The cask is gone and the command succeeds: the leftover is a warning,
    // not an error line on an exit-0 run.
    try testing.expectEqual(@as(usize, 0), lines.errs);
    try testing.expect(lines.warns > 0);
}

test "a cask without flight steps stores NULL and installs as before" {
    var fx = try Fixture.init("plain");
    defer fx.deinit();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"plain","name":["Plain"],"version":"1","url":"https://example.invalid/p.zip","artifacts":[{"app":["P.app"]}]}
    , null);
    defer c.deinit();
    try cask.recordInstall(&db, &c, null, null);
    try testing.expect((try cask.readFlightSteps(&db, testing.allocator, "plain")) == null);
}

/// A zip artefact for `token` whose top-level entry is `<App>.app`, placed
/// where an upgrade's prefetch looks first, so the whole flow stays offline.
fn seedZipArtifact(fx: *Fixture, io: std.Io, token: []const u8, version: []const u8, app: []const u8) ![64]u8 {
    const a = fx.arena.allocator();
    const stage = try a.print("{s}/stage-{s}/{s}", .{ fx.base, version, app });
    try putFile(io, try a.print("{s}/Contents/MacOS/bin", .{stage}), version);
    const zip = try a.print("{s}/cache/Cask/{s}-{s}.zip", .{ fx.base, token, version });
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/ditto", "-c", "-k", test_io.path.dirname(stage).?, zip },
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.ZipFixtureFailed;
    const bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "upgrade runs the outgoing version's uninstall steps and the new version's postflight" {
    var fx = try Fixture.init("upgrade");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    // The appdir is pinned under the fixture so the swap never reaches the
    // real /Applications.
    const appdir = fx.p("Applications");
    const block = try a.allocSentinel(?[*:0]const u8, 2, null);
    block[0] = (try a.printSentinel("HOME={s}", .{fx.home}, 0)).ptr;
    block[1] = (try a.printSentinel("MALT_APPDIR={s}", .{appdir}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();

    const v1_json =
        \\{"token":"plain","name":["Plain"],"version":"1.0","url":"https://example.invalid/plain-1.0.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Plain.app"]},
        \\  {"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"libplain.1.0.dylib"},
        \\    "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libplain.1.dylib"},"uninstall":true}]}]},
        \\  {"uninstall_postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/plain.gone"},"content":"{{version}}"}]}]}]}
    ;
    // The installer stages under `<prefix>/tmp`, which `mt` creates at init.
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const sha = try seedZipArtifact(&fx, io, "plain", "2.0", "Plain.app");
    const v2_json = try a.print(
        \\{{"token":"plain","name":["Plain"],"version":"2.0","url":"https://example.invalid/plain-2.0.zip","sha256":"{s}",
        \\ "artifacts":[{{"app":["Plain.app"]}},
        \\  {{"postflight_steps":[{{"steps":[{{"type":"write","path":{{"base":"home","path":"Library/plain.conf"}},"content":"v={{{{version}}}}"}}]}}]}}]}}
    , .{sha});
    try putFile(io, fx.p("cache/api/cask_plain.json"), v2_json);

    // The installed version on disk and in the row, steps stored as install does.
    const old_app = try a.print("{s}/Plain.app", .{appdir});
    try putFile(io, try a.print("{s}/Contents/MacOS/bin", .{old_app}), "1.0");
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, v1_json, null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, old_app, null);
        // The link v1's postflight placed, as the install left it.
        try test_io.cwd().createDirPath(io, fx.p("lib"));
        try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/plain/1.0/libplain.1.0.dylib"), fx.p("lib/libplain.1.dylib"), .{});
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "plain" }) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    const gone = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.h("Library/plain.gone"), 64);
    defer testing.allocator.free(gone);
    try testing.expectEqualStrings("1.0", gone);
    const conf = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.h("Library/plain.conf"), 64);
    defer testing.allocator.free(conf);
    try testing.expectEqualStrings("v=2.0", conf);
    const placed = try test_io.readFileAbsoluteAlloc(io, testing.allocator, try a.print("{s}/Contents/MacOS/bin", .{old_app}), 64);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings("2.0", placed);
    // v1 asked for its link to go with it.
    try testing.expect(!linkExists(io, fx.p("lib/libplain.1.dylib")));
}

test "upgrade replaces a running app and runs its stored steps" {
    var fx = try Fixture.init("upgrade_running");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    const appdir = fx.p("Applications");
    const block = try a.allocSentinel(?[*:0]const u8, 2, null);
    block[0] = (try a.printSentinel("HOME={s}", .{fx.home}, 0)).ptr;
    block[1] = (try a.printSentinel("MALT_APPDIR={s}", .{appdir}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();

    const v1_json =
        \\{"token":"live","name":["Live"],"version":"1.0","url":"https://example.invalid/live-1.0.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Live.app"]},
        \\  {"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"liblive.1.0.dylib"},
        \\    "target":{"path":"{{HOMEBREW_PREFIX}}/lib/liblive.1.dylib"},"uninstall":true}]}]},
        \\  {"uninstall_preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/live.pre"},"content":"ran"}]}]}]}
    ;
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const sha = try seedZipArtifact(&fx, io, "live", "2.0", "Live.app");
    try putFile(io, fx.p("cache/api/cask_live.json"), try a.print(
        \\{{"token":"live","name":["Live"],"version":"2.0","url":"https://example.invalid/live-2.0.zip","sha256":"{s}","artifacts":[{{"app":["Live.app"]}}]}}
    , .{sha}));

    const old_app = try a.print("{s}/Live.app", .{appdir});
    const exe = try a.print("{s}/Contents/MacOS/live", .{old_app});
    try putFile(io, exe, "");
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, v1_json, null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, old_app, null);
        try test_io.cwd().createDirPath(io, fx.p("lib"));
        try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/live/1.0/liblive.1.0.dylib"), fx.p("lib/liblive.1.dylib"), .{});
    }

    // What `isAppRunning` sees: a process whose command line names the bundle.
    var child = try std.process.spawn(io, .{ .argv = &.{ "/usr/bin/tail", "-f", exe }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io); // kill also reaps

    var tries: usize = 0;
    while (tries < 300 and !cask.CaskInstaller.isAppRunningPub(io, old_app)) : (tries += 1) {}
    try testing.expect(cask.CaskInstaller.isAppRunningPub(io, old_app));

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(true);
    defer malt.output.setQuiet(prior_quiet);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    try malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "live" });

    try testing.expect(cask.CaskInstaller.isAppRunningPub(io, old_app));
    try testing.expect(!linkExists(io, fx.p("lib/liblive.1.dylib")));
    try testing.expect(exists(io, fx.h("Library/live.pre")));
    const placed = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Live.app/Contents/MacOS/bin"), 64);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings("2.0", placed);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try testing.expectEqualStrings("2.0", (try cask.lookupInstalledChecked(&db, "live")).?.version());
}

test "uninstall --dry-run runs no stored step; the real run drops the declared symlink" {
    var fx = try Fixture.init("uninstall_symlink");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const json =
        \\{"token":"box","name":["Box"],"version":"6.0","url":"https://example.invalid/box.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Box.app"]},
        \\  {"postflight_steps":[{"steps":[
        \\    {"type":"symlink","source":{"base":"staged_path","path":"libbox.6.0.dylib"},"target":{"path":"{{HOMEBREW_PREFIX}}/lib/libbox.6.dylib"},"uninstall":true},
        \\    {"type":"symlink","source":{"base":"staged_path","path":"box"},"target":{"path":"{{HOMEBREW_PREFIX}}/share/box"}}]}]},
        \\  {"uninstall_preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/box.pre"},"content":"ran"}]}]}]}
    ;
    const app_path = fx.p("Applications/Box.app");
    try putFile(io, fx.p("Applications/Box.app/Contents/MacOS/box"), "bin");
    try putFile(io, fx.p("Caskroom/box/6.0/libbox.6.0.dylib"), "lib");
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c = try cask.parseCaskWithMajor(testing.allocator, json, null);
        defer c.deinit();
        try cask.recordInstall(&db, &c, app_path, null);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var flog = cask.FlightLog.init(testing.allocator);
        defer flog.deinit();
        var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
        installer.flight = .{ .log = &flog, .allocator = arena.allocator() };
        try testing.expect(installer.runFlight("box", "6.0", c.flight_steps.get(.postflight).?, null));
    }
    try testing.expect(linkExists(io, fx.p("lib/libbox.6.dylib")));

    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    // Stored steps are recorded side effects, not checks: a preview that ran
    // them would change the system it only claims to describe.
    {
        malt.output.setDryRun(true);
        defer malt.output.setDryRun(false);
        try malt.cli_uninstall.execute(&ctx, testing.allocator, &.{ "--cask", "box" });
        try testing.expect(!exists(io, fx.h("Library/box.pre")));
        try testing.expect(linkExists(io, fx.p("lib/libbox.6.dylib")));
        try testing.expect(exists(io, app_path));
    }

    try malt.cli_uninstall.execute(&ctx, testing.allocator, &.{ "--cask", "box" });

    // The preflight the preview skipped is live, so the check above is not vacuous.
    try testing.expect(exists(io, fx.h("Library/box.pre")));
    try testing.expect(!exists(io, app_path));
    try testing.expect(!linkExists(io, fx.p("lib/libbox.6.dylib")));
    // Declared without `uninstall`: upstream leaves it, so does malt.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(io, fx.p("share/box"), &buf);
}

// --- routed tap-cask upgrade over a loopback forge ---------------------------

const net = std.Io.net;
const head_sha = "0123456789abcdef0123456789abcdef01234567";

/// A gitea-shaped forge on loopback: answers the HEAD probe and serves one
/// cask `.rb`; anything else 404s. Runs until a connection carrying no
/// request (the test's knock) tells it the client is done.
const Forge = struct {
    io: std.Io,
    listener: *net.Server,
    rb: []const u8,

    fn serve(f: *Forge) void {
        while (true) {
            const stream = f.listener.accept(f.io) catch return;
            defer stream.close(f.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var wbuf: [16 * 1024]u8 = undefined;
            var reader = stream.reader(f.io, &rbuf);
            var writer = stream.writer(f.io, &wbuf);
            var srv = std.http.Server.init(&reader.interface, &writer.interface);
            // A connection carrying no request is the knock: the test is done.
            var req = srv.receiveHead() catch return;
            const target = req.head.target;
            // One request per connection: an idle kept-alive one would park
            // this single-threaded server and stall the next client's dial.
            if (std.mem.find(u8, target, "/api/v1/repos/grp/tap/commits") != null) {
                req.respond("[{\"sha\":\"" ++ head_sha ++ "\"}]", .{ .keep_alive = false }) catch {};
            } else if (std.mem.endsWith(u8, target, "/Casks/plain.rb")) {
                req.respond(f.rb, .{ .keep_alive = false }) catch {};
            } else {
                req.respond("", .{ .status = .not_found, .keep_alive = false }) catch {};
            }
        }
    }

    fn knock(io: std.Io, port: u16) void {
        var addr = net.IpAddress.parseIp4("127.0.0.1", port) catch return;
        const s = addr.connect(io, .{ .mode = .stream }) catch return;
        s.close(io);
    }
};

/// The pieces every routed-upgrade test shares: a prefix whose appdir is
/// pinned inside it, a loopback forge, a tap row aimed at it, and `plain`
/// 1.0 installed from that tap with its flight steps stored.
const TapUpgradeRig = struct {
    fx: Fixture,
    threaded: std.Io.Threaded,
    environ: std.process.Environ,
    listener: net.Server,
    forge: Forge,
    thread: std.Thread,
    port: u16,

    fn init(tag: []const u8, comptime rb_fmt: []const u8, zip_app: []const u8) !*TapUpgradeRig {
        const rig = try testing.allocator.create(TapUpgradeRig);
        errdefer testing.allocator.destroy(rig);
        rig.fx = try Fixture.init(tag);
        const a = rig.fx.arena.allocator();
        const appdir = rig.fx.p("Applications");
        const block = try a.allocSentinel(?[*:0]const u8, 2, null);
        block[0] = (try a.printSentinel("HOME={s}", .{rig.fx.home}, 0)).ptr;
        block[1] = (try a.printSentinel("MALT_APPDIR={s}", .{appdir}, 0)).ptr;
        rig.environ = .{ .block = .{ .slice = block } };
        rig.threaded = .init(testing.allocator, .{ .environ = rig.environ });
        const io_ = rig.threaded.io();

        var addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
        rig.listener = try addr.listen(io_, .{ .reuse_address = true });
        rig.port = rig.listener.socket.address.getPort();

        // The 2.0 artefact is digest-pinned and already cached, so the
        // forge never has to serve bytes and the prefetch is a cache hit.
        try test_io.cwd().createDirPath(io_, rig.fx.p("tmp"));
        const sha = try seedZipArtifact(&rig.fx, io_, "plain", "2.0", zip_app);
        rig.forge = .{ .io = io_, .listener = &rig.listener, .rb = try a.print(rb_fmt, .{sha}) };
        rig.thread = try std.Thread.spawn(.{}, Forge.serve, .{&rig.forge});

        const v1_json =
            \\{"token":"plain","name":["Plain"],"version":"1.0","url":"https://example.invalid/plain-1.0.zip","sha256":"no_check",
            \\ "artifacts":[{"app":["Plain.app"]},
            \\  {"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"libplain.1.0.dylib"},
            \\    "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libplain.1.dylib"},"uninstall":true}]}]},
            \\  {"uninstall_postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/plain.gone"},"content":"{{version}}"}]}]}]}
        ;
        const old_app = try a.print("{s}/Plain.app", .{appdir});
        try putFile(io_, try a.print("{s}/Contents/MacOS/bin", .{old_app}), "1.0");
        try test_io.cwd().createDirPath(io_, rig.fx.p("db"));
        var db = try sqlite.Database.open(rig.fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        const host = try a.print("http://127.0.0.1:{d}", .{rig.port});
        try malt.tap.addWithForge(&db, "grp/tap", "grp", "tap", host, .gitea, head_sha);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, v1_json, null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, old_app, "grp/tap");
        try test_io.cwd().createDirPath(io_, rig.fx.p("lib"));
        try std.Io.Dir.symLinkAbsolute(io_, rig.fx.p("Caskroom/plain/1.0/libplain.1.0.dylib"), rig.fx.p("lib/libplain.1.dylib"), .{});
        return rig;
    }

    fn io(rig: *TapUpgradeRig) std.Io {
        return rig.threaded.io();
    }

    fn deinit(rig: *TapUpgradeRig) void {
        Forge.knock(rig.io(), rig.port);
        rig.thread.join();
        rig.listener.deinit(rig.io());
        rig.threaded.deinit();
        rig.fx.deinit();
        testing.allocator.destroy(rig);
    }
};

// The artefact is digest-pinned and pre-cached, so its URL is never dialled.
const plain_rb =
    \\cask "plain" do
    \\  version "2.0"
    \\  sha256 "{s}"
    \\  url "https://example.invalid/plain-2.0.zip"
    \\  app "Plain.app"
    \\end
;

test "a tap-routed upgrade replaces a running app and runs its stored steps" {
    const rig = try TapUpgradeRig.init("tap_upgrade", plain_rb, "Plain.app");
    defer rig.deinit();
    const io = rig.io();
    var fx = &rig.fx;
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");

    const old_app = fx.p("Applications/Plain.app");
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/tail", "-f", fx.p("Applications/Plain.app/Contents/MacOS/bin") },
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var tries: usize = 0;
    while (tries < 300 and !cask.CaskInstaller.isAppRunningPub(io, old_app)) : (tries += 1) {}
    try testing.expect(cask.CaskInstaller.isAppRunningPub(io, old_app));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "plain" }) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try testing.expect(cask.CaskInstaller.isAppRunningPub(io, old_app));
    const gone = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.h("Library/plain.gone"), 64);
    defer testing.allocator.free(gone);
    try testing.expectEqualStrings("1.0", gone);
    try testing.expect(!linkExists(io, fx.p("lib/libplain.1.dylib")));
    const placed = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Plain.app/Contents/MacOS/bin"), 64);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings("2.0", placed);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    const row = (try cask.lookupInstalledChecked(&db, "plain")).?;
    try testing.expectEqualStrings("2.0", row.version());
    try testing.expectEqualStrings("grp/tap", row.tap().?);
}

test "a tap-routed upgrade whose install fails puts the old version back" {
    // The 2.0 payload names the wrong bundle, so placement fails after the
    // old version is already gone.
    const rig = try TapUpgradeRig.init("tap_upgrade_restore", plain_rb, "Other.app");
    defer rig.deinit();
    const io = rig.io();
    var fx = &rig.fx;
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");

    // What a real 1.0 install leaves behind for a restore: its history row
    // and its digest-pinned artefact in the cache.
    const sha1 = try seedZipArtifact(fx, io, "plain", "1.0", "Plain.app");
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try cask.recordCaskVersion(&db, "plain", "1.0", "https://example.invalid/plain-1.0.zip", &sha1, "zip", fx.p("cache/Cask/plain-1.0.zip"));
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    const outcome = blk: {
        // ditto reports the missing bundle on the inherited stderr; park
        // fd 2 on /dev/null only for the call so the runner's output stays
        // clean and the assert below still speaks.
        const saved = std.c.dup(std.posix.STDERR_FILENO);
        if (saved < 0) return error.Unexpected;
        defer _ = std.c.close(saved);
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
        if (devnull < 0) return error.Unexpected;
        defer _ = std.c.close(devnull);
        if (std.c.dup2(devnull, std.posix.STDERR_FILENO) < 0) return error.Unexpected;
        defer _ = std.c.dup2(saved, std.posix.STDERR_FILENO);
        break :blk malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "plain" });
    };
    try testing.expectError(error.Aborted, outcome);
    try testing.expect(std.mem.find(u8, captured.items, "plain 1.0 is back in place") != null);

    const bin = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Plain.app/Contents/MacOS/bin"), 64);
    defer testing.allocator.free(bin);
    try testing.expectEqualStrings("1.0", bin);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    const row = (try cask.lookupInstalledChecked(&db, "plain")).?;
    try testing.expectEqualStrings("1.0", row.version());
    try testing.expectEqualStrings("grp/tap", row.tap().?);
}

test "uninstall --force or --dry-run still refuses a running app before any stored step acts" {
    var fx = try Fixture.init("uninstall_force_running");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const json =
        \\{"token":"live","name":["Live"],"version":"1.0","url":"https://example.invalid/live.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Live.app"]},
        \\  {"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"liblive.1.0.dylib"},
        \\    "target":{"path":"{{HOMEBREW_PREFIX}}/lib/liblive.1.dylib"},"uninstall":true}]}]},
        \\  {"uninstall_preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/live.pre"},"content":"ran"}]}]}]}
    ;
    const app_path = fx.p("Applications/Live.app");
    const exe = fx.p("Applications/Live.app/Contents/MacOS/live");
    try putFile(io, exe, "");
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c = try cask.parseCaskWithMajor(testing.allocator, json, null);
        defer c.deinit();
        try cask.recordInstall(&db, &c, app_path, null);
        try test_io.cwd().createDirPath(io, fx.p("lib"));
        try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/live/1.0/liblive.1.0.dylib"), fx.p("lib/liblive.1.dylib"), .{});
    }
    var child = try std.process.spawn(io, .{ .argv = &.{ "/usr/bin/tail", "-f", exe }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io); // kill also reaps

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(true);
    defer malt.output.setQuiet(prior_quiet);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    // `--force` overrides dependents; it never removed a live app, and now
    // it does not run the stored phases on one either.
    try testing.expectError(error.Aborted, malt.cli_uninstall.execute(&ctx, testing.allocator, &.{ "--cask", "--force", "live" }));
    // A preview must give the answer the real run would, not "would uninstall".
    malt.output.setDryRun(true);
    defer malt.output.setDryRun(false);
    try testing.expectError(error.Aborted, malt.cli_uninstall.execute(&ctx, testing.allocator, &.{ "--cask", "live" }));

    try testing.expect(linkExists(io, fx.p("lib/liblive.1.dylib")));
    try testing.expect(!exists(io, fx.h("Library/live.pre")));
    try testing.expect(exists(io, exe));
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try testing.expect(try cask.isInstalled(&db, "live"));
}

test "rollback runs the outgoing version's uninstall steps and drops its declared symlink" {
    var fx = try Fixture.init("rollback_phases");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    const appdir = fx.p("Applications");
    const block = try a.allocSentinel(?[*:0]const u8, 2, null);
    block[0] = (try a.printSentinel("HOME={s}", .{fx.home}, 0)).ptr;
    block[1] = (try a.printSentinel("MALT_APPDIR={s}", .{appdir}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();

    // 2.0 is installed with steps on record; 1.0 is in history with its
    // artefact cached, which is all a rollback needs.
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const sha1 = try seedZipArtifact(&fx, io, "plain", "1.0", "Plain.app");
    const v2_json =
        \\{"token":"plain","name":["Plain"],"version":"2.0","url":"https://example.invalid/plain-2.0.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Plain.app"]},
        \\  {"postflight_steps":[{"steps":[{"type":"symlink","source":{"base":"staged_path","path":"libplain.{{version}}.dylib"},
        \\    "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libplain.dylib"},"uninstall":true}]}]},
        \\  {"uninstall_postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/plain.gone"},"content":"{{version}}"}]}]}]}
    ;
    const app = try a.print("{s}/Plain.app", .{appdir});
    try putFile(io, try a.print("{s}/Contents/MacOS/bin", .{app}), "2.0");
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c2 = try cask.parseCaskWithMajor(testing.allocator, v2_json, null);
        defer c2.deinit();
        try cask.recordInstall(&db, &c2, app, null);
        try cask.recordCaskVersion(&db, "plain", "1.0", "https://example.invalid/plain-1.0.zip", &sha1, "zip", fx.p("cache/Cask/plain-1.0.zip"));
        // The link 2.0's postflight placed, as the install left it.
        try test_io.cwd().createDirPath(io, fx.p("lib"));
        try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/plain/2.0/libplain.2.0.dylib"), fx.p("lib/libplain.dylib"), .{});
    }

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(true);
    defer malt.output.setQuiet(prior_quiet);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    try malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0" });

    // A later uninstall would expand the source with 1.0 and never match
    // this link, so it has to go now, while 2.0 is the version leaving.
    try testing.expect(!linkExists(io, fx.p("lib/libplain.dylib")));
    const gone = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.h("Library/plain.gone"), 64);
    defer testing.allocator.free(gone);
    try testing.expectEqualStrings("2.0", gone);
    const bin = try test_io.readFileAbsoluteAlloc(io, testing.allocator, try a.print("{s}/Contents/MacOS/bin", .{app}), 64);
    defer testing.allocator.free(bin);
    try testing.expectEqualStrings("1.0", bin);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try testing.expectEqualStrings("1.0", (try cask.lookupInstalledChecked(&db, "plain")).?.version());
}

test "rollback to the current version with its app gone restores it without replaying uninstall steps" {
    var fx = try Fixture.init("rollback_lost_app");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    const appdir = fx.p("Applications");
    const block = try a.allocSentinel(?[*:0]const u8, 2, null);
    block[0] = (try a.printSentinel("HOME={s}", .{fx.home}, 0)).ptr;
    block[1] = (try a.printSentinel("MALT_APPDIR={s}", .{appdir}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();

    // The failed upgrade already ran 1.0's uninstall steps and removed the
    // app; the row is back at 1.0 and the cached archive is all that is left.
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const sha1 = try seedZipArtifact(&fx, io, "plain", "1.0", "Plain.app");
    const json =
        \\{"token":"plain","name":["Plain"],"version":"1.0","url":"https://example.invalid/plain-1.0.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Plain.app"]},
        \\  {"uninstall_preflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/plain.pre"},"content":"ran"}]}]},
        \\  {"uninstall_postflight_steps":[{"steps":[{"type":"write","path":{"base":"home","path":"Library/plain.post"},"content":"ran"}]}]}]}
    ;
    const app = try a.print("{s}/Plain.app", .{appdir});
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, json, null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, app, null);
        try cask.recordCaskVersion(&db, "plain", "1.0", "https://example.invalid/plain-1.0.zip", &sha1, "zip", fx.p("cache/Cask/plain-1.0.zip"));
    }

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(true);
    defer malt.output.setQuiet(prior_quiet);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    try malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0" });

    const bin = try test_io.readFileAbsoluteAlloc(io, testing.allocator, try a.print("{s}/Contents/MacOS/bin", .{app}), 64);
    defer testing.allocator.free(bin);
    try testing.expectEqualStrings("1.0", bin);
    // Nothing is leaving, so no stored step has a version to remove: a
    // postflight step would undo what was just put back.
    try testing.expect(!exists(io, fx.h("Library/plain.pre")));
    try testing.expect(!exists(io, fx.h("Library/plain.post")));
}

/// A `plain` 1.0 row whose app is gone and whose cached archive is the only
/// copy left: `tap` and `no_check` choose the kind of cask. Returns the app path.
fn seedLostPlain(fx: *Fixture, io: std.Io, tap: ?[]const u8, no_check: bool) ![]const u8 {
    const a = fx.arena.allocator();
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const sha1 = try seedZipArtifact(fx, io, "plain", "1.0", "Plain.app");
    const app = try a.print("{s}/Applications/Plain.app", .{fx.base});
    const json = try a.print(
        \\{{"token":"plain","name":["Plain"],"version":"1.0","url":"https://example.invalid/plain-1.0.zip","sha256":"{s}","artifacts":[{{"app":["Plain.app"]}}]}}
    , .{if (no_check) "no_check" else &sha1});
    try test_io.cwd().createDirPath(io, fx.p("db"));
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    try schema.initSchema(&db);
    var c1 = try cask.parseCaskWithMajor(testing.allocator, json, null);
    defer c1.deinit();
    try cask.recordInstall(&db, &c1, app, tap);
    try cask.recordCaskVersion(&db, "plain", "1.0", c1.url, c1.sha256, "zip", fx.p("cache/Cask/plain-1.0.zip"));
    return app;
}

fn lostPlainEnviron(fx: *Fixture) !std.process.Environ {
    const a = fx.arena.allocator();
    const block = try a.allocSentinel(?[*:0]const u8, 2, null);
    block[0] = (try a.printSentinel("HOME={s}", .{fx.home}, 0)).ptr;
    block[1] = (try a.printSentinel("MALT_APPDIR={s}/Applications", .{fx.base}, 0)).ptr;
    return .{ .block = .{ .slice = block } };
}

test "rollback of an unpinned tap cask needs --allow-unpinned and warns when it has it" {
    var fx = try Fixture.init("rollback_unpinned_tap");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const environ = try lostPlainEnviron(&fx);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    const app = try seedLostPlain(&fx, io, "grp/tap", true);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };

    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &err_buf);
    defer malt.output.endStderrCapture();

    // Refused before anything changes, and the flag is named.
    try testing.expectError(error.Aborted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "--allow-unpinned") != null);
    try testing.expect(!exists(io, app));
    // The preview answers like the real run.
    try testing.expectError(error.Aborted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0", "--dry-run" }));

    // With the flag the gate opens and the warning shows. An unpinned image is
    // fetched again, so the offline run stops at the download, past the gate.
    err_buf.clearRetainingCapacity();
    try testing.expectError(error.Aborted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0", "--allow-unpinned" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "not checksum-verified") != null);
    try testing.expect(std.mem.find(u8, err_buf.items, "pass --allow-unpinned") == null);
}

test "rollback of an unpinned API cask needs no flag" {
    var fx = try Fixture.init("rollback_unpinned_api");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const environ = try lostPlainEnviron(&fx);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    _ = try seedLostPlain(&fx, io, null, true);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &err_buf);
    defer malt.output.endStderrCapture();

    // An API cask installs unpinned today, so rolling back to it is no new
    // risk: the run reaches the (offline) download with no refusal.
    try testing.expectError(error.Aborted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "--allow-unpinned") == null);
    try testing.expect(std.mem.find(u8, err_buf.items, "failed to reinstall plain 1.0") != null);
}

test "the put-back of a failed upgrade restores an unpinned tap cask with no flag" {
    var fx = try Fixture.init("putback_unpinned_tap");
    defer fx.deinit();
    const environ = try lostPlainEnviron(&fx);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    _ = try seedLostPlain(&fx, io, "grp/tap", true);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &err_buf);
    defer malt.output.endStderrCapture();

    // The rollback gate is not in this path: gating it would leave the user
    // with no app. Offline, it goes on to the download and fails there, with no refusal.
    var installer = cask.CaskInstaller.init(io, environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.put_back = true;
    try testing.expectError(error.DownloadFailed, installer.reinstallFromHistory("plain", "1.0"));
    try testing.expect(std.mem.find(u8, err_buf.items, "--allow-unpinned") == null);
}

test "a failed put-back of an unpinned tap cask prints a command rollback accepts" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_putback_hint", plain_dmg_rb, "Plain.app");
    defer rig.deinit();
    const fx = &rig.fx;
    const io = rig.io();
    try enterPrefix(fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const zip = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("cache/Cask/plain-2.0.zip"), 1 << 20);
    defer testing.allocator.free(zip);
    try putFile(io, fx.p("cache/Cask/plain-2.0.dmg"), zip);
    try seedBrokenDmgHistory(io, fx, "plain", "1.0");
    // 1.0 has no digest, and an http origin is refused fast, so the put-back fails with no network.
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try db.exec("UPDATE cask_versions SET sha256 = 'no_check', url = 'http://127.0.0.1:9/plain-1.0.dmg' WHERE token = 'plain';");
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "plain", &captured));
    // Without the flag, rollback refuses the very command that is printed.
    try testing.expect(std.mem.find(u8, captured.items, "run `mt rollback --cask plain --to '1.0' --allow-unpinned`") != null);
}

/// Runs `mt upgrade --cask <token> --dry-run` and captures its output.
fn captureDryRun(ctx: *const malt.app_ctx.AppCtx, token: []const u8, captured: *std.ArrayList(u8)) !void {
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    return malt.upgrade.execute(ctx, testing.allocator, &.{ "--cask", token, "--dry-run" });
}

test "an API cask moving backward prints an undo command rollback accepts" {
    var fx = try Fixture.init("api_backward_hint");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const environ = try lostPlainEnviron(&fx);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c3 = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"box","name":["Box"],"version":"3.0","url":"https://example.invalid/box-3.0.zip","sha256":"no_check","artifacts":[{"app":["Box.app"]}]}
        , null);
        defer c3.deinit();
        try cask.recordInstall(&db, &c3, fx.p("Applications/Box.app"), null);
        try cask.recordCaskVersion(&db, "box", "3.0", c3.url, c3.sha256, "zip", fx.p("cache/Cask/box-3.0.zip"));
    }
    // The newest the API offers is older than what is installed.
    try putFile(io, try a.dupe(u8, fx.p("cache/api/cask_box.json")),
        \\{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.zip","sha256":"no_check","artifacts":[{"app":["Box.app"]}]}
    );

    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try captureDryRun(&ctx, "box", &captured);
    // Without --cask, a formula of the same name would be rolled back.
    try testing.expect(std.mem.find(u8, captured.items, "`mt rollback --cask box`") != null);
}

test "a tap cask moving backward prints an undo command with the flag rollback asks for" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_backward_hint", plain_rb, "Plain.app");
    defer rig.deinit();
    const fx = &rig.fx;
    const io = rig.io();
    try enterPrefix(fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        // 3.0 is installed with no digest; the tap offers 2.0.
        try db.exec("UPDATE casks SET version = '3.0';");
        try cask.recordCaskVersion(&db, "plain", "3.0", "https://example.invalid/plain-3.0.zip", "no_check", "zip", fx.p("cache/Cask/plain-3.0.zip"));
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try captureDryRun(&ctx, "plain", &captured);
    try testing.expect(std.mem.find(u8, captured.items, "`mt rollback --cask plain --allow-unpinned`") != null);
}

fn mountSmallVolume(io: std.Io, fx: *Fixture, sub: []const u8) !void {
    const a = fx.arena.allocator();
    const at = fx.p(sub);
    try test_io.cwd().createDirPath(io, at);
    const image = try a.print("{s}/{s}.small.dmg", .{ fx.base, sub });
    try malt.child.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "smallapps", image });
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const report = try malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", at, image });
        if (report.code == 0) return;
        _ = malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "detach", at, "-quiet", "-force" }) catch {};
        if (attempt == 4) return error.SmallVolumeAttachFailed;
        try io.sleep(.fromMilliseconds(@as(i64, 250) << @intCast(attempt)), .awake);
    }
}

test "a restore of a tarball cask that fails halfway leaves no app for the next run to call installed" {
    try restoreOntoFullVolume("rollback_tarball_partial", "tar.gz", "tar_gz");
}

test "a restore of a zip cask that fails halfway leaves no app for the next run to call installed" {
    try restoreOntoFullVolume("rollback_zip_partial", "zip", "zip");
}

fn restoreOntoFullVolume(name: []const u8, ext: []const u8, tag: []const u8) !void {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init(name);
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const environ = try lostPlainEnviron(&fx);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try mountSmallVolume(io, &fx, "Applications");
    defer _ = malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "detach", fx.p("Applications"), "-quiet", "-force" }) catch {};

    // An 8 MB app cannot be copied onto the 4 MB apps volume.
    const stage = try a.print("{s}/stage/Plain.app/Contents/MacOS", .{fx.base});
    try test_io.cwd().createDirPath(io, stage);
    const big = try a.alloc(u8, 8 << 20);
    @memset(big, 0);
    try putFile(io, try a.print("{s}/bin", .{stage}), big);
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const tgz = try a.dupe(u8, fx.p(try a.print("cache/Cask/plain-1.0.{s}", .{ext})));
    if (std.mem.eql(u8, ext, "zip")) {
        try malt.child.runOrFail(io, a, &.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", try a.print("{s}/stage/Plain.app", .{fx.base}), tgz });
    } else {
        try malt.child.runOrFail(io, a, &.{ "/usr/bin/tar", "-czf", tgz, "-C", try a.print("{s}/stage", .{fx.base}), "Plain.app" });
    }
    const bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, tgz, 1 << 20);
    defer testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const sha = std.fmt.bytesToHex(digest, .lower);
    const app = try a.print("{s}/Applications/Plain.app", .{fx.base});
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, try a.print(
            \\{{"token":"plain","name":["Plain"],"version":"1.0","url":"https://example.invalid/plain-1.0.{s}","sha256":"{s}","artifacts":[{{"app":["Plain.app"]}}]}}
        , .{ ext, sha }), null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, app, null);
        try cask.recordCaskVersion(&db, "plain", "1.0", c1.url, c1.sha256, tag, tgz);
    }

    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = environ, .offline = true };
    var err_buf: std.ArrayList(u8) = .empty;
    defer err_buf.deinit(testing.allocator);
    malt.output.beginStderrCapture(testing.allocator, &err_buf);
    defer malt.output.endStderrCapture();

    try testing.expectError(error.Aborted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0" }));
    try testing.expect(!exists(io, app));
    // A truncated bundle at the recorded path would make this run answer "already at".
    try testing.expectError(error.Aborted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "plain", "--to", "1.0" }));
    try testing.expect(std.mem.find(u8, err_buf.items, "already at") == null);
}

/// Seeds box 1.0 (a zip in history) as installed and serves 2.0 as a
/// cached file that is not a disk image, so the 2.0 attach fails at once.
fn seedBoxToBrokenDmg(io: std.Io, fx: *Fixture) !void {
    return seedBoxToDmg(io, fx, "not a disk image");
}

fn seedBoxToDmg(io: std.Io, fx: *Fixture, dmg_bytes: []const u8) !void {
    const a = fx.arena.allocator();
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const sha1 = try seedBoxZip(io, fx, "1.0");
    const app_path = fx.p("Applications/Box.app");
    try putFile(io, fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCaskWithMajor(testing.allocator, try a.print(
            \\{{"token":"box","name":["Box"],"version":"1.0","url":"https://example.invalid/box-1.0.zip","sha256":"{s}","artifacts":[{{"app":["Box.app"]}}]}}
        , .{sha1}), null);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, app_path, null);
        try cask.recordCaskVersion(&db, "box", "1.0", c1.url, c1.sha256, "zip", fx.p("cache/Cask/box-1.0.zip"));
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(dmg_bytes, &digest, .{});
    try putFile(io, fx.p("cache/Cask/box-2.0.dmg"), dmg_bytes);
    try putFile(io, fx.p("cache/api/cask_box.json"), try a.print(
        \\{{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.dmg","sha256":"{s}","artifacts":[{{"app":["Box.app"]}}]}}
    , .{std.fmt.bytesToHex(digest, .lower)}));
}

/// Makes `version` in history a file that is not a disk image, so a
/// put-back of it runs a real attach and hdiutil refuses the image.
fn seedBrokenDmgHistory(io: std.Io, fx: *Fixture, token: []const u8, version: []const u8) !void {
    return seedDmgHistory(io, fx, token, version, "not a disk image");
}

fn seedDmgHistory(io: std.Io, fx: *Fixture, token: []const u8, version: []const u8, bytes: []const u8) !void {
    const a = fx.arena.allocator();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const sha = std.fmt.bytesToHex(digest, .lower);
    const cache_path = try a.print("{s}/cache/Cask/{s}-{s}.dmg", .{ fx.base, token, version });
    try putFile(io, cache_path, bytes);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    // The insert keeps an existing row, so the old artefact must go first.
    try db.exec(try a.printSentinel("DELETE FROM cask_versions WHERE token='{s}' AND version='{s}';", .{ token, version }, 0));
    try cask.recordCaskVersion(&db, token, version, try a.print("https://example.invalid/{s}-{s}.dmg", .{ token, version }), &sha, "dmg", cache_path);
}

/// Runs `mt upgrade <args>` with a Ctrl-C at the 2.0 attach, which is
/// poll `polls` of the interrupt flag. Output goes to `captured`.
fn runCtrlCUpgrade(fx: *Fixture, io: std.Io, args: []const []const u8, polls: usize, captured: *std.ArrayList(u8)) !void {
    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    malt.signals.armInterruptAfterForTest(polls);
    defer malt.signals.armInterruptAfterForTest(0);

    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    return malt.upgrade.execute(&ctx, arena.allocator(), args);
}

/// A Ctrl-C is not a failure: the run puts 1.0 back and must not exit
/// non-zero or name box as failed.
fn expectCtrlCUpgradeKeepsOldVersion(tag: []const u8, args: []const []const u8, polls: usize) !void {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init(tag);
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try seedBoxToBrokenDmg(io, &fx);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    runCtrlCUpgrade(&fx, io, args, polls, &captured) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try testing.expect(std.mem.find(u8, captured.items, "Interrupted.\n") != null);
    try testing.expect(std.mem.find(u8, captured.items, "box 1.0 is back in place") != null);
    try testing.expect(std.mem.find(u8, captured.items, "failed to upgrade") == null);
    try testing.expect(std.mem.find(u8, captured.items, "Failed") == null);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    const info = (try cask.lookupInstalledChecked(&db, "box")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1.0", info.version());
}

test "a Ctrl-C during a named cask upgrade puts the old version back and is not a failure" {
    // One loop-top poll, then the check after the attach.
    try expectCtrlCUpgradeKeepsOldVersion("upgrade_irq_named", &.{ "--cask", "box" }, 2);
}

test "a Ctrl-C during an upgrade of all casks is not counted as a failed cask" {
    // One loop-top poll, then the check after the attach.
    try expectCtrlCUpgradeKeepsOldVersion("upgrade_irq_all", &.{"--cask"}, 2);
}

test "a Ctrl-C upgrade whose put-back fails still exits non-zero" {
    // The old version is gone; the user must see the run failed.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_irq_lost");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try seedBoxToBrokenDmg(io, &fx);
    try test_io.deleteFileAbsolute(io, fx.p("cache/Cask/box-1.0.zip"));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try testing.expectError(error.Aborted, runCtrlCUpgrade(&fx, io, &.{ "--cask", "box", "zzother" }, 2, &captured));
    try testing.expect(std.mem.find(u8, captured.items, "box 1.0 could not be reinstalled") != null);
    // The failed put-back is not a Ctrl-C error, so the loop-top check must stop the next name.
    try testing.expect(std.mem.find(u8, captured.items, "zzother") == null);
}

test "a Ctrl-C upgrade does not stop the attach that puts a disk image back" {
    // The old version is already gone; a put-back that stops at the Ctrl-C
    // leaves no version, so the attach must run and fail for its own cause.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_irq_dmg_back");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try seedBoxToBrokenDmg(io, &fx);
    try seedBrokenDmgHistory(io, &fx, "box", "1.0");

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    try testing.expectError(error.Aborted, runCtrlCUpgrade(&fx, io, &.{ "--cask", "box" }, 2, &captured));
    // hdiutil's refusal, not the Ctrl-C, is the cause the user sees.
    try testing.expect(std.mem.find(u8, captured.items, "box 1.0 could not be reinstalled (InstallFailed)") != null);
    // A bare name would pick a formula of the same name.
    try testing.expect(std.mem.find(u8, captured.items, "run `mt rollback --cask box --to '1.0'`") != null);
}

test "a Ctrl-C during an upgrade --dry-run of all packages writes no outdated snapshot" {
    // The walk stopped before it saw box, so a snapshot would say box is current.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_irq_dry");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try seedBoxToBrokenDmg(io, &fx);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    // The loop-top check of the cask walk is the first poll.
    runCtrlCUpgrade(&fx, io, &.{"--dry-run"}, 1, &captured) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };
    try testing.expectError(error.FileNotFound, test_io.cwd().access(io, fx.p("cache/outdated.json"), .{}));
}

test "a Ctrl-C during a cask rollback says so and keeps the current version" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("rollback_irq");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));

    // 2.0 is installed; 1.0 is in history as a file that is not a disk image.
    const app_path = fx.p("Applications/Box.app");
    try putFile(io, fx.p("Applications/Box.app/Contents/MacOS/box"), "2.0");
    const dmg_bytes = "not a disk image";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(dmg_bytes, &digest, .{});
    const sha1 = std.fmt.bytesToHex(digest, .lower);
    try putFile(io, fx.p("cache/Cask/box-1.0.dmg"), dmg_bytes);
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c2 = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.zip","sha256":"no_check","artifacts":[{"app":["Box.app"]}]}
        , null);
        defer c2.deinit();
        try cask.recordInstall(&db, &c2, app_path, null);
        try cask.recordCaskVersion(&db, "box", "1.0", "https://example.invalid/box-1.0.dmg", &sha1, "dmg", fx.p("cache/Cask/box-1.0.dmg"));
    }

    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    // The check after the failed attach is the first poll.
    malt.signals.armInterruptAfterForTest(1);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    // Exit 130, as other commands a Ctrl-C stops; the rollback did not happen.
    try testing.expectError(error.UserInterrupted, malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" }));

    // A Ctrl-C, not an install failure with the error's raw name.
    try testing.expect(std.mem.find(u8, captured.items, "Interrupted.\n") != null);
    try testing.expect(std.mem.find(u8, captured.items, "failed to reinstall") == null);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    const info = (try cask.lookupInstalledChecked(&db, "box")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("2.0", info.version());
}

// The 2.0 file is cached under a .dmg name but is a zip, so the attach fails.
const plain_dmg_rb =
    \\cask "plain" do
    \\  version "2.0"
    \\  sha256 "{s}"
    \\  url "https://example.invalid/plain-2.0.dmg"
    \\  app "Plain.app"
    \\end
;

test "a Ctrl-C during a tap upgrade of a keg from Casks/ is not a failed tap formula" {
    try expectCtrlCTapFormulaUpgrade("tap_formula_irq", &.{"plain"});
}

test "a Ctrl-C during an upgrade of all formulas is not counted as a failed formula" {
    try expectCtrlCTapFormulaUpgrade("tap_formula_irq_all", &.{});
}

/// `plain` is a keg from the tap's Casks/, so the formula side upgrades it
/// through its cask install, which a Ctrl-C stops at the attach.
fn expectCtrlCTapFormulaUpgrade(tag: []const u8, args: []const []const u8) !void {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init(tag, plain_dmg_rb, "Plain.app");
    defer rig.deinit();
    const io = rig.io();
    var fx = &rig.fx;
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const zip = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("cache/Cask/plain-2.0.zip"), 1 << 20);
    defer testing.allocator.free(zip);
    try putFile(io, fx.p("cache/Cask/plain-2.0.dmg"), zip);
    // A fresh versions index answers the bulk audit, so it asks no live API.
    inline for (.{ .formula, .cask }) |kind| {
        var key_buf: [64]u8 = undefined;
        const key = malt.api.BrewApi.versionsKey(&key_buf, kind);
        try putFile(io, try fx.arena.allocator().print("{s}/cache/api/versions_{s}.txt", .{ fx.base, key }), "zzunrelated\t1.0\t0\n");
    }
    {
        // A keg installed from the tap's Casks/ at an older commit, so the
        // upgrade takes the tap formula route and its cask side.
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try db.exec(
            \\INSERT INTO kegs (name, full_name, version, store_sha256, cellar_path, tap, tap_rb_subtree, tap_commit_sha)
            \\VALUES ('plain', 'grp/tap/plain', '1.0', 'sha', '/c/plain/1.0', 'grp/tap', 'cask', 'old');
        );
    }

    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    // One loop-top poll, then the check after the failed attach.
    malt.signals.armInterruptAfterForTest(2);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    malt.upgrade.execute(&ctx, testing.allocator, args) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try testing.expect(std.mem.find(u8, captured.items, "Interrupted.\n") != null);
    try testing.expect(std.mem.find(u8, captured.items, "Failed to upgrade tap formula") == null);
    try testing.expect(std.mem.find(u8, captured.items, "failed to upgrade") == null);
}

/// Runs `install` (or `installAll` with the tap as `dep_tap`) on `alpha`
/// then the tap's `plain`, with a Ctrl-C at the attach of the broken
/// plain-2.0.dmg. `alpha` is queued before `plain`, so a run that left the
/// package loop would go on to download it.
fn expectCtrlCTapInstallStops(tag: []const u8, via_dep_tap: bool) !void {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init(tag, plain_dmg_rb, "Plain.app");
    defer rig.deinit();
    const fx = &rig.fx;
    const io = rig.io();
    try enterPrefix(fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    const zip = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("cache/Cask/plain-2.0.zip"), 1 << 20);
    defer testing.allocator.free(zip);
    try putFile(io, fx.p("cache/Cask/plain-2.0.dmg"), zip);
    {
        // Not installed yet, so the install goes as far as the attach.
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try db.exec("DELETE FROM casks WHERE token='plain';");
    }
    try putFile(io, fx.p("cache/api/formula_alpha.json"), alpha_json);
    // Core misses, so the unqualified name reaches the tap sibling.
    try putFile(io, fx.p("cache/api/formula_plain.404"), "");
    try putFile(io, fx.p("cache/api/cask_plain.404"), "");

    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    // Before resolution, one loop-top check per package, then the check
    // after the failed attach.
    malt.signals.armInterruptAfterForTest(4);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    const run = if (via_dep_tap)
        malt.install.installAll(&ctx, a, &.{ "alpha", "plain" }, .{ .dep_tap = "grp/tap" })
    else
        malt.install.execute(&ctx, a, &.{ "alpha", "grp/tap/plain" });
    run catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try testing.expect(std.mem.find(u8, captured.items, "Interrupted.\n") != null);
    try testing.expect(std.mem.find(u8, captured.items, "Failed to install") == null);
    // The cask's own Ctrl-C line, not the loop-top one.
    try testing.expect(std.mem.find(u8, captured.items, "Interrupted during resolution") == null);
    try testing.expect(std.mem.find(u8, captured.items, "Downloading") == null);
}

/// A bottle the store does not hold, so a run past the loop downloads it.
const alpha_json =
    \\{"name":"alpha","full_name":"alpha","tap":"homebrew/core","desc":"","homepage":"",
    \\ "versions":{"stable":"1.0"},"revision":0,"dependencies":[],"oldnames":[],
    \\ "keg_only":false,"post_install_defined":false,
    \\ "bottle":{"stable":{"root_url":"https://example.invalid/alpha","files":{
    \\   "arm64_tahoe":{"cellar":":any","url":"https://example.invalid/a","sha256":"2222222222222222222222222222222222222222222222222222222222222222"},
    \\   "arm64_sequoia":{"cellar":":any","url":"https://example.invalid/a","sha256":"2222222222222222222222222222222222222222222222222222222222222222"},
    \\   "arm64_sonoma":{"cellar":":any","url":"https://example.invalid/a","sha256":"2222222222222222222222222222222222222222222222222222222222222222"},
    \\   "tahoe":{"cellar":":any","url":"https://example.invalid/x","sha256":"6666666666666666666666666666666666666666666666666666666666666666"},
    \\   "sequoia":{"cellar":":any","url":"https://example.invalid/x","sha256":"6666666666666666666666666666666666666666666666666666666666666666"}
    \\ }}}}
;

test "a Ctrl-C during a tap cask install stops the install" {
    try expectCtrlCTapInstallStops("install_tap_irq", false);
}

test "a Ctrl-C during a tap sibling install stops the install" {
    try expectCtrlCTapInstallStops("install_sibling_irq", true);
}

test "a Ctrl-C while the tap probe upgrades a cask with no recorded tap is not a failure" {
    // A legacy row has no tap: core misses, so the probe asks each tap in turn.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_probe_irq", plain_dmg_rb, "Plain.app");
    defer rig.deinit();
    const fx = &rig.fx;
    const io = rig.io();
    try enterPrefix(fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const zip = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("cache/Cask/plain-2.0.zip"), 1 << 20);
    defer testing.allocator.free(zip);
    try putFile(io, fx.p("cache/Cask/plain-2.0.dmg"), zip);
    try putFile(io, fx.p("cache/api/cask_plain.404"), "");
    // The 1.0 history row and artefact let the put-back succeed.
    const sha1 = try seedZipArtifact(fx, io, "plain", "1.0", "Plain.app");
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try db.exec("UPDATE casks SET tap=NULL WHERE token='plain';");
        try cask.recordCaskVersion(&db, "plain", "1.0", "https://example.invalid/plain-1.0.zip", &sha1, "zip", fx.p("cache/Cask/plain-1.0.zip"));
    }

    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    // One loop-top poll, then the check after the failed attach.
    malt.signals.armInterruptAfterForTest(2);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "plain" }) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try testing.expect(std.mem.find(u8, captured.items, "Interrupted.\n") != null);
    try testing.expect(std.mem.find(u8, captured.items, "plain 1.0 is back in place") != null);
    try testing.expect(std.mem.find(u8, captured.items, "Could not fetch cask info") == null);
}

test "a Ctrl-C tap cask upgrade does not stop the attach that puts a disk image back" {
    // As on the core route: the old version is gone, so the put-back runs on.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_irq_dmg_back", plain_dmg_rb, "Plain.app");
    defer rig.deinit();
    const fx = &rig.fx;
    const io = rig.io();
    try enterPrefix(fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const zip = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("cache/Cask/plain-2.0.zip"), 1 << 20);
    defer testing.allocator.free(zip);
    try putFile(io, fx.p("cache/Cask/plain-2.0.dmg"), zip);
    try seedBrokenDmgHistory(io, fx, "plain", "1.0");

    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    // One loop-top poll, then the check after the failed 2.0 attach.
    malt.signals.armInterruptAfterForTest(2);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    const outcome = malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "plain" });
    testing.expectError(error.Aborted, outcome) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };
    try testing.expect(std.mem.find(u8, captured.items, "plain 1.0 could not be reinstalled (InstallFailed)") != null);
    try testing.expect(std.mem.find(u8, captured.items, "run `mt rollback --cask plain --to '1.0'`") != null);
}

test "a Ctrl-C while an upgrade walks a suffix-less URL is not a failure" {
    // The URL names no format, so the upgrade asks the server first.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_irq_walk");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try seedBoxToBrokenDmg(io, &fx);

    // A server that never answers keeps the walk in flight until the Ctrl-C.
    var addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    try putFile(io, fx.p("cache/api/cask_box.json"), try fx.arena.allocator().print(
        \\{{"token":"box","name":["Box"],"version":"2.0","url":"http://127.0.0.1:{d}/box","sha256":"no_check","artifacts":[{{"app":["Box.app"]}}]}}
    , .{listener.socket.address.getPort()}));

    const prior_cancel = malt.client.HttpClient.defaultCancel();
    defer malt.client.HttpClient.setDefaultCancel(prior_cancel);
    malt.client.HttpClient.setDefaultCancel(&malt.signals.isInterrupted);
    const prior_interrupted = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior_interrupted);
    malt.signals.setInterruptedForTest(false);
    // One loop-top poll, then the first cancel poll of the walk.
    malt.signals.armInterruptAfterForTest(2);
    defer malt.signals.armInterruptAfterForTest(0);

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = false };
    malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "box" }) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try testing.expect(std.mem.find(u8, captured.items, "Interrupted.\n") != null);
    try testing.expect(std.mem.find(u8, captured.items, "Could not resolve the download URL") == null);
}

const license_resources =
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

/// The copy at `plain.dmg` is taken before the license goes in, so a test can
/// attach it.
fn licensedDmg(io: std.Io, fx: *Fixture, app: []const u8, bin: []const u8, version: []const u8) ![]const u8 {
    const a = fx.arena.allocator();
    try putFile(io, try a.print("{s}/{s}/Contents/MacOS/{s}", .{ fx.p("dmgsrc"), app, bin }), version);
    const image = fx.p("licensed.dmg");
    try malt.child.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-fs", "HFS+", "-srcfolder", fx.p("dmgsrc"), image });
    try std.Io.Dir.copyFileAbsolute(image, fx.p("plain.dmg"), io, .{});
    try putFile(io, fx.p("license.plist"), license_resources);
    const report = try malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "udifrez", image, "-xml", fx.p("license.plist") });
    if (report.code != 0) return error.LicenseFixtureFailed;
    return test_io.readFileAbsoluteAlloc(io, a, image, 16 * 1024 * 1024);
}

fn captureUpgrade(ctx: *const malt.app_ctx.AppCtx, token: []const u8, captured: *std.ArrayList(u8)) !void {
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    return malt.upgrade.execute(ctx, testing.allocator, &.{ "--cask", token });
}

fn expectVersion(io: std.Io, fx: *Fixture, token: []const u8, bin: []const u8, want: []const u8) !void {
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, bin, 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(want, body);
    var db = try sqlite.Database.open(fx.p("db/malt.db"));
    defer db.close();
    const row = (try cask.lookupInstalledChecked(&db, token)) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(want, row.version());
}

fn expectNoDmgLeftovers(io: std.Io, fx: *Fixture) !void {
    var dir = try std.Io.Dir.openDirAbsolute(io, fx.p("tmp"), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        std.testing.expect(!std.mem.startsWith(u8, entry.name, "cask_")) catch |e| {
            std.debug.print("left under tmp: {s}\n", .{entry.name});
            return e;
        };
    }
}

const license_text = " comes with a license agreement that malt did not show";
const no_room_text = "Not enough disk space to upgrade ";

/// Mounts a 4 MB volume (its room is below 8 MB) over `<prefix>/tmp`. It is another filesystem than
/// the cache, so a copy of an image cannot be a clone, and it has less room
/// than `oversizedLicensedDmg`. Call `unmountSmallTmp` before the fixture goes.
fn mountSmallTmp(io: std.Io, fx: *Fixture) !void {
    const a = fx.arena.allocator();
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const image = fx.p("small.dmg");
    try malt.child.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "smalltmp", image });
    // hdiutil can fail with "Resource temporarily unavailable" while a
    // parallel test run holds the disk image service: retry before failing.
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const report = try malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", fx.p("tmp"), image });
        if (report.code == 0) return;
        // A failed attach can still leave the volume mounted.
        unmountSmallTmp(io, fx);
        if (attempt == 4) return error.SmallTmpAttachFailed;
        try io.sleep(.fromMilliseconds(@as(i64, 250) << @intCast(attempt)), .awake);
    }
}

fn unmountSmallTmp(io: std.Io, fx: *Fixture) void {
    const a = fx.arena.allocator();
    _ = malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "detach", fx.p("tmp"), "-quiet", "-force" }) catch {};
}

/// A licensed image of `size` bytes, so a full copy of it cannot fit on the
/// small volume. Only its license key and trailer are real.
fn oversizedLicensedDmg(a: std.mem.Allocator, size: usize) ![]u8 {
    const key = "<key>LPic</key>";
    const image = try a.alloc(u8, size);
    @memset(image, 0);
    @memcpy(image[0..key.len], key);
    const trailer = image[size - 512 ..];
    @memcpy(trailer[0..4], "koly");
    std.mem.writeInt(u64, trailer[224..232], key.len, .big);
    return image;
}

test "an upgrade whose licensed image cannot be copied leaves the old version untouched" {
    // Past the uninstall the put-back needs the same room.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_no_room");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    try seedBoxToDmg(io, &fx, try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    try testing.expect(std.mem.find(u8, captured.items, no_room_text ++ "box") != null);
    // "Back in place" would mean that the old version was removed first.
    try testing.expect(std.mem.find(u8, captured.items, "back in place") == null);
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
}

test "a tap-routed upgrade whose licensed image cannot be copied leaves the old version untouched" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_no_room", plain_rb, "Plain.app");
    defer rig.deinit();
    const io = rig.io();
    const fx = &rig.fx;
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    try mountSmallTmp(io, fx);
    defer unmountSmallTmp(io, fx);
    try serveTapDmg(rig, try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "plain", &captured));
    try testing.expect(std.mem.find(u8, captured.items, no_room_text ++ "plain") != null);
    try testing.expect(std.mem.find(u8, captured.items, "back in place") == null);
    try expectVersion(io, fx, "plain", fx.p("Applications/Plain.app/Contents/MacOS/bin"), "1.0");
}

test "an upgrade refuses when the installed image, not the new one, has no room for its put-back" {
    // A failed upgrade copies the installed licensed image back; no room
    // there would leave the user with no app at all.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_putback_no_room");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    const plain = try fx.arena.allocator().alloc(u8, 64 << 10);
    @memset(plain, 0);
    try seedBoxToDmg(io, &fx, plain);
    try seedDmgHistory(io, &fx, "box", "1.0", try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    try testing.expect(std.mem.find(u8, captured.items, no_room_text ++ "box: a failed upgrade could not put back 1.0") != null);
    try testing.expect(std.mem.find(u8, captured.items, "back in place") == null);
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
    // The new image has a digest, so the next try reuses it.
    try std.Io.Dir.accessAbsolute(io, fx.p("cache/Cask/box-2.0.dmg"), .{});
}

test "a tap-routed upgrade refuses when the installed image has no room for its put-back" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_putback_no_room", plain_rb, "Plain.app");
    defer rig.deinit();
    const io = rig.io();
    const fx = &rig.fx;
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    try mountSmallTmp(io, fx);
    defer unmountSmallTmp(io, fx);
    try seedDmgHistory(io, fx, "plain", "1.0", try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "plain", &captured));
    try testing.expect(std.mem.find(u8, captured.items, no_room_text ++ "plain: a failed upgrade could not put back 1.0") != null);
    try testing.expect(std.mem.find(u8, captured.items, "back in place") == null);
    try expectVersion(io, fx, "plain", fx.p("Applications/Plain.app/Contents/MacOS/bin"), "1.0");
}

test "an install whose licensed image cannot be copied reports a full disk" {
    // Without the mapping the user would read a bare InstallFailed.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("install_no_room");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    const image = try oversizedLicensedDmg(a, 8 << 20);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image, &digest, .{});
    try putFile(io, fx.p("cache/Cask/box-2.0.dmg"), image);

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, try a.print(
        \\{{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.dmg","sha256":"{s}","artifacts":[{{"app":["Box.app"]}}]}}
    , .{std.fmt.bytesToHex(digest, .lower)}), null);
    defer c.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;

    try testing.expectError(error.NoSpace, installer.install(&c));
    try expectNoDmgLeftovers(io, &fx);
}

test "an upgrade sizes the image the put-back opens, not a stale path in its history row" {
    // A moved cache keeps the old path in the row; reading it as "fits"
    // would let the uninstall run with no room to put the app back.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_stale_row_path");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    const plain = try fx.arena.allocator().alloc(u8, 64 << 10);
    @memset(plain, 0);
    try seedBoxToDmg(io, &fx, plain);
    try seedDmgHistory(io, &fx, "box", "1.0", try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try db.exec("UPDATE cask_versions SET cache_path='/nonexistent/old-cache/Cask/box-1.0.dmg' WHERE token='box' AND version='1.0';");
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    try testing.expect(std.mem.find(u8, captured.items, no_room_text ++ "box: a failed upgrade could not put back 1.0") != null);
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
}

test "an upgrade sizes the image the put-back opens, and falls back to its history row when the cache moved" {
    // After MALT_CACHE changes the image may sit only at the row path;
    // a missing computed path must not read as "fits".
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_row_path_only");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    const plain = try fx.arena.allocator().alloc(u8, 64 << 10);
    @memset(plain, 0);
    try seedBoxToDmg(io, &fx, plain);
    try seedDmgHistory(io, &fx, "box", "1.0", try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));
    const old_image = fx.p("old-cache/Cask/box-1.0.dmg");
    try putFile(io, old_image, try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20));
    try std.Io.Dir.cwd().deleteFile(io, fx.p("cache/Cask/box-1.0.dmg"));
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try db.exec(try fx.arena.allocator().printSentinel("UPDATE cask_versions SET cache_path='{s}' WHERE token='box' AND version='1.0';", .{old_image}, 0));
    }

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    try testing.expect(std.mem.find(u8, captured.items, no_room_text ++ "box: a failed upgrade could not put back 1.0") != null);
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
}

test "the stale-copy sweep frees its room before the space check measures it" {
    // A killed run's copy can be what fills the disk; measuring first would refuse a fitting image.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("sweep_before_measure");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    const stale = try a.alloc(u8, 3 << 20);
    @memset(stale, 1);
    try putFile(io, fx.p("tmp/cask_convert_stale/image.dmg"), stale);
    const image_path = fx.p("cache/Cask/box-2.0.dmg");
    try putFile(io, image_path, try oversizedLicensedDmg(a, 2 << 20));
    // The fixture must start short, or the order would not matter.
    try testing.expect((malt.clonefile.freeBytes(fx.p("tmp")) orelse 0) < 2 << 20);

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));

    try testing.expect(installer.copyShortfall(image_path) == null);
    try testing.expectError(error.FileNotFound, test_io.cwd().statFile(io, fx.p("tmp/cask_convert_stale"), .{}));
}

const CtrlCOutcome = struct { err: anyerror, skipped: bool };

/// Installs `image` as box 2.0 over the small tmp volume with Ctrl-C already
/// pressed, and returns the error. `skipped` says whether the license copy ran to its end.
fn installFailureUnderCtrlC(io: std.Io, fx: *Fixture, image: []const u8, put_back: bool) !CtrlCOutcome {
    const a = fx.arena.allocator();
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(image, &digest, .{});
    try putFile(io, fx.p("cache/Cask/box-2.0.dmg"), image);
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCaskWithMajor(testing.allocator, try a.print(
        \\{{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.dmg","sha256":"{s}","artifacts":[{{"app":["Box.app"]}}]}}
    , .{std.fmt.bytesToHex(digest, .lower)}), null);
    defer c.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.put_back = put_back;

    const prior = malt.signals.isInterrupted();
    defer malt.signals.setInterruptedForTest(prior);
    malt.signals.setInterruptedForTest(true);
    const result = installer.install(&c);
    if (result) |path| {
        testing.allocator.free(path);
        return error.TestUnexpectedSuccess;
    } else |e| return .{ .err = e, .skipped = installer.license_skipped };
}

test "Ctrl-C stops the licensed-image copy of an install, so a full disk is not reported" {
    // An image too big for the volume must end as an interrupt: the stop check
    // runs before the first write, so no later check can supply this result.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("ctrlc_install_copy");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    const r = try installFailureUnderCtrlC(io, &fx, try oversizedLicensedDmg(fx.arena.allocator(), 8 << 20), false);
    try testing.expectEqual(error.UserInterrupted, r.err);
    try testing.expect(!r.skipped);
    try expectNoDmgLeftovers(io, &fx);
}

test "Ctrl-C does not stop the licensed-image copy of a put-back" {
    // A put-back repairs a failed upgrade, so its copy must reach its end.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("ctrlc_putback_copy");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try mountSmallTmp(io, &fx);
    defer unmountSmallTmp(io, &fx);
    // The fixture is not a real image, so the attach after the copy fails.
    const r = try installFailureUnderCtrlC(io, &fx, try oversizedLicensedDmg(fx.arena.allocator(), 2 << 20), true);
    try testing.expectEqual(error.InstallFailed, r.err);
    try testing.expect(r.skipped);
}

/// Makes the forge's 2.0 a disk image. Call before the upgrade dials it.
fn serveTapDmg(rig: *TapUpgradeRig, bytes: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try putFile(rig.io(), rig.fx.p("cache/Cask/plain-2.0.dmg"), bytes);
    rig.forge.rb = try rig.fx.arena.allocator().print(
        \\cask "plain" do
        \\  version "2.0"
        \\  sha256 "{s}"
        \\  url "https://example.invalid/plain-2.0.dmg"
        \\  app "Plain.app"
        \\end
    , .{std.fmt.bytesToHex(digest, .lower)});
}

test "an upgrade to a licensed image says so, and clears what a killed run left" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("upgrade_licensed");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    const a = fx.arena.allocator();
    try seedBoxToDmg(io, &fx, try licensedDmg(io, &fx, "Box.app", "box", "2.0"));

    // A run killed between its attach and its teardown leaves the copy, and
    // the image stays attached from it.
    const stale_mount = fx.p("tmp/cask_mount_box_0");
    const stale_copy = fx.p("tmp/cask_convert_box_0");
    try test_io.cwd().createDirPath(io, stale_mount);
    try test_io.cwd().createDirPath(io, stale_copy);
    const stale_image = try a.print("{s}/image.dmg", .{stale_copy});
    try std.Io.Dir.copyFileAbsolute(fx.p("plain.dmg"), stale_image, io, .{});
    try malt.child.runOrFail(io, a, &.{ "/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", stale_mount, stale_image });
    defer if (malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "detach", stale_mount, "-quiet", "-force" })) |_| {} else |_| {};

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    captureUpgrade(&ctx, "box", &captured) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };
    try testing.expect(std.mem.find(u8, captured.items, "box" ++ license_text) != null);
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "2.0");
    try expectNoDmgLeftovers(io, &fx);
    const info = try malt.child.run(io, a, &.{ "/usr/bin/hdiutil", "info", "-plist" });
    try testing.expect(std.mem.find(u8, info.stdout, fx.base) == null);
}

test "a failed upgrade puts back an old version whose own image is licensed" {
    // The put-back attaches with no terminal too, so it needs its own image copy.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("put_back_licensed");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try seedBoxToBrokenDmg(io, &fx);
    try seedDmgHistory(io, &fx, "box", "1.0", try licensedDmg(io, &fx, "Box.app", "box", "1.0"));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try testing.expectError(error.Aborted, captureUpgrade(&ctx, "box", &captured));
    testing.expect(std.mem.find(u8, captured.items, "box 1.0 is back in place") != null) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
    try expectNoDmgLeftovers(io, &fx);
}

test "a rollback to a licensed image says so" {
    // The put-back mounts a copy without the license, as an install does.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var fx = try Fixture.init("rollback_licensed");
    defer fx.deinit();
    try enterPrefix(&fx);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    // 2.0 is installed; 1.0 is in history as a licensed disk image.
    const app_path = fx.p("Applications/Box.app");
    try putFile(io, fx.p("Applications/Box.app/Contents/MacOS/box"), "2.0");
    {
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c2 = try cask.parseCaskWithMajor(testing.allocator,
            \\{"token":"box","name":["Box"],"version":"2.0","url":"https://example.invalid/box-2.0.zip","sha256":"no_check","artifacts":[{"app":["Box.app"]}]}
        , null);
        defer c2.deinit();
        try cask.recordInstall(&db, &c2, app_path, null);
    }
    try seedDmgHistory(io, &fx, "box", "1.0", try licensedDmg(io, &fx, "Box.app", "box", "1.0"));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const prior_quiet = malt.output.isQuiet();
    malt.output.setQuiet(false);
    malt.output.beginStderrCapture(testing.allocator, &captured);
    defer {
        malt.output.endStderrCapture();
        malt.output.setQuiet(prior_quiet);
    }
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = fx.environ, .offline = true };
    try malt.cli_rollback.execute(&ctx, testing.allocator, &.{ "box", "--to", "1.0" });
    testing.expect(std.mem.find(u8, captured.items, "box" ++ license_text) != null) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };
    try expectVersion(io, &fx, "box", fx.p("Applications/Box.app/Contents/MacOS/box"), "1.0");
    try expectNoDmgLeftovers(io, &fx);
}

test "a tap-routed upgrade to a licensed image says so" {
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    const rig = try TapUpgradeRig.init("tap_licensed", plain_rb, "Plain.app");
    defer rig.deinit();
    const io = rig.io();
    const fx = &rig.fx;
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    try serveTapDmg(rig, try licensedDmg(io, fx, "Plain.app", "bin", "2.0"));

    var captured: std.ArrayList(u8) = .empty;
    defer captured.deinit(testing.allocator);
    const ctx: malt.app_ctx.AppCtx = .{ .io = io, .environ = rig.environ, .offline = false };
    captureUpgrade(&ctx, "plain", &captured) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };
    try testing.expect(std.mem.find(u8, captured.items, "plain" ++ license_text) != null);
    try expectVersion(io, fx, "plain", fx.p("Applications/Plain.app/Contents/MacOS/bin"), "2.0");
    try expectNoDmgLeftovers(io, fx);
}

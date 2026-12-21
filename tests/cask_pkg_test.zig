//! malt — PKG cask install integration
//! Once `installer` has run, the package is on the host whatever malt does
//! next, so a gap after that point is named, never turned into a failed
//! install with no record. `pkg_run` stands in for `sudo installer`.

const std = @import("std");
const testing = std.testing;
const malt = @import("malt");
const test_io = @import("test_io");
const cask = malt.cask;
const child = malt.child;
const sqlite = malt.sqlite;
const schema = malt.schema;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,
    environ: std.process.Environ,

    fn init(tag: []const u8) !Fixture {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const base = try a.dupeSentinel(u8, try test_io.uniqueTempPath(a, "pkg", tag), 0);
        test_io.deleteTreeAbsolute(std.Options.debug_io, base) catch {};
        for ([_][]const u8{ "tmp", "cache/Cask" }) |sub| {
            try test_io.cwd().createDirPath(std.Options.debug_io, try a.print("{s}/{s}", .{ base, sub }));
        }
        const kv = try a.printSentinel("HOME={s}", .{base}, 0);
        const block = try a.allocSentinel(?[*:0]const u8, 1, null);
        block[0] = kv.ptr;
        return .{ .arena = arena, .base = base, .environ = .{ .block = .{ .slice = block } } };
    }

    fn p(self: *Fixture, sub: []const u8) [:0]const u8 {
        return self.arena.allocator().printSentinel("{s}/{s}", .{ self.base, sub }, 0) catch @panic("OOM");
    }

    fn deinit(self: *Fixture) void {
        test_io.deleteTreeAbsolute(std.Options.debug_io, self.base) catch {};
        self.arena.deinit();
    }
};

fn exists(io: std.Io, path: []const u8) bool {
    return if (std.Io.Dir.accessAbsolute(io, path, .{})) |_| true else |_| false;
}

/// Counts calls and keeps the choices file, which installPkg deletes as
/// soon as the installer returns.
const FakeInstaller = struct {
    var calls: usize = 0;
    var argv_len: usize = 0;
    var choices: ?[]u8 = null;

    fn reset() void {
        calls = 0;
        argv_len = 0;
        if (choices) |c| std.heap.page_allocator.free(c);
        choices = null;
    }

    fn run(io: std.Io, argv: []const []const u8) child.ChildError!void {
        calls += 1;
        argv_len = argv.len;
        for (argv, 0..) |arg, i| if (std.mem.eql(u8, arg, "-applyChoiceChangesXML")) {
            choices = test_io.cwd().readFileAlloc(io, argv[i + 1], std.heap.page_allocator, .limited(1 << 16)) catch
                return error.SpawnFailed;
        };
    }
};

/// Installs cask `sdk` 1 from a cached `.pkg` with `artifacts` as its stanzas.
fn installSdk(fx: *Fixture, io: std.Io, installer: *cask.CaskInstaller, artifacts: []const u8) ![]const u8 {
    const pkg = fx.p("cache/Cask/sdk-1.pkg");
    const f = try test_io.createFileAbsolute(io, pkg, .{ .truncate = true });
    f.close(io);
    const json = try fx.arena.allocator().print(
        \\{{"token":"sdk","name":["SDK"],"version":"1","url":"https://example.invalid/sdk.pkg","sha256":"no_check","artifacts":[{s}]}}
    , .{artifacts});
    var c = try cask.parseCaskWithMajor(testing.allocator, json, null);
    defer c.deinit();
    installer.offline = true;
    installer.prefetched_artifact = pkg;
    installer.pkg_run = FakeInstaller.run;
    return installer.install(&c);
}

/// A root no host has, so the link fails on the missing source before any
/// write and nothing touches the real /Applications.
const missing_root = "/Applications/MaltTestNoSuchSdk";

test "a pkg whose binary cannot be linked after installer ran stays installed and names the gap" {
    var fx = try Fixture.init("link_gap");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    try testing.expect(!exists(io, missing_root));
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    FakeInstaller.reset();
    defer FakeInstaller.reset();

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    const app_path = try installSdk(&fx, io, &installer,
        \\{"uninstall":[{"delete":"/Applications/MaltTestNoSuchSdk"}]},{"pkg":["sdk.pkg"]},
        \\{"binary":["/Applications/MaltTestNoSuchSdk/bin/cc"]}
    );
    defer testing.allocator.free(app_path);
    try testing.expectEqual(@as(usize, 1), FakeInstaller.calls);
    try testing.expect(installer.links_incomplete);
    // Rollback and uninstall find a pkg install by this dir.
    try testing.expect(exists(io, fx.p("Caskroom/sdk/1")));
    try testing.expect(!exists(io, fx.p("bin/cc")));
}

test "a pkg install reports no gap when nothing failed, even after an earlier install did" {
    var fx = try Fixture.init("no_gap");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    FakeInstaller.reset();
    defer FakeInstaller.reset();

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    // An installer reused across casks must not carry the last one's gap.
    installer.links_incomplete = true;
    const app_path = try installSdk(&fx, io, &installer,
        \\{"pkg":["sdk.pkg"]}
    );
    defer testing.allocator.free(app_path);
    try testing.expectEqual(@as(usize, 1), FakeInstaller.calls);
    try testing.expect(!installer.links_incomplete);
}

test "a pkg hands installer its declared choices as a plist, and no choices flag without them" {
    var fx = try Fixture.init("choices");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    FakeInstaller.reset();
    defer FakeInstaller.reset();

    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    testing.allocator.free(try installSdk(&fx, io, &installer,
        \\{"pkg":["sdk.pkg",{"choices":[{"choiceIdentifier":"a<b","choiceAttribute":"selected","attributeSetting":0}]}]}
    ));
    // sudo installer -pkg P -target / -applyChoiceChangesXML F
    try testing.expectEqual(@as(usize, 8), FakeInstaller.argv_len);
    try testing.expectEqualStrings(
        "<?xml version=\"1.0\"?><plist version=\"1.0\"><array><dict><key>choiceIdentifier</key><string>a&lt;b</string>" ++
            "<key>choiceAttribute</key><string>selected</string><key>attributeSetting</key><integer>0</integer></dict></array></plist>",
        FakeInstaller.choices.?,
    );
    // The choices file lives only for the installer call.
    var tmp = try std.Io.Dir.openDirAbsolute(io, fx.p("tmp"), .{ .iterate = true });
    defer tmp.close(io);
    var it = tmp.iterate();
    try testing.expect(try it.next(io) == null);

    FakeInstaller.reset();
    var again = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    testing.allocator.free(try installSdk(&fx, io, &again,
        \\{"pkg":["sdk.pkg"]}
    ));
    try testing.expectEqual(@as(usize, 6), FakeInstaller.argv_len);
    try testing.expect(FakeInstaller.choices == null);
}

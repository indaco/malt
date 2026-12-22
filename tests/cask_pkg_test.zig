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

/// `exists` follows the link, so a dangling one would read as gone.
fn isLink(io: std.Io, path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return if (std.Io.Dir.readLinkAbsolute(io, path, &buf)) |_| true else |_| false;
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
    try f.writeStreamingAll(io, "pkg");
    f.close(io);
    // Pinned, so a later reinstall reuses the cached package offline.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("pkg", &digest, .{});
    const json = try fx.arena.allocator().print(
        \\{{"token":"sdk","name":["SDK"],"version":"1","url":"https://example.invalid/sdk.pkg","sha256":"{x}","artifacts":[{s}]}}
    , .{ digest, artifacts });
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

test "a pkg whose choices installer cannot apply is refused before its download, and installer never runs" {
    var fx = try Fixture.init("bad_choices");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = fx.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    FakeInstaller.reset();
    defer FakeInstaller.reset();

    var c = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"sdk","version":"1","url":"https://example.invalid/sdk.pkg","sha256":"no_check","artifacts":[
        \\{"pkg":["sdk.pkg",{"choices":[{"choiceIdentifier":"gui","choiceAttribute":"selected","attributeSetting":2}]}]}]}
    , null);
    defer c.deinit();
    var installer = cask.CaskInstaller.init(io, fx.environ, testing.allocator, &db, fx.base, fx.p("cache"));
    // Offline with nothing cached: a download attempt fails as DownloadFailed.
    installer.offline = true;
    installer.pkg_run = FakeInstaller.run;
    try testing.expectError(error.ParseFailed, installer.install(&c));
    try testing.expectEqual(@as(usize, 0), FakeInstaller.calls);
    try testing.expect(!exists(io, fx.p("Caskroom/sdk")));
}

test "a pkg put back with no recorded spec says installer used its defaults, and one with a spec does not" {
    var fx = try Fixture.init("no_spec");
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
    const app_path = try installSdk(&fx, io, &installer,
        \\{"pkg":["sdk.pkg",{"choices":[{"choiceIdentifier":"gui","choiceAttribute":"selected","attributeSetting":0}]}]}
    );
    var row = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"sdk","name":["SDK"],"version":"1","url":"https://example.invalid/sdk.pkg","sha256":"no_check"}
    , null);
    defer row.deinit();
    try cask.recordInstall(&db, &row, app_path, null);
    testing.allocator.free(app_path);

    // The spec is there: the put-back replays the recorded choices.
    try db.exec("UPDATE casks SET version = '2' WHERE token = 'sdk';");
    FakeInstaller.reset();
    try installer.reinstallFromHistory("sdk", "1");
    try testing.expectEqual(@as(usize, 8), FakeInstaller.argv_len);
    try testing.expect(!installer.pkg_spec_missing);

    // History from before pkg specs, or a spec write that failed.
    try test_io.cwd().deleteFile(io, fx.p("cache/Cask/sdk-1.pkg-spec"));
    try db.exec("UPDATE casks SET version = '2' WHERE token = 'sdk';");
    FakeInstaller.reset();
    try installer.reinstallFromHistory("sdk", "1");
    try testing.expectEqual(@as(usize, 6), FakeInstaller.argv_len);
    try testing.expect(installer.pkg_spec_missing);
}

test "an upgrade's uninstall that keeps the pkg for reuse still removes the links the old version placed" {
    var fx = try Fixture.init("spared");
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
    const app_path = try installSdk(&fx, io, &installer,
        \\{"pkg":["sdk.pkg"]}
    );
    defer testing.allocator.free(app_path);
    var row = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"sdk","name":["SDK"],"version":"1","url":"https://example.invalid/sdk.pkg","sha256":"no_check"}
    , null);
    defer row.deinit();
    try cask.recordInstall(&db, &row, app_path, null);

    // What a linked pkg binary leaves: an anchor in the Caskroom, a link to
    // it, and the manifest line that names the link.
    try test_io.cwd().createDirPath(io, fx.p("Caskroom/sdk/1"));
    // Under the real path, as the link pass writes it (/tmp is a link).
    var room_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const room_len = try std.Io.Dir.realPathFileAbsolute(io, fx.p("Caskroom/sdk/1"), &room_buf);
    const anchor = try fx.arena.allocator().print("{s}/.pkg-cc", .{room_buf[0..room_len]});
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    (try test_io.createFileAbsolute(io, anchor, .{ .truncate = true })).close(io);
    try std.Io.Dir.symLinkAbsolute(io, anchor, fx.p("bin/cc"), .{});
    const manifest = try test_io.createFileAbsolute(io, fx.p("Caskroom/sdk/1/" ++ cask.LINKS_MANIFEST_NAME), .{ .truncate = true });
    try manifest.writeStreamingAll(io, try fx.arena.allocator().print("{s}\n", .{fx.p("bin/cc")}));
    manifest.close(io);
    try testing.expect(isLink(io, fx.p("bin/cc")));

    // The upgrade prefetched the very package this row names, so uninstall
    // spares the file; the old links must still go.
    try testing.expectEqualStrings(installer.prefetched_artifact.?, app_path);
    try installer.uninstall("sdk");
    try testing.expect(exists(io, app_path));
    try testing.expect(!isLink(io, fx.p("bin/cc")));
}

test "a pkg put back after a failed upgrade links what its own version recorded, not the new version's binaries" {
    var fx = try Fixture.init("put_back");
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
    // Version 1 declares the root but no command; its spec says so.
    const app_path = try installSdk(&fx, io, &installer,
        \\{"uninstall":[{"delete":"/Applications/MaltTestNoSuchSdk"}]},{"pkg":["sdk.pkg"]}
    );
    var row = try cask.parseCaskWithMajor(testing.allocator,
        \\{"token":"sdk","name":["SDK"],"version":"1","url":"https://example.invalid/sdk.pkg","sha256":"no_check"}
    , null);
    defer row.deinit();
    try cask.recordInstall(&db, &row, app_path, null);
    testing.allocator.free(app_path);
    try db.exec("UPDATE casks SET version = '2' WHERE token = 'sdk';");

    // An upgrade hands in the failed version 2's binaries as the stand-in.
    const stand_in = [_]cask.BinaryEntry{.{ .source = missing_root ++ "/bin/cc", .target = "cc" }};
    installer.binary_entries_override = &stand_in;
    try installer.reinstallFromHistory("sdk", "1");
    try testing.expectEqual(@as(usize, 2), FakeInstaller.calls);
    try testing.expect(!exists(io, fx.p("bin/cc")));
}

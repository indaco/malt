//! malt - binary-only zip cask integration
//! A zip cask that ships a bare executable and no `.app` links it into
//! `<prefix>/bin` from a persisted Caskroom copy, the way a tarball already
//! does. Feeds a pre-populated extract dir so no ditto or network is needed.

const std = @import("std");
const testing = std.testing;
const malt = @import("malt");
const test_io = @import("test_io");
const cask = malt.cask;
const sqlite = malt.sqlite;
const schema = malt.schema;

fn putFile(io: std.Io, path: []const u8, body: []const u8) !void {
    if (test_io.path.dirname(path)) |dir| try test_io.cwd().createDirPath(io, dir);
    const f = try test_io.createFileAbsolute(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, body);
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,

    fn init(tag: []const u8) !Fixture {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const base = try test_io.uniqueTempPath(arena.allocator(), "binzip", tag);
        const base_z = try arena.allocator().dupeSentinel(u8, base, 0);
        test_io.deleteTreeAbsolute(std.Options.debug_io, base_z) catch {};
        try test_io.cwd().createDirPath(std.Options.debug_io, base_z);
        return .{ .arena = arena, .base = base_z };
    }

    fn p(self: *Fixture, sub: []const u8) [:0]const u8 {
        return self.arena.allocator().printSentinel("{s}/{s}", .{ self.base, sub }, 0) catch @panic("OOM");
    }

    fn deinit(self: *Fixture) void {
        test_io.deleteTreeAbsolute(std.Options.debug_io, self.base) catch {};
        self.arena.deinit();
    }
};

fn linkTarget(io: std.Io, link: []const u8, buf: []u8) ![]const u8 {
    const n = try std.Io.Dir.readLinkAbsolute(io, link, buf);
    return buf[0..n];
}

// The live shape: `target` is a sibling of `binary`, spelled as a full
// `$HOMEBREW_PREFIX/bin/<name>` path.
const rabbit_json =
    \\{"token":"rabbit","name":["Rabbit"],"version":"0.7.8","url":"https://example.invalid/rabbit-darwin-arm64.zip","sha256":"no_check",
    \\ "artifacts":[{"binary":["rabbit"],"target":"$HOMEBREW_PREFIX/bin/rabbit"},{"zap":[{"trash":"~/.rabbit"}]}]}
;

test "a binary-only zip cask links its executable from a persisted Caskroom copy" {
    var fx = try Fixture.init("link");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, rabbit_json);
    defer c.deinit();

    const extract = fx.p("extract");
    try putFile(io, fx.p("extract/rabbit"), "#!/bin/sh\necho rabbit\n");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    const placed = try installer.placeExtracted(extract, fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings(fx.p("bin/rabbit"), placed);

    // The extract dir is gone after a real install, so the link must point
    // into the Caskroom, not back at the stage. The link content is the
    // resolved path, so compare against the real one.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const want = real_buf[0..try std.Io.Dir.cwd().realPathFile(io, fx.p("Caskroom/rabbit/0.7.8/rabbit"), &real_buf)];
    try testing.expectEqualStrings(want, try linkTarget(io, placed, &buf));
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, placed, 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("#!/bin/sh\necho rabbit\n", body);
    const st = try std.Io.Dir.cwd().statFile(io, fx.p("Caskroom/rabbit/0.7.8/rabbit"), .{});
    try testing.expect(@backingInt(st.permissions) & 0o111 != 0);
}

test "the link conflict check refuses a casks table it cannot read" {
    var fx = try Fixture.init("conflict_unreadable");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();

    // No schema: the recorded-bundle lookup fails the way a damaged table
    // would. Read as a miss, the bundle on record would screen as foreign.
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    var c = try cask.parseCask(testing.allocator, rabbit_json);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(threaded.io(), .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.InstallFailed, installer.checkLinkConflicts(&c));
}

test "a binary target outside the prefix bin dir is refused at parse time" {
    for ([_][]const u8{
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["x"],"target":"$HOMEBREW_PREFIX/etc/x"}]}
        ,
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["x"],"target":"/usr/local/bin/x"}]}
        ,
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["x"],"target":"$HOMEBREW_PREFIX/bin/../x"}]}
        ,
        // A control byte would split the sidecar and link-manifest lines.
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["x"],"target":"code\nx"}]}
        ,
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["a\tb"]}]}
        ,
    }) |json| {
        try testing.expectError(error.ParseFailed, cask.parseCask(testing.allocator, json));
    }
    // A bare name and the `<prefix>/bin/` form both name the same link.
    try expectSingleTarget("x",
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["x-arm64"],"target":"$HOMEBREW_PREFIX/bin/x"}]}
    );
}

fn expectSingleTarget(want: []const u8, json: []const u8) !void {
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();
    const entries = (try cask.collectBinaryArtifacts(testing.allocator, c.parsed.value.object)).?;
    defer testing.allocator.free(entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings(want, entries[0].target.?);
}

test "a zip cask declaring both an app and a binary still places the app" {
    var fx = try Fixture.init("app_and_binary");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    // The editor shape: the binary lives inside the bundle, under `$APPDIR`.
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1.0","url":"https://example.invalid/editor.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]},{"binary":["$APPDIR/Editor.app/Contents/MacOS/editor"],"target":"$HOMEBREW_PREFIX/bin/editor"}]}
    );
    defer c.deinit();

    const extract = fx.p("extract");
    try putFile(io, fx.p("extract/Editor.app/Contents/MacOS/editor"), "bin");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    const placed = try installer.placeExtracted(extract, fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings(fx.p("Applications/Editor.app"), placed);
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Editor.app/Contents/MacOS/editor"), 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("bin", body);
}

test "a full-path target inside the binary array names the same link as the sibling form" {
    try expectSingleTarget("x",
        \\{"token":"x","version":"1","url":"https://e/x.zip","artifacts":[{"binary":["x-arm64",{"target":"$HOMEBREW_PREFIX/bin/x"}]}]}
    );
}

fn exists(io: std.Io, path: []const u8) bool {
    return if (std.Io.Dir.accessAbsolute(io, path, .{})) |_| true else |_| false;
}

fn runTool(argv: []const []const u8) !void {
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{ .environ = malt.app_ctx.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore });
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) return error.ToolFailed,
        else => return error.ToolFailed,
    }
}

// A synthetic cask the way reinstallFromHistory builds it: no `artifacts`,
// so the dispatch sees neither an `app` nor a `binary`.
const synthetic_json =
    \\{"token":"tool","name":["Tool"],"version":"1.0","url":"https://example.invalid/tool.zip","sha256":"no_check"}
;

test "placeExtracted honors binary_entries_override on an artifact-less cask" {
    var fx = try Fixture.init("override");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, synthetic_json);
    defer c.deinit();

    const extract = fx.p("extract");
    try putFile(io, fx.p("extract/tool-arm64"), "#!/bin/sh\necho 1.0\n");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    // The override carries what the synthetic JSON lost, the rollback
    // re-source path: the link name comes from the recorded target.
    const entries = [_]cask.BinaryEntry{.{ .source = "tool-arm64", .target = "tool" }};
    installer.binary_entries_override = &entries;

    const placed = try installer.placeExtracted(extract, fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings(fx.p("bin/tool"), placed);

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const want = real_buf[0..try std.Io.Dir.cwd().realPathFile(io, fx.p("Caskroom/tool/1.0/tool-arm64"), &real_buf)];
    try testing.expectEqualStrings(want, try linkTarget(io, placed, &buf));
}

test "binary_entries_override is re-checked: a tampered sidecar source cannot leave the Caskroom" {
    var fx = try Fixture.init("tamper");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, synthetic_json);
    defer c.deinit();

    try putFile(io, fx.p("extract/tool"), "bin");
    try putFile(io, fx.p("secret"), "SECRET");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    // The sidecar sits on disk and could be edited; a `..` hop must still be
    // refused at link time, not trusted because it was recorded.
    for ([_]cask.BinaryEntry{
        .{ .source = "../../secret", .target = "tool" },
        .{ .source = "tool", .target = "../../escaped" },
    }) |entry| {
        const entries = [_]cask.BinaryEntry{entry};
        installer.binary_entries_override = &entries;
        try testing.expectError(error.InstallFailed, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    }
    try testing.expect(!exists(io, fx.p("bin/tool")));
    try testing.expect(!exists(io, fx.p("escaped")));
}

test "a fresh binary-only install persists a per-version sidecar that round-trips the stanzas" {
    var fx = try Fixture.init("sidecar");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, rabbit_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/rabbit"), "#!/bin/sh\necho rabbit\n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/rabbit-0.7.8.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expectEqualStrings(fx.p("bin/rabbit"), app_path);

    // Next to the cached artefact, the way the font sidecar is, so a later
    // rollback finds it offline without the cask JSON.
    var spec = (try installer.readBinarySpec("rabbit", "0.7.8")).?;
    defer spec.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), spec.entries.len);
    try testing.expectEqualStrings("rabbit", spec.entries[0].source);
    try testing.expectEqualStrings("rabbit", spec.entries[0].target.?);
}

test "a binary-only cask rolls back to a version that still links its executable" {
    var fx = try Fixture.init("rollback");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try putFile(io, fx.p("stage/rabbit"), "#!/bin/sh\necho 0.7.8\n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/rabbit-0.7.8.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    // The history row must pin the real digest: only a digest-pinned
    // artefact is reused from the cache, and offline there is no fetch.
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    const json = try testing.allocator.print(
        \\{{"token":"rabbit","name":["Rabbit"],"version":"0.7.8","url":"https://example.invalid/rabbit-darwin-arm64.zip","sha256":"{x}",
        \\ "artifacts":[{{"binary":["rabbit"],"target":"$HOMEBREW_PREFIX/bin/rabbit"}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try cask.recordInstall(&db, &c, app_path, null);

    // The casks row moved on and the link went with it, as a failed upgrade
    // leaves things; only the history row and the cached zip remain.
    // The link is left dangling into the wiped Caskroom: still this cask's
    // own, so the rollback may take it over.
    try db.exec("UPDATE casks SET version = '0.8.0' WHERE token = 'rabbit';");
    try test_io.deleteTreeAbsolute(io, fx.p("Caskroom/rabbit"));

    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("rabbit", "0.7.8");

    const info = (try cask.lookupInstalledChecked(&db, "rabbit")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("0.7.8", info.version());
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const want = real_buf[0..try std.Io.Dir.cwd().realPathFile(io, fx.p("Caskroom/rabbit/0.7.8/rabbit"), &real_buf)];
    try testing.expectEqualStrings(want, try linkTarget(io, fx.p("bin/rabbit"), &buf));
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("bin/rabbit"), 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("#!/bin/sh\necho 0.7.8\n", body);
}

// The editor shape: the binaries live inside the bundle, under `$APPDIR`.
const editor_json =
    \\{"token":"editor","name":["Editor"],"version":"1.0","url":"https://example.invalid/editor.zip","sha256":"no_check",
    \\ "artifacts":[{"app":["Editor.app"]},
    \\  {"binary":["$APPDIR/Editor.app/Contents/MacOS/editor"],"target":"$HOMEBREW_PREFIX/bin/editor"},
    \\  {"binary":["$APPDIR/Editor.app/Contents/MacOS/editor-tunnel"],"target":"$HOMEBREW_PREFIX/bin/editor-tunnel"}]}
;

fn expectLinkInto(io: std.Io, link: []const u8, file: []const u8) !void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const want = real_buf[0..try std.Io.Dir.cwd().realPathFile(io, file, &real_buf)];
    try testing.expectEqualStrings(want, try linkTarget(io, link, &buf));
}

test "links an APPDIR binary into the placed bundle" {
    var fx = try Fixture.init("appdir_link");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"), "tunnel");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    // Every stanza is linked, in order, from the bundle just placed.
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app"));
    try expectLinkInto(io, fx.p("bin/editor"), fx.p("Applications/Editor.app/Contents/MacOS/editor"));
    try expectLinkInto(io, fx.p("bin/editor-tunnel"), fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"));
    const st = try std.Io.Dir.cwd().statFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), .{});
    try testing.expect(@backingInt(st.permissions) & 0o111 != 0);

    // The links are recorded under the Caskroom so uninstall can remove them.
    const manifest = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Caskroom/editor/1.0/" ++ cask.LINKS_MANIFEST_NAME), 4096);
    defer testing.allocator.free(manifest);
    const want = try testing.allocator.print("{s}\n{s}\n", .{ fx.p("bin/editor"), fx.p("bin/editor-tunnel") });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, manifest);
}

test "an APPDIR binary naming a bundle other than the placed one is refused" {
    var fx = try Fixture.init("appdir_other");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"editor","name":["Editor"],"version":"1.0","url":"https://example.invalid/editor.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Editor.app"]},{"binary":["$APPDIR/Other.app/Contents/MacOS/x"],"target":"$HOMEBREW_PREFIX/bin/x"}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Other.app/Contents/MacOS/x"), "x");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    // Only the bundle this install placed is a legitimate link source; a
    // stanza reaching into a neighbour is an error, not a skip.
    try testing.expectError(error.InstallFailed, installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app")));
    try testing.expect(!exists(io, fx.p("bin/x")));
}

test "uninstall removes every placed link" {
    var fx = try Fixture.init("appdir_uninstall");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = malt.app_ctx.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"), "tunnel");
    var installer = cask.CaskInstaller.init(io, malt.app_ctx.processEnviron(), testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app"));
    try cask.recordInstall(&db, &c, fx.p("Applications/Editor.app"), null);
    // A manifest line that is not an absolute path is skipped, never asserted on.
    {
        const manifest_path = fx.p("Caskroom/editor/1.0/" ++ cask.LINKS_MANIFEST_NAME);
        const before = try test_io.readFileAbsoluteAlloc(io, testing.allocator, manifest_path, 4096);
        defer testing.allocator.free(before);
        const after = try testing.allocator.print("{s}relative\n", .{before});
        defer testing.allocator.free(after);
        try putFile(io, manifest_path, after);
    }

    try installer.uninstall("editor");

    // `app_path` still names the bundle; the links went with the manifest.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/editor"), &buf));
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/editor-tunnel"), &buf));
    try testing.expect(!exists(io, fx.p("Applications/Editor.app")));
    try testing.expect(!exists(io, fx.p("Caskroom/editor")));
    try testing.expect(!try cask.isInstalled(&db, "editor"));
}

test "an app cask installs and rolls back with its APPDIR binaries linked" {
    var fx = try Fixture.init("appdir_rollback");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try putFile(io, fx.p("stage/Editor.app/Contents/MacOS/editor"), "#!/bin/sh\necho 1.0\n");
    try putFile(io, fx.p("stage/Editor.app/Contents/MacOS/editor-tunnel"), "tunnel");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/editor-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    // A digest-pinned history row is what lets the rollback reuse the
    // cached zip offline.
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    const json = try testing.allocator.print(
        \\{{"token":"editor","name":["Editor"],"version":"1.0","url":"https://example.invalid/editor.zip","sha256":"{x}",
        \\ "artifacts":[{{"app":["Editor.app"]}},
        \\  {{"binary":["$APPDIR/Editor.app/Contents/MacOS/editor"],"target":"$HOMEBREW_PREFIX/bin/editor"}},
        \\  {{"binary":["$APPDIR/Editor.app/Contents/MacOS/editor-tunnel"],"target":"$HOMEBREW_PREFIX/bin/editor-tunnel"}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expectEqualStrings(fx.p("Applications/Editor.app"), app_path);
    try expectLinkInto(io, fx.p("bin/editor"), fx.p("Applications/Editor.app/Contents/MacOS/editor"));
    try expectLinkInto(io, fx.p("bin/editor-tunnel"), fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"));
    try cask.recordInstall(&db, &c, app_path, null);

    // A newer version replaced everything, then went missing: only the
    // history row and the cached zip are left to restore from.
    try db.exec("UPDATE casks SET version = '2.0' WHERE token = 'editor';");
    try test_io.deleteTreeAbsolute(io, fx.p("Applications/Editor.app"));
    try test_io.deleteTreeAbsolute(io, fx.p("Caskroom/editor"));

    // The outgoing 2.0 linked a helper 1.0 does not ship; the swap must
    // remove it rather than leave it pointing into the older bundle.
    const stale_manifest = try testing.allocator.print("{s}\n", .{fx.p("bin/editor-new")});
    defer testing.allocator.free(stale_manifest);
    try putFile(io, fx.p("Caskroom/editor/2.0/" ++ cask.LINKS_MANIFEST_NAME), stale_manifest);
    // Real links store the resolved path; the fixture must too.
    var apps_real: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const apps = apps_real[0..try std.Io.Dir.cwd().realPathFile(io, fx.p("Applications"), &apps_real)];
    const stale_target = try testing.allocator.print("{s}/Editor.app/Contents/MacOS/editor-new", .{apps});
    defer testing.allocator.free(stale_target);
    try std.Io.Dir.symLinkAbsolute(io, stale_target, fx.p("bin/editor-new"), .{});

    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("editor", "1.0");

    const info = (try cask.lookupInstalledChecked(&db, "editor")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1.0", info.version());
    try expectLinkInto(io, fx.p("bin/editor"), fx.p("Applications/Editor.app/Contents/MacOS/editor"));
    try expectLinkInto(io, fx.p("bin/editor-tunnel"), fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"));
    var stale: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/editor-new"), &stale));
}

test "an app cask whose declared binary is missing installs nothing" {
    var fx = try Fixture.init("appdir_partial");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    // The bundle ships `editor` but not `editor-tunnel`.
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/Editor.app/Contents/MacOS/editor"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/editor-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;

    // A half-linked install is worse than none: no bundle left in the app
    // dir, no dangling first link, nothing to roll back to.
    try testing.expectError(error.InstallFailed, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Applications/Editor.app")));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/editor"), &buf));
    try testing.expect(!exists(io, fx.p("Caskroom/editor/1.0/" ++ cask.LINKS_MANIFEST_NAME)));
    try testing.expect((try installer.readBinarySpec("editor", "1.0")) == null);
}

test "an app cask with a staged-path binary rolls back with its bundle and its link" {
    var fx = try Fixture.init("staged_rollback");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try putFile(io, fx.p("stage/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("stage/pad-cli"), "cli");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/pad-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    // The live shape of a few editors: the bundle plus a helper that sits
    // beside it in the archive rather than inside it.
    const json = try testing.allocator.print(
        \\{{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"{x}",
        \\ "artifacts":[{{"app":["Pad.app"]}},{{"binary":["pad-cli"],"target":"$HOMEBREW_PREFIX/bin/pad"}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expectEqualStrings(fx.p("Applications/Pad.app"), app_path);
    try cask.recordInstall(&db, &c, app_path, null);
    // The helper is linked from a Caskroom copy of the stage, and the
    // sidecar records it so the rollback can re-link it offline.
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Caskroom/pad/1.0/pad-cli"));
    var spec = (try installer.readBinarySpec("pad", "1.0")) orelse return error.TestUnexpectedResult;
    defer spec.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), spec.entries.len);
    try testing.expectEqualStrings("pad-cli", spec.entries[0].source);
    try testing.expectEqualStrings("pad", spec.entries[0].target.?);

    try db.exec("UPDATE casks SET version = '2.0' WHERE token = 'pad';");
    try test_io.deleteTreeAbsolute(io, fx.p("Applications/Pad.app"));
    try std.Io.Dir.deleteFileAbsolute(io, fx.p("bin/pad"));

    // The rollback must take the bundle path the install took, not the
    // binary-only one: the record cannot turn an app cask into a CLI cask,
    // and the helper comes back with the bundle.
    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("pad", "1.0");
    const info = (try cask.lookupInstalledChecked(&db, "pad")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(fx.p("Applications/Pad.app"), info.appPath().?);
    try testing.expect(exists(io, fx.p("Applications/Pad.app/Contents/MacOS/pad")));
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Caskroom/pad/1.0/pad-cli"));
}

// The live shape of a few editors: the bundle plus a helper that sits
// beside it in the archive rather than inside it.
const pad_json =
    \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"no_check",
    \\ "artifacts":[{"app":["Pad.app"]},{"binary":["pad-cli"],"target":"$HOMEBREW_PREFIX/bin/pad"}]}
;

test "an app cask links a relative binary from the Caskroom copy beside its placed bundle" {
    var fx = try Fixture.init("staged_link");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, pad_json);
    defer c.deinit();

    try putFile(io, fx.p("extract/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("extract/pad-cli"), "cli");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings(fx.p("Applications/Pad.app"), placed);
    try installer.linkPlacedBinaries(&c, placed);

    // The stage is gone after a real install, so the helper lives on in a
    // Caskroom copy that holds the stage minus the promoted bundle.
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Caskroom/pad/1.0/pad-cli"));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0/Pad.app")));
    const manifest = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Caskroom/pad/1.0/" ++ cask.LINKS_MANIFEST_NAME), 4096);
    defer testing.allocator.free(manifest);
    const want = try testing.allocator.print("{s}\n", .{fx.p("bin/pad")});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, manifest);
}

test "an app cask links APPDIR and relative binaries in one pass" {
    var fx = try Fixture.init("two_roots");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Pad.app"]},
        \\  {"binary":["$APPDIR/Pad.app/Contents/MacOS/pad"],"target":"pad"},
        \\  {"binary":["pad-cli"]}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("extract/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("extract/pad-cli"), "cli");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try installer.linkPlacedBinaries(&c, placed);

    // Each source resolves against its own root, and one manifest records
    // both so uninstall removes both.
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Applications/Pad.app/Contents/MacOS/pad"));
    try expectLinkInto(io, fx.p("bin/pad-cli"), fx.p("Caskroom/pad/1.0/pad-cli"));
    const manifest = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Caskroom/pad/1.0/" ++ cask.LINKS_MANIFEST_NAME), 4096);
    defer testing.allocator.free(manifest);
    const want = try testing.allocator.print("{s}\n{s}\n", .{ fx.p("bin/pad"), fx.p("bin/pad-cli") });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, manifest);
}

test "an app cask whose relative binary is missing from the stage installs nothing" {
    var fx = try Fixture.init("staged_partial");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, pad_json);
    defer c.deinit();

    // The archive ships the bundle but not the declared helper.
    try putFile(io, fx.p("stage/Pad.app/Contents/MacOS/pad"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/pad-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;

    // A declared helper that is missing is an error, not a skip: no bundle,
    // no link, no Caskroom copy left behind.
    try testing.expectError(error.InstallFailed, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Applications/Pad.app")));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/pad"), &buf));
    try testing.expect(!exists(io, fx.p("Caskroom/pad")));
}

test "uninstall removes the relative link, the bundle and the Caskroom copy" {
    var fx = try Fixture.init("staged_uninstall");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = malt.app_ctx.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, pad_json);
    defer c.deinit();

    try putFile(io, fx.p("extract/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("extract/pad-cli"), "cli");
    var installer = cask.CaskInstaller.init(io, malt.app_ctx.processEnviron(), testing.allocator, &db, fx.base, fx.p("cache"));
    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try installer.linkPlacedBinaries(&c, placed);
    try cask.recordInstall(&db, &c, placed, null);

    try installer.uninstall("pad");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/pad"), &buf));
    try testing.expect(!exists(io, fx.p("Applications/Pad.app")));
    try testing.expect(!exists(io, fx.p("Caskroom/pad")));
    try testing.expect(!try cask.isInstalled(&db, "pad"));
}

test "a tarball cask with an app and a relative binary promotes the bundle and links the binary" {
    var fx = try Fixture.init("staged_tar");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Pad.app"]},{"binary":["pad-cli"],"target":"$HOMEBREW_PREFIX/bin/pad"}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("src/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("src/pad-cli"), "cli");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const tgz = fx.p("cache/Cask/pad-1.0.tar.gz");
    try runTool(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Pad.app", "pad-cli" });

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;

    // The bundle wins the dispatch; the helper is linked from the extracted
    // tree, which for a tarball already is the Caskroom version dir. That
    // dir ends up as the stage minus the bundle, the same as zip and dmg.
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expectEqualStrings(fx.p("Applications/Pad.app"), app_path);
    try testing.expect(exists(io, fx.p("Applications/Pad.app/Contents/MacOS/pad")));
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Caskroom/pad/1.0/pad-cli"));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0/Pad.app")));
}

test "a binary-only cask whose archive also holds an app still takes the binary-only branch" {
    var fx = try Fixture.init("binary_with_stray_app");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"tool","name":["Tool"],"version":"1.0","url":"https://example.invalid/tool.zip","sha256":"no_check",
        \\ "artifacts":[{"binary":["tool"]}]}
    );
    defer c.deinit();

    // A fresh install trusts the declaration, not the archive: only a
    // rollback's artifact-less cask lets the stage decide.
    try putFile(io, fx.p("extract/tool"), "tool");
    try putFile(io, fx.p("extract/Stray.app/Contents/Info.plist"), "plist");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings(fx.p("bin/tool"), placed);
    try testing.expect(!exists(io, fx.p("Applications/Stray.app")));
}

const two_tools_json =
    \\{"token":"tools","name":["Tools"],"version":"1.0","url":"https://example.invalid/tools.zip","sha256":"no_check",
    \\ "artifacts":[{"binary":["a"]},{"binary":["b"]}]}
;

test "a binary-only cask with two stanzas records both links so uninstall removes both" {
    var fx = try Fixture.init("two_tools");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = malt.app_ctx.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, two_tools_json);
    defer c.deinit();

    try putFile(io, fx.p("extract/a"), "a");
    try putFile(io, fx.p("extract/b"), "b");
    var installer = cask.CaskInstaller.init(io, malt.app_ctx.processEnviron(), testing.allocator, &db, fx.base, fx.p("cache"));
    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings(fx.p("bin/a"), placed);
    try expectLinkInto(io, fx.p("bin/b"), fx.p("Caskroom/tools/1.0/b"));
    try cask.recordInstall(&db, &c, placed, null);

    // `app_path` names one link; the second must go through the manifest.
    try installer.uninstall("tools");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/a"), &buf));
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/b"), &buf));
}

test "a binary-only cask missing its second stanza installs nothing" {
    var fx = try Fixture.init("two_tools_partial");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, two_tools_json);
    defer c.deinit();

    try putFile(io, fx.p("extract/a"), "a");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    // No row will be written, so the first link and the Caskroom copy must
    // not outlive the failure.
    try testing.expectError(error.InstallFailed, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/a"), &buf));
    try testing.expect(!exists(io, fx.p("Caskroom/tools")));
}

test "uninstall refuses a version too long to name the links manifest" {
    var fx = try Fixture.init("long_version");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    const long = &@as([300]u8, @splat('9'));
    try db.exec("INSERT INTO casks(token,name,version,url,sha256,app_path) VALUES('x','x','" ++ long ++ "','https://e/x.zip','aa','/nowhere/X.app');");

    // A truncated version would silently miss the manifest and leave the
    // links dangling; refusing is the same choice `lookupInstalledChecked` makes.
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.UninstallFailed, installer.uninstall("x"));
}

test "a font cask that also declares an APPDIR binary still installs its fonts" {
    var fx = try Fixture.init("font_appdir");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"font-x","name":["FontX"],"version":"1.0","url":"https://example.invalid/x.zip","sha256":"no_check",
        \\ "artifacts":[{"font":["A.ttf"]},{"binary":["$APPDIR/X.app/Contents/MacOS/x"],"target":"x"}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("stage/A.ttf"), "AAA");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/font-x-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    // There is no bundle to link from, so the stanza is ignored the way it
    // was before, not turned into a failure that strands the placed fonts.
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expect(exists(io, fx.p("Fonts/A.ttf")));
}

test "a bin entry this cask does not own is refused, not replaced" {
    var fx = try Fixture.init("conflict");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"), "tunnel");
    try putFile(io, fx.p("Cellar/tool/1.0/bin/editor-tunnel"), "formula");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    // A formula's link and a plain file are both foreign; brew refuses the
    // same. The first stanza linked fine and must be unwound.
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Cellar/tool/1.0/bin/editor-tunnel"), fx.p("bin/editor-tunnel"), .{});
    try testing.expectError(error.LinkConflict, installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app")));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(fx.p("Cellar/tool/1.0/bin/editor-tunnel"), try linkTarget(io, fx.p("bin/editor-tunnel"), &buf));
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/editor"), &buf));

    try std.Io.Dir.cwd().deleteFile(io, fx.p("bin/editor-tunnel"));
    try putFile(io, fx.p("bin/editor-tunnel"), "user's own");
    try testing.expectError(error.LinkConflict, installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app")));
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("bin/editor-tunnel"), 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("user's own", body);
}

// --- review findings on the links manifest ---

test "a symlinked links manifest inside the archive cannot redirect the manifest write" {
    var fx = try Fixture.init("manifest_symlink");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, rabbit_json);
    defer c.deinit();

    // The archive plants `.malt-links` as a symlink to a user file; the
    // ditto copy into the Caskroom preserves it.
    try putFile(io, fx.p("victim"), "keep me\n");
    try putFile(io, fx.p("extract/rabbit"), "bin");
    try std.Io.Dir.symLinkAbsolute(io, fx.p("victim"), fx.p("extract/" ++ cask.LINKS_MANIFEST_NAME), .{});
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));

    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    const victim = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("victim"), 64);
    defer testing.allocator.free(victim);
    try testing.expectEqualStrings("keep me\n", victim);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.NotLink, std.Io.Dir.readLinkAbsolute(io, fx.p("Caskroom/rabbit/0.7.8/" ++ cask.LINKS_MANIFEST_NAME), &buf));
}

test "uninstall removes only bin links that still resolve into this cask" {
    var fx = try Fixture.init("manifest_planted");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = malt.app_ctx.processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"), "tunnel");
    try putFile(io, fx.p("Cellar/tool/1.0/bin/editor-tunnel"), "formula");
    try putFile(io, fx.p("secret"), "SECRET");
    var installer = cask.CaskInstaller.init(io, malt.app_ctx.processEnviron(), testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app"));
    try cask.recordInstall(&db, &c, fx.p("Applications/Editor.app"), null);

    // Since the install, a formula took over `editor-tunnel`, and the
    // manifest (which an archive can plant) names a file outside bin.
    try std.Io.Dir.cwd().deleteFile(io, fx.p("bin/editor-tunnel"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Cellar/tool/1.0/bin/editor-tunnel"), fx.p("bin/editor-tunnel"), .{});
    const manifest = try testing.allocator.print("{s}\n{s}\n{s}\n", .{ fx.p("bin/editor"), fx.p("bin/editor-tunnel"), fx.p("secret") });
    defer testing.allocator.free(manifest);
    try putFile(io, fx.p("Caskroom/editor/1.0/" ++ cask.LINKS_MANIFEST_NAME), manifest);

    try installer.uninstall("editor");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/editor"), &buf));
    try testing.expectEqualStrings(fx.p("Cellar/tool/1.0/bin/editor-tunnel"), try linkTarget(io, fx.p("bin/editor-tunnel"), &buf));
    try testing.expect(exists(io, fx.p("secret")));
}

test "a bin conflict is refused before the bundle on disk is touched" {
    var fx = try Fixture.init("precheck");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/Editor.app/Contents/MacOS/editor"), "new");
    try putFile(io, fx.p("stage/Editor.app/Contents/MacOS/editor-tunnel"), "new");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/editor-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    // The bundle already on disk and a formula's link in the way: the
    // refusal must come while that bundle is still whole.
    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "old");
    try putFile(io, fx.p("Cellar/tool/1.0/bin/editor-tunnel"), "formula");
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Cellar/tool/1.0/bin/editor-tunnel"), fx.p("bin/editor-tunnel"), .{});

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    try testing.expectError(error.LinkConflict, installer.install(&c));
    try testing.expectEqualStrings(fx.p("bin/editor-tunnel"), installer.conflictPath().?);
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Editor.app/Contents/MacOS/editor"), 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("old", body);
}

test "a failed rollback leaves the current version's links in place" {
    var fx = try Fixture.init("rollback_fails");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, editor_json);
    defer c.deinit();

    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor"), "bin");
    try putFile(io, fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"), "tunnel");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Editor.app"));
    try cask.recordInstall(&db, &c, fx.p("Applications/Editor.app"), null);

    // 0.9 is on record but its artefact is gone and we are offline.
    try db.exec("INSERT INTO cask_versions(token,version,url,sha256,artifact_type,cache_path) VALUES('editor','0.9','https://example.invalid/e.zip','aa','zip',NULL);");
    installer.offline = true;
    try testing.expect(if (installer.reinstallFromHistory("editor", "0.9")) |_| false else |_| true);
    try expectLinkInto(io, fx.p("bin/editor"), fx.p("Applications/Editor.app/Contents/MacOS/editor"));
    try expectLinkInto(io, fx.p("bin/editor-tunnel"), fx.p("Applications/Editor.app/Contents/MacOS/editor-tunnel"));
}

test "a caller-supplied override stands in when a version predates the sidecar" {
    var fx = try Fixture.init("no_sidecar");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try putFile(io, fx.p("stage/rabbit"), "#!/bin/sh\necho 0.7.8\n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/rabbit-0.7.8.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    const json = try testing.allocator.print(
        \\{{"token":"rabbit","name":["Rabbit"],"version":"0.7.8","url":"https://example.invalid/r.zip","sha256":"{x}",
        \\ "artifacts":[{{"binary":["rabbit"]}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();

    // The row and artefact exist as an older malt left them: no sidecar.
    try cask.recordInstall(&db, &c, fx.p("bin/rabbit"), null);
    try cask.recordCaskVersion(&db, "rabbit", "0.7.8", c.url, c.sha256, "zip", zip);
    try db.exec("UPDATE casks SET version = '0.8.0' WHERE token = 'rabbit';");

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    const entries = (try cask.collectBinaryArtifacts(testing.allocator, c.parsed.value.object)).?;
    defer testing.allocator.free(entries);
    installer.binary_entries_override = &.{};
    try testing.expectError(error.NothingToPlace, installer.reinstallFromHistory("rabbit", "0.7.8"));
    installer.binary_entries_override = entries;
    try installer.reinstallFromHistory("rabbit", "0.7.8");
    try expectLinkInto(io, fx.p("bin/rabbit"), fx.p("Caskroom/rabbit/0.7.8/rabbit"));
}

test "a sibling cask's link is not this cask's to replace" {
    var fx = try Fixture.init("sibling");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"foo","name":["Foo"],"version":"1","url":"https://example.invalid/foo.zip","sha256":"no_check","artifacts":[{"binary":["foo"]}]}
    );
    defer c.deinit();

    // `foo-cli` owns the name; a prefix compare would mistake its Caskroom
    // for `foo`'s.
    try putFile(io, fx.p("Caskroom/foo-cli/1.0/foo"), "sibling");
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Caskroom/foo-cli/1.0/foo"), fx.p("bin/foo"), .{});
    try putFile(io, fx.p("extract/foo"), "mine");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.LinkConflict, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(fx.p("Caskroom/foo-cli/1.0/foo"), try linkTarget(io, fx.p("bin/foo"), &buf));
}

test "a binary-only zip cask with a stray APPDIR stanza leaves no Caskroom copy behind" {
    var fx = try Fixture.init("mixed_zip");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"mixed","name":["Mixed"],"version":"1","url":"https://example.invalid/m.zip","sha256":"no_check",
        \\ "artifacts":[{"binary":["cli"]},{"binary":["$APPDIR/X.app/Contents/MacOS/x"],"target":"x"}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("stage/cli"), "cli");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/mixed-1.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    try testing.expectError(error.InstallFailed, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Caskroom/mixed")));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("bin/cli"), &buf));
}

test "a restore keeps the bundle when a declared helper cannot be linked" {
    var fx = try Fixture.init("restore_incomplete");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    // The old bundle ships `editor` only; the stand-in guessed from a newer
    // version also names `editor-tunnel`.
    try putFile(io, fx.p("stage/Editor.app/Contents/MacOS/editor"), "old");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/editor-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    const json = try testing.allocator.print(
        \\{{"token":"editor","name":["Editor"],"version":"1.0","url":"https://example.invalid/e.zip","sha256":"{x}","artifacts":[{{"app":["Editor.app"]}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();
    try cask.recordInstall(&db, &c, fx.p("Applications/Editor.app"), null);
    try cask.recordCaskVersion(&db, "editor", "1.0", c.url, c.sha256, "zip", zip);
    try db.exec("UPDATE casks SET version = '2.0' WHERE token = 'editor';");

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    const stand_in = [_]cask.BinaryEntry{
        .{ .source = "$APPDIR/Editor.app/Contents/MacOS/editor", .target = "editor" },
        .{ .source = "$APPDIR/Editor.app/Contents/MacOS/editor-tunnel", .target = "editor-tunnel" },
    };
    installer.binary_entries_override = &stand_in;

    // The user had this version; a link the guess got wrong must not cost
    // them the bundle, only be named.
    try testing.expectError(error.LinksIncomplete, installer.reinstallFromHistory("editor", "1.0"));
    try testing.expect(exists(io, fx.p("Applications/Editor.app/Contents/MacOS/editor")));
    const info = (try cask.lookupInstalledChecked(&db, "editor")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1.0", info.version());
    try testing.expect((try installer.readBinarySpec("editor", "1.0")) == null);
}

test "the conflict check screens only the links the install will create" {
    var fx = try Fixture.init("precheck_scope");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    // The staged-path shape: `pad-cli` is linked from the Caskroom copy, so
    // a formula holding the name is a conflict, not a skip.
    var c = try cask.parseCask(testing.allocator, pad_json);
    defer c.deinit();

    try putFile(io, fx.p("Cellar/pad/1.0/bin/pad"), "formula");
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("Cellar/pad/1.0/bin/pad"), fx.p("bin/pad"), .{});
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.LinkConflict, installer.checkLinkConflicts(&c));

    // A pkg without a matching install root still skips bundle-relative sources.
    var pkg = try cask.parseCask(testing.allocator,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.pkg","sha256":"no_check",
        \\ "artifacts":[{"binary":["$APPDIR/Pad.app/Contents/MacOS/pad"],"target":"pad"}]}
    );
    defer pkg.deinit();
    try installer.checkLinkConflicts(&pkg);

    var sdk = try cask.parseCask(testing.allocator,
        \\{"token":"sdk","url":"https://example.invalid/sdk.pkg","artifacts":[{"pkg":["sdk.pkg"]},
        \\{"uninstall":[{"delete":["/Applications/SDK"]}]},{"binary":["/Applications/SDK/bin/pad"]}]}
    );
    defer sdk.deinit();
    try testing.expectError(error.LinkConflict, installer.checkLinkConflicts(&sdk));
}

test "an upgrade repoints the relative link at the new Caskroom copy and drops the old one" {
    var fx = try Fixture.init("staged_upgrade");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    // The appdir is pinned under the fixture so the swap never reaches the
    // real /Applications.
    const block = try a.allocSentinel(?[*:0]const u8, 1, null);
    block[0] = (try a.printSentinel("MALT_APPDIR={s}/Applications", .{fx.base}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();

    // 1.0 as the fixed install leaves it: bundle, Caskroom copy, link, row.
    try putFile(io, fx.p("Applications/Pad.app/Contents/MacOS/pad"), "1.0");
    try putFile(io, fx.p("Caskroom/pad/1.0/pad-cli"), "1.0");
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    // An install links the resolved source path, and ownership is judged
    // on resolved paths.
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_cli = real_buf[0..try std.Io.Dir.cwd().realPathFile(io, fx.p("Caskroom/pad/1.0/pad-cli"), &real_buf)];
    try std.Io.Dir.symLinkAbsolute(io, real_cli, fx.p("bin/pad"), .{});
    try putFile(io, fx.p("Caskroom/pad/1.0/" ++ cask.LINKS_MANIFEST_NAME), try a.print("{s}\n", .{fx.p("bin/pad")}));
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCask(testing.allocator, pad_json);
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, fx.p("Applications/Pad.app"), null);
    }

    // 2.0 in the offline API cache, its zip in the artefact cache.
    try putFile(io, fx.p("stage/Pad.app/Contents/MacOS/pad"), "2.0");
    try putFile(io, fx.p("stage/pad-cli"), "2.0");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/pad-2.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    try putFile(io, fx.p("cache/api/cask_pad.json"), try a.print(
        \\{{"token":"pad","name":["Pad"],"version":"2.0","url":"https://example.invalid/pad-2.0.zip","sha256":"{x}",
        \\ "artifacts":[{{"app":["Pad.app"]}},{{"binary":["pad-cli"],"target":"$HOMEBREW_PREFIX/bin/pad"}}]}}
    , .{digest}));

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
    malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "pad" }) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    // The outgoing link is this cask's own, so the swap takes it over rather
    // than refusing it, and the outgoing copy goes with the outgoing version.
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Caskroom/pad/2.0/pad-cli"));
    const helper = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("bin/pad"), 64);
    defer testing.allocator.free(helper);
    try testing.expectEqualStrings("2.0", helper);
    const placed = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Applications/Pad.app/Contents/MacOS/pad"), 64);
    defer testing.allocator.free(placed);
    try testing.expectEqualStrings("2.0", placed);
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0")));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/2.0/Pad.app")));
}

test "the Caskroom copy holds only the entries the linked helpers need" {
    var fx = try Fixture.init("copy_scope");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Pad.app"]},{"binary":["pad-cli"]},{"binary":["Extras/pad.sh"],"target":"pad-sh"}]}
    );
    defer c.deinit();

    // A dmg volume's usual clutter beside the declared helpers.
    try putFile(io, fx.p("extract/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("extract/pad-cli"), "cli");
    try putFile(io, fx.p("extract/Extras/pad.sh"), "sh");
    try putFile(io, fx.p("extract/Extras/Manual.pdf"), "pdf");
    try putFile(io, fx.p("extract/Other.app/Contents/Info.plist"), "plist");
    try putFile(io, fx.p("extract/.Trashes/x"), "x");
    try std.Io.Dir.symLinkAbsolute(io, "/Applications", fx.p("extract/Applications"), .{});
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try installer.linkPlacedBinaries(&c, placed);

    try expectLinkInto(io, fx.p("bin/pad-cli"), fx.p("Caskroom/pad/1.0/pad-cli"));
    try expectLinkInto(io, fx.p("bin/pad-sh"), fx.p("Caskroom/pad/1.0/Extras/pad.sh"));
    // The named entry comes whole; nothing else from the stage does.
    try testing.expect(exists(io, fx.p("Caskroom/pad/1.0/Extras/Manual.pdf")));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0/Pad.app")));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0/Other.app")));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0/.Trashes")));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(io, fx.p("Caskroom/pad/1.0/Applications"), &buf));
}

test "a bundle reached through a stage symlink is never deleted from where the link points" {
    var fx = try Fixture.init("symlink_bundle");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    // A nested `app` name whose first component the archive plants as a
    // symlink to a directory the user owns.
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Applications/Victim.app"]},{"binary":["pad-cli"]}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("victim/Victim.app/Contents/MacOS/victim"), "precious");
    try putFile(io, fx.p("extract/pad-cli"), "cli");
    try std.Io.Dir.symLinkAbsolute(io, fx.p("victim"), fx.p("extract/Applications"), .{});
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try installer.linkPlacedBinaries(&c, placed);

    try testing.expect(exists(io, fx.p("victim/Victim.app/Contents/MacOS/victim")));
    try expectLinkInto(io, fx.p("bin/pad-cli"), fx.p("Caskroom/pad/1.0/pad-cli"));
}

test "a tarball bundle reached through an archive symlink is left in place, not deleted through it" {
    var fx = try Fixture.init("symlink_tar");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.tar.gz","sha256":"no_check",
        \\ "artifacts":[{"app":["Applications/Pad.app"]}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("src/Real/Pad.app/Contents/MacOS/pad"), "bin");
    {
        // A relative link, as an archive carries it.
        var src_dir = try std.Io.Dir.openDirAbsolute(io, fx.p("src"), .{});
        defer src_dir.close(io);
        try src_dir.symLink(io, "Real", "Applications", .{});
    }
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const tgz = fx.p("cache/Cask/pad-1.0.tar.gz");
    try runTool(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("src"), "Real", "Applications" });

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expectEqualStrings("Pad.app", std.Io.Dir.path.basename(app_path));
    // The duplicate under the Caskroom is only reclaimed when the name is a
    // single component; a nested name could resolve through a symlink.
    try testing.expect(exists(io, fx.p("Caskroom/pad/1.0/Real/Pad.app/Contents/MacOS/pad")));
}

test "a staged-relative binary inside the declared bundle links from the placed bundle" {
    var fx = try Fixture.init("bundle_relative");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    // The live shape of a CLI shipped as a bundle: the source names the
    // bundle by its staged name, not through `$APPDIR`.
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"clean","name":["Clean"],"version":"5.0","url":"https://example.invalid/clean.zip","sha256":"no_check",
        \\ "artifacts":[{"app":["Clean.app"]},{"binary":["Clean.app/Contents/MacOS/clean",{"target":"cmm"}]}]}
    );
    defer c.deinit();

    try putFile(io, fx.p("extract/Clean.app/Contents/MacOS/clean"), "bin");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    const placed = try installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c);
    defer testing.allocator.free(placed);
    try installer.linkPlacedBinaries(&c, placed);

    try expectLinkInto(io, fx.p("bin/cmm"), fx.p("Applications/Clean.app/Contents/MacOS/clean"));
    try testing.expect(!exists(io, fx.p("Caskroom/clean/5.0/Clean.app")));
}

test "a binary-only cask whose archive holds an app rolls back to its links, not to a bundle" {
    var fx = try Fixture.init("binary_stray_app_rollback");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    // The live shape: a CLI whose archive root is a `.app` the cask never
    // declares, with every binary inside it.
    try putFile(io, fx.p("stage/Tool.app/Contents/MacOS/tool"), "1.0");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/tool-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    const json = try testing.allocator.print(
        \\{{"token":"tool","name":["Tool"],"version":"1.0","url":"https://example.invalid/tool.zip","sha256":"{x}",
        \\ "artifacts":[{{"binary":["Tool.app/Contents/MacOS/tool"]}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try testing.expectEqualStrings(fx.p("bin/tool"), app_path);
    try cask.recordInstall(&db, &c, app_path, null);
    try db.exec("UPDATE casks SET version = '2.0' WHERE token = 'tool';");

    // The record says this cask links binaries; the stage's `.app` must not
    // turn the rollback into a bundle install that drops every link.
    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("tool", "1.0");
    try expectLinkInto(io, fx.p("bin/tool"), fx.p("Caskroom/tool/1.0/Tool.app/Contents/MacOS/tool"));
    try testing.expect(!exists(io, fx.p("Applications/Tool.app")));
    const info = (try cask.lookupInstalledChecked(&db, "tool")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(fx.p("bin/tool"), info.appPath().?);
}

test "a successful rollback reclaims the outgoing version's Caskroom dir" {
    var fx = try Fixture.init("rollback_reclaim");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);

    try putFile(io, fx.p("stage/Pad.app/Contents/MacOS/pad"), "1.0");
    try putFile(io, fx.p("stage/pad-cli"), "1.0");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    try test_io.cwd().createDirPath(io, fx.p("Applications"));
    const zip = fx.p("cache/Cask/pad-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const zip_bytes = try test_io.readFileAbsoluteAlloc(io, testing.allocator, zip, 1 << 20);
    defer testing.allocator.free(zip_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(zip_bytes, &digest, .{});
    const json = try testing.allocator.print(
        \\{{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"{x}",
        \\ "artifacts":[{{"app":["Pad.app"]}},{{"binary":["pad-cli"],"target":"$HOMEBREW_PREFIX/bin/pad"}}]}}
    , .{digest});
    defer testing.allocator.free(json);
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();

    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const app_path = try installer.install(&c);
    defer testing.allocator.free(app_path);
    try cask.recordInstall(&db, &c, app_path, null);
    // 2.0 as an install left it: its own Caskroom copy and the row.
    try putFile(io, fx.p("Caskroom/pad/2.0/pad-cli"), "2.0");
    try db.exec("UPDATE casks SET version = '2.0' WHERE token = 'pad';");

    // The cached artefact is what a roll-forward re-installs from, so the
    // outgoing copy has nothing left to serve.
    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("pad", "1.0");
    try testing.expect(!exists(io, fx.p("Caskroom/pad/2.0")));
    try expectLinkInto(io, fx.p("bin/pad"), fx.p("Caskroom/pad/1.0/pad-cli"));
}

const wrapper_json =
    \\{"token":"tool","version":"1.0","url":"https://example.invalid/tool.zip","sha256":"no_check",
    \\ "artifacts":[{"command_wrapper":["tool",{"executable":"$HOMEBREW_PREFIX/Caskroom/tool/1.0/payload","env":{"WRAPPER_TEST":"a'b $(echo unsafe)"},"args":["fixed argument",""]}],"target":"$HOMEBREW_PREFIX/bin/tool"}]}
;

test "command_wrapper participates in binary link conflict checks" {
    var fx = try Fixture.init("wrapper_conflict");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, wrapper_json);
    defer c.deinit();
    try putFile(io, fx.p("bin/tool"), "user's executable");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.LinkConflict, installer.checkLinkConflicts(&c));
}

test "command_wrapper preserves env and argv through install rollback and uninstall" {
    try wrapperLifecycle(false);
}

test "command_wrapper tarball preserves env and argv through offline rollback" {
    try wrapperLifecycle(true);
}

fn wrapperLifecycle(tarball: bool) !void {
    var fx = try Fixture.init("wrapper_lifecycle");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, wrapper_json);
    defer c.deinit();
    try putFile(io, fx.p("stage/payload"), "#!/bin/sh\nprintf '<%s>\\n' \"$WRAPPER_TEST\" \"$@\"\nexit 7\n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p(if (tarball) "cache/Cask/tool-1.0.tar.gz" else "cache/Cask/tool-1.0.zip");
    if (tarball) {
        c.url = "https://example.invalid/tool.tar.gz";
        try runTool(&.{ "/usr/bin/tar", "-czf", zip, "-C", fx.p("stage"), "payload" });
    } else try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const digest = try cask.hashFileSha256(io, zip);
    c.sha256 = &digest;
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.retain_history = true;
    installer.prefetched_artifact = zip;
    const placed = try installer.install(&c);
    defer testing.allocator.free(placed);
    try cask.recordInstall(&db, &c, placed, null);
    try expectWrapperOutput(io, placed);
    try installer.uninstall("tool");
    try testing.expect(!exists(io, placed));
    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("tool", "1.0");
    try expectWrapperOutput(io, placed);
    try installer.uninstall("tool");
    try testing.expect(!exists(io, placed));
}

fn expectWrapperOutput(io: std.Io, path: []const u8) !void {
    const result = try std.process.run(testing.allocator, io, .{
        .argv = &.{ path, "user's argument", "$(echo unsafe)", "" },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, result.term);
    try testing.expectEqualStrings("<a'b $(echo unsafe)>\n<fixed argument>\n<>\n<user's argument>\n<$(echo unsafe)>\n<>\n", result.stdout);
}

fn expectInvalidWrapper(value: []const u8) !void {
    const json = try testing.allocator.print("{{\"token\":\"tool\",\"version\":\"1\",\"url\":\"https://example.invalid/tool.zip\",\"artifacts\":[{{\"command_wrapper\":{s}}}]}}", .{value});
    defer testing.allocator.free(json);
    if (cask.parseCask(testing.allocator, json)) |parsed| {
        var c = parsed;
        c.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.ParseFailed, err);
}

test "command_wrapper refuses a name escaping bin" {
    try expectInvalidWrapper(
        \\["../escape",{"executable":"payload"}]
    );
}
test "command_wrapper refuses an executable escaping the stage" {
    try expectInvalidWrapper(
        \\["tool",{"executable":"../../escape"}]
    );
}
test "command_wrapper refuses an executable escaping the prefix" {
    try expectInvalidWrapper(
        \\["tool",{"executable":"$HOMEBREW_PREFIX/../escape"}]
    );
}
test "command_wrapper refuses invalid environment names" {
    try expectInvalidWrapper(
        \\["tool",{"executable":"payload","env":{"INVALID=NAME":"x"}}]
    );
}
test "command_wrapper refuses non-string environment values" {
    try expectInvalidWrapper(
        \\["tool",{"executable":"payload","env":{"OK":true}}]
    );
}
test "command_wrapper refuses non-string arguments" {
    try expectInvalidWrapper(
        \\["tool",{"executable":"payload","args":[42]}]
    );
}
test "command_wrapper refuses NUL in arguments" {
    try expectInvalidWrapper(
        \\["tool",{"executable":"payload","args":["\u0000"]}]
    );
}
// A wrapper form malt does not run must not hide the rest of the cask from
// parse, so info, outdated and the app install still work.
fn expectSkippedWrapper(json: []const u8) !void {
    var c = try cask.parseCask(testing.allocator, json);
    defer c.deinit();
    try testing.expect((try cask.collectBinaryArtifacts(testing.allocator, c.parsed.value.object)) == null);
}

test "command_wrapper with content mixed with other options is skipped, not a parse failure" {
    try expectSkippedWrapper(
        \\{"token":"tool","version":"1","url":"https://example.invalid/tool.zip","artifacts":[{"command_wrapper":["tool",{"content":"arbitrary script","args":["a"]}]}]}
    );
}

test "command_wrapper with an absolute system executable is skipped, not a parse failure" {
    try expectSkippedWrapper(
        \\{"token":"ide","version":"1","url":"https://example.invalid/ide.dmg","artifacts":[{"app":["IDE.app"]},{"command_wrapper":["ide",{"executable":"/usr/bin/open","args":["-na","IDE.app","--args"]}],"target":"$HOMEBREW_PREFIX/bin/ide"}]}
    );
}

test "command_wrapper shapes without a runnable executable are skipped" {
    const shapes = [_][]const u8{
        \\"tool"
        ,
        \\["tool"]
        ,
        \\["tool","payload"]
        ,
        \\["tool",{"args":["a"]}]
        ,
        \\["tool",{"executable":42}]
        ,
        \\["tool",{"executable":"payload","content":"echo"}]
        ,
        \\["tool",{"executable":"/Applications/Tool.app/Contents/MacOS/tool"}]
        ,
        // A prefix path outside the Caskroom only exists after a flight step.
        \\["tool",{"executable":"$HOMEBREW_PREFIX/share/tool/run"}]
        ,
        \\["tool",{"executable":"$HOMEBREW_PREFIX/Caskroomx/run"}]
    };
    for (shapes) |shape| {
        const json = try testing.allocator.print("{{\"token\":\"tool\",\"version\":\"1\",\"url\":\"https://example.invalid/tool.zip\",\"artifacts\":[{{\"command_wrapper\":{s}}}]}}", .{shape});
        defer testing.allocator.free(json);
        expectSkippedWrapper(json) catch |e| {
            std.debug.print("shape: {s}\n", .{shape});
            return e;
        };
    }
}

test "command_wrapper expands the prefix placeholder in env and args" {
    var fx = try Fixture.init("wrapper_placeholder");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"tool","version":"1.0","url":"https://example.invalid/tool.zip","artifacts":[{"command_wrapper":["tool",{"executable":"payload","env":{"TOOL_HOME":"$HOMEBREW_PREFIX/share/tool"},"args":["--prefix","$HOMEBREW_PREFIX/lib"]}]}]}
    );
    defer c.deinit();
    try putFile(io, fx.p("Caskroom/tool/1.0/payload"), "#!/bin/sh\nprintf '<%s>' \"$TOOL_HOME\" \"$@\"\n");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Tool.app"));
    const result = try std.process.run(testing.allocator, io, .{ .argv = &.{fx.p("bin/tool")} });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    const want = try fx.arena.allocator().print("<{s}/share/tool><--prefix><{s}/lib>", .{ fx.base, fx.base });
    try testing.expectEqualStrings(want, result.stdout);
    // Resolving the app dir creates it, and nothing here names it.
    try testing.expect(!exists(io, fx.p("Applications")));
}

test "command_wrapper without a placed bundle expands APPDIR in env and args to the app dir" {
    var fx = try Fixture.init("wrapper_appdir_arg");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"tool","version":"1.0","url":"https://example.invalid/tool.zip","artifacts":[{"command_wrapper":["tool",{"executable":"payload","args":["$APPDIR/Other.app"]}]},{"command_wrapper":["envtool",{"executable":"payload","env":{"APP":"$APPDIR/Env.app"}}]}]}
    );
    defer c.deinit();
    try putFile(io, fx.p("Caskroom/tool/1.0/payload"), "#!/bin/sh\nprintf '<%s>' \"$APP\" \"$@\"\n");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Tool.app"));
    // A non-default prefix keeps its apps under `<prefix>/Applications`.
    // Each wrapper names the app dir in one place only, so each place is checked.
    const cases = [_]struct { bin: []const u8, want: []const u8 }{
        .{ .bin = "bin/tool", .want = "<><{s}/Applications/Other.app>" },
        .{ .bin = "bin/envtool", .want = "<{s}/Applications/Env.app>" },
    };
    inline for (cases) |case| {
        const result = try std.process.run(testing.allocator, io, .{ .argv = &.{fx.p(case.bin)} });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        const want = try fx.arena.allocator().print(case.want, .{fx.base});
        try testing.expectEqualStrings(want, result.stdout);
    }
}

test "several command_wrappers and a binary in one cask each link and uninstall" {
    var fx = try Fixture.init("wrapper_many");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"multi","version":"1.0","url":"https://example.invalid/multi.zip","sha256":"no_check","artifacts":[
        \\ {"command_wrapper":["one",{"executable":"run","args":["first"]}],"target":"$HOMEBREW_PREFIX/bin/one"},
        \\ {"binary":["plain"],"target":"$HOMEBREW_PREFIX/bin/plain"},
        \\ {"command_wrapper":["two",{"executable":"run","args":["second"]}],"target":"$HOMEBREW_PREFIX/bin/two"}]}
    );
    defer c.deinit();
    try putFile(io, fx.p("stage/run"), "#!/bin/sh\nprintf '%s' \"$1\"\n");
    try putFile(io, fx.p("stage/plain"), "#!/bin/sh\n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/multi-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const digest = try cask.hashFileSha256(io, zip);
    c.sha256 = &digest;
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = zip;
    const placed = try installer.install(&c);
    defer testing.allocator.free(placed);
    try cask.recordInstall(&db, &c, placed, null);

    // Each wrapper keeps its own args, so neither file overwrote the other.
    for ([_][2][]const u8{ .{ "one", "first" }, .{ "two", "second" } }) |pair| {
        try expectLinkInto(io, fx.p(try fx.arena.allocator().print("bin/{s}", .{pair[0]})), fx.p(try fx.arena.allocator().print("Caskroom/multi/1.0/.malt-wrapper-{s}", .{pair[0]})));
        const result = try std.process.run(testing.allocator, io, .{ .argv = &.{fx.p(try fx.arena.allocator().print("bin/{s}", .{pair[0]}))} });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expectEqualStrings(pair[1], result.stdout);
    }
    try expectLinkInto(io, fx.p("bin/plain"), fx.p("Caskroom/multi/1.0/plain"));
    const manifest = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Caskroom/multi/1.0/" ++ cask.LINKS_MANIFEST_NAME), 4096);
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings(try fx.arena.allocator().print("{s}\n{s}\n{s}\n", .{ fx.p("bin/one"), fx.p("bin/plain"), fx.p("bin/two") }), manifest);

    try installer.uninstall("multi");
    for ([_][]const u8{ "bin/one", "bin/plain", "bin/two", "Caskroom/multi" }) |gone| try testing.expect(!exists(io, fx.p(gone)));
}

test "command_wrapper links the generated wrapper, not a same-named payload file" {
    var fx = try Fixture.init("wrapper_decoy");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, wrapper_json);
    defer c.deinit();
    try putFile(io, fx.p("Caskroom/tool/1.0/payload"), "#!/bin/sh\n");
    // Archive entries with the wrapper's name sort before and after the
    // top-level file, so any walk order meets one of them first.
    for ([_][]const u8{ "a", "m", "z", ".a", "_" }) |d| {
        try putFile(io, try fx.arena.allocator().print("{s}/Caskroom/tool/1.0/{s}/.malt-wrapper-tool", .{ fx.base, d }), "decoy");
    }
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Tool.app"));
    try expectLinkInto(io, fx.p("bin/tool"), fx.p("Caskroom/tool/1.0/.malt-wrapper-tool"));
}

test "a command_wrapper whose executable is its own wrapper file is refused" {
    var fx = try Fixture.init("wrapper_self_exec");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"tool","version":"1.0","url":"https://example.invalid/tool.zip","artifacts":[{"command_wrapper":["tool",{"executable":".malt-wrapper-tool"}]}]}
    );
    defer c.deinit();
    // A reinstall finds the wrapper from the last install. A wrapper that
    // runs itself would loop forever, so the link must fail.
    try putFile(io, fx.p("Caskroom/tool/1.0/.malt-wrapper-tool"), "#!/bin/sh\n");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.InstallFailed, installer.linkPlacedBinaries(&c, fx.p("Applications/Tool.app")));
    try testing.expect(!exists(io, fx.p("bin/tool")));
}

test "an upgrade from a binary stanza to a command_wrapper takes over the old link" {
    var fx = try Fixture.init("wrapper_upgrade");
    defer fx.deinit();
    _ = test_io.c.setenv("MALT_PREFIX", fx.base.ptr, 1);
    defer _ = test_io.c.unsetenv("MALT_PREFIX");
    const a = fx.arena.allocator();
    const block = try a.allocSentinel(?[*:0]const u8, 1, null);
    block[0] = (try a.printSentinel("MALT_APPDIR={s}/Applications", .{fx.base}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();

    // 1.0 as a binary install leaves it: Caskroom copy, link, manifest, row.
    try putFile(io, fx.p("Caskroom/tool/1.0/tool"), "#!/bin/sh\necho 1.0\n");
    try test_io.cwd().createDirPath(io, fx.p("bin"));
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_tool = real_buf[0..try std.Io.Dir.cwd().realPathFile(io, fx.p("Caskroom/tool/1.0/tool"), &real_buf)];
    try std.Io.Dir.symLinkAbsolute(io, real_tool, fx.p("bin/tool"), .{});
    try putFile(io, fx.p("Caskroom/tool/1.0/" ++ cask.LINKS_MANIFEST_NAME), try a.print("{s}\n", .{fx.p("bin/tool")}));
    {
        try test_io.cwd().createDirPath(io, fx.p("db"));
        var db = try sqlite.Database.open(fx.p("db/malt.db"));
        defer db.close();
        try schema.initSchema(&db);
        var c1 = try cask.parseCask(testing.allocator,
            \\{"token":"tool","version":"1.0","url":"https://example.invalid/tool-1.0.zip","sha256":"no_check",
            \\ "artifacts":[{"binary":["tool"],"target":"$HOMEBREW_PREFIX/bin/tool"}]}
        );
        defer c1.deinit();
        try cask.recordInstall(&db, &c1, fx.p("bin/tool"), null);
    }

    // 2.0 swaps the binary for a wrapper around a payload.
    try putFile(io, fx.p("stage/payload"), "#!/bin/sh\nprintf '<%s>' \"$TOOL_MODE\" \"$@\"\n");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const zip = fx.p("cache/Cask/tool-2.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), zip });
    const digest = try cask.hashFileSha256(io, zip);
    try putFile(io, fx.p("cache/api/cask_tool.json"), try a.print(
        \\{{"token":"tool","version":"2.0","url":"https://example.invalid/tool-2.0.zip","sha256":"{s}",
        \\ "artifacts":[{{"command_wrapper":["tool",{{"executable":"$HOMEBREW_PREFIX/Caskroom/tool/2.0/payload","env":{{"TOOL_MODE":"wrapped"}},"args":["fixed"]}}],"target":"$HOMEBREW_PREFIX/bin/tool"}}]}}
    , .{digest}));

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
    malt.upgrade.execute(&ctx, testing.allocator, &.{ "--cask", "tool" }) catch |e| {
        std.debug.print("{s}\n", .{captured.items});
        return e;
    };

    try expectLinkInto(io, fx.p("bin/tool"), fx.p("Caskroom/tool/2.0/.malt-wrapper-tool"));
    const result = try std.process.run(testing.allocator, io, .{ .argv = &.{ fx.p("bin/tool"), "user" } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("<wrapped><fixed><user>", result.stdout);
    try testing.expect(!exists(io, fx.p("Caskroom/tool/1.0")));
}

test "command_wrapper links an APPDIR executable with a single fixed argument" {
    var fx = try Fixture.init("wrapper_appdir");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"tool","version":"1.0","url":"https://example.invalid/tool.zip","artifacts":[{"app":["Tool.app"]},{"command_wrapper":["tool",{"executable":"$APPDIR/Tool.app/Contents/MacOS/payload","args":"a'b"}]}]}
    );
    defer c.deinit();
    try putFile(io, fx.p("Applications/Tool.app/Contents/MacOS/payload"), "#!/bin/sh\nprintf '%s' \"$1\"\n");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try installer.linkPlacedBinaries(&c, fx.p("Applications/Tool.app"));
    const result = try std.process.run(testing.allocator, io, .{ .argv = &.{fx.p("bin/tool")} });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try testing.expectEqualStrings("a'b", result.stdout);
}

test "command_wrapper refuses a symlinked executable outside its cask" {
    var fx = try Fixture.init("wrapper_escape");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, wrapper_json);
    defer c.deinit();
    try putFile(io, fx.p("outside"), "untouched");
    try test_io.cwd().createDirPath(io, fx.p("extract"));
    try std.Io.Dir.symLinkAbsolute(io, fx.p("outside"), fx.p("extract/payload"), .{});
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.AccessDenied, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    try testing.expect(!exists(io, fx.p("bin/tool")));
}

// A cask whose only artifact is a wrapper malt cannot run (it points at a
// system executable), so the cask has nothing to place.
const content_wrapper_json =
    \\{"token":"gogs","name":["Gogs"],"version":"0.14.4","url":"https://example.invalid/gogs.zip","sha256":"no_check",
    \\ "artifacts":[{"command_wrapper":["gogs",{"executable":"/usr/bin/gogs"}],"target":"$HOMEBREW_PREFIX/bin/gogs"},{"zap":[]}]}
;

test "a zip cask with only a skipped wrapper reports nothing to place and links nothing" {
    var fx = try Fixture.init("nothing_zip");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, content_wrapper_json);
    defer c.deinit();

    try putFile(io, fx.p("extract/gogs/gogs"), "bin");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.NothingToPlace, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
    try testing.expect(!exists(io, fx.p("bin/gogs")));
    try testing.expect(!exists(io, fx.p("Caskroom/gogs")));
}

test "a zip cask with no artifacts and no bundle reports nothing to place" {
    var fx = try Fixture.init("nothing_bare");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator,
        \\{"token":"bare","version":"1","url":"https://example.invalid/bare.zip","sha256":"no_check","artifacts":[]}
    );
    defer c.deinit();

    try putFile(io, fx.p("extract/README"), "x");
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    try testing.expectError(error.NothingToPlace, installer.placeExtracted(fx.p("extract"), fx.p("Applications"), &c));
}

test "a tarball cask with only a skipped wrapper reports nothing to place and keeps no stage" {
    var fx = try Fixture.init("nothing_tar");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, content_wrapper_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/gogs/gogs"), "bin");
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const tgz = fx.p("cache/Cask/gogs-0.14.4.tar.gz");
    c.url = "https://example.invalid/gogs.tar.gz";
    try runTool(&.{ "/usr/bin/tar", "-czf", tgz, "-C", fx.p("stage"), "gogs" });
    const digest = try cask.hashFileSha256(io, tgz);
    c.sha256 = &digest;
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = tgz;
    try testing.expectError(error.NothingToPlace, installer.install(&c));
    try testing.expect(!exists(io, fx.p("Caskroom/gogs")));
}

// The live shape: the API spells the script as inline `content`, with the
// prefix as a placeholder.
const gogs_json =
    \\{"token":"gogs","name":["Gogs"],"version":"0.14.4","url":"https://example.invalid/gogs.zip","sha256":"no_check",
    \\ "artifacts":[{"command_wrapper":["gogs",{"content":"#!/bin/sh\ncd '$HOMEBREW_PREFIX/Caskroom/gogs/0.14.4/gogs' && ./gogs \"$@\"\n"}],"target":"$HOMEBREW_PREFIX/bin/gogs"},{"zap":[]}]}
;

test "a content wrapper cask installs from a zip and runs its payload" {
    try contentWrapperLifecycle(false);
}

test "a content wrapper cask installs from a tarball and runs its payload" {
    try contentWrapperLifecycle(true);
}

fn contentWrapperLifecycle(tarball: bool) !void {
    var fx = try Fixture.init("content_wrapper");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, gogs_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/gogs/gogs"), "#!/bin/sh\nprintf 'ran:%s' \"$1\"\n");
    try runTool(&.{ "/bin/chmod", "755", fx.p("stage/gogs/gogs") });
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const archive = fx.p(if (tarball) "cache/Cask/gogs-0.14.4.tar.gz" else "cache/Cask/gogs-0.14.4.zip");
    if (tarball) {
        c.url = "https://example.invalid/gogs.tar.gz";
        try runTool(&.{ "/usr/bin/tar", "-czf", archive, "-C", fx.p("stage"), "gogs" });
    } else try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), archive });
    const digest = try cask.hashFileSha256(io, archive);
    c.sha256 = &digest;
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.retain_history = true;
    installer.prefetched_artifact = archive;
    const placed = try installer.install(&c);
    defer testing.allocator.free(placed);
    try cask.recordInstall(&db, &c, placed, null);
    try expectContentWrapperRuns(io, fx.p("bin/gogs"));
    // The placeholder is gone and the script is not writable by others.
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("Caskroom/gogs/0.14.4/.malt-wrapper-gogs"), 1 << 16);
    defer testing.allocator.free(body);
    try testing.expect(std.mem.find(u8, body, "$HOMEBREW_PREFIX") == null);
    try testing.expect(std.mem.find(u8, body, fx.base) != null);
    const st = try std.Io.Dir.cwd().statFile(io, fx.p("Caskroom/gogs/0.14.4/.malt-wrapper-gogs"), .{});
    try testing.expectEqual(@as(u32, 0o755), @backingInt(st.permissions) & 0o7777);

    try installer.uninstall("gogs");
    try testing.expect(!exists(io, fx.p("bin/gogs")));
    installer.prefetched_artifact = null;
    try installer.reinstallFromHistory("gogs", "0.14.4");
    try expectContentWrapperRuns(io, fx.p("bin/gogs"));
    try installer.uninstall("gogs");
    try testing.expect(!exists(io, fx.p("bin/gogs")));
}

fn expectContentWrapperRuns(io: std.Io, path: []const u8) !void {
    const result = try std.process.run(testing.allocator, io, .{ .argv = &.{ path, "hi" } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try testing.expectEqualStrings("ran:hi", result.stdout);
}

const pad_content_json =
    \\{"token":"pad","name":["Pad"],"version":"1.0","url":"https://example.invalid/pad.zip","sha256":"no_check",
    \\ "artifacts":[{"app":["Pad.app"]},
    \\  {"command_wrapper":["pad-run",{"content":"#!/bin/sh\n'$HOMEBREW_PREFIX/Caskroom/pad/1.0/Extras/run.sh' \"$@\"\n"}],"target":"$HOMEBREW_PREFIX/bin/pad-run"}]}
;

test "an app cask keeps the payload its content script runs, through install and uninstall" {
    var fx = try Fixture.init("app_content_flow");
    defer fx.deinit();
    const a = fx.arena.allocator();
    // The appdir is pinned under the fixture so the bundle never lands in /Applications.
    const block = try a.allocSentinel(?[*:0]const u8, 1, null);
    block[0] = (try a.printSentinel("MALT_APPDIR={s}/Applications", .{fx.base}, 0)).ptr;
    const environ: std.process.Environ = .{ .block = .{ .slice = block } };
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = environ });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, pad_content_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/Pad.app/Contents/MacOS/pad"), "bin");
    try putFile(io, fx.p("stage/Extras/run.sh"), "#!/bin/sh\nprintf 'ran:%s' \"$1\"\n");
    try runTool(&.{ "/bin/chmod", "755", fx.p("stage/Extras/run.sh") });
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const archive = fx.p("cache/Cask/pad-1.0.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), archive });
    const digest = try cask.hashFileSha256(io, archive);
    c.sha256 = &digest;
    var installer = cask.CaskInstaller.init(io, environ, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.prefetched_artifact = archive;
    const placed = try installer.install(&c);
    defer testing.allocator.free(placed);
    try cask.recordInstall(&db, &c, placed, null);

    // The bundle moved to the appdir, but the script's payload must stay under the Caskroom.
    try testing.expect(exists(io, fx.p("Applications/Pad.app/Contents/MacOS/pad")));
    try testing.expect(exists(io, fx.p("Caskroom/pad/1.0/Extras/run.sh")));
    try expectContentWrapperRuns(io, fx.p("bin/pad-run"));

    try installer.uninstall("pad");
    try testing.expect(!exists(io, fx.p("bin/pad-run")));
    try testing.expect(!exists(io, fx.p("Caskroom/pad/1.0/Extras/run.sh")));
}

test "a restore with the new version's stanzas links a script that still names the new version" {
    // Pins a known limit: a version installed before the side-car existed is
    // restored from the new version's stanzas, so its script keeps their paths.
    var fx = try Fixture.init("restore_stand_in");
    defer fx.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var db = try sqlite.Database.open(":memory:");
    defer db.close();
    try schema.initSchema(&db);
    var c = try cask.parseCask(testing.allocator, gogs_json);
    defer c.deinit();

    try putFile(io, fx.p("stage/gogs/gogs"), "#!/bin/sh\nprintf 'ran:%s' \"$1\"\n");
    try runTool(&.{ "/bin/chmod", "755", fx.p("stage/gogs/gogs") });
    try test_io.cwd().createDirPath(io, fx.p("cache/Cask"));
    try test_io.cwd().createDirPath(io, fx.p("tmp"));
    const archive = fx.p("cache/Cask/gogs-0.14.4.zip");
    try runTool(&.{ "/usr/bin/ditto", "-c", "-k", fx.p("stage"), archive });
    const digest = try cask.hashFileSha256(io, archive);
    c.sha256 = &digest;
    var installer = cask.CaskInstaller.init(io, .empty, testing.allocator, &db, fx.base, fx.p("cache"));
    installer.offline = true;
    installer.retain_history = true;
    installer.prefetched_artifact = archive;
    const placed = try installer.install(&c);
    defer testing.allocator.free(placed);
    try cask.recordInstall(&db, &c, placed, null);
    try installer.uninstall("gogs");
    installer.prefetched_artifact = null;
    // An install from before the side-car existed has no record of its own binaries.
    try std.Io.Dir.cwd().deleteFile(io, fx.p("cache/Cask/gogs-0.14.4.binaries"));

    const newer_json = try std.mem.replaceOwned(u8, testing.allocator, gogs_json, "0.14.4", "0.14.5");
    defer testing.allocator.free(newer_json);
    var newer = try cask.parseCask(testing.allocator, newer_json);
    defer newer.deinit();
    const stand_in = try cask.collectBinaryArtifacts(testing.allocator, newer.parsed.value.object);
    defer if (stand_in) |entries| testing.allocator.free(entries);
    installer.binary_entries_override = stand_in;
    try installer.reinstallFromHistory("gogs", "0.14.4");

    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, fx.p("bin/gogs"), 1 << 16);
    defer testing.allocator.free(body);
    try testing.expect(std.mem.find(u8, body, "Caskroom/gogs/0.14.5") != null);
}

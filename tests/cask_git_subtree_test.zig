//! malt — Git subtree cask fetch integration
//! A tap chooses the repository URL, so the `git` malt runs for it must not
//! read the user's config, prompt, stall forever or fill the disk, and a
//! rollback must fetch it the same way. `git_run`
//! stands in for git: it checks what it was handed and writes a prebuilt
//! archive where `git archive` would.

const std = @import("std");
const testing = std.testing;
const malt = @import("malt");
const test_io = @import("test_io");
const cask = malt.cask;
const child = malt.child;
const signals = malt.signals;
const sqlite = malt.sqlite;
const schema = malt.schema;

const developer_dir = "/Library/Developer/CommandLineTools";
const commit_a = "7fd1a60b01f91b314f59955a4e4d4e80d8edf11d";
const commit_b = "553c2077f0edc3d5dc5d17262f6aa498e69d6f8e";
const proxy = "http://127.0.0.1:9";

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,
    environ: std.process.Environ,

    fn init(tag: []const u8) !Fixture {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const base = try a.dupeSentinel(u8, try test_io.uniqueTempPath(a, "gitsub", tag), 0);
        test_io.deleteTreeAbsolute(std.Options.debug_io, base) catch {};
        for ([_][]const u8{ "tmp", "cache/Cask", "src" }) |sub| {
            try test_io.cwd().createDirPath(std.Options.debug_io, try a.print("{s}/{s}", .{ base, sub }));
        }
        const vars = [_][:0]const u8{
            try a.printSentinel("HOME={s}", .{base}, 0),
            // Each one would change what git does or who it talks to.
            "GIT_DIR=/nonexistent/malt-test",
            "MALT_TEST_SECRET=leak",
            "DEVELOPER_DIR=" ++ developer_dir,
            "https_proxy=" ++ proxy,
        };
        const block = try a.allocSentinel(?[*:0]const u8, vars.len, null);
        for (vars, 0..) |v, i| block[i] = v.ptr;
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

fn hasArg(argv: []const []const u8, want: []const u8) bool {
    for (argv) |arg| if (std.mem.eql(u8, arg, want)) return true;
    return false;
}

fn envIs(env: *const std.process.Environ.Map, key: []const u8, want: []const u8) bool {
    return std.mem.eql(u8, env.get(key) orelse return false, want);
}

const FakeGit = struct {
    var payload: []const u8 = "";
    var cache_dir: []const u8 = "";
    var prefix_tmp: []const u8 = "";
    var clones: usize = 0;
    var interrupt_on_clone = false;
    var fail_archive = false;
    var own_env = false;
    var leaked = false;
    var passed_through = false;
    var stall_limits = false;
    var out_beside_cache = false;
    /// Where the remote branch points; a clone records it as git does.
    var tip: []const u8 = commit_a;
    var calls: usize = 0;
    var fetches: usize = 0;
    var fail_fetch = false;
    var fetched_buf: [128]u8 = undefined;
    var fetched: []const u8 = "";
    var tree_buf: [128]u8 = undefined;
    var tree: []const u8 = "";
    /// The dir each archive call wrote into, and the last one's mode.
    var part_dir_bufs: [2][256]u8 = undefined;
    var part_dir_lens: [2]usize = .{ 0, 0 };
    var archives: usize = 0;
    var part_dir_mode: std.posix.mode_t = 0;

    fn reset() void {
        archives = 0;
        part_dir_mode = 0;
        tip = commit_a;
        calls = 0;
        fetches = 0;
        fail_fetch = false;
        fetched = "";
        tree = "";
        clones = 0;
        interrupt_on_clone = false;
        fail_archive = false;
        own_env = false;
        leaked = false;
        passed_through = false;
        stall_limits = false;
        out_beside_cache = false;
    }

    fn run(io: std.Io, a: std.mem.Allocator, argv: []const []const u8, env: *const std.process.Environ.Map) child.ChildError!void {
        calls += 1;
        stall_limits = hasArg(argv, "http.lowSpeedLimit=1024") and hasArg(argv, "http.lowSpeedTime=30");
        if (hasArg(argv, "fetch")) {
            fetches += 1;
            const want = argv[argv.len - 1];
            @memcpy(fetched_buf[0..want.len], want);
            fetched = fetched_buf[0..want.len];
            if (fail_fetch) return error.NonZeroExit;
            return;
        }
        if (hasArg(argv, "init") or hasArg(argv, "remote")) return;
        if (hasArg(argv, "clone")) {
            clones += 1;
            own_env = envIs(env, "GIT_CONFIG_NOSYSTEM", "1") and envIs(env, "GIT_CONFIG_GLOBAL", "/dev/null") and
                envIs(env, "GIT_TERMINAL_PROMPT", "0") and envIs(env, "PATH", "/usr/bin:/bin") and
                std.mem.startsWith(u8, env.get("HOME") orelse "", prefix_tmp);
            leaked = env.get("GIT_DIR") != null or env.get("MALT_TEST_SECRET") != null;
            passed_through = envIs(env, "DEVELOPER_DIR", developer_dir) and envIs(env, "https_proxy", proxy);
            if (interrupt_on_clone) {
                // The terminal's Ctrl-C reaches git first and ends it.
                signals.setInterruptedForTest(true);
                return error.NonZeroExit;
            }
            // A depth-1 bare clone keeps its one branch in packed-refs.
            const refs = std.Io.Dir.path.join(a, &.{ argv[2], "packed-refs" }) catch return error.OutOfMemory;
            defer a.free(refs);
            const body = a.print("# pack-refs with: peeled fully-peeled sorted \n{s} refs/heads/main\n", .{tip}) catch return error.OutOfMemory;
            defer a.free(body);
            const f = test_io.createFileAbsolute(io, refs, .{ .truncate = true }) catch return error.IoError;
            defer f.close(io);
            f.writeStreamingAll(io, body) catch return error.IoError;
            return;
        }
        const want = argv[argv.len - 1];
        @memcpy(tree_buf[0..want.len], want);
        tree = tree_buf[0..want.len];
        if (fail_archive) return error.NonZeroExit;
        const out_arg = for (argv) |arg| {
            if (std.mem.startsWith(u8, arg, "--output=")) break arg["--output=".len..];
        } else return error.NonZeroExit;
        // `-C <dir>` is argv[1..3]; a relative output lands there.
        const out = if (std.Io.Dir.path.isAbsolute(out_arg)) out_arg else std.Io.Dir.path.join(a, &.{ argv[2], out_arg }) catch return error.OutOfMemory;
        defer if (out.ptr != out_arg.ptr) a.free(out);
        out_beside_cache = std.mem.startsWith(u8, out, cache_dir);
        const part_dir = std.Io.Dir.path.dirname(out) orelse return error.IoError;
        if (archives < part_dir_bufs.len) {
            @memcpy(part_dir_bufs[archives][0..part_dir.len], part_dir);
            part_dir_lens[archives] = part_dir.len;
        }
        archives += 1;
        const st = std.Io.Dir.cwd().statFile(io, part_dir, .{}) catch return error.IoError;
        part_dir_mode = st.permissions.toMode() & 0o777;
        const bytes = test_io.readFileAbsoluteAlloc(io, a, payload, 1 << 20) catch return error.IoError;
        defer a.free(bytes);
        const f = test_io.createFileAbsolute(io, out, .{ .truncate = true }) catch return error.IoError;
        defer f.close(io);
        f.writeStreamingAll(io, bytes) catch return error.IoError;
    }
};

const json =
    \\{"token":"gtool","name":["G"],"version":"1","url":"https://127.0.0.1:1/repo.git",
    \\ "url_specs":{"branch":"main","only_path":"pkg/tool"},"sha256":"no_check","artifacts":[{"binary":["tool"]}]}
;

const Run = struct {
    fx: Fixture,
    threaded: std.Io.Threaded,
    db: sqlite.Database,
    installer: cask.CaskInstaller,
    archive_len: u64,

    fn init(r: *Run, tag: []const u8) !void {
        r.fx = try Fixture.init(tag);
        errdefer r.fx.deinit();
        r.threaded = .init(testing.allocator, .{ .environ = r.fx.environ });
        const io = r.threaded.io();
        const tool = try test_io.createFileAbsolute(io, r.fx.p("src/tool"), .{ .truncate = true });
        try tool.writeStreamingAll(io, "#!/bin/ok\n");
        tool.close(io);
        const tgz = r.fx.p("archive.tar.gz");
        var tar = try std.process.spawn(io, .{ .argv = &.{ "/usr/bin/tar", "-czf", tgz, "-C", r.fx.p("src"), "tool" }, .stdout = .ignore, .stderr = .ignore });
        if ((try tar.wait(io)) != .exited) return error.TarFailed;
        r.archive_len = (try std.Io.Dir.cwd().statFile(io, tgz, .{})).size;
        r.db = try sqlite.Database.open(":memory:");
        try schema.initSchema(&r.db);
        r.installer = cask.CaskInstaller.init(io, r.fx.environ, testing.allocator, &r.db, r.fx.base, r.fx.p("cache"));
        r.installer.git_run = FakeGit.run;
        FakeGit.reset();
        FakeGit.payload = tgz;
        FakeGit.cache_dir = r.fx.p("cache/Cask/");
        FakeGit.prefix_tmp = r.fx.p("tmp/");
    }

    fn install(r: *Run) ![]const u8 {
        var c = try cask.parseCaskWithMajor(testing.allocator, json, null);
        defer c.deinit();
        return r.installer.install(&c);
    }

    /// No partial archive or its dir left beside what the cache holds.
    fn partialLeft(r: *Run) !bool {
        const io = r.threaded.io();
        var dir = try std.Io.Dir.openDirAbsolute(io, r.fx.p("cache/Cask"), .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| if (std.mem.find(u8, e.name, ".part") != null) return true;
        return false;
    }

    fn deinit(r: *Run) void {
        FakeGit.reset();
        r.db.close();
        r.threaded.deinit();
        r.fx.deinit();
    }
};

test "a git subtree fetch runs git with its own environment, not the user's config or GIT_ variables" {
    var r: Run = undefined;
    try r.init("env");
    defer r.deinit();
    FakeGit.fail_archive = true;
    try testing.expectError(cask.CaskError.DownloadFailed, r.install());
    try testing.expectEqual(@as(usize, 1), FakeGit.clones);
    try testing.expect(FakeGit.own_env);
    try testing.expect(!FakeGit.leaked);
    // The developer tools location and a proxy still reach it.
    try testing.expect(FakeGit.passed_through);
}

test "a git subtree fetch gives up on a stalled transfer instead of waiting forever" {
    var r: Run = undefined;
    try r.init("stall");
    defer r.deinit();
    FakeGit.fail_archive = true;
    try testing.expectError(cask.CaskError.DownloadFailed, r.install());
    try testing.expect(FakeGit.stall_limits);
}

test "a git subtree fetch stopped by Ctrl-C reports the interrupt, not a failed download" {
    var r: Run = undefined;
    try r.init("interrupt");
    defer r.deinit();
    defer signals.setInterruptedForTest(false);
    FakeGit.interrupt_on_clone = true;
    try testing.expectError(cask.CaskError.UserInterrupted, r.install());
}

test "a git subtree archive is written beside its cache entry and leaves no partial file" {
    var r: Run = undefined;
    try r.init("beside");
    defer r.deinit();
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    // Same directory as the entry, so the rename cannot cross a volume.
    try testing.expect(FakeGit.out_beside_cache);
    try testing.expect(exists(r.threaded.io(), r.fx.p("cache/Cask/gtool-1.tar.gz")));
    try testing.expect(!try r.partialLeft());
    try testing.expect(exists(r.threaded.io(), r.fx.p("bin/tool")));
}

test "a link planted where a partial archive could go is never written through" {
    var r: Run = undefined;
    try r.init("planted");
    defer r.deinit();
    const io = r.threaded.io();
    const victim = r.fx.p("victim");
    const f = try test_io.createFileAbsolute(io, victim, .{ .truncate = true });
    try f.writeStreamingAll(io, "keep");
    f.close(io);
    // The predictable name a fixed partial path would use.
    try test_io.symLinkAbsolute(io, victim, r.fx.p("cache/Cask/gtool-1.tar.gz.part"), .{});
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    const body = try test_io.readFileAbsoluteAlloc(io, testing.allocator, victim, 64);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("keep", body);
}

test "the partial archive dir is open to its owner only, so no other user can plant a link in it" {
    var r: Run = undefined;
    try r.init("part_mode");
    defer r.deinit();
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    try testing.expectEqual(@as(usize, 1), FakeGit.archives);
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), FakeGit.part_dir_mode);
}

test "two fetches of the same archive use different partial dirs, so the name cannot be guessed" {
    var r: Run = undefined;
    try r.init("part_nonce");
    defer r.deinit();
    try installThenLose(&r);
    try r.installer.reinstallFromHistory("gtool", "1");
    // Both fetches target the same cache entry; only the nonce tells them apart.
    try testing.expectEqual(@as(usize, 2), FakeGit.archives);
    const first = FakeGit.part_dir_bufs[0][0..FakeGit.part_dir_lens[0]];
    const second = FakeGit.part_dir_bufs[1][0..FakeGit.part_dir_lens[1]];
    try testing.expect(std.mem.startsWith(u8, first, FakeGit.cache_dir));
    try testing.expect(!std.mem.eql(u8, first, second));
}

test "a git subtree archive one byte over the budget is refused and leaves nothing in the cache" {
    var r: Run = undefined;
    try r.init("over_budget");
    defer r.deinit();
    r.installer.git_archive_budget = r.archive_len - 1;
    try testing.expectError(cask.CaskError.DownloadFailed, r.install());
    try testing.expect(!exists(r.threaded.io(), r.fx.p("cache/Cask/gtool-1.tar.gz")));
    try testing.expect(!try r.partialLeft());
}

test "a git subtree archive exactly at the budget installs" {
    var r: Run = undefined;
    try r.init("at_budget");
    defer r.deinit();
    r.installer.git_archive_budget = r.archive_len;
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    try testing.expect(exists(r.threaded.io(), r.fx.p("bin/tool")));
}
/// Puts the history row and the `casks` row in place, as the CLI does after
/// an install.
fn recordGtool(r: *Run, app_path: []const u8) !void {
    var row = try cask.parseCaskWithMajor(testing.allocator, json, null);
    defer row.deinit();
    try cask.recordInstall(&r.db, &row, app_path, null);
}

/// Installs, records, then takes version 1 away as the failed upgrade had.
fn installThenLose(r: *Run) !void {
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    try recordGtool(r, app_path);
    const io = r.threaded.io();
    try test_io.deleteTreeAbsolute(io, r.fx.p("Caskroom/gtool"));
    try test_io.deleteFileAbsolute(io, r.fx.p("bin/tool"));
}

test "a git subtree install archives the commit its branch pointed at, not the branch name" {
    var r: Run = undefined;
    try r.init("install_commit");
    defer r.deinit();
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    // The branch can move between the clone and the archive.
    try testing.expectEqualStrings(commit_a ++ ":pkg/tool", FakeGit.tree);
}

test "a git subtree rollback fetches the commit it installed, not where the branch is now" {
    var r: Run = undefined;
    try r.init("reinstall");
    defer r.deinit();
    try installThenLose(&r);
    try testing.expectEqual(@as(usize, 1), FakeGit.clones);
    FakeGit.tip = commit_b;

    // The URL answers nothing over HTTP, so only git can put it back.
    try r.installer.reinstallFromHistory("gtool", "1");
    try testing.expectEqual(@as(usize, 1), FakeGit.clones);
    try testing.expectEqual(@as(usize, 1), FakeGit.fetches);
    try testing.expectEqualStrings(commit_a, FakeGit.fetched);
    try testing.expectEqualStrings(commit_a ++ ":pkg/tool", FakeGit.tree);
    try testing.expect(exists(r.threaded.io(), r.fx.p("bin/tool")));
}

test "a git subtree rollback whose commit is gone from the server fails, never taking the branch tip" {
    var r: Run = undefined;
    try r.init("commit_gone");
    defer r.deinit();
    try installThenLose(&r);
    FakeGit.fail_fetch = true;
    try testing.expectError(cask.CaskError.DownloadFailed, r.installer.reinstallFromHistory("gtool", "1"));
    try testing.expectEqual(@as(usize, 1), FakeGit.fetches);
    try testing.expectEqual(@as(usize, 1), FakeGit.clones);
    try testing.expect(!exists(r.threaded.io(), r.fx.p("bin/tool")));
}

test "a git subtree history spec without a usable commit is refused before git runs" {
    const specs = [_][]const u8{
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"}}
        ,
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"},"commit":1}
        ,
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"},"commit":"main"}
        ,
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"},"commit":"7fd1a60b01f91b314f59955a4e4d4e80d8edf11"}
        ,
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"},"commit":"7fd1a60b01f91b314f59955a4e4d4e80d8edf11dd"}
        ,
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"},"commit":"7FD1A60B01F91B314F59955A4E4D4E80D8EDF11D"}
        ,
        \\{"url_specs":{"branch":"main","only_path":"pkg/tool"},"commit":"--upload-pack=/x/y/z/w/v/u/t/s/r/q/p/o/n/m"}
        ,
    };
    for (specs) |spec| {
        var r: Run = undefined;
        try r.init("bad_commit");
        defer r.deinit();
        try installThenLose(&r);
        const io = r.threaded.io();
        const f = try test_io.createFileAbsolute(io, r.fx.p("cache/Cask/gtool-1.git-spec"), .{ .truncate = true });
        try f.writeStreamingAll(io, spec);
        f.close(io);
        FakeGit.calls = 0;
        r.installer.reinstallFromHistory("gtool", "1") catch |e| {
            testing.expectEqual(cask.CaskError.ParseFailed, e) catch |e2| {
                std.debug.print("spec: {s}\n", .{spec});
                return e2;
            };
            try testing.expectEqual(@as(usize, 0), FakeGit.calls);
            continue;
        };
        std.debug.print("spec: {s}\n", .{spec});
        return error.TestExpectedError;
    }
}

test "a git subtree history row whose recorded spec was pruned is refused before any fetch" {
    var r: Run = undefined;
    try r.init("no_spec");
    defer r.deinit();
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    try recordGtool(&r, app_path);
    const io = r.threaded.io();
    try testing.expect(exists(io, r.fx.p("cache/Cask/gtool-1.git-spec")));
    // The prune `mt cleanup` runs: a spec it missed would outlive its archive.
    try testing.expect(cask.deletePerVersionCacheFile(io, r.fx.p("cache"), "gtool", "1", null));
    try testing.expect(!exists(io, r.fx.p("cache/Cask/gtool-1.git-spec")));
    try testing.expectError(cask.CaskError.InstallFailed, r.installer.reinstallFromHistory("gtool", "1"));
    try testing.expectEqual(@as(usize, 1), FakeGit.clones);
}

test "a git subtree install served from the cache records no commit it did not fetch" {
    var r: Run = undefined;
    try r.init("cache_served");
    defer r.deinit();
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    const io = r.threaded.io();
    const a = r.fx.arena.allocator();
    // A second cask whose pinned archive is already cached: nothing is cloned.
    const bytes = try test_io.readFileAbsoluteAlloc(io, a, r.fx.p("archive.tar.gz"), 1 << 20);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const seeded = try test_io.createFileAbsolute(io, r.fx.p("cache/Cask/gtool2-1.tar.gz"), .{ .truncate = true });
    try seeded.writeStreamingAll(io, bytes);
    seeded.close(io);
    const other = try a.print(
        \\{{"token":"gtool2","name":["G"],"version":"1","url":"https://127.0.0.1:1/repo.git",
        \\ "url_specs":{{"branch":"main","only_path":"pkg/tool"}},"sha256":"{s}","artifacts":[{{"binary":["tool",{{"target":"tool2"}}]}}]}}
    , .{&std.fmt.bytesToHex(digest, .lower)});
    var c = try cask.parseCaskWithMajor(testing.allocator, other, null);
    defer c.deinit();
    const other_path = try r.installer.install(&c);
    defer testing.allocator.free(other_path);
    try testing.expectEqual(@as(usize, 1), FakeGit.clones);
    // gtool's commit is not gtool2's version.
    try testing.expect(!exists(io, r.fx.p("cache/Cask/gtool2-1.git-spec")));
}

test "a git subtree install served from the cache keeps the commit its first fetch recorded" {
    var r: Run = undefined;
    try r.init("cache_carry");
    defer r.deinit();
    const app_path = try r.install();
    defer testing.allocator.free(app_path);
    const io = r.threaded.io();
    const a = r.fx.arena.allocator();
    const bytes = try test_io.readFileAbsoluteAlloc(io, a, r.fx.p("archive.tar.gz"), 1 << 20);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const pinned = try a.print(
        \\{{"token":"gtool2","name":["G"],"version":"1","url":"https://127.0.0.1:1/repo.git",
        \\ "url_specs":{{"branch":"main","only_path":"pkg/tool"}},"sha256":"{s}","artifacts":[{{"binary":["tool",{{"target":"tool2"}}]}}]}}
    , .{&std.fmt.bytesToHex(digest, .lower)});
    var c = try cask.parseCaskWithMajor(testing.allocator, pinned, null);
    defer c.deinit();
    const first = try r.installer.install(&c);
    testing.allocator.free(first);
    try testing.expectEqual(@as(usize, 2), FakeGit.clones);

    try test_io.deleteTreeAbsolute(io, r.fx.p("Caskroom/gtool2"));
    try test_io.deleteFileAbsolute(io, r.fx.p("bin/tool2"));
    FakeGit.tip = commit_b;
    const again = try r.installer.install(&c);
    testing.allocator.free(again);
    // Served from the cache, so the archive is still the commit_a one.
    try testing.expectEqual(@as(usize, 2), FakeGit.clones);
    const spec = try test_io.readFileAbsoluteAlloc(io, a, r.fx.p("cache/Cask/gtool2-1.git-spec"), 1 << 16);
    try testing.expect(std.mem.find(u8, spec, commit_a) != null);
    try testing.expect(std.mem.find(u8, spec, commit_b) == null);
}

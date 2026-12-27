//! malt - a bare name the API does not have is looked up in the registered
//! taps, so the user learns the full name. Nothing is installed from a tap.

const std = @import("std");
const malt = @import("malt");
const test_io = @import("test_io");
const testing = std.testing;

const install = malt.install;
const InstallError = malt.install_record.InstallError;
const output = malt.output;
const c = test_io.c;

const sha_a = "1111111111111111111111111111111111111111";
const sha_b = "2222222222222222222222222222222222222222";

const recipe =
    \\class Widget < Formula
    \\  version "1.0"
    \\  url "https://example.invalid/widget-1.0.tar.gz"
    \\  sha256 "1111111111111111111111111111111111111111111111111111111111111111"
    \\end
    \\
;

const line_a = "Found in a registered tap: mt install acme/tools/widget";
const line_b = "Found in a registered tap: mt install beta/more/widget";

/// Answers 200 to a request whose path contains one of `hits`, else 404.
const TapHost = struct {
    io: std.Io,
    listener: *std.Io.net.Server,
    hits: []const []const u8,
    body: []const u8 = recipe,
    /// Hang up without an answer, as a dead host does.
    drop: std.atomic.Value(bool) = .init(false),
    seen: std.atomic.Value(usize) = .init(0),
    /// Act as a Ctrl-C that arrives during the first probe.
    interrupt: std.atomic.Value(bool) = .init(false),

    fn serve(self: *TapHost) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var wbuf: [1024]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var writer = stream.writer(self.io, &wbuf);
            var srv = std.http.Server.init(&reader.interface, &writer.interface);
            // A connection with no request ends the loop.
            var req = srv.receiveHead() catch return;
            _ = self.seen.fetchAdd(1, .monotonic);
            if (self.interrupt.load(.acquire)) malt.signals.setInterruptedForTest(true);
            if (self.drop.load(.acquire)) continue;
            const status: std.http.Status = for (self.hits) |hit| {
                if (std.mem.find(u8, req.head.target, hit) != null) break .ok;
            } else .not_found;
            req.respond(if (status == .ok) self.body else "", .{ .status = status, .keep_alive = false }) catch return;
        }
    }
};

/// A prefix where `widget` is a cached API miss and two pinned taps (plus one
/// never pinned) are registered.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    listener: std.Io.net.Server,
    host: TapHost = undefined,
    thread: std.Thread = undefined,
    prefix: [:0]const u8,
    raw_base: []const u8 = "",
    err_out: std.ArrayList(u8) = .empty,
    prior_quiet: bool = false,

    fn start(f: *Fixture, tag: []const u8, hits: []const []const u8) !void {
        f.* = .{ .arena = .init(testing.allocator), .threaded = .init(testing.allocator, .{}), .listener = undefined, .prefix = undefined };
        const a = f.arena.allocator();
        const unique = try test_io.uniqueTempPath(a, "install_tap_hint", tag);
        f.prefix = try a.dupeSentinel(u8, unique, 0);
        test_io.deleteTreeAbsolute(std.Options.debug_io, f.prefix) catch {};
        for ([_][]const u8{ "db", "cache/api" }) |dir| {
            try test_io.cwd().createDirPath(std.Options.debug_io, try a.print("{s}/{s}", .{ f.prefix, dir }));
        }
        for ([_][]const u8{ "formula_widget.404", "cask_widget.404" }) |marker| {
            (try test_io.cwd().createFile(std.Options.debug_io, try a.print("{s}/cache/api/{s}", .{ f.prefix, marker }), .{})).close(std.Options.debug_io);
        }
        _ = c.setenv("MALT_PREFIX", f.prefix.ptr, 1);
        _ = c.unsetenv("MALT_CACHE");

        var db = try malt.sqlite.Database.open(try a.printSentinel("{s}/db/malt.db", .{f.prefix}, 0));
        defer db.close();
        try malt.schema.initSchema(&db);
        try malt.tap.add(&db, "acme/tools", "acme", "homebrew-tools", sha_a);
        try malt.tap.add(&db, "beta/more", "beta", "homebrew-more", sha_b);
        try malt.tap.add(&db, "gamma/unpinned", "gamma", "homebrew-unpinned", null);

        const io = f.threaded.io();
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        f.listener = try addr.listen(io, .{ .reuse_address = true });
        f.raw_base = try a.print("http://127.0.0.1:{d}", .{f.listener.socket.address.getPort()});
        f.host = .{ .io = io, .listener = &f.listener, .hits = hits };
        f.thread = try std.Thread.spawn(.{}, TapHost.serve, .{&f.host});
        // Quiet is process-global and hides the hint.
        f.prior_quiet = output.isQuiet();
        output.setQuiet(false);
        output.beginStderrCapture(testing.allocator, &f.err_out);
    }

    fn ctx(f: *Fixture) malt.app_ctx.AppCtx {
        return .{ .io = f.threaded.io(), .environ = .empty, .tap_hint_raw_base = f.raw_base };
    }

    fn expectMiss(f: *Fixture, app: malt.app_ctx.AppCtx, args: []const []const u8) !void {
        try testing.expectError(InstallError.PartialFailure, install.execute(&app, f.arena.allocator(), args));
    }

    fn said(f: *Fixture, text: []const u8) usize {
        return std.mem.count(u8, f.err_out.items, text);
    }

    fn deinit(f: *Fixture) void {
        output.endStderrCapture();
        output.setQuiet(f.prior_quiet);
        const io = f.threaded.io();
        if (f.listener.socket.address.connect(io, .{ .mode = .stream })) |knock| knock.close(io) else |_| {}
        f.thread.join();
        f.listener.deinit(io);
        _ = c.unsetenv("MALT_PREFIX");
        test_io.deleteTreeAbsolute(std.Options.debug_io, f.prefix) catch {};
        f.err_out.deinit(testing.allocator);
        f.threaded.deinit();
        f.arena.deinit();
    }
};

test "a bare name one tap ships is answered with its full name" {
    var f: Fixture = undefined;
    try f.start("one", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();

    try f.expectMiss(f.ctx(), &.{"widget"});
    try testing.expectEqual(1, f.said(line_a));
    try testing.expectEqual(1, f.said("Found in a registered tap"));
}

test "every tap that ships the name is listed" {
    var f: Fixture = undefined;
    // The second tap uses the root layout.
    try f.start("two", &.{ sha_a ++ "/Formula/widget.rb", sha_b ++ "/widget.rb" });
    defer f.deinit();

    try f.expectMiss(f.ctx(), &.{"widget"});
    try testing.expectEqual(1, f.said(line_a));
    try testing.expectEqual(1, f.said(line_b));
}

test "no hint when no tap ships the name" {
    var f: Fixture = undefined;
    try f.start("none", &.{});
    defer f.deinit();

    try f.expectMiss(f.ctx(), &.{"widget"});
    try testing.expectEqual(0, f.said("Found in a registered tap"));
    // Five URLs for each of the two pinned taps. The unpinned tap adds none.
    try testing.expectEqual(10, f.host.seen.load(.monotonic));
}

test "--formula looks only for a formula" {
    var f: Fixture = undefined;
    try f.start("formula", &.{ sha_a ++ "/Formula/widget.rb", sha_b ++ "/Casks/widget.rb" });
    defer f.deinit();

    try f.expectMiss(f.ctx(), &.{ "--formula", "widget" });
    try testing.expectEqual(1, f.said("Found in a registered tap: mt install --formula acme/tools/widget"));
    try testing.expectEqual(0, f.said("beta/more"));
}

test "--cask looks only for a cask, sharded taps included" {
    var f: Fixture = undefined;
    try f.start("cask", &.{ sha_a ++ "/Formula/widget.rb", sha_b ++ "/Casks/w/widget.rb" });
    defer f.deinit();

    try f.expectMiss(f.ctx(), &.{ "--cask", "widget" });
    try testing.expectEqual(1, f.said("Found in a registered tap: mt install --cask beta/more/widget"));
    try testing.expectEqual(0, f.said("acme/tools"));
}

test "a failed formula lookup does not probe, even with no such cask" {
    var f: Fixture = undefined;
    try f.start("formuladown", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    const a = f.arena.allocator();
    // The cask miss stays cached; only the formula answer is unknown.
    try test_io.deleteFileAbsolute(std.Options.debug_io, try a.print("{s}/cache/api/formula_widget.404", .{f.prefix}));
    var app = f.ctx();
    app.mirrors.api_base = "http://127.0.0.1:1";

    try f.expectMiss(app, &.{"widget"});
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "a cask that exists but cannot be read is not a miss" {
    var f: Fixture = undefined;
    try f.start("badcask", &.{sha_a ++ "/Casks/widget.rb"});
    defer f.deinit();
    const a = f.arena.allocator();
    try test_io.deleteFileAbsolute(std.Options.debug_io, try a.print("{s}/cache/api/cask_widget.404", .{f.prefix}));
    const body = try test_io.cwd().createFile(std.Options.debug_io, try a.print("{s}/cache/api/cask_widget.json", .{f.prefix}), .{});
    defer body.close(std.Options.debug_io);
    try body.writeStreamingAll(std.Options.debug_io, "not json");

    try f.expectMiss(f.ctx(), &.{ "--cask", "widget" });
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "a sibling dependency miss does not search other taps" {
    var f: Fixture = undefined;
    try f.start("dep", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    const app = f.ctx();

    // `local` names no tap, so nothing but the guard keeps the taps unasked.
    try testing.expectError(InstallError.PartialFailure, install.installAll(&app, f.arena.allocator(), &.{"widget"}, .{ .dep_tap = "local" }));
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "a dependency with no tap of its own gets the hint" {
    var f: Fixture = undefined;
    try f.start("localdep", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    const app = f.ctx();

    // `--local` dependencies carry no `dep_tap`.
    try testing.expectError(InstallError.PartialFailure, install.installAll(&app, f.arena.allocator(), &.{"widget"}, .{}));
    try testing.expectEqual(1, f.said(line_a));
}

test "offline mode does not probe the taps" {
    var f: Fixture = undefined;
    try f.start("offline", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    var app = f.ctx();
    app.offline = true;

    try f.expectMiss(app, &.{"widget"});
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "an unreachable API is not a miss, so the taps are not probed" {
    var f: Fixture = undefined;
    try f.start("apidown", &.{sha_a ++ "/Formula/gadget.rb"});
    defer f.deinit();
    var app = f.ctx();
    // Nothing cached for `gadget`, and nothing listens on port 1.
    app.mirrors.api_base = "http://127.0.0.1:1";

    try f.expectMiss(app, &.{ "--formula", "gadget" });
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "a tap host that cannot answer adds no output" {
    var f: Fixture = undefined;
    try f.start("deadhost", &.{});
    defer f.deinit();
    var app = f.ctx();
    app.tap_hint_raw_base = "http://127.0.0.1:1";

    try f.expectMiss(app, &.{"widget"});
    try testing.expectEqual(0, f.said("Found in a registered tap"));
    try testing.expectEqual(0, f.said("127.0.0.1"));
}

test "a name the API refuses is never sent to a tap" {
    var f: Fixture = undefined;
    try f.start("badname", &.{});
    defer f.deinit();

    try f.expectMiss(f.ctx(), &.{ "--cask", "bad..name" });
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "Ctrl-C stops the probe before the next tap" {
    var f: Fixture = undefined;
    try f.start("interrupt", &.{ sha_a ++ "/Formula/widget.rb", sha_b ++ "/Formula/widget.rb" });
    defer f.deinit();
    f.host.interrupt.store(true, .release);
    defer malt.signals.setInterruptedForTest(false);

    try f.expectMiss(f.ctx(), &.{"widget"});
    try testing.expectEqual(1, f.said(line_a));
    try testing.expectEqual(0, f.said(line_b));
}

test "a 200 that is not a recipe gives no hint" {
    var f: Fixture = undefined;
    try f.start("portal", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    f.host.body = "<html>Sign in to continue</html>";

    try f.expectMiss(f.ctx(), &.{"widget"});
    try testing.expect(f.host.seen.load(.monotonic) > 0);
    try testing.expectEqual(0, f.said("Found in a registered tap"));
}

test "--quiet does not probe the taps" {
    var f: Fixture = undefined;
    try f.start("quiet", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    output.setQuiet(true);

    try f.expectMiss(f.ctx(), &.{"widget"});
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "a sink that drops the hint does not probe the taps" {
    var f: Fixture = undefined;
    try f.start("sink", &.{sha_a ++ "/Formula/widget.rb"});
    defer f.deinit();
    const app = f.ctx();

    try testing.expectError(InstallError.PartialFailure, install.installAll(&app, f.arena.allocator(), &.{"widget"}, .{ .sink = malt.install_sink.silent }));
    try testing.expectEqual(0, f.host.seen.load(.monotonic));
}

test "a dead tap host costs one run one retry budget" {
    var f: Fixture = undefined;
    try f.start("tripped", &.{});
    defer f.deinit();
    f.host.drop.store(true, .release);
    const a = f.arena.allocator();
    for ([_][]const u8{ "formula_gadget.404", "cask_gadget.404" }) |marker| {
        (try test_io.cwd().createFile(std.Options.debug_io, try a.print("{s}/cache/api/{s}", .{ f.prefix, marker }), .{})).close(std.Options.debug_io);
    }

    try f.expectMiss(f.ctx(), &.{"widget"});
    const one_name = f.host.seen.load(.monotonic);
    try testing.expect(one_name > 0);
    try f.expectMiss(f.ctx(), &.{ "widget", "gadget" });
    try testing.expectEqual(2 * one_name, f.host.seen.load(.monotonic));
}

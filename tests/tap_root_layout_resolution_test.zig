//! malt — offline integration for root-layout tap resolution.
//!
//! Inline tests in `src/core/forge.zig` cover the `.formula_root` URL
//! shape in isolation; this file pins the *assembled probe sequence*
//! `installTapRb` runs against a localhost `std.http.Server`, never live
//! network. raw_base in production is https-only (built in
//! `buildBaseUrls`), so the full `installTapRb` wiring is proven by the
//! `scripts/regressions/tap-root-layout-resolve-*.sh` field test; here we
//! drive the same forge seam (`rawFileUrl` + `getRawFile`) the probe loop
//! uses, against a server that models a root-layout tap: `Formula/`,
//! `Casks/` and the lowercase `formula/` 404, the bare root `<name>.rb` 200s.
//!
//! It proves the fix's contract: a Formula/ + Casks/ double-404 falls
//! back to the no-subdir root `.rb` and resolves — the URL the old probe
//! chain never built. A tap that only has `formula/` resolves one probe
//! earlier and never reaches the root.

const std = @import("std");
const testing = std.testing;

const malt = @import("malt");
const client = malt.client;
const tap = malt.tap;
const forge = malt.forge;
const net = std.Io.net;

const fixture_sha = "0123456789abcdef0123456789abcdef01234567";
const root_body = "class Yabai < Formula\n  url \"https://example.com/yabai.tar.gz\"\nend\n";

const Fixture = struct {
    io: std.Io,
    listener: *net.Server,
    root_body: []const u8,
    // Number of probe requests to serve before the thread returns.
    expected: usize,
    // Whether the lowercase `/formula/` dir holds the file.
    has_lower: bool = false,
    // Whether the sharded `Casks/<letter>/` path holds the file.
    has_shard: bool = false,
    saw_shard: bool = false,
};

// Serves `fx.expected` requests, routing by target: any `/Formula/` or
// `/Casks/` path 404s (the subtrees a root-layout tap lacks); everything
// else 200s with the root body. `keep_alive = false` closes each
// connection so the pooled client reconnects and `accept` fires per probe.
// Errors are swallowed: a failed serve surfaces as a client-side
// assertion failure in the test thread.
fn serveProbes(fx: *Fixture) void {
    var served: usize = 0;
    while (served < fx.expected) : (served += 1) {
        const stream = fx.listener.accept(fx.io) catch return;
        defer stream.close(fx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var reader = stream.reader(fx.io, &rbuf);
        var writer = stream.writer(fx.io, &wbuf);
        var srv = std.http.Server.init(&reader.interface, &writer.interface);
        var req = srv.receiveHead() catch return;
        const target = req.head.target;
        const is_shard = std.mem.endsWith(u8, target, "/Casks/y/yabai.rb");
        if (is_shard) fx.saw_shard = true;
        const is_lower = std.mem.find(u8, target, "/formula/") != null;
        const is_subdir = std.mem.find(u8, target, "/Formula/") != null or
            (std.mem.find(u8, target, "/Casks/") != null and !(is_shard and fx.has_shard)) or
            (is_lower and !fx.has_lower);
        if (is_subdir) {
            req.respond("not found\n", .{ .status = .not_found, .keep_alive = false }) catch return;
        } else {
            req.respond(fx.root_body, .{ .keep_alive = false }) catch return;
        }
    }
}

fn listenLocal(io: std.Io) !net.Server {
    var addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
    return addr.listen(io, .{ .reuse_address = true });
}

// A connection with no request: it ends a server still waiting in `accept`
// for a probe the client never sent.
fn knock(io: std.Io, port: u16) void {
    var addr = net.IpAddress.parseIp4("127.0.0.1", port) catch return;
    const s = addr.connect(io, .{ .mode = .stream }) catch return;
    s.close(io);
}

test "tap probe selection: Formula/ + Casks/ double-404 falls back to the root-layout .rb" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var listener = try listenLocal(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var fx = Fixture{ .io = io, .listener = &listener, .root_body = root_body, .expected = 5 };
    const server_thread = try std.Thread.spawn(.{}, serveProbes, .{&fx});
    // A missing probe must fail the test, not leave `join` waiting.
    var joined = false;
    defer if (!joined) {
        knock(io, port);
        server_thread.join();
    };

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    var inner: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    var http = client.HttpClient.initWith(&inner, io, .empty, testing.allocator);
    defer http.deinit();

    var url_buf: [256]u8 = undefined;

    // Probe 1 — Formula/ : the modern layout, absent here → 404.
    const formula_url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, .formula, "yabai");
    var formula_resp = try tap.getRawFile(&http, .empty, .github, formula_url);
    defer formula_resp.deinit();
    try testing.expectEqual(@as(u16, 404), formula_resp.status);

    // Probes 2 and 3 — both flat and sharded Casks/ are absent.
    const cask_url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, .cask, "yabai");
    var cask_resp = try tap.getRawFile(&http, .empty, .github, cask_url);
    defer cask_resp.deinit();
    try testing.expectEqual(@as(u16, 404), cask_resp.status);

    // Probe 4 — formula/ : a lowercase dir, absent here → 404.
    const lower_url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, .formula_lower, "yabai");
    var lower_resp = try tap.getRawFile(&http, .empty, .github, lower_url);
    defer lower_resp.deinit();
    try testing.expectEqual(@as(u16, 404), lower_resp.status);

    // Probe 5 — root `<name>.rb` : the added fallback resolves the formula.
    const root_url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, .formula_root, "yabai");
    var root_resp = try tap.getRawFile(&http, .empty, .github, root_url);
    defer root_resp.deinit();
    try testing.expectEqual(@as(u16, 200), root_resp.status);
    try testing.expectEqualStrings(root_body, root_resp.body);

    // The resolving URL is the no-subdir root tail — the URL the old
    // two-probe chain never built.
    var exp_buf: [256]u8 = undefined;
    const expected = try std.mem.print(&exp_buf, "http://127.0.0.1:{d}/{s}/yabai.rb", .{ port, fixture_sha });
    try testing.expectEqualStrings(expected, root_url);
    knock(io, port);
    server_thread.join();
    joined = true;
    try testing.expect(fx.saw_shard);
}

test "tap probe selection: a lowercase formula/ dir resolves before the root layout" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var listener = try listenLocal(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    // Formula/, both Casks/ layouts, then formula/ answers.
    var fx = Fixture{ .io = io, .listener = &listener, .root_body = root_body, .expected = 4, .has_lower = true };
    const server_thread = try std.Thread.spawn(.{}, serveProbes, .{&fx});
    // A missing probe must fail the test, not leave `join` waiting.
    var joined = false;
    defer if (!joined) {
        knock(io, port);
        server_thread.join();
    };

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    var inner: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    var http = client.HttpClient.initWith(&inner, io, .empty, testing.allocator);
    defer http.deinit();

    var url_buf: [256]u8 = undefined;
    for ([_]forge.RawKind{ .formula, .cask }) |kind| {
        const url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, kind, "yabai");
        var resp = try tap.getRawFile(&http, .empty, .github, url);
        defer resp.deinit();
        try testing.expectEqual(@as(u16, 404), resp.status);
    }
    const lower_url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, .formula_lower, "yabai");
    var lower_resp = try tap.getRawFile(&http, .empty, .github, lower_url);
    defer lower_resp.deinit();
    try testing.expectEqual(@as(u16, 200), lower_resp.status);
    knock(io, port);
    server_thread.join();
    joined = true;
    try testing.expect(fx.saw_shard);
}

test "tap probe selection: a cask kept under a Casks/<letter>/ shard resolves from there" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var listener = try listenLocal(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    // The flat Casks/ path 404s, then the shard answers.
    var fx = Fixture{ .io = io, .listener = &listener, .root_body = root_body, .expected = 2, .has_shard = true };
    const server_thread = try std.Thread.spawn(.{}, serveProbes, .{&fx});
    var joined = false;
    defer if (!joined) {
        knock(io, port);
        server_thread.join();
    };

    var base_buf: [64]u8 = undefined;
    const raw_base = try std.mem.print(&base_buf, "http://127.0.0.1:{d}", .{port});

    var inner: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    var http = client.HttpClient.initWith(&inner, io, .empty, testing.allocator);
    defer http.deinit();

    var url_buf: [256]u8 = undefined;
    const cask_url = try forge.rawFileUrl(&url_buf, .github, raw_base, fixture_sha, .cask, "yabai");
    var resp = try tap.getRawFile(&http, .empty, .github, cask_url);
    defer resp.deinit();
    try testing.expectEqual(@as(u16, 200), resp.status);
    try testing.expectEqualStrings(root_body, resp.body);
    knock(io, port);
    server_thread.join();
    joined = true;
    try testing.expect(fx.saw_shard);
}

//! malt — install output sink.
//!
//! Injected emission seam for the install pipeline. The bundle runner's
//! `Dispatcher` calls `installAll`, but the global `ui/output` quiet/mode
//! flags are set once before workers spawn and must not be flipped at
//! runtime — so a non-terminal consumer cannot quiet per-keg output by
//! toggling the global. A sink threaded through `InstallAllOpts` lets it.
//!
//! Mirrors `core/bundle/runner.zig`'s `Dispatcher`: `ctx` + runtime
//! function pointers, so a future headless consumer injects its own sink
//! rather than picking from a closed mode enum. The built-in `terminal`
//! sink forwards to `ui/output` (behaviour identical to today); `silent`
//! swallows the human lines, and bundle's capture sink keeps only the first
//! error for its structured `Report`. ndjson events and `--dry-run`/`--json` queries stay on the
//! global on purpose — they are an always-on machine channel and run
//! configuration, not suppressible human output.

const std = @import("std");

const output = @import("../../ui/output.zig");

pub const OutputSink = struct {
    ctx: ?*anyopaque = null,
    writeInfo: *const fn (ctx: ?*anyopaque, msg: []const u8) void,
    writeWarn: *const fn (ctx: ?*anyopaque, msg: []const u8) void,
    writeSuccess: *const fn (ctx: ?*anyopaque, msg: []const u8) void,
    writeErr: *const fn (ctx: ?*anyopaque, msg: []const u8) void,
    /// Whether long-running steps render progress bars. Bars also self-gate
    /// on the global progress mode, but bundle can't flip that mid-run, so
    /// the silent sink clears this and the construction sites skip the bar.
    show_progress: bool = true,

    /// Comptime format wrappers mirror `output.emitPrefixLine`'s 4096-byte
    /// `bufPrint` so an over-long message is dropped identically to today;
    /// the rendered bytes then dispatch through the runtime vtable.
    pub fn info(self: *const OutputSink, comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        const msg = std.mem.print(&buf, fmt, args) catch return;
        self.writeInfo(self.ctx, msg);
    }
    /// False when an info line reaches no reader, so costly ones can be skipped.
    pub fn showsInfo(self: *const OutputSink) bool {
        if (self.writeInfo == &swallow) return false;
        return self.writeInfo != &termInfo or !output.isQuiet();
    }
    pub fn warn(self: *const OutputSink, comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        const msg = std.mem.print(&buf, fmt, args) catch return;
        self.writeWarn(self.ctx, msg);
    }
    pub fn success(self: *const OutputSink, comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        const msg = std.mem.print(&buf, fmt, args) catch return;
        self.writeSuccess(self.ctx, msg);
    }
    pub fn err(self: *const OutputSink, comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        const msg = std.mem.print(&buf, fmt, args) catch return;
        self.writeErr(self.ctx, msg);
    }
};

// `"{s}"` re-format keeps `output`'s prefix/colour/quiet handling intact;
// the message bytes are identical regardless of the formatting round-trip.
fn termInfo(_: ?*anyopaque, msg: []const u8) void {
    // An empty message is a paragraph break, not a line with a bare prefix.
    if (msg.len == 0) return output.blankLine();
    output.info("{s}", .{msg});
}
fn termWarn(_: ?*anyopaque, msg: []const u8) void {
    output.warn("{s}", .{msg});
}
fn termSuccess(_: ?*anyopaque, msg: []const u8) void {
    output.success("{s}", .{msg});
}
fn termErr(_: ?*anyopaque, msg: []const u8) void {
    output.err("{s}", .{msg});
}

fn swallow(_: ?*anyopaque, _: []const u8) void {}

/// Default sink: behaviour identical to calling `ui/output.*` directly.
pub const terminal: OutputSink = .{
    .writeInfo = termInfo,
    .writeWarn = termWarn,
    .writeSuccess = termSuccess,
    .writeErr = termErr,
    .show_progress = true,
};

/// Non-terminal sink: human lines are dropped so a structured consumer
/// owns reporting. ndjson still flows.
pub const silent: OutputSink = .{
    .writeInfo = swallow,
    .writeWarn = swallow,
    .writeSuccess = swallow,
    .writeErr = swallow,
    .show_progress = false,
};

/// Swallows every human line but keeps the progress bar. An upgrade's
/// prefetch is the only real download of the run, so the bar has to survive
/// even though the per-install narration around it would duplicate the
/// upgrade's own output — and the upgrade reports its own failures.
pub const progress_only: OutputSink = .{
    .writeInfo = swallow,
    .writeWarn = swallow,
    .writeSuccess = swallow,
    .writeErr = swallow,
    .show_progress = true,
};

test "progress_only differs from silent only in keeping the bar" {
    // The swallowing is `silent`'s test above; what matters here is that a
    // long download still shows feedback.
    try std.testing.expect(progress_only.show_progress);
    try std.testing.expect(!silent.show_progress);
}

test "terminal sink forwards human lines to ui/output" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    terminal.info("hello {d}", .{7});
    terminal.err("boom", .{});

    try std.testing.expect(std.mem.find(u8, buf.items, "hello 7") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "boom") != null);
}

test "terminal sink turns an empty info message into a bare line break" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    terminal.info("{s}", .{""});
    try std.testing.expectEqualStrings("\n", buf.items);
}

test "silent sink swallows every human line" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    silent.info("x", .{});
    silent.warn("y", .{});
    silent.success("z", .{});
    silent.err("w", .{});

    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
}

test "showsInfo follows the sink and --quiet" {
    const prior = output.isQuiet();
    defer output.setQuiet(prior);

    output.setQuiet(false);
    try std.testing.expect(terminal.showsInfo());
    try std.testing.expect(!silent.showsInfo());
    try std.testing.expect(!progress_only.showsInfo());

    output.setQuiet(true);
    try std.testing.expect(!terminal.showsInfo());
    var rec: RecordingSink = .{};
    // A custom sink does not obey the global flag.
    try std.testing.expect(rec.sink().showsInfo());
}

test "silent sink disables progress; terminal enables it" {
    try std.testing.expect(terminal.show_progress);
    try std.testing.expect(!silent.show_progress);
}

const RecordingSink = struct {
    infos: usize = 0,
    errs: usize = 0,

    fn writeInfo(ctx: ?*anyopaque, _: []const u8) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        self.infos += 1;
    }
    fn writeErr(ctx: ?*anyopaque, _: []const u8) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx));
        self.errs += 1;
    }
    fn writeNoop(_: ?*anyopaque, _: []const u8) void {}

    fn sink(self: *RecordingSink) OutputSink {
        return .{
            .ctx = self,
            .writeInfo = writeInfo,
            .writeWarn = writeNoop,
            .writeSuccess = writeNoop,
            .writeErr = writeErr,
        };
    }
};

test "injected sink routes through ctx, not the global output" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    var rec: RecordingSink = .{};
    const s = rec.sink();
    s.info("a", .{});
    s.info("b", .{});
    s.err("c", .{});

    try std.testing.expectEqual(@as(usize, 2), rec.infos);
    try std.testing.expectEqual(@as(usize, 1), rec.errs);
    // A custom sink must not leak onto the global stderr channel.
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
}

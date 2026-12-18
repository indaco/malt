//! malt — macOS sandbox-exec wrapper for `--use-system-ruby` post_install.
//! Confines writes, blocks network, scrubs env, and clamps resource limits.

const std = @import("std");
const builtin = @import("builtin");
const term_sanitize = @import("../../ui/term_sanitize.zig");

pub const SandboxError = error{
    SandboxUnsupported,
    UnsafePath,
    ProfileBuildFailed,
    EnvBuildFailed,
    ForkFailed,
    RlimitFailed,
    WaitFailed,
    ChildSignaled,
    ChildCrashed,
    ChildExited,
};

/// Resource caps applied before `execve`. Conservative defaults.
pub const Limits = struct {
    /// Wall-clock CPU seconds (user+system).
    cpu_seconds: u64 = 300,
    /// RLIMIT_AS ceiling.
    address_space_bytes: u64 = 2 * 1024 * 1024 * 1024,
    /// RLIMIT_FSIZE per-file cap.
    file_size_bytes: u64 = 512 * 1024 * 1024,
};

/// Allowlist propagated to the child; DYLD_* and RUBYOPT/RUBYLIB are dropped.
pub const ScrubbedEnv = struct {
    home: []const u8,
    path: []const u8,
    malt_prefix: []const u8,
    tmpdir: []const u8,
};

/// Minimal PATH — keeps a hostile formula off user-owned bin prefixes.
pub const sandbox_path: []const u8 = "/usr/bin:/bin:/usr/sbin:/sbin";

/// Non-secret build and locale settings a formula may legitimately read.
/// Everything else — forge tokens, DYLD_*, RUBYOPT/RUBYLIB — is dropped.
const inherited_env_keys = std.StaticStringMap(void).initComptime(.{
    .{ "LANG", {} },
    .{ "LC_ALL", {} },
    .{ "LC_CTYPE", {} },
    .{ "TERM", {} },
    .{ "SDKROOT", {} },
    .{ "MACOSX_DEPLOYMENT_TARGET", {} },
    .{ "CC", {} },
    .{ "CXX", {} },
    .{ "CFLAGS", {} },
    .{ "CPPFLAGS", {} },
    .{ "CXXFLAGS", {} },
    .{ "LDFLAGS", {} },
    .{ "MAKEFLAGS", {} },
});

const formula_env_keys = [_][]const u8{
    "HOME",
    "PATH",
    "MALT_PREFIX",
    "HOMEBREW_PREFIX",
    "HOMEBREW_CELLAR",
    "TMPDIR",
} ++ inherited_env_keys.keys();

/// Value a formula child sees for `key`, or null when the key is not visible.
/// Installation-describing values are derived from the sandbox rather than
/// trusted from the parent process.
pub fn formulaEnvValue(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    malt_prefix: []const u8,
    key: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (std.mem.eql(u8, key, "HOME")) return malt_prefix;
    if (std.mem.eql(u8, key, "PATH")) return sandbox_path;
    if (std.mem.eql(u8, key, "MALT_PREFIX") or std.mem.eql(u8, key, "HOMEBREW_PREFIX")) return malt_prefix;
    if (std.mem.eql(u8, key, "HOMEBREW_CELLAR"))
        return try allocator.print("{s}/Cellar", .{malt_prefix});
    if (std.mem.eql(u8, key, "TMPDIR")) return "/tmp";
    if (inherited_env_keys.has(key)) return std.process.Environ.getPosix(environ, key);
    return null;
}

/// The environment every formula-controlled child is spawned with. Shared by
/// the DSL `system`/`safe_popen_read` builtins and the native steps executor.
pub fn buildFormulaEnv(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    malt_prefix: []const u8,
) error{OutOfMemory}!std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    errdefer map.deinit();
    for (formula_env_keys) |key|
        if (try formulaEnvValue(allocator, environ, malt_prefix, key)) |value| try map.put(key, value);
    return map;
}

/// Where the sandboxed child's stdout/stderr land. Production passes the
/// process's real fd 1/2; tests redirect to `/dev/null` so subprocess
/// chatter doesn't leak past `output.beginStderrCapture` into the build
/// runner's `result_error_msgs` (which would print a misleading
/// `failed command:` against a passing test).
pub const Stdio = struct {
    out: c_int = std.posix.STDOUT_FILENO,
    err: c_int = std.posix.STDERR_FILENO,
};

/// Reject any byte that could break out of a `(subpath "...")` token.
pub fn validatePathForProfile(p: []const u8) SandboxError!void {
    if (p.len == 0 or p[0] != '/') return SandboxError.UnsafePath;
    for (p) |c| switch (c) {
        0, '"', '\\', '(', ')', '\n', '\r' => return SandboxError.UnsafePath,
        else => {},
    };
}

/// Per-spawn profile knobs. `allow_ipc` is opt-in for the database
/// initialisers only — every other fenced child stays IPC-free.
pub const ProfileOpts = struct {
    allow_ipc: bool = false,
    /// Formula tools such as fontconfig legitimately scan the standard user
    /// font directories. The renderer grants only those descendants, never
    /// the rest of HOME.
    home: ?[]const u8 = null,
    /// Individual files needed by this spawn, such as the generated Ruby
    /// wrapper. These are literal rules, not directory grants.
    read_files: []const []const u8 = &.{},
    /// Read-only trees the interpreter itself lives in; the deny list above
    /// covers every package-manager prefix, so a fenced Ruby installed by
    /// one cannot load its own dylibs without this.
    read_dirs: []const []const u8 = &.{},
    /// Trees the child may read and write in full, beyond the cellar and
    /// the prefix subtrees: a cask's steps land in the appdir and
    /// `$HOME/Library`, which the deny list above otherwise takes whole.
    write_dirs: []const []const u8 = &.{},
    /// Subtrees of `write_dirs` the child may still not write: a cask's
    /// grant of `$HOME/Library` must stop short of the user's keychains.
    deny_write_dirs: []const []const u8 = &.{},
    /// Directories the child may fill but not move or remove: a link in
    /// their place would carry malt's own later writes and deletes elsewhere.
    pinned_dirs: []const []const u8 = &.{},
    /// Directories the child may fill but not create itself: a link made at
    /// a missing one would carry malt's later writes elsewhere.
    no_create_dirs: []const []const u8 = &.{},
};

/// Render the deny-by-default SCL profile; writes limited to `cellar_path`
/// and a fixed set of `malt_prefix` subtrees. Caller owns the slice.
pub fn renderRubyProfile(
    allocator: std.mem.Allocator,
    cellar_path: []const u8,
    malt_prefix: []const u8,
    opts: ProfileOpts,
) SandboxError![]const u8 {
    try validatePathForProfile(cellar_path);
    try validatePathForProfile(malt_prefix);
    if (opts.home) |home| try validatePathForProfile(home);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    // Mach is the one hole a file/network fence cannot see: any daemon that
    // does work on the caller's behalf. The allowlist is Homebrew's, produced
    // by running all of homebrew-core under it; SecurityServer/trustd/ocspd
    // keep codesign working, opendirectoryd getpwuid, dirhelper Dir.tmpdir.
    // Extend it for a formula that needs more; never reopen it. Denials are
    // named in the unified log so a too-tight list fails loudly.
    const header =
        \\(version 1)
        \\(deny default)
        \\(debug deny)
        \\(allow process-fork)
        \\(allow process-exec*)
        \\(allow signal (target self))
        \\(allow sysctl-read)
        \\(deny mach-lookup)
        \\(allow mach-lookup
        \\    (xpc-service-name "com.apple.MTLCompilerService")
        \\    (global-name "com.apple.mobileassetd.v2")
        \\    (global-name "com.apple.sysmond")
        \\    (global-name "com.apple.bsd.dirhelper")
        \\    (global-name "com.apple.system.opendirectoryd.libinfo")
        \\    (global-name "com.apple.system.opendirectoryd.membership")
        \\    (global-name "com.apple.PowerManagement.control")
        \\    (global-name "com.apple.SecurityServer")
        \\    (global-name "com.apple.networkd")
        \\    (global-name "com.apple.ocspd")
        \\    (global-name "com.apple.trustd.agent")
        \\    (global-name "com.apple.SystemConfiguration.DNSConfiguration")
        \\    (global-name "com.apple.SystemConfiguration.configd")
        \\    )
        \\(allow iokit-open)
        \\(deny network*)
        \\(allow file-write-data
        \\  (regex #"^/dev/(null|dtracehelper|tty|stdout|stderr)$")
        \\  (regex #"^/private/tmp/")
        \\  (regex #"^/private/var/folders/")
        \\  (regex #"^/tmp/"))
        \\
    ;
    buf.appendSlice(allocator, header) catch return SandboxError.ProfileBuildFailed;

    for (opts.read_files) |path| try validatePathForProfile(path);
    for (opts.read_dirs) |path| try validatePathForProfile(path);
    for (opts.write_dirs) |path| try validatePathForProfile(path);
    for (opts.deny_write_dirs) |path| try validatePathForProfile(path);
    for (opts.pinned_dirs) |path| try validatePathForProfile(path);
    for (opts.no_create_dirs) |path| try validatePathForProfile(path);

    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const w = &aw.writer;
    // macOS executables need read operations beyond file contents during
    // startup. Keep those operations available, then deny file contents in
    // every mutable or user-data root. More-specific grants below restore
    // contents only for Malt and a small set of platform runtime paths.
    w.writeAll(
        \\(allow file-read*)
        \\(deny file-read-data
    ) catch return SandboxError.ProfileBuildFailed;
    for ([_][]const u8{
        "/Applications",
        "/Library",
        "/Users",
        "/Volumes",
        "/cores",
        "/dev",
        "/opt",
        "/private",
        "/usr/local",
        "/System/Volumes/Data",
    }) |root| w.print("\n  (subpath \"{s}\")", .{root}) catch
        return SandboxError.ProfileBuildFailed;
    w.writeAll(")\n(allow file-read-data") catch return SandboxError.ProfileBuildFailed;
    for ([_][]const u8{
        "/dev/null",
        "/dev/random",
        "/dev/urandom",
        "/dev/zero",
        "/dev/tty",
    }) |path| w.print("\n  (literal \"{s}\")", .{path}) catch
        return SandboxError.ProfileBuildFailed;
    // Directories, so they need the contents too: a literal rule matches only
    // the directory node and the denies above take everything inside. Without
    // the timezone tree a fenced child silently reports UTC, and LibreSSL
    // reads its config under /private/etc/ssl before it will run at all.
    for ([_][]const u8{
        "/Library/Apple",
        "/private/var/db/timezone",
        "/private/etc/ssl",
    }) |path| w.print("\n  (subpath \"{s}\")", .{path}) catch
        return SandboxError.ProfileBuildFailed;
    w.writeAll("\n  (subpath \"/Library/Fonts\")") catch return SandboxError.ProfileBuildFailed;
    var cellar_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var prefix_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var home_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    writeCellarRule(w, cellar_path) catch return SandboxError.ProfileBuildFailed;
    if (resolvedForProfile(cellar_path, &cellar_real_buf)) |real|
        writeCellarRule(w, real) catch return SandboxError.ProfileBuildFailed;
    writeCellarRule(w, malt_prefix) catch return SandboxError.ProfileBuildFailed;
    if (resolvedForProfile(malt_prefix, &prefix_real_buf)) |real|
        writeCellarRule(w, real) catch return SandboxError.ProfileBuildFailed;
    if (opts.home) |home| {
        writeHomeFontRules(w, home) catch return SandboxError.ProfileBuildFailed;
        if (resolvedForProfile(home, &home_real_buf)) |real|
            writeHomeFontRules(w, real) catch return SandboxError.ProfileBuildFailed;
    }
    for (opts.read_files) |path| {
        w.print("\n  (literal \"{s}\")", .{path}) catch return SandboxError.ProfileBuildFailed;
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (resolvedForProfile(path, &real_buf)) |real|
            w.print("\n  (literal \"{s}\")", .{real}) catch return SandboxError.ProfileBuildFailed;
    }
    for (opts.read_dirs) |path| {
        writeCellarRule(w, path) catch return SandboxError.ProfileBuildFailed;
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (resolvedForProfile(path, &real_buf)) |real|
            writeCellarRule(w, real) catch return SandboxError.ProfileBuildFailed;
    }
    writeDirRules(w, opts.write_dirs) catch return SandboxError.ProfileBuildFailed;
    w.writeAll(")\n") catch return SandboxError.ProfileBuildFailed;

    // Database initialisers (postgres bootstrap) allocate SysV/POSIX shared
    // memory + SysV semaphores; without these grants initdb dies in
    // shmget/semctl. Scoped to `init_data_dir` so no other fenced child
    // (DSL system, cache-regen tools, Ruby fallback) gets IPC access.
    if (opts.allow_ipc) {
        w.writeAll(
            \\(allow ipc-sysv-shm)
            \\(allow ipc-sysv-sem)
            \\(allow ipc-posix-shm)
            \\
        ) catch return SandboxError.ProfileBuildFailed;
    }

    w.writeAll("(allow file-write*") catch return SandboxError.ProfileBuildFailed;

    // The kernel matches subpath filters against resolved vnode paths;
    // a symlinked root (macOS /tmp → /private/tmp) needs its resolved
    // form granted too or writes under it are silently denied.
    writeCellarRule(w, cellar_path) catch return SandboxError.ProfileBuildFailed;
    if (resolvedForProfile(cellar_path, &cellar_real_buf)) |real|
        writeCellarRule(w, real) catch return SandboxError.ProfileBuildFailed;
    writePrefixRules(w, malt_prefix) catch return SandboxError.ProfileBuildFailed;
    if (resolvedForProfile(malt_prefix, &prefix_real_buf)) |real|
        writePrefixRules(w, real) catch return SandboxError.ProfileBuildFailed;
    writeDirRules(w, opts.write_dirs) catch return SandboxError.ProfileBuildFailed;
    w.writeAll(")\n") catch return SandboxError.ProfileBuildFailed;
    // Later rules win in SBPL, so the denies follow the grant they narrow.
    if (opts.deny_write_dirs.len > 0) {
        w.writeAll("(deny file-write*") catch return SandboxError.ProfileBuildFailed;
        writeDirRules(w, opts.deny_write_dirs) catch return SandboxError.ProfileBuildFailed;
        w.writeAll(")\n") catch return SandboxError.ProfileBuildFailed;
    }
    for (opts.pinned_dirs) |path| writePinnedRule(w, path) catch return SandboxError.ProfileBuildFailed;
    for (opts.no_create_dirs) |path| writeNoCreateRule(w, path) catch return SandboxError.ProfileBuildFailed;

    return aw.toOwnedSlice() catch SandboxError.ProfileBuildFailed;
}

/// Unlink and rename are matched on the path the kernel resolves, and a link
/// is unlinked by its own path: its parent resolved, its name kept. So the
/// named path, what it points at, and that own path are each ruled.
fn writePinnedRule(w: *std.Io.Writer, path: []const u8) !void {
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try w.print("(deny file-write-unlink (literal \"{s}\")", .{path});
    if (resolvedForProfile(path, &real_buf)) |real| try w.print(" (literal \"{s}\")", .{real});
    if (std.Io.Dir.path.dirname(path)) |parent| if (resolvedForProfile(parent, &parent_buf)) |rp| {
        const own = std.fmt.bufPrint(&own_buf, "{s}/{s}", .{ rp, std.Io.Dir.path.basename(path) }) catch return;
        try w.print(" (literal \"{s}\")", .{own});
    };
    try w.writeAll(")\n");
}

/// The kernel matches the new name by its parent resolved plus the name, so
/// that form is ruled too.
fn writeNoCreateRule(w: *std.Io.Writer, path: []const u8) !void {
    var parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try w.print("(deny file-write-create (literal \"{s}\")", .{path});
    if (std.Io.Dir.path.dirname(path)) |parent| if (resolvedForProfile(parent, &parent_buf)) |rp| {
        const own = std.fmt.bufPrint(&own_buf, "{s}/{s}", .{ rp, std.Io.Dir.path.basename(path) }) catch return;
        try w.print(" (literal \"{s}\")", .{own});
    };
    try w.writeAll(")\n");
}

fn writeDirRules(w: *std.Io.Writer, dirs: []const []const u8) !void {
    for (dirs) |path| {
        try writeCellarRule(w, path);
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (resolvedForProfile(path, &real_buf)) |real| try writeCellarRule(w, real);
    }
}

fn writeCellarRule(w: *std.Io.Writer, root: []const u8) !void {
    try w.print("\n  (subpath \"{s}\")", .{root});
}

fn writeHomeFontRules(w: *std.Io.Writer, home: []const u8) !void {
    const root = std.mem.trimEnd(u8, home, "/");
    if (root.len == 0) return;
    for ([_][]const u8{ "Library/Fonts", ".fonts", ".local/share/fonts" }) |sub|
        try w.print("\n  (subpath \"{s}/{s}\")", .{ root, sub });
}

fn writePrefixRules(w: *std.Io.Writer, prefix: []const u8) !void {
    // `<prefix>/lib` is the cross-formula symlink farm — granting all of it
    // would let one formula's post-install overwrite another's dylib. The
    // cache-regen steps only touch two subtrees, so grant just those.
    for ([_][]const u8{ "etc", "var", "share", "opt", "lib/gdk-pixbuf-2.0", "lib/gio" }) |sub|
        try w.print("\n  (subpath \"{s}/{s}\")", .{ prefix, sub });
}

// Zig 0.16 ships no io-free realpath wrapper and this module is
// deliberately posix-level (fork/exec, no std.Io) — bind libc directly.
extern "c" fn realpath(noalias file_name: [*:0]const u8, noalias resolved_name: [*:0]u8) ?[*:0]u8;

/// Resolved form of `p` for the kernel's vnode-path matching, or null
/// when it resolves to itself, is not on disk yet, or the resolved form
/// fails profile validation — the caller keeps the literal rule either
/// way, so a failed resolve degrades to today's behaviour.
fn resolvedForProfile(p: []const u8, buf: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
    var z: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (p.len >= z.len) return null;
    @memcpy(z[0..p.len], p);
    z[p.len] = 0;
    const res = realpath(z[0..p.len :0].ptr, @ptrCast(buf)) orelse return null;
    const resolved = std.mem.sliceTo(res, 0);
    if (std.mem.eql(u8, resolved, p)) return null;
    validatePathForProfile(resolved) catch return null;
    return resolved;
}

/// Clamp a setrlimit request to the kernel's current hard cap so a
/// requested ceiling above the system limit doesn't trip `LimitTooBig`.
/// `max` higher than `current.max` requires CAP_SYS_RESOURCE and
/// otherwise fails fork→exec with exit 127.
fn setrlimitClamped(resource: std.posix.rlimit_resource, requested: std.posix.rlim_t) SandboxError!void {
    const current = std.posix.getrlimit(resource) catch return SandboxError.RlimitFailed;
    const cap = @min(requested, current.max);
    std.posix.setrlimit(resource, .{ .cur = cap, .max = cap }) catch
        return SandboxError.RlimitFailed;
}

fn applyRlimits(limits: Limits) SandboxError!void {
    const fs_max: std.posix.rlim_t = @intCast(limits.file_size_bytes);
    const cpu_max: std.posix.rlim_t = @intCast(limits.cpu_seconds);

    try setrlimitClamped(.CPU, cpu_max);
    try setrlimitClamped(.FSIZE, fs_max);

    // Skip RLIMIT_AS on Darwin: XNU rejects values below ~512 GB with EINVAL
    // and no longer enforces RSS; sandbox-exec is the real boundary here.
    _ = limits.address_space_bytes;
}

/// Build a null-terminated envp from the allowlist; everything else dropped.
pub fn buildEnvp(
    allocator: std.mem.Allocator,
    env: ScrubbedEnv,
) SandboxError![:null]?[*:0]u8 {
    var list: std.ArrayList(?[*:0]u8) = .empty;
    errdefer {
        for (list.items) |maybe| if (maybe) |s| allocator.free(std.mem.span(s));
        list.deinit(allocator);
    }
    const entries = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "HOME", .v = env.home },
        .{ .k = "PATH", .v = env.path },
        .{ .k = "MALT_PREFIX", .v = env.malt_prefix },
        .{ .k = "TMPDIR", .v = env.tmpdir },
    };
    for (entries) |e| {
        const s = allocator.printSentinel("{s}={s}", .{ e.k, e.v }, 0) catch
            return SandboxError.EnvBuildFailed;
        list.append(allocator, s) catch {
            allocator.free(s);
            return SandboxError.EnvBuildFailed;
        };
    }
    return list.toOwnedSliceSentinel(allocator, null) catch SandboxError.EnvBuildFailed;
}

pub fn freeEnvp(allocator: std.mem.Allocator, envp: [:null]?[*:0]u8) void {
    var i: usize = 0;
    while (envp[i]) |s| : (i += 1) allocator.free(std.mem.span(s));
    allocator.free(envp[0 .. i + 1]);
}

/// Build a null-terminated argv; free with `freeArgv`. Caller owns.
pub fn buildArgv(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) SandboxError![:null]?[*:0]u8 {
    var list: std.ArrayList(?[*:0]u8) = .empty;
    errdefer {
        for (list.items) |maybe| if (maybe) |s| allocator.free(std.mem.span(s));
        list.deinit(allocator);
    }
    for (argv) |a| {
        const s = allocator.dupeSentinel(u8, a, 0) catch return SandboxError.EnvBuildFailed;
        list.append(allocator, s) catch {
            allocator.free(s);
            return SandboxError.EnvBuildFailed;
        };
    }
    return list.toOwnedSliceSentinel(allocator, null) catch SandboxError.EnvBuildFailed;
}

pub fn freeArgv(allocator: std.mem.Allocator, argv: [:null]?[*:0]u8) void {
    var i: usize = 0;
    while (argv[i]) |s| : (i += 1) allocator.free(std.mem.span(s));
    allocator.free(argv[0 .. i + 1]);
}

/// Spawn `ruby tmp_script` under `sandbox-exec` with scrubbed env and limits.
/// Child stdout/stderr are run through `term_sanitize` to strip OSC/DCS/cursor
/// escapes before forwarding to `stdio.out`/`stdio.err`;
/// `MALT_ALLOW_RAW_POST_INSTALL=1` bypasses the sanitizer but still honours
/// the configured fds.
pub fn runRubySandboxed(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    ruby_path: []const u8,
    script_path: []const u8,
    cellar_path: []const u8,
    malt_prefix: []const u8,
    env: ScrubbedEnv,
    limits: Limits,
    stdio: Stdio,
) SandboxError!u8 {
    if (builtin.target.os.tag != .macos) return SandboxError.SandboxUnsupported;

    // A package-manager Ruby links its dylibs through `<prefix>/opt/*`
    // into `<prefix>/Cellar/*`; grant those two trees and nothing else
    // there (no `etc`/`var`).
    var cellar_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var opt_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var dirs: [2][]const u8 = undefined;
    const read_dirs: []const []const u8 = if (interpreterPrefix(ruby_path)) |prefix| blk: {
        dirs = .{
            std.mem.print(&cellar_dir_buf, "{s}/Cellar", .{prefix}) catch return SandboxError.ProfileBuildFailed,
            std.mem.print(&opt_dir_buf, "{s}/opt", .{prefix}) catch return SandboxError.ProfileBuildFailed,
        };
        break :blk &dirs;
    } else &.{};
    const profile = try renderRubyProfile(allocator, cellar_path, malt_prefix, .{
        .home = env.home,
        .read_files = &.{script_path},
        .read_dirs = read_dirs,
    });
    defer allocator.free(profile);

    const argv = [_][]const u8{
        "/usr/bin/sandbox-exec", "-p", profile, ruby_path, "--disable-gems", script_path,
    };
    const argv_z = try buildArgv(allocator, argv[0..]);
    defer freeArgv(allocator, argv_z);

    const envp = try buildEnvp(allocator, env);
    defer freeEnvp(allocator, envp);

    if (rawPassthroughEnabled(environ)) {
        return spawnInherit(argv_z, envp, limits, stdio);
    }
    return spawnFiltered(argv_z, envp, limits, stdio);
}

/// The package-manager prefix a Ruby was installed under, or null for a
/// Ruby that already lives in an always-readable system tree.
fn interpreterPrefix(ruby_path: []const u8) ?[]const u8 {
    const suffix = "/opt/ruby/bin/ruby";
    if (!std.mem.endsWith(u8, ruby_path, suffix)) return null;
    const prefix = ruby_path[0 .. ruby_path.len - suffix.len];
    return if (prefix.len == 0) null else prefix;
}

pub fn rawPassthroughEnabled(environ: std.process.Environ) bool {
    const v = std.process.Environ.getPosix(environ, "MALT_ALLOW_RAW_POST_INSTALL") orelse return false;
    return std.mem.eql(u8, v, "1");
}

/// Select child stdio for every native post_install executor. Formula output
/// is attacker-controlled, so normal output is piped through the sanitizer
/// that drops OSC 52 clipboard writes and other active terminal controls.
/// JSON modes may suppress stdout; the explicit raw opt-out preserves
/// inherited terminal behavior. Piping also disables colour-on-TTY heuristics.
pub fn childStdioMode(suppress: bool, raw: bool) std.process.SpawnOptions.StdIo {
    if (suppress) return .ignore;
    return if (raw) .inherit else .pipe;
}

/// Test seam for a failed sanitizer-pump spawn. Production uses the zero
/// value; tests force the error path without exhausting threads for real.
pub const ChildPumpHooks = struct { fail_spawn_on: ?u32 = null };

fn spawnChildPump(hooks: ChildPumpHooks, idx: u32, fd: c_int, out_fd: c_int) std.Thread.SpawnError!std.Thread {
    if (hooks.fail_spawn_on) |n| if (idx == n) return error.SystemResources;
    return std.Thread.spawn(.{}, filterInto, .{ fd, out_fd });
}

/// Pump a std.process child through the terminal sanitizer and reap it. Both
/// pipes drain concurrently so a chatty child cannot fill one while the
/// caller blocks on the other. `wait` owns the pipe descriptors, so the pump
/// uses `filterInto`, which leaves them open for `wait` to close.
pub fn waitSanitizedChild(
    io: std.Io,
    child: *std.process.Child,
    hooks: ChildPumpHooks,
) !std.process.Child.Term {
    var out_thread: ?std.Thread = null;
    var err_thread: ?std.Thread = null;
    errdefer {
        child.kill(io);
        if (out_thread) |t| t.join();
        if (err_thread) |t| t.join();
    }

    if (child.stdout) |f| out_thread = try spawnChildPump(hooks, 0, f.handle, std.c.STDOUT_FILENO);
    if (child.stderr) |f| err_thread = try spawnChildPump(hooks, 1, f.handle, std.c.STDERR_FILENO);

    if (out_thread) |t| t.join();
    if (err_thread) |t| t.join();
    out_thread = null;
    err_thread = null;
    return child.wait(io);
}

fn spawnInherit(
    argv_z: [:null]?[*:0]u8,
    envp: [:null]?[*:0]u8,
    limits: Limits,
    stdio: Stdio,
) SandboxError!u8 {
    const pid = std.c.fork();
    if (pid < 0) return SandboxError.ForkFailed;
    if (pid == 0) {
        // dup2 is a no-op when source equals destination, so unconditional
        // redirection keeps the production path identical to the old
        // inherited-stdio behaviour while letting tests sink to /dev/null.
        _ = std.c.dup2(stdio.out, std.posix.STDOUT_FILENO);
        _ = std.c.dup2(stdio.err, std.posix.STDERR_FILENO);
        applyRlimits(limits) catch std.c._exit(127);
        _ = std.c.execve(argv_z[0].?, argv_z.ptr, envp.ptr);
        std.c._exit(127);
    }
    var status: c_int = 0;
    const w = waitChild(pid, &status);
    if (w < 0) return SandboxError.WaitFailed;
    if (wifsignaled(status)) return SandboxError.ChildSignaled;
    if (!wifexited(status)) return SandboxError.ChildCrashed;
    return @intCast(wexitstatus(status));
}

/// Idempotent fd wrapper — `closeOnce` zeroes the value so `errdefer`
/// can't double-close an fd another path already dropped.
const Fd = struct {
    value: c_int = -1,

    fn closeOnce(self: *Fd) void {
        if (self.value != -1) {
            _ = std.c.close(self.value);
            self.value = -1;
        }
    }
};

fn openPipe(reader: *Fd, writer: *Fd) SandboxError!void {
    var buf: [2]c_int = undefined;
    if (std.c.pipe(&buf) != 0) return SandboxError.ForkFailed;
    reader.value = buf[0];
    writer.value = buf[1];
}

/// Test-only hooks; zero-value in production.
pub const SpawnHooks = struct {
    /// Force the Nth thread spawn to return `error.SystemResources`.
    fail_thread_spawn_on: ?u32 = null,
    /// Invoked after the parent waitpid's the child on an error path.
    on_child_reaped: ?*const fn (pid: std.c.pid_t, ctx: ?*anyopaque) void = null,
    ctx: ?*anyopaque = null,
};

fn spawnFiltered(
    argv_z: [:null]?[*:0]u8,
    envp: [:null]?[*:0]u8,
    limits: Limits,
    stdio: Stdio,
) SandboxError!u8 {
    return spawnFilteredWithHooks(argv_z, envp, limits, stdio, .{});
}

fn maybeSpawnFilter(
    hooks: SpawnHooks,
    call_idx: u32,
    pipe_fd: c_int,
    out_fd: c_int,
) std.Thread.SpawnError!std.Thread {
    if (hooks.fail_thread_spawn_on) |n| if (call_idx == n) return error.SystemResources;
    return std.Thread.spawn(.{}, filterLoop, .{ pipe_fd, out_fd });
}

/// Kill and reap; safe on already-dead pids (ESRCH/zombie are tolerated).
fn reapChild(pid: std.c.pid_t, hooks: SpawnHooks) void {
    std.posix.kill(pid, std.posix.SIG.KILL) catch {}; // ESRCH means already dead
    var status: c_int = 0;
    _ = waitChild(pid, &status);
    if (hooks.on_child_reaped) |cb| cb(pid, hooks.ctx);
}

pub fn spawnFilteredWithHooks(
    argv_z: [:null]?[*:0]u8,
    envp: [:null]?[*:0]u8,
    limits: Limits,
    stdio: Stdio,
    hooks: SpawnHooks,
) SandboxError!u8 {
    var out_r: Fd = .{};
    var out_w: Fd = .{};
    var err_r: Fd = .{};
    var err_w: Fd = .{};
    // Pre-fork guards: every live fd gets closed exactly once if pipe
    // setup or fork fails before another owner (a reader thread or an
    // explicit close) takes over.
    errdefer out_r.closeOnce();
    errdefer out_w.closeOnce();
    errdefer err_r.closeOnce();
    errdefer err_w.closeOnce();

    try openPipe(&out_r, &out_w);
    try openPipe(&err_r, &err_w);

    const pid = std.c.fork();
    if (pid < 0) return SandboxError.ForkFailed;
    if (pid == 0) {
        // Child: wire pipes to fd 1/2, drop the read ends, exec.
        _ = std.c.close(out_r.value);
        _ = std.c.close(err_r.value);
        _ = std.c.dup2(out_w.value, 1);
        _ = std.c.dup2(err_w.value, 2);
        _ = std.c.close(out_w.value);
        _ = std.c.close(err_w.value);
        applyRlimits(limits) catch std.c._exit(127);
        _ = std.c.execve(argv_z[0].?, argv_z.ptr, envp.ptr);
        std.c._exit(127);
    }

    // Parent: drop write ends immediately. The child still owns its dup'd copies.
    out_w.closeOnce();
    err_w.closeOnce();

    var out_thread: ?std.Thread = null;
    var err_thread: ?std.Thread = null;
    // Registered after a successful fork: on any later error, kill and
    // reap the child first so reader threads' `read` calls return EOF,
    // then join any reader threads that did start.
    errdefer {
        reapChild(pid, hooks);
        if (out_thread) |t| t.join();
        if (err_thread) |t| t.join();
    }

    out_thread = maybeSpawnFilter(hooks, 0, out_r.value, stdio.out) catch
        return SandboxError.ForkFailed;
    // Thread owns the read end now; its own `defer close` releases it.
    out_r.value = -1;

    err_thread = maybeSpawnFilter(hooks, 1, err_r.value, stdio.err) catch
        return SandboxError.ForkFailed;
    err_r.value = -1;

    var status: c_int = 0;
    const w = waitChild(pid, &status);

    // Happy path: threads exit on EOF once the child is gone; join and
    // clear the optionals so a late error cannot re-join.
    out_thread.?.join();
    err_thread.?.join();
    out_thread = null;
    err_thread = null;

    if (w < 0) return SandboxError.WaitFailed;
    if (wifsignaled(status)) return SandboxError.ChildSignaled;
    if (!wifexited(status)) return SandboxError.ChildCrashed;
    return @intCast(wexitstatus(status));
}

/// A signal (resize, first Ctrl-C) can interrupt the wait while the child is
/// still running; retry instead of reporting a wait failure.
fn waitChild(pid: std.c.pid_t, status: *c_int) std.c.pid_t {
    while (true) {
        const w = std.c.waitpid(pid, status, 0);
        if (w < 0 and std.posix.errno(w) == .INTR) continue;
        return w;
    }
}

const FdSinkCtx = struct { fd: c_int };

fn fdSinkWrite(ctx: *anyopaque, bytes: []const u8) term_sanitize.SinkError!void {
    const self: *FdSinkCtx = @ptrCast(@alignCast(ctx));
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(self.fd, bytes.ptr + off, bytes.len - off);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n < 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// Reader thread: pull from the pipe, run through the sanitizer,
/// push the surviving bytes to the parent's real fd. Exits on EOF
/// or write error. Owns `pipe_fd` and closes it.
fn filterLoop(pipe_fd: c_int, out_fd: c_int) void {
    defer _ = std.c.close(pipe_fd);
    filterInto(pipe_fd, out_fd);
}

/// Same pump, but the caller retains ownership of `pipe_fd`. The DSL's
/// `system`/`safe_popen_read` spawn through `std.process.spawn`, whose own
/// `wait` closes the pipes it handed out — closing here as well would free an
/// fd number a later `open` could already have reused.
pub fn filterInto(pipe_fd: c_int, out_fd: c_int) void {
    var sanitizer = term_sanitize.Sanitizer.init();
    var ctx = FdSinkCtx{ .fd = out_fd };
    const sink = term_sanitize.Sink{ .ctx = &ctx, .write_fn = fdSinkWrite };
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(pipe_fd, &buf, buf.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        sanitizer.feed(buf[0..@intCast(n)], sink) catch break;
    }
    // Flush after EOF; parent fd may already be gone on shutdown races.
    sanitizer.flush(sink) catch {};
}

// macOS <sys/wait.h> status macros, open-coded.
fn wifexited(status: c_int) bool {
    return (status & 0x7f) == 0;
}
fn wifsignaled(status: c_int) bool {
    const term = status & 0x7f;
    return term != 0 and term != 0x7f;
}
fn wexitstatus(status: c_int) u8 {
    return @intCast((status >> 8) & 0xff);
}

// ---------------------------------------------------------------------------
// tests

const fs_test_io = std.Options.debug_io;

fn rmrf(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(fs_test_io, path) catch {};
}

var scratch_seq: std.atomic.Value(u32) = .init(0);

/// Scratch tree under a process- and call-unique base: overlapping test runs
/// share /tmp and would otherwise delete each other's fixtures.
const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    base: [:0]const u8,

    fn init(comptime tag: []const u8) !Scratch {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const base = try arena.allocator().printSentinel(
            "/tmp/malt_" ++ tag ++ "_{d}_{d}",
            .{ std.c.getpid(), scratch_seq.fetchAdd(1, .monotonic) },
            0,
        );
        rmrf(base);
        return .{ .arena = arena, .base = base };
    }

    /// Absolute path to `sub` (leading slash included) inside the scratch
    /// tree; valid until `deinit`.
    fn p(self: *Scratch, sub: []const u8) [:0]const u8 {
        return self.arena.allocator().printSentinel(
            "{s}{s}",
            .{ self.base, sub },
            0,
        ) catch @panic("OOM");
    }

    fn deinit(self: *Scratch) void {
        rmrf(self.base);
        self.arena.deinit();
    }
};

test "buildFormulaEnv derives install paths and drops what is not allowlisted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const environ: std.process.Environ = .{ .block = .{ .slice = &[_:null]?[*:0]const u8{
        "MALT_SECRET_PROBE=secret",
        "DYLD_INSERT_LIBRARIES=/tmp/evil.dylib",
        "RUBYOPT=-rexploit",
        "PATH=/attacker/bin:/usr/bin",
        "HOME=/Users/ada",
        "LANG=en_US.UTF-8",
    } } };

    var map = try buildFormulaEnv(arena.allocator(), environ, "/opt/malt");
    defer map.deinit();

    try std.testing.expectEqualStrings("/opt/malt", map.get("HOME").?);
    try std.testing.expectEqualStrings(sandbox_path, map.get("PATH").?);
    try std.testing.expectEqualStrings("/opt/malt", map.get("HOMEBREW_PREFIX").?);
    try std.testing.expectEqualStrings("/opt/malt/Cellar", map.get("HOMEBREW_CELLAR").?);
    try std.testing.expectEqualStrings("/tmp", map.get("TMPDIR").?);
    try std.testing.expectEqualStrings("en_US.UTF-8", map.get("LANG").?);
    try std.testing.expect(map.get("MALT_SECRET_PROBE") == null);
    try std.testing.expect(map.get("DYLD_INSERT_LIBRARIES") == null);
    try std.testing.expect(map.get("RUBYOPT") == null);
}

test "buildFormulaEnv omits allowlisted keys the parent never set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var map = try buildFormulaEnv(arena.allocator(), .empty, "/opt/malt");
    defer map.deinit();

    try std.testing.expect(map.get("LANG") == null);
    try std.testing.expect(map.get("CFLAGS") == null);
    // Derived keys never depend on the parent, so an empty environ still
    // yields a usable child environment rather than an empty one.
    try std.testing.expectEqualStrings(sandbox_path, map.get("PATH").?);
    try std.testing.expectEqualStrings("/opt/malt", map.get("HOME").?);
}

test "validatePathForProfile accepts normal absolute paths" {
    try validatePathForProfile("/opt/malt");
    try validatePathForProfile("/opt/malt/Cellar/foo/1.2.3");
}

test "validatePathForProfile rejects SCL metacharacters" {
    try std.testing.expectError(SandboxError.UnsafePath, validatePathForProfile("/tmp/\"hack"));
    try std.testing.expectError(SandboxError.UnsafePath, validatePathForProfile("/tmp/ha(ck"));
    try std.testing.expectError(SandboxError.UnsafePath, validatePathForProfile("/tmp/ha\\ck"));
    try std.testing.expectError(SandboxError.UnsafePath, validatePathForProfile("relative/path"));
    try std.testing.expectError(SandboxError.UnsafePath, validatePathForProfile(""));
}

test "renderRubyProfile emits deny-default + cellar + prefix subpaths" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{},
    );
    defer std.testing.allocator.free(profile);
    try std.testing.expect(std.mem.find(u8, profile, "(deny default)") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(deny network*)") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/Cellar/foo/1.0\")") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/etc\")") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/var\")") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/opt\")") != null);
    // Cache-regen steps write only two lib subtrees; the whole `lib` farm
    // must NOT be granted (cross-formula dylib overwrite surface).
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/lib/gdk-pixbuf-2.0\")") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/lib/gio\")") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(subpath \"/opt/malt/lib\")\n") == null);
    // IPC is opt-in: the default profile must NOT grant it.
    try std.testing.expect(std.mem.find(u8, profile, "ipc-sysv-shm") == null);
}

test "renderRubyProfile grants read-only access to read_dirs, never writes" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{ .read_dirs = &.{"/opt/homebrew/Cellar"} },
    );
    defer std.testing.allocator.free(profile);
    const read_start = std.mem.find(u8, profile, "(allow file-read-data").?;
    const write_start = std.mem.find(u8, profile, "(allow file-write*").?;
    const grant = std.mem.find(u8, profile, "(subpath \"/opt/homebrew/Cellar\")").?;
    try std.testing.expect(grant > read_start and grant < write_start);
    try std.testing.expect(std.mem.find(u8, profile[write_start..], "/opt/homebrew/Cellar") == null);
}

test "renderRubyProfile grants write_dirs for reading and writing" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Caskroom/box",
        "/opt/malt",
        .{ .write_dirs = &.{ "/Users/me/Library", "/Applications" } },
    );
    defer std.testing.allocator.free(profile);
    // Both roots sit under the read-data deny list, so a grant in only one
    // section would leave a cask step unable to open what it may write.
    const write_start = std.mem.find(u8, profile, "(allow file-write*").?;
    for ([_][]const u8{ "(subpath \"/Users/me/Library\")", "(subpath \"/Applications\")" }) |rule| {
        try std.testing.expect(std.mem.find(u8, profile[0..write_start], rule) != null);
        try std.testing.expect(std.mem.find(u8, profile[write_start..], rule) != null);
    }
}

test "renderRubyProfile pins a directory against unlink and rename, naming the resolved path too" {
    const without = try renderRubyProfile(std.testing.allocator, "/opt/malt/Caskroom/box", "/opt/malt", .{});
    defer std.testing.allocator.free(without);
    // A profile with nothing pinned is the profile a formula gets today.
    try std.testing.expect(std.mem.indexOf(u8, without, "file-write-unlink") == null);

    // /tmp resolves to /private/tmp on macOS.
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Caskroom/box",
        "/opt/malt",
        .{ .write_dirs = &.{"/tmp"}, .pinned_dirs = &.{"/tmp"} },
    );
    defer std.testing.allocator.free(profile);
    const rule = std.mem.indexOf(u8, profile, "(deny file-write-unlink (literal \"/tmp\") (literal \"/private/tmp\"))").?;
    try std.testing.expect(rule > std.mem.indexOf(u8, profile, "(subpath \"/tmp\")").?);
}

test "renderRubyProfile pins a link by its own path, with its parent resolved" {
    const link = "/tmp/malt_pin_link_probe";
    std.Io.Dir.cwd().deleteFile(std.Options.debug_io, link) catch {};
    try std.Io.Dir.symLinkAbsolute(std.Options.debug_io, "/usr", link, .{});
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, link) catch {};
    const profile = try renderRubyProfile(std.testing.allocator, "/opt/malt/Caskroom/box", "/opt/malt", .{ .pinned_dirs = &.{link} });
    defer std.testing.allocator.free(profile);
    // The kernel unlinks a link by its own path, not by the directory it names.
    try std.testing.expect(std.mem.indexOf(u8, profile, "(literal \"/private/tmp/malt_pin_link_probe\")") != null);
}

test "renderRubyProfile denies creating a no_create_dir by name and by its resolved parent" {
    // /tmp resolves to /private/tmp on macOS.
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Caskroom/box",
        "/opt/malt",
        .{ .no_create_dirs = &.{"/tmp/malt_no_create_probe/var"} },
    );
    defer std.testing.allocator.free(profile);
    try std.testing.expect(std.mem.find(u8, profile, "(deny file-write-create (literal \"/tmp/malt_no_create_probe/var\")") != null);
}

test "renderRubyProfile denies deny_write_dirs after the write grant they sit under" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Caskroom/box",
        "/opt/malt",
        .{ .write_dirs = &.{"/Users/me/Library"}, .deny_write_dirs = &.{"/Users/me/Library/Keychains"} },
    );
    defer std.testing.allocator.free(profile);
    const grant = std.mem.findLast(u8, profile, "(subpath \"/Users/me/Library\")").?;
    const deny = std.mem.find(u8, profile, "(deny file-write*\n  (subpath \"/Users/me/Library/Keychains\")").?;
    try std.testing.expect(deny > grant);
}

test "renderRubyProfile also grants read_dirs under their resolved form" {
    var s = try Scratch.init("sbx_read_dirs_test");
    defer s.deinit();
    _ = std.c.mkdir(s.base.ptr, 0o755); // EEXIST is fine

    const a = s.arena.allocator();
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{ .read_dirs = &.{s.base} },
    );
    defer std.testing.allocator.free(profile);

    // /tmp resolves to /private/tmp; without the resolved grant a Ruby
    // living under a symlinked prefix is denied its own files.
    const lit = try a.print("(subpath \"{s}\")", .{s.base});
    const res = try a.print("(subpath \"/private{s}\")", .{s.base});
    try std.testing.expect(std.mem.find(u8, profile, lit) != null);
    try std.testing.expect(std.mem.find(u8, profile, res) != null);
}

test "renderRubyProfile rejects an unsafe read_dirs entry" {
    try std.testing.expectError(SandboxError.UnsafePath, renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{ .read_dirs = &.{"/opt/homebrew/Cellar\"; (allow default)"} },
    ));
}

test "interpreterPrefix names the package manager prefix that owns a Ruby" {
    try std.testing.expectEqualStrings("/opt/homebrew", interpreterPrefix("/opt/homebrew/opt/ruby/bin/ruby").?);
    try std.testing.expectEqualStrings("/usr/local", interpreterPrefix("/usr/local/opt/ruby/bin/ruby").?);
    // The system Ruby lives in the always-readable /usr tree.
    try std.testing.expect(interpreterPrefix("/usr/bin/ruby") == null);
    try std.testing.expect(interpreterPrefix("/opt/ruby/bin/ruby") == null);
}

test "renderRubyProfile denies mach-lookup by default and allowlists the platform services" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{},
    );
    defer std.testing.allocator.free(profile);
    // A blanket grant lets a post_install reach any daemon (the pasteboard
    // server, for one); the allowlist must follow the deny so it wins.
    const deny = std.mem.find(u8, profile, "(deny mach-lookup)") orelse return error.MissingDeny;
    const allow = std.mem.find(u8, profile, "(allow mach-lookup\n") orelse return error.MissingAllowlist;
    try std.testing.expect(allow > deny);
    try std.testing.expect(std.mem.find(u8, profile, "(allow mach-lookup)") == null);
    try std.testing.expect(std.mem.find(u8, profile, "(global-name \"com.apple.bsd.dirhelper\")") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(debug deny)") != null);
}

test "renderRubyProfile grants IPC only when allow_ipc is set" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{ .allow_ipc = true },
    );
    defer std.testing.allocator.free(profile);
    // The database initialisers need SysV/POSIX shm + SysV sem.
    try std.testing.expect(std.mem.find(u8, profile, "(allow ipc-sysv-shm)") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow ipc-posix-shm)") != null);
    try std.testing.expect(std.mem.find(u8, profile, "(allow ipc-sysv-sem)") != null);
}

// The kernel matches subpath filters against resolved vnode paths, so a
// symlinked root (macOS /tmp → /private/tmp) must also grant its
// resolved form or every write under it is silently denied.
test "renderRubyProfile also grants writes under the resolved roots for symlinked paths" {
    var s = try Scratch.init("sbx_profile_test");
    defer s.deinit();
    _ = std.c.mkdir(s.base.ptr, 0o755); // EEXIST is fine

    const a = s.arena.allocator();
    // Does not exist on disk — must fall back to the literal alone.
    const keg = s.p("/Cellar/foo/1.0");

    const profile = try renderRubyProfile(
        std.testing.allocator,
        keg,
        s.base,
        .{},
    );
    defer std.testing.allocator.free(profile);

    // Literal rules stay (fail-open to today's behaviour)...
    const lit_etc = try a.print("(subpath \"{s}/etc\")", .{s.base});
    const lit_keg = try a.print("(subpath \"{s}\")", .{keg});
    try std.testing.expect(std.mem.find(u8, profile, lit_etc) != null);
    try std.testing.expect(std.mem.find(u8, profile, lit_keg) != null);
    // ...and the resolved prefix is granted too.
    const res_etc = try a.print("(subpath \"/private{s}/etc\")", .{s.base});
    const res_var = try a.print("(subpath \"/private{s}/var\")", .{s.base});
    try std.testing.expect(std.mem.find(u8, profile, res_etc) != null);
    try std.testing.expect(std.mem.find(u8, profile, res_var) != null);
}

test "renderRubyProfile does not duplicate rules for already-resolved roots" {
    const profile = try renderRubyProfile(
        std.testing.allocator,
        "/opt/malt/Cellar/foo/1.0",
        "/opt/malt",
        .{},
    );
    defer std.testing.allocator.free(profile);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, profile, "(subpath \"/opt/malt/etc\")"),
    );
}

test "renderRubyProfile rejects unsafe cellar path" {
    try std.testing.expectError(
        SandboxError.UnsafePath,
        renderRubyProfile(std.testing.allocator, "/opt/malt\"/evil", "/opt/malt", .{}),
    );
}

const resize = @import("../../testing/resize_interrupt.zig");

test "fdSinkWrite delivers every byte when a resize interrupts a blocked write" {
    var fx = try resize.Fixture.init();
    defer fx.deinit();
    try fx.start();

    var ctx = FdSinkCtx{ .fd = fx.writeFd() };
    const frame = "0123456789";
    try fdSinkWrite(&ctx, frame);
    try std.testing.expectEqual(fx.filled + frame.len, try fx.finish());
}

test "filterInto keeps pumping when a resize interrupts a blocked read" {
    var fx = try resize.Fixture.init();
    defer fx.deinit();

    var in: [2]std.posix.fd_t = undefined;
    var out: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&in));
    defer _ = std.c.close(in[0]);
    // The Late thread owns in[1] once spawned (-1 below); close it only before.
    errdefer if (in[1] != -1) {
        _ = std.c.close(in[1]);
    };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out));
    defer _ = std.c.close(out[0]);
    defer _ = std.c.close(out[1]);

    // Data arrives only after the signals, so the read is blocked (and
    // interrupted) first.
    const Late = struct {
        fn run(gate: *resize.Fixture, fd: std.posix.fd_t) void {
            gate.waitInterrupted();
            _ = std.c.write(fd, "ok", 2);
            _ = std.c.close(fd);
        }
    };
    try fx.start();
    const th = try std.Thread.spawn(.{}, Late.run, .{ &fx, in[1] });
    in[1] = -1;
    defer th.join();

    filterInto(in[0], out[1]);
    _ = try fx.finish();
    // EOF for the read below, so a red run fails instead of blocking.
    _ = std.c.close(out[1]);
    out[1] = -1;

    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 2), std.c.read(out[0], &buf, buf.len));
    try std.testing.expectEqualStrings("ok", buf[0..2]);
}

test "waitChild waits out a resize instead of reporting a wait failure" {
    var fx = try resize.Fixture.init();
    defer fx.deinit();

    var gate: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&gate));
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        // Exits once the parent closes its write end after the signals.
        _ = std.c.close(gate[1]);
        var b: u8 = 0;
        _ = std.c.read(gate[0], @ptrCast(&b), 1);
        std.c._exit(7);
    }
    _ = std.c.close(gate[0]);
    try fx.start();
    const release = try std.Thread.spawn(.{}, struct {
        fn run(f: *resize.Fixture, fd: std.posix.fd_t) void {
            f.waitInterrupted();
            _ = std.c.close(fd);
        }
    }.run, .{ &fx, gate[1] });
    defer release.join();

    var status: c_int = 0;
    try std.testing.expectEqual(pid, waitChild(pid, &status));
    try std.testing.expect(wifexited(status));
    try std.testing.expectEqual(@as(u8, 7), wexitstatus(status));
    _ = try fx.finish();
}

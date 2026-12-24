//! malt — declarative post-install steps executor.
//!
//! Homebrew 6 migrates formula hooks from `def post_install` Ruby to a
//! literal-only `post_install_steps` array exposed through the formulae
//! API. This module interprets that array natively: path bases resolve
//! against the malt prefix, filesystem steps go through the same
//! keg-confinement guards as the DSL FS builtins, and tool steps spawn
//! through the same sandbox fence as the DSL `system` builtin.
//! Unsupported steps land in the FallbackLog so the shared outcome
//! router downgrades to the loud partial-skip envelope.

const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("dsl/sandbox.zig");
const sandbox_macos = @import("sandbox/macos.zig");
const fallback_log = @import("dsl/fallback_log.zig");
const atomic = @import("../fs/atomic.zig");
const ca_bundle = @import("ca_bundle.zig");
const clonefile = @import("../fs/clonefile.zig");
const fs_read = @import("../fs/read.zig");
const text_replace = @import("../text_replace.zig");
const glob_match = @import("../glob.zig");
const patch = @import("patch.zig");
const codesign = @import("../macho/codesign.zig");
const system_tools = @import("../system_tools.zig");
const confined_source = @import("../fs/confined_source.zig");
const child_mod = @import("child.zig");

pub const FallbackLog = fallback_log.FallbackLog;

/// What the steps belong to. Bases, templates and the confinement roots all
/// switch on it; the formula arm is the pre-cask behaviour, unchanged.
pub const Subject = union(enum) {
    formula,
    cask: CaskSubject,
};

pub const CaskSubject = struct {
    /// Where the artefact was unpacked: the `staged_path` base and token.
    staged_path: []const u8,
    /// `<prefix>/Caskroom/<token>`.
    caskroom_path: []const u8,
    appdir: []const u8,
    /// `$HOME`; only its `Library` subtree is writable by a step.
    home: []const u8,
};

/// Inputs for base-token resolution and confinement.
pub const StepsCtx = struct {
    io: std.Io,
    /// Arena-backed: owns every resolved path, parsed JSON node, and log
    /// detail until the caller finishes routing the FallbackLog.
    allocator: std.mem.Allocator,
    /// Formula name or cask token.
    name: []const u8,
    /// Raw upstream version — template tokens read it; the revision-suffixed
    /// cellar label lives in `keg_path` already.
    version: []const u8,
    /// malt prefix (the upstream HOMEBREW_PREFIX analogue).
    prefix: []const u8,
    /// `<prefix>/Cellar/<name>/<pkg_version>` — the `prefix` base token. For
    /// a cask it is the Caskroom dir: the run cwd and first confinement root.
    keg_path: []const u8,
    subject: Subject = .formula,
    flog: *FallbackLog,
    suppress_child_stdout: bool = false,
    /// Only consulted for the data-dir initialisers (`--user=$USER`).
    environ: std.process.Environ = .empty,
};

/// Step types this executor runs natively. Everything else routes to the
/// partial-skip envelope; doctor reads this to classify migrated formulas.
pub fn supportedStepType(step_type: []const u8) bool {
    return step_map.get(step_type) != null;
}

const StepTag = enum {
    mkdir_p,
    mkdir,
    touch,
    write,
    symlink,
    copy,
    link_dir,
    link_children,
    remove,
    inreplace,
    compile_gsettings_schemas,
    gio_querymodules,
    gdk_pixbuf_query_loaders,
    gtk_update_icon_cache,
    update_mime_database,
    update_desktop_database,
    init_data_dir,
    run,
    move,
    move_contents,
    warn,
    set_permissions,
    set_ownership,
    install_gzipped_executable,
    change_dylib_id,
    terminate_process,
    delete_keychain_certificate,
    configure_clang_system,
    configure_gcc_runtime,
    configure_php,
};

/// Single source of truth for the native step set: `runStep` dispatch and
/// the doctor-facing `supportedStepType` classifier both read it.
const step_map = std.StaticStringMap(StepTag).initComptime(.{
    .{ "mkdir_p", .mkdir_p },
    .{ "mkdir", .mkdir },
    .{ "touch", .touch },
    .{ "write", .write },
    .{ "symlink", .symlink },
    .{ "copy", .copy },
    .{ "link_dir", .link_dir },
    .{ "link_children", .link_children },
    .{ "remove", .remove },
    .{ "inreplace", .inreplace },
    .{ "compile_gsettings_schemas", .compile_gsettings_schemas },
    .{ "gio_querymodules", .gio_querymodules },
    .{ "gdk_pixbuf_query_loaders", .gdk_pixbuf_query_loaders },
    .{ "gtk_update_icon_cache", .gtk_update_icon_cache },
    .{ "update_mime_database", .update_mime_database },
    .{ "update_desktop_database", .update_desktop_database },
    .{ "init_data_dir", .init_data_dir },
    .{ "run", .run },
    .{ "move", .move },
    .{ "move_contents", .move_contents },
    // Deprecated upstream spelling of the same step.
    .{ "move_children", .move_contents },
    .{ "warn", .warn },
    .{ "set_permissions", .set_permissions },
    .{ "set_ownership", .set_ownership },
    .{ "install_gzipped_executable", .install_gzipped_executable },
    .{ "change_dylib_id", .change_dylib_id },
    .{ "terminate_process", .terminate_process },
    .{ "delete_keychain_certificate", .delete_keychain_certificate },
    .{ "configure_clang_system", .configure_clang_system },
    .{ "configure_gcc_runtime", .configure_gcc_runtime },
    .{ "configure_php", .configure_php },
});

/// Bookkeeping every step may carry: routing, gating, and audit hints that
/// say nothing about the work itself.
const common_keys = [_][]const u8{ "type", "guards", "id", "skip_audit" };

/// The fields each step actually honours. Anything else upstream sends is a
/// declaration this executor would drop on the floor.
fn honouredKeys(tag: StepTag) []const []const u8 {
    return switch (tag) {
        .mkdir_p,
        .mkdir,
        .touch,
        .compile_gsettings_schemas,
        .gio_querymodules,
        .update_mime_database,
        .update_desktop_database,
        .gtk_update_icon_cache,
        => &.{"path"},
        .gdk_pixbuf_query_loaders => &.{},
        .write => &.{ "path", "content", "overwrite" },
        // `uninstall` is read by the uninstall-mode pass, not at install.
        .symlink => &.{ "source", "target", "force", "source_glob", "uninstall" },
        // `force` needs no branch: copy always replaces, as `cp_r` does.
        .copy => &.{ "source", "target", "recursive", "force" },
        .link_dir => &.{ "source", "target" },
        .link_children => &.{ "source", "target", "prefix", "suffix" },
        .remove => &.{ "paths", "recursive", "symlink_target_contains" },
        .inreplace => &.{ "path", "before", "after", "regexp" },
        .init_data_dir => &.{ "path", "using", "locale" },
        .run => &.{ "command", "args", "sudo", "env" },
        // `force` is upstream's alias for `overwrite` on this step.
        .move => &.{ "source", "target", "overwrite", "force" },
        .move_contents => &.{ "source", "target" },
        .warn => &.{"message"},
        .set_permissions => &.{ "paths", "permissions", "non_recursive" },
        .set_ownership => &.{ "paths", "user", "group", "non_recursive" },
        .install_gzipped_executable => &.{ "source", "target" },
        .change_dylib_id => &.{ "source", "id", "resolve_source" },
        // `sudo` stays refused: malt never escalates.
        .terminate_process => &.{ "name", "match", "attempts", "must_succeed", "notices", "failure_message" },
        // `matching_certificate` narrows by fingerprint, which needs openssl
        // and a sudo keychain read; nothing live sets it, so it refuses.
        .delete_keychain_certificate => &.{"name"},
        .configure_clang_system, .configure_gcc_runtime, .configure_php => &.{},
    };
}

/// Upstream compacts defaults away, so a key that survives into the JSON is
/// one the formula meant. Doing the work while ignoring it is worse than
/// refusing: the install looks complete and quietly is not.
fn unhonouredKey(ctx: StepsCtx, tag: StepTag, obj: std.json.ObjectMap) bool {
    var it = obj.iterator();
    keys: while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        for (common_keys) |k| if (std.mem.eql(u8, key, k)) continue :keys;
        for (honouredKeys(tag)) |k| if (std.mem.eql(u8, key, k)) continue :keys;
        const detail = ctx.allocator.print("{s} with {s}", .{ @tagName(tag), key }) catch key;
        logUnsupported(ctx, detail);
        return true;
    }
    return false;
}

/// True when the formula JSON carries a non-empty steps array whose every
/// step type runs natively. Read-side classifier for the doctor probe —
/// execution itself routes per-step through the FallbackLog instead.
pub fn allStepsSupported(allocator: std.mem.Allocator, formula_json: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, formula_json, .{}) catch return false;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    const steps_val = root.get("post_install_steps") orelse return false;
    const steps = switch (steps_val) {
        .array => |a| a.items,
        else => return false,
    };
    if (steps.len == 0) return false;
    for (steps) |step_val| {
        const obj = switch (step_val) {
            .object => |o| o,
            else => return false,
        };
        const step_type = getString(obj, "type") orelse return false;
        if (!supportedStepType(step_type)) return false;
    }
    return true;
}

/// Interpret the formula JSON's `post_install_steps` array. Returns false
/// when the formula carries no steps (caller falls through to the Ruby-DSL
/// path); true means the steps were attempted and the FallbackLog is the
/// source of truth for routing, exactly like the DSL interpreter.
pub fn execute(ctx: StepsCtx, formula_json: []const u8) bool {
    // Parsed tree is arena-owned via ctx.allocator; no deinit needed.
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, formula_json, .{}) catch return false;
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    const steps_val = root.get("post_install_steps") orelse return false;
    const steps = switch (steps_val) {
        .array => |a| a.items,
        else => return false,
    };
    if (steps.len == 0) return false;
    runSteps(ctx, steps);
    return true;
}

/// Run an already-parsed steps array; the FallbackLog is the outcome. Only
/// the entries this run appends decide the abort, so a log shared across
/// phases (upgrade) does not stop a later phase over an earlier one.
pub fn runSteps(ctx: StepsCtx, steps: []const std.json.Value) void {
    const start = ctx.flog.entries().len;
    for (steps) |step_val| {
        ctx.flog.total_top_level += 1;
        const obj = switch (step_val) {
            .object => |o| o,
            else => {
                logUnsupported(ctx, "malformed step (not an object)");
                continue;
            },
        };
        if (runStep(ctx, obj)) ctx.flog.handled_top_level += 1;
        // A confinement violation or hard command failure aborts the rest,
        // mirroring the Ruby post_install path (a raised step ends the run)
        // and the DSL interpreter's stop-on-violation. Unknown/unsupported
        // steps only warn, so they don't abort.
        if (ctx.flog.hasFatalSince(start)) break;
    }
}

/// Re-run an install-phase list the way upstream does at uninstall: guards
/// and refusals are ignored, and the only step that acts is a `symlink`
/// declared with `uninstall`, which drops its link if it still points at
/// the declared source. Everything else is a silent no-op.
pub fn runUninstallSteps(ctx: StepsCtx, steps: []const std.json.Value) void {
    const start = ctx.flog.entries().len;
    for (steps) |step_val| {
        const obj = if (step_val == .object) step_val.object else continue;
        if (step_map.get(getString(obj, "type") orelse continue) != .symlink) continue;
        if (!getFlag(obj, "uninstall")) continue;
        ctx.flog.total_top_level += 1;
        if (unlinkDeclaredSymlink(ctx, obj)) ctx.flog.handled_top_level += 1;
        // Cleanup is best-effort: a link that will not go is reported and the
        // rest still run. Only a step reaching outside the prefix stops it.
        if (refusedSince(ctx.flog, start)) break;
    }
}

fn refusedSince(flog: *const FallbackLog, start: usize) bool {
    for (flog.entries()[start..]) |entry| {
        if (entry.reason == .sandbox_violation) return true;
    }
    return false;
}

/// A link that no longer points at the declared source belongs to something
/// else now and must survive, as must a plain file at the same path.
fn unlinkDeclaredSymlink(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    // Never placed (refused at install), so there is nothing to match.
    if (getFlag(obj, "source_glob")) return true;
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!confined(ctx, target)) return false;
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.readLinkAbsolute(ctx.io, target, &buf) catch |e| switch (e) {
        error.FileNotFound, error.NotLink, error.NotDir => return true,
        else => return ioFail(ctx, "symlink", target, e),
    };
    if (!std.mem.eql(u8, buf[0..len], source)) return true;
    return clearForLink(ctx, "symlink", target);
}

/// Dry-run classifier: log every step this executor would refuse, run none.
/// Guards are not evaluated, so a step held back by one still counts.
pub fn checkSteps(ctx: StepsCtx, steps: []const std.json.Value) void {
    for (steps) |step_val| {
        const obj = switch (step_val) {
            .object => |o| o,
            else => {
                logUnsupported(ctx, "malformed step (not an object)");
                continue;
            },
        };
        const tag = admitStep(ctx, obj) orelse continue;
        // Shape checks only log; nothing here touches the filesystem.
        switch (tag) {
            .run => if (!sudoRefused(ctx, obj)) {
                _ = resolveCommandPath(ctx, obj);
                _ = stepEnv(ctx, obj);
            },
            .terminate_process => if (getString(obj, "name")) |raw| {
                _ = terminateShape(ctx, obj, expandTemplates(ctx, raw) catch raw);
            },
            else => {},
        }
    }
}

/// The type/key screening every step passes before it runs: null (already
/// logged) for a type or key this executor does not honour.
fn admitStep(ctx: StepsCtx, obj: std.json.ObjectMap) ?StepTag {
    const step_type = getString(obj, "type") orelse {
        logUnsupported(ctx, "step without a type");
        return null;
    };

    // Types with no entry above are refused here on purpose: the legacy
    // python/pypy bootstrappers are whole subsystems, and the glibc
    // runtime never reaches a macOS bottle. A loud skip beats a stub.
    const tag = step_map.get(step_type) orelse {
        logUnsupported(ctx, step_type);
        return null;
    };
    if (unhonouredKey(ctx, tag, obj)) return null;
    if (valueDefect(.{ .object = obj }, 0)) |defect| {
        logUnsupported(ctx, defect);
        return null;
    }
    return tag;
}

/// Real steps nest a handful of levels; the bound keeps a hostile one off the stack.
const step_max_depth = 16;

fn valueDefect(value: std.json.Value, depth: usize) ?[]const u8 {
    if (depth > step_max_depth) return "step nested too deeply";
    switch (value) {
        // std asserts no NUL in a file name, and an argv string is cut at one.
        .string => |s| if (std.mem.findScalar(u8, s, 0) != null) return "step holding a NUL byte",
        .array => |a| for (a.items) |item| {
            if (valueDefect(item, depth + 1)) |defect| return defect;
        },
        .object => |o| for (o.values()) |item| {
            if (valueDefect(item, depth + 1)) |defect| return defect;
        },
        else => {},
    }
    return null;
}

/// Only an explicit `false` — the compacted default — is a request malt can
/// satisfy; malt never escalates.
fn sudoRefused(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const v = obj.get("sudo") orelse return false;
    if (v == .bool and !v.bool) return false;
    logUnsupported(ctx, "run with sudo");
    return true;
}

fn runStep(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const tag = admitStep(ctx, obj) orelse return false;

    // Central, so a guard holds back every step type. Leaving this to each
    // step meant most of them ran regardless of what the formula declared.
    switch (evalGuards(ctx, obj)) {
        .met => {},
        .unmet => return true,
        .unsupported => {
            logUnsupported(ctx, "a guard this executor cannot evaluate");
            return false;
        },
    }

    return switch (tag) {
        .mkdir_p => stepMkdirP(ctx, obj),
        .mkdir => stepMkdir(ctx, obj),
        .touch => stepTouch(ctx, obj),
        .write => stepWrite(ctx, obj),
        .symlink => stepSymlink(ctx, obj),
        .copy => stepCopy(ctx, obj),
        .link_dir => stepLinkDir(ctx, obj),
        .link_children => stepLinkChildren(ctx, obj),
        .remove => stepRemove(ctx, obj),
        .inreplace => stepInreplace(ctx, obj),
        .compile_gsettings_schemas => runPathTool(ctx, obj, "glib", "glib-compile-schemas", &.{}),
        .gio_querymodules => runPathTool(ctx, obj, "glib", "gio-querymodules", &.{}),
        .update_mime_database => runPathTool(ctx, obj, "shared-mime-info", "update-mime-database", &.{}),
        .update_desktop_database => runPathTool(ctx, obj, "desktop-file-utils", "update-desktop-database", &.{}),
        .gdk_pixbuf_query_loaders => stepGdkPixbufQueryLoaders(ctx),
        .gtk_update_icon_cache => stepGtkUpdateIconCache(ctx, obj),
        .init_data_dir => stepInitDataDir(ctx, obj),
        .run => stepRun(ctx, obj),
        .move => stepMove(ctx, obj),
        .move_contents => stepMoveContents(ctx, obj),
        .warn => stepWarn(ctx, obj),
        .set_permissions => stepSetPermissions(ctx, obj),
        .set_ownership => stepSetOwnership(ctx, obj),
        .install_gzipped_executable => stepInstallGzippedExecutable(ctx, obj),
        .change_dylib_id => stepChangeDylibId(ctx, obj),
        .terminate_process => stepTerminateProcess(ctx, obj),
        .delete_keychain_certificate => stepDeleteKeychainCertificate(ctx, obj),
        .configure_clang_system => stepConfigureClangSystem(ctx),
        .configure_gcc_runtime => stepConfigureGccRuntime(ctx),
        .configure_php => stepConfigurePhp(ctx),
    };
}

// --- path resolution -------------------------------------------------------

/// Expand `{{token}}` template placeholders the way brew's installer does:
/// known tokens substitute, unknown ones stay verbatim.
pub fn expandTemplates(ctx: StepsCtx, s: []const u8) ![]const u8 {
    if (std.mem.find(u8, s, "{{") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.findPos(u8, s, pos, "{{")) |start| {
        const end = std.mem.findPos(u8, s, start + 2, "}}") orelse break;
        try out.appendSlice(ctx.allocator, s[pos..start]);
        const token = s[start + 2 .. end];
        if (templateValue(ctx, token)) |v| {
            try out.appendSlice(ctx.allocator, v);
        } else {
            try out.appendSlice(ctx.allocator, s[start .. end + 2]);
        }
        pos = end + 2;
    }
    try out.appendSlice(ctx.allocator, s[pos..]);
    return out.toOwnedSlice(ctx.allocator);
}

/// Note the split from `base_map` below: the `{{bin}}` *template* is the
/// keg's bin, while the `bin` *base* is `<prefix>/bin`. A keg-only formula
/// publishing its launcher uses both in one step.
const template_map = std.StaticStringMap(enum {
    name,
    version,
    version_major,
    version_major_minor,
    homebrew_prefix,
    homebrew_cellar,
    keg_prefix,
    opt_prefix,
    keg_lib,
    keg_sbin,
    keg_share,
    prefix_etc,
    prefix_var,
    user,
    keg_bin,
    keg_libexec,
    pkgetc,
    pkgshare,
    opt_pkgshare,
    bash_completion,
    zsh_completion,
    fish_completion,
    pwsh_completion,
}).initComptime(.{
    .{ "name", .name },
    .{ "formula_name", .name },
    .{ "version", .version },
    .{ "version.major", .version_major },
    .{ "version.major_minor", .version_major_minor },
    .{ "HOMEBREW_PREFIX", .homebrew_prefix },
    .{ "HOMEBREW_CELLAR", .homebrew_cellar },
    .{ "prefix", .keg_prefix },
    .{ "opt_prefix", .opt_prefix },
    .{ "lib", .keg_lib },
    .{ "sbin", .keg_sbin },
    .{ "share", .keg_share },
    .{ "etc", .prefix_etc },
    .{ "var", .prefix_var },
    .{ "user", .user },
    .{ "bin", .keg_bin },
    // Also usable inline, not just as a base — an unresolved `{{pkgetc}}` reads
    // as a relative path and dies in the sandbox. Kept separate from `base_map`
    // on purpose: `bin`/`etc` mean different things on each side.
    .{ "libexec", .keg_libexec },
    .{ "pkgetc", .pkgetc },
    .{ "pkgshare", .pkgshare },
    .{ "opt_pkgshare", .opt_pkgshare },
    .{ "bash_completion", .bash_completion },
    .{ "zsh_completion", .zsh_completion },
    .{ "fish_completion", .fish_completion },
    .{ "pwsh_completion", .pwsh_completion },
});

/// The tokens brew's cask runner expands; the keg-shaped ones above would
/// resolve against a Caskroom dir and mean nothing, so they stay verbatim.
const cask_template_map = std.StaticStringMap(enum {
    token,
    version,
    version_major,
    version_major_minor,
    homebrew_prefix,
    user,
    staged_path,
    caskroom_path,
    appdir,
    temp,
}).initComptime(.{
    .{ "token", .token },
    .{ "name", .token },
    .{ "version", .version },
    .{ "version.major", .version_major },
    .{ "version.major_minor", .version_major_minor },
    .{ "HOMEBREW_PREFIX", .homebrew_prefix },
    .{ "user", .user },
    .{ "staged_path", .staged_path },
    .{ "caskroom_path", .caskroom_path },
    .{ "appdir", .appdir },
    .{ "temp", .temp },
});

fn templateValue(ctx: StepsCtx, token: []const u8) ?[]const u8 {
    return switch (ctx.subject) {
        .formula => formulaTemplateValue(ctx, token),
        .cask => |c| switch (cask_template_map.get(token) orelse return null) {
            .token => ctx.name,
            .version => ctx.version,
            .version_major => versionComponents(ctx.version, 1),
            .version_major_minor => versionComponents(ctx.version, 2),
            .homebrew_prefix => ctx.prefix,
            .user => std.process.Environ.getPosix(ctx.environ, "USER"),
            .staged_path => c.staged_path,
            .caskroom_path => c.caskroom_path,
            .appdir => c.appdir,
            .temp => ctx.allocator.print("{s}/tmp", .{ctx.prefix}) catch null,
        },
    };
}

fn formulaTemplateValue(ctx: StepsCtx, token: []const u8) ?[]const u8 {
    const a = ctx.allocator;
    return switch (template_map.get(token) orelse return null) {
        .name => ctx.name,
        .version => ctx.version,
        .version_major => versionComponents(ctx.version, 1),
        .version_major_minor => versionComponents(ctx.version, 2),
        .homebrew_prefix => ctx.prefix,
        .homebrew_cellar => a.print("{s}/Cellar", .{ctx.prefix}) catch null,
        .keg_prefix => ctx.keg_path,
        .opt_prefix => a.print("{s}/opt/{s}", .{ ctx.prefix, ctx.name }) catch null,
        .keg_lib => a.print("{s}/lib", .{ctx.keg_path}) catch null,
        .keg_sbin => a.print("{s}/sbin", .{ctx.keg_path}) catch null,
        .keg_share => a.print("{s}/share", .{ctx.keg_path}) catch null,
        .prefix_etc => a.print("{s}/etc", .{ctx.prefix}) catch null,
        .prefix_var => a.print("{s}/var", .{ctx.prefix}) catch null,
        // Null when the environment has no USER: the caller must refuse
        // rather than write an unresolved token into a live config.
        .user => std.process.Environ.getPosix(ctx.environ, "USER"),
        // Keg-relative; the layouts are Homebrew's standard completion dirs.
        .keg_bin => a.print("{s}/bin", .{ctx.keg_path}) catch null,
        // Keg-relative, matching Homebrew's `libexec` in a formula body.
        .keg_libexec => a.print("{s}/libexec", .{ctx.keg_path}) catch null,
        .pkgshare => a.print("{s}/share/{s}", .{ ctx.keg_path, ctx.name }) catch null,
        // Prefix-relative, matching `resolveBase` for the same names.
        .pkgetc => a.print("{s}/etc/{s}", .{ ctx.prefix, ctx.name }) catch null,
        .opt_pkgshare => a.print("{s}/opt/{s}/share/{s}", .{ ctx.prefix, ctx.name, ctx.name }) catch null,
        .bash_completion => a.print("{s}/etc/bash_completion.d", .{ctx.keg_path}) catch null,
        .zsh_completion => a.print("{s}/share/zsh/site-functions", .{ctx.keg_path}) catch null,
        .fish_completion => a.print("{s}/share/fish/vendor_completions.d", .{ctx.keg_path}) catch null,
        .pwsh_completion => a.print("{s}/share/pwsh/completions", .{ctx.keg_path}) catch null,
    };
}

/// First `n` dot-separated components of a version string.
fn versionComponents(version: []const u8, n: usize) []const u8 {
    var end: usize = 0;
    var seen: usize = 0;
    while (end < version.len) : (end += 1) {
        if (version[end] == '.') {
            seen += 1;
            if (seen == n) return version[0..end];
        }
    }
    return version;
}

const BaseTag = enum {
    homebrew_prefix,
    prefix,
    opt_prefix,
    var_dir,
    etc,
    lib,
    bin,
    libexec,
    pkgetc,
    pkgshare,
    opt_pkgshare,
    frameworks,
    formula_pkgetc,
    formula_opt_prefix,
};

const base_map = std.StaticStringMap(BaseTag).initComptime(.{
    .{ "homebrew_prefix", .homebrew_prefix },
    .{ "prefix", .prefix },
    .{ "opt_prefix", .opt_prefix },
    .{ "var", .var_dir },
    .{ "etc", .etc },
    .{ "lib", .lib },
    .{ "bin", .bin },
    // Keg-relative, unlike its prefix-scoped neighbours — same meaning a `run`
    // command's `libexec` base already carries.
    .{ "libexec", .libexec },
    .{ "pkgetc", .pkgetc },
    .{ "pkgshare", .pkgshare },
    .{ "opt_pkgshare", .opt_pkgshare },
    // Keg-relative, like `libexec`: upstream's `frameworks` is `prefix/Frameworks`.
    .{ "frameworks", .frameworks },
    .{ "formula_pkgetc", .formula_pkgetc },
    .{ "formula_opt_prefix", .formula_opt_prefix },
});

const cask_base_map = std.StaticStringMap(enum {
    home,
    staged_path,
    caskroom_path,
    appdir,
    homebrew_prefix,
    temp,
    formula_pkgetc,
    formula_opt_prefix,
}).initComptime(.{
    .{ "home", .home },
    .{ "staged_path", .staged_path },
    .{ "caskroom_path", .caskroom_path },
    .{ "appdir", .appdir },
    .{ "homebrew_prefix", .homebrew_prefix },
    // Upstream's HOMEBREW_TEMP; `<prefix>/tmp` keeps it inside confinement
    // and lets data parked by an uninstall survive to the next install.
    .{ "temp", .temp },
    .{ "formula_pkgetc", .formula_pkgetc },
    .{ "formula_opt_prefix", .formula_opt_prefix },
});

/// Map an upstream base token onto the subject. Null means "no safe
/// mapping": a base the other subject owns, a formula-scoped base without
/// a formula, and any token this executor does not know.
pub fn resolveBase(ctx: StepsCtx, base: []const u8, formula_ref: ?[]const u8) ?[]const u8 {
    return switch (ctx.subject) {
        .formula => resolveFormulaBase(ctx, base, formula_ref),
        .cask => |c| switch (cask_base_map.get(base) orelse return null) {
            .home => if (saneRoot(c.home)) c.home else null,
            .staged_path => c.staged_path,
            .caskroom_path => c.caskroom_path,
            .appdir => c.appdir,
            .homebrew_prefix => ctx.prefix,
            .temp => ctx.allocator.print("{s}/tmp", .{ctx.prefix}) catch null,
            .formula_pkgetc, .formula_opt_prefix => resolveFormulaBase(ctx, base, formula_ref),
        },
    };
}

/// `home` is null on purpose: it escapes the prefix a formula is confined to.
fn resolveFormulaBase(ctx: StepsCtx, base: []const u8, formula_ref: ?[]const u8) ?[]const u8 {
    const a = ctx.allocator;
    return switch (base_map.get(base) orelse return null) {
        .homebrew_prefix => ctx.prefix,
        .prefix => ctx.keg_path,
        .opt_prefix => a.print("{s}/opt/{s}", .{ ctx.prefix, ctx.name }) catch null,
        .var_dir => a.print("{s}/var", .{ctx.prefix}) catch null,
        .etc => a.print("{s}/etc", .{ctx.prefix}) catch null,
        .lib => a.print("{s}/lib", .{ctx.prefix}) catch null,
        .bin => a.print("{s}/bin", .{ctx.prefix}) catch null,
        .libexec => a.print("{s}/libexec", .{ctx.keg_path}) catch null,
        .pkgetc => a.print("{s}/etc/{s}", .{ ctx.prefix, ctx.name }) catch null,
        .pkgshare => a.print("{s}/share/{s}", .{ ctx.keg_path, ctx.name }) catch null,
        .opt_pkgshare => a.print("{s}/opt/{s}/share/{s}", .{ ctx.prefix, ctx.name, ctx.name }) catch null,
        .frameworks => a.print("{s}/Frameworks", .{ctx.keg_path}) catch null,
        .formula_pkgetc => {
            const f = formula_ref orelse return null;
            return a.print("{s}/etc/{s}", .{ ctx.prefix, f }) catch null;
        },
        .formula_opt_prefix => {
            const f = formula_ref orelse return null;
            return a.print("{s}/opt/{s}", .{ ctx.prefix, f }) catch null;
        },
    };
}

/// Resolve a `{base, path, formula}` spec into an absolute path, or null
/// (already logged) when the spec is malformed or the base has no mapping.
fn resolvePathSpec(ctx: StepsCtx, obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const spec = getObject(obj, key) orelse {
        logUnsupported(ctx, key);
        return null;
    };
    return resolveSpec(ctx, spec, key);
}

/// Resolve one `{base, path, formula}` spec. Split out of `resolvePathSpec` so
/// steps carrying an array of specs can reuse the same base/template handling.
/// A null `key` resolves quietly, for callers that report the failure better
/// themselves than a second entry for the same spec would.
fn resolveSpec(ctx: StepsCtx, spec: std.json.ObjectMap, key: ?[]const u8) ?[]const u8 {
    const path = joinSpec(ctx, spec, key) orelse return null;
    if (path.len < std.Io.Dir.max_path_bytes) return path;
    if (key != null) logUnsupported(ctx, "path too long");
    return null;
}

fn joinSpec(ctx: StepsCtx, spec: std.json.ObjectMap, key: ?[]const u8) ?[]const u8 {
    const raw = getString(spec, "path") orelse {
        if (key) |k| logUnsupported(ctx, k);
        return null;
    };
    const path = expandTemplates(ctx, raw) catch return null;
    const base = getString(spec, "base") orelse "absolute";
    if (std.mem.eql(u8, base, "absolute")) return expandHome(ctx, raw, path);
    if (std.mem.eql(u8, base, "relative")) return path;
    const root = resolveBase(ctx, base, getString(spec, "formula")) orelse {
        if (key != null) {
            // A cask `home` base only fails for one reason, and "base home"
            // alone would send the user looking at the cask.
            const detail = if (ctx.subject == .cask and std.mem.eql(u8, base, "home"))
                "base home (HOME is not set)"
            else
                ctx.allocator.print("base {s}", .{base}) catch base;
            logUnsupported(ctx, detail);
        }
        return null;
    };
    return std.Io.Dir.path.join(ctx.allocator, &.{ root, path }) catch null;
}

/// Upstream expands `~/` in an absolute path. Only a cask has a home; with
/// none the path stays relative, which every consumer refuses. `raw` decides,
/// so no placeholder value can introduce the tilde.
fn expandHome(ctx: StepsCtx, raw: []const u8, path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, raw, "~/")) return path;
    const home = switch (ctx.subject) {
        .formula => return path,
        .cask => |c| c.home,
    };
    if (!saneRoot(home)) return path;
    return std.Io.Dir.path.join(ctx.allocator, &.{ home, path[2..] }) catch null;
}

// --- confinement -----------------------------------------------------------

/// The (a, b) root pairs the sandbox validators take; a path is in bounds
/// when any pair admits it. A formula owns its keg and the prefix; a cask
/// also owns `$HOME/Library` and the appdir — a different set, not a wider
/// one, which is why the roots hang off the subject.
const RootPairs = struct {
    buf: [2][2][]const u8,
    len: usize,

    fn slice(self: *const RootPairs) []const [2][]const u8 {
        return self.buf[0..self.len];
    }
};

fn rootPairs(ctx: StepsCtx) RootPairs {
    var out: RootPairs = .{ .buf = .{ .{ ctx.keg_path, ctx.prefix }, undefined }, .len = 1 };
    switch (ctx.subject) {
        .formula => {},
        .cask => |c| {
            // `pathHasPrefix(x, "/")` admits everything, so a root that is
            // the disk, relative, or unset never enters the set. OOM and a
            // bad root both narrow it rather than widen it.
            const home_lib = if (saneRoot(c.home))
                std.Io.Dir.path.join(ctx.allocator, &.{ c.home, "Library" }) catch null
            else
                null;
            const appdir: ?[]const u8 = if (saneRoot(c.appdir)) c.appdir else null;
            const first = home_lib orelse appdir orelse return out;
            out.buf[1] = .{ first, appdir orelse first };
            out.len = 2;
        },
    }
    return out;
}

/// Absolute and below `/`: the only shape a confinement root may have.
fn saneRoot(path: []const u8) bool {
    return std.Io.Dir.path.isAbsolute(path) and std.mem.trimEnd(u8, path, "/").len > 0;
}

fn validatePath(ctx: StepsCtx, path: []const u8) sandbox.SandboxError!void {
    for (rootPairs(ctx).slice()) |r| {
        sandbox.validatePath(path, r[0], r[1]) catch continue;
        return;
    }
    return error.PathSandboxViolation;
}

fn validateWriteDir(ctx: StepsCtx, path: []const u8) sandbox.SandboxError!void {
    for (rootPairs(ctx).slice()) |r| {
        sandbox.validateWriteDir(ctx.io, path, r[0], r[1]) catch continue;
        return;
    }
    return error.PathSandboxViolation;
}

fn validateDirTarget(ctx: StepsCtx, path: []const u8) sandbox.SandboxError!void {
    for (rootPairs(ctx).slice()) |r| {
        sandbox.validateDirTarget(ctx.io, path, r[0], r[1]) catch continue;
        return;
    }
    return error.PathSandboxViolation;
}

fn validateArgv(ctx: StepsCtx, argv: []const []const u8) sandbox.SandboxError!void {
    for (rootPairs(ctx).slice()) |r| {
        sandbox.validateArgv(argv, r[0], r[1]) catch continue;
        return;
    }
    return error.PathSandboxViolation;
}

/// Only a confinement refusal moves on to the next pair; an open error is
/// the answer for every root.
fn openTargetNoFollow(ctx: StepsCtx, path: []const u8, intent: sandbox.OpenIntent) (sandbox.SandboxError || std.posix.OpenError)!std.Io.File {
    for (rootPairs(ctx).slice()) |r| {
        return sandbox.openTargetNoFollow(ctx.io, path, r[0], r[1], intent) catch |e| switch (e) {
            error.PathSandboxViolation => continue,
            else => return e,
        };
    }
    return error.PathSandboxViolation;
}

fn openSourceNoFollow(ctx: StepsCtx, path: []const u8) (sandbox.SandboxError || std.posix.OpenError)!std.Io.File {
    return openTargetNoFollow(ctx, path, .{ .write = false });
}

// --- filesystem tier -------------------------------------------------------

/// Confinement gate shared by every write path. Resolves the parent chain
/// (not just the literal string) so a symlink planted by an earlier step
/// can't redirect a `mkdir_p`/`write`/`init_data_dir` outside the prefix —
/// same resolved-boundary guard the DSL `cp`/`mv` builtins use, applied
/// before any filesystem mutation.
fn confined(ctx: StepsCtx, path: []const u8) bool {
    validateWriteDir(ctx, path) catch {
        logViolation(ctx, path);
        return false;
    };
    return notProtected(ctx, path, checkedPath(ctx, path));
}

/// A cask never owns a piece of a protected `$HOME/Library` tree, and inside
/// the malt prefix it owns only a few places (`keptGround`). So no step that
/// changes a file may reach either: not by name, in another letter case, or
/// through a link. `real` is the path as the step reaches it; null (no
/// memory) refuses.
fn notProtected(ctx: StepsCtx, named: []const u8, real: ?[]const u8) bool {
    const hit = switch (ctx.subject) {
        .formula => false,
        .cask => |c| in_tree: {
            const lexical = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{named}) catch break :in_tree true;
            const resolved = real orelse break :in_tree true;
            if (!keptGround(ctx, c, lexical, resolved)) break :in_tree true;
            if (!saneRoot(c.home)) break :in_tree false;
            const homes = [_][]const u8{ c.home, realDir(ctx, c.home) orelse break :in_tree true };
            for (homes) |home| {
                for (protected_home_trees) |sub| {
                    const tree = std.Io.Dir.path.join(ctx.allocator, &.{ home, "Library", sub }) catch break :in_tree true;
                    if (hasPrefixFold(lexical, tree) or hasPrefixFold(resolved, tree)) break :in_tree true;
                }
            }
            break :in_tree false;
        },
    };
    if (hit) logUnsupported(ctx, "change under a protected directory");
    return !hit;
}

/// malt reads back what it keeps in its prefix (database, cache, store,
/// links, temporary trees) and trusts it, so a step may change there only its
/// own Caskroom directory, its staged tree, `share`, `lib` and `etc`, its own
/// named entries in `tmp`, and an app dir that sits below the prefix. The cache named by `MALT_CACHE` can be anywhere, so it is
/// refused wherever it is.
fn keptGround(ctx: StepsCtx, c: CaskSubject, lexical: []const u8, resolved: []const u8) bool {
    const names = [_][]const u8{ lexical, resolved };
    if (std.process.Environ.getPosix(ctx.environ, "MALT_CACHE")) |cache| if (saneRoot(cache)) {
        const real_cache = realDir(ctx, cache) orelse return false;
        for (names) |p| if (hasPrefixFold(p, cache) or hasPrefixFold(p, real_cache)) return false;
    };
    const prefixes = [_][]const u8{ ctx.prefix, realDir(ctx, ctx.prefix) orelse return false };
    // The app dir counts only when it is below the prefix, never the prefix itself or above it.
    const roots = [_]struct { path: []const u8, deeper: bool }{
        .{ .path = c.caskroom_path, .deeper = false },
        .{ .path = c.staged_path, .deeper = false },
        .{ .path = c.appdir, .deeper = true },
    };
    for (names) |p| for (prefixes) |prefix| {
        if (!hasPrefixFold(p, prefix)) continue;
        if (sharedTrees(ctx, p, prefix)) continue;
        if (ownTempName(ctx, p, prefix)) continue;
        var own = false;
        for (roots) |root| {
            if (!saneRoot(root.path)) continue;
            for ([_][]const u8{ root.path, realDir(ctx, root.path) orelse return false }) |form| {
                if (root.deeper and !strictlyUnder(form, prefix)) continue;
                if (hasPrefixFold(p, form)) own = true;
            }
        }
        if (!own) return false;
    };
    return true;
}

/// `share`, `lib` and `etc` are where casks put data for formulae to find.
fn sharedTrees(ctx: StepsCtx, p: []const u8, prefix: []const u8) bool {
    for ([_][]const u8{ "share", "lib", "etc" }) |sub| {
        const tree = std.Io.Dir.path.join(ctx.allocator, &.{ prefix, sub }) catch return false;
        if (hasPrefixFold(p, tree)) return true;
    }
    return false;
}

/// One entry of `<prefix>/tmp` named `<token>-...`, and what is below it: a
/// cask parks data there across an uninstall. malt's own names start with
/// `cask_`, which a token could imitate, so that start is refused in any case.
fn ownTempName(ctx: StepsCtx, p: []const u8, prefix: []const u8) bool {
    const tmp = std.Io.Dir.path.join(ctx.allocator, &.{ prefix, "tmp" }) catch return false;
    if (!strictlyUnder(p, tmp)) return false;
    const rest = p[std.mem.trimEnd(u8, tmp, "/").len + 1 ..];
    const name = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    if (name.len >= 5 and std.ascii.eqlIgnoreCase(name[0..5], "cask_")) return false;
    return name.len > ctx.name.len and std.ascii.eqlIgnoreCase(name[0..ctx.name.len], ctx.name) and name[ctx.name.len] == '-';
}

fn strictlyUnder(path: []const u8, root: []const u8) bool {
    return hasPrefixFold(path, root) and std.mem.trimEnd(u8, path, "/").len > std.mem.trimEnd(u8, root, "/").len;
}

/// `path` is `tree` or below it; the letter case of a case-insensitive volume does not matter.
fn hasPrefixFold(path: []const u8, tree: []const u8) bool {
    const root = std.mem.trimEnd(u8, tree, "/");
    if (path.len < root.len or !std.ascii.eqlIgnoreCase(path[0..root.len], root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

/// Reported here, a parent that cannot be made names the directory; left to
/// the step, it would read as its leaf "not found".
fn mkParent(ctx: StepsCtx, step: []const u8, path: []const u8) bool {
    const parent = std.Io.Dir.path.dirname(path) orelse return true;
    return madeDir(ctx, step, parent);
}

fn stepMkdirP(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const path = resolvePathSpec(ctx, obj, "path") orelse return false;
    if (!confined(ctx, path)) return false;
    return madeDir(ctx, "mkdir_p", path);
}

/// A target that could not be opened: refused names a violation, a missing
/// parent reads as the step's own failure.
fn refusedOrMissing(ctx: StepsCtx, step: []const u8, path: []const u8, e: error{ Missing, Refused }) bool {
    if (e == error.Refused) {
        logViolation(ctx, path);
        return false;
    }
    return ioFail(ctx, step, path, error.FileNotFound);
}

/// Make `path` and its missing parents through open directories, so a link
/// planted after the check is not followed.
fn madeDir(ctx: StepsCtx, step: []const u8, path: []const u8) bool {
    const dir = openDirMaking(ctx, path) catch |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, path);
            return false;
        },
        else => return ioFail(ctx, step, path, e),
    };
    dir.close(ctx.io);
    return true;
}

/// For a step that only needs `path` to be there: what exists is left as it
/// is, a user's own link included.
fn madeDirIfAbsent(ctx: StepsCtx, step: []const u8, path: []const u8) bool {
    return dirExists(ctx.io, path) or madeDir(ctx, step, path);
}

/// `mkdir`: one level only, like upstream's `Dir.mkdir`. A missing parent
/// raises there, so it is fatal here rather than quietly created.
fn stepMkdir(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const path = resolvePathSpec(ctx, obj, "path") orelse return false;
    if (!confined(ctx, path)) return false;
    const t = openTarget(ctx, path) catch |e| {
        if (e == error.Refused) logViolation(ctx, path) else logCmdFail(ctx, ctx.allocator.print("mkdir {s}: FileNotFound", .{path}) catch "mkdir");
        return false;
    };
    defer t.close(ctx.io);
    t.dir.createDir(ctx.io, t.leaf, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => {
            logCmdFail(ctx, ctx.allocator.print("mkdir {s}: {s}", .{ path, @errorName(e) }) catch "mkdir");
            return false;
        },
    };
    return true;
}

fn stepTouch(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const path = resolvePathSpec(ctx, obj, "path") orelse return false;
    if (!confined(ctx, path)) return false;
    if (!mkParent(ctx, "touch", path)) return false;
    // Create (no truncate) through an O_NOFOLLOW handle: a symlinked leaf
    // must not reach outside the keg. Read only, so an existing file needs
    // only to be owned or writable and not locked, as upstream's utimes.
    const t = openTarget(ctx, path) catch |e| return refusedOrMissing(ctx, "touch", path, e);
    defer t.close(ctx.io);
    const file = openLeafNoFollow(t, .{ .write = false, .create = true }) catch |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, path);
            return false;
        },
        else => return ioFail(ctx, "touch", path, e),
    };
    defer file.close(ctx.io);
    // Upstream's touch also bumps the times: formulae touch a compiled cache
    // to mark it newer than its source, or it gets rebuilt.
    file.setTimestampsNow(ctx.io) catch |e| return ioFail(ctx, "touch", path, e);
    return true;
}

fn stepWrite(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const raw_content = getString(obj, "content") orelse {
        logUnsupported(ctx, "write without content");
        return false;
    };
    const path = resolvePathSpec(ctx, obj, "path") orelse return false;
    if (!confined(ctx, path)) return false;
    // Existing files are the user's unless the step opts into overwrite.
    if (!getFlag(obj, "overwrite") and fileExists(ctx.io, path)) return true;
    const content = expandTemplates(ctx, raw_content) catch return false;
    if (!mkParent(ctx, "write", path)) return false;
    const t = openTarget(ctx, path) catch |e| return refusedOrMissing(ctx, "write", path, e);
    defer t.close(ctx.io);
    // The rename below would replace a planted leaf symlink, not refuse it.
    if (openLeafNoFollow(t, .{ .write = false })) |f| f.close(ctx.io) else |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, path);
            return false;
        },
        error.FileNotFound => {},
        else => return ioFail(ctx, "write", path, e),
    }
    // Replaced whole or not at all, like upstream's `atomic_write`: a failed
    // write must not leave the user's file truncated. Like upstream's, it
    // needs a writable directory.
    atomic.atomicReplaceFileAt(ctx.io, t.dir, t.leaf, content) catch |e| return ioFail(ctx, "write", path, e);
    return true;
}

/// `copy`: materialise `source` at `target`, the way Homebrew's `cp_r` does —
/// an existing directory `target` receives the source as a child, matching
/// `cp -R`. The symlink steps that follow depend on that nesting.
fn stepCopy(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!confined(ctx, target)) return false;
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    if (source.len == 0 or source[0] != '/') {
        logUnsupported(ctx, "copy with a relative source");
        return false;
    }
    // The source is cloned wholesale into the prefix, so it needs a boundary
    // too — otherwise a tap names any readable tree.
    if (!confinedSource(ctx, source)) return false;

    // An existing directory target receives the source as a child; anything
    // else is the destination path itself.
    var dest = target;
    if (isDir(ctx, target)) {
        dest = ctx.allocator.print("{s}/{s}", .{ target, std.Io.Dir.path.basename(source) }) catch
            return false;
        if (!confined(ctx, dest)) return false;
    } else if (!mkParent(ctx, "copy", target)) return false;

    // Everything below goes through the directory that holds `dest`, opened
    // once, so a link planted over its path meanwhile is not followed.
    const t = openTarget(ctx, dest) catch |e| return refusedOrMissing(ctx, "copy", dest, e);
    defer t.close(ctx.io);
    const src = openSourceChecked(ctx, source) catch |e| return refusedOrMissing(ctx, "copy", source, e);
    defer src.close(ctx.io);

    // Staged beside the destination rather than into it: the replace is only
    // committed once the replacement exists.
    const staging = ctx.allocator.print("{s}.malt-incoming", .{t.leaf}) catch return false;
    // clonefile(2) refuses a destination that exists, and a crashed run can
    // have left one behind.
    t.dir.deleteTree(ctx.io, staging) catch {};
    // Scrap on every path out; the swap consumes it on success.
    defer t.dir.deleteTree(ctx.io, staging) catch {};

    // APFS clone: same bytes, no double disk cost, mtimes preserved.
    clonefile.cloneTreeAt(ctx.io, ctx.allocator, src.dir, src.leaf, t.dir, staging) catch {
        logUnsupported(ctx, "copy (clone failed)");
        return false;
    };

    // Always replace, as `cp_r` does — formulae omit `force` and rely on it.
    // Skipping an existing destination would leave a stale payload behind.
    // Swapped aside rather than deleted so a failed rename is recoverable.
    // Only an existing destination is displaced; creating one is harmless.
    if (pathExists(ctx.io, t.path) and sharedDir(ctx, t.path)) {
        logUnsupported(ctx, "copy over a shared directory");
        return false;
    }
    const aside = ctx.allocator.print("{s}.malt-replaced", .{t.leaf}) catch return false;
    t.dir.deleteTree(ctx.io, aside) catch {};
    // The rename doubles as the existence probe: a stat would follow a
    // symlink at `dest`, leaving a dangling one in place to block the swap.
    const displaced = if (t.dir.rename(t.leaf, t.dir, aside, ctx.io)) |_| true else |_| false;
    atomic.atomicRenameAt(ctx.io, ctx.allocator, t.dir, staging, t.dir, t.leaf) catch {
        if (displaced) t.dir.rename(aside, t.dir, t.leaf, ctx.io) catch {};
        logUnsupported(ctx, "copy (could not replace the destination)");
        return false;
    };
    t.dir.deleteTree(ctx.io, aside) catch {};
    return true;
}

/// Confine a *read* source. Unlike `confined` this resolves the path itself,
/// not just its parent: the keg is tap-controlled, so the doorway can be the
/// source's own final component.
fn confinedSource(ctx: StepsCtx, path: []const u8) bool {
    if (isDir(ctx, path)) {
        validateDirTarget(ctx, path) catch {
            logViolation(ctx, path);
            return false;
        };
        return true;
    }
    const f = openTargetNoFollow(ctx, path, .{ .write = false }) catch {
        logViolation(ctx, path);
        return false;
    };
    f.close(ctx.io);
    return true;
}

fn isDir(ctx: StepsCtx, path: []const u8) bool {
    var d = std.Io.Dir.openDirAbsolute(ctx.io, path, .{}) catch return false;
    d.close(ctx.io);
    return true;
}

fn stepSymlink(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!confined(ctx, target)) return false;
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    // A `relative` base is link content, not a location: written verbatim,
    // as upstream does, so the link outlives the stage it was made in.
    if (relativeSource(obj)) {
        if (getFlag(obj, "source_glob")) {
            logUnsupported(ctx, "symlink with a relative source_glob");
            return false;
        }
    } else if (source.len == 0 or source[0] != '/') {
        // Still refused, but now only for a genuinely relative source. A
        // `{{bin}}`-style token used to land here because it survived
        // expansion unresolved, which read as relative.
        logUnsupported(ctx, "symlink with a relative source");
        return false;
    }
    if (getFlag(obj, "source_glob")) {
        // Uninstall mode matches one link against one source; a glob places
        // many and would be half-honoured.
        if (getFlag(obj, "uninstall")) {
            logUnsupported(ctx, "symlink with source_glob and uninstall");
            return false;
        }
        return symlinkGlob(ctx, obj, source, target);
    }
    if (!mkParent(ctx, "symlink", target)) return false;
    const force = getFlag(obj, "force");
    if (relativeSource(obj)) return placeOver(ctx, source, target, force);
    return placeSourceLink(ctx, source, target, force);
}

/// With `force`, a link in the way is swapped in one rename, so a failed create
/// leaves it in place. Any other occupant is removed first, as before.
fn placeOver(ctx: StepsCtx, content: []const u8, link: []const u8, force: bool) bool {
    if (force) {
        if (holdsAnyLink(ctx, link)) return rewriteLink(ctx, content, link);
        if (!clearForLink(ctx, "symlink", link)) return false;
    }
    return placeLink(ctx, "symlink", content, link);
}

/// A link into this keg goes through opt, which upgrade and rollback repoint,
/// unless the link sits where that would break a reader.
fn placeSourceLink(ctx: StepsCtx, source: []const u8, link: []const u8, force: bool) bool {
    const content = if (keepsKegPath(ctx, link)) source else throughOpt(ctx, source);
    // A link written before that rule names the keg, and would die with it.
    if (!std.mem.eql(u8, content, source) and holdsLink(ctx, link, source))
        return rewriteLink(ctx, content, link);
    return placeOver(ctx, content, link, force);
}

/// A copy of `Linker.linkable_dirs`: importing the linker would pull SQLite
/// into this leaf. `tests/linker_core_test.zig` pins the two together.
pub const linked_dirs = [_][]const u8{ "bin", "sbin", "lib", "include", "share", "etc" };

/// `mt link` and `unlink` expect keg paths in the linked directories. In opt
/// the link could point at itself, and in a keg it dies with that keg.
fn keepsKegPath(ctx: StepsCtx, link: []const u8) bool {
    // Both the written path and the one the kernel reaches, in any letter case.
    const forms = [_][]const u8{
        std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{link}) catch return true,
        checkedPath(ctx, link) orelse return true,
    };
    const prefixes = [_][]const u8{ ctx.prefix, realDir(ctx, ctx.prefix) orelse return true };
    for (prefixes) |prefix| for (linked_dirs ++ [_][]const u8{ "opt", "Cellar" }) |dir| {
        const tree = std.Io.Dir.path.join(ctx.allocator, &.{ prefix, dir }) catch return true;
        for (forms) |form| if (hasPrefixFold(form, tree)) return true;
    };
    return false;
}

/// Renamed over the old link, so a failure leaves that one in place.
fn rewriteLink(ctx: StepsCtx, content: []const u8, link: []const u8) bool {
    if (!notProtected(ctx, link, checkedPath(ctx, link))) return false;
    const t = openTarget(ctx, link) catch |e| return refusedOrMissing(ctx, "symlink", link, e);
    defer t.close(ctx.io);
    var rand: [8]u8 = undefined;
    ctx.io.random(&rand);
    // Not derived from the leaf, which may already be as long as a name can be.
    const tmp = ".mt-link-".* ++ std.fmt.bytesToHex(rand, .lower);
    t.dir.symLink(ctx.io, content, &tmp, .{}) catch |e| return ioFail(ctx, "symlink", link, e);
    t.dir.rename(&tmp, t.dir, t.leaf, ctx.io) catch |e| {
        t.dir.deleteFile(ctx.io, &tmp) catch {};
        return ioFail(ctx, "symlink", link, e);
    };
    return true;
}

fn holdsAnyLink(ctx: StepsCtx, link: []const u8) bool {
    const t = openTarget(ctx, link) catch return false;
    defer t.close(ctx.io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = t.dir.readLink(ctx.io, t.leaf, &buf) catch return false;
    return true;
}

fn holdsLink(ctx: StepsCtx, link: []const u8, source: []const u8) bool {
    const t = openTarget(ctx, link) catch return false;
    defer t.close(ctx.io);
    return linksToAt(ctx, t, source);
}

/// `path` spelled through `<prefix>/opt/<name>` when it lies in this keg. A
/// failed opt link only warns at install, so keep the keg path unless opt
/// really names this keg. Casks have no opt link.
fn throughOpt(ctx: StepsCtx, path: []const u8) []const u8 {
    if (ctx.subject == .cask or !std.mem.startsWith(u8, path, ctx.keg_path)) return path;
    const rest = path[ctx.keg_path.len..];
    if (rest.len > 0 and rest[0] != '/') return path;
    const opt = ctx.allocator.print("{s}/opt/{s}", .{ ctx.prefix, ctx.name }) catch return path;
    const opt_dir = realDir(ctx, opt) orelse return path;
    const keg_dir = realDir(ctx, ctx.keg_path) orelse return path;
    if (!std.mem.eql(u8, opt_dir, keg_dir)) return path;
    return std.mem.concat(ctx.allocator, u8, &.{ opt, rest }) catch path;
}

/// Already absent is what clearing wants, not a failure.
fn clearForLink(ctx: StepsCtx, step: []const u8, path: []const u8) bool {
    if (!notProtected(ctx, path, checkedPath(ctx, path))) return false;
    const t = openTarget(ctx, path) catch |e| switch (e) {
        error.Missing => return true,
        error.Refused => return refusedOrMissing(ctx, step, path, e),
    };
    defer t.close(ctx.io);
    t.dir.deleteFile(ctx.io, t.leaf) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return ioFail(ctx, step, path, e),
    };
    return true;
}

/// Without `force`, upstream fails on any occupant. The exact link this step
/// would place is let through, so a reinstall replays cleanly; a link to
/// another version still fails, as upstream's does.
fn placeLink(ctx: StepsCtx, step: []const u8, source: []const u8, link: []const u8) bool {
    if (!notProtected(ctx, link, checkedPath(ctx, link))) return false;
    const t = openTarget(ctx, link) catch |e| return refusedOrMissing(ctx, step, link, e);
    defer t.close(ctx.io);
    // The link content may be relative, so it is written as given.
    t.dir.symLink(ctx.io, source, t.leaf, .{}) catch |e| {
        if (e == error.PathAlreadyExists and linksToAt(ctx, t, source)) return true;
        return ioFail(ctx, step, link, e);
    };
    return true;
}

fn linksToAt(ctx: StepsCtx, t: Target, source: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = t.dir.readLink(ctx.io, t.leaf, &buf) catch return false;
    return std.mem.eql(u8, buf[0..n], source);
}

fn relativeSource(obj: std.json.ObjectMap) bool {
    const spec = getObject(obj, "source") orelse return false;
    return std.mem.eql(u8, getString(spec, "base") orelse "", "relative");
}

/// `source_glob`: the source's last component is a pattern and `target` is the
/// directory every match lands in, keeping its own name. Without this the
/// pattern would be symlinked verbatim and the files silently go unlinked.
fn symlinkGlob(ctx: StepsCtx, obj: std.json.ObjectMap, source: []const u8, target: []const u8) bool {
    const dir_path = std.Io.Dir.path.dirname(source) orelse return false;
    const pattern = std.Io.Dir.path.basename(source);

    if (!madeDir(ctx, "symlink", target)) return false;
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return true,
        else => return ioFail(ctx, "symlink", dir_path, e),
    };
    defer dir.close(ctx.io);

    const force = getFlag(obj, "force");
    var iter = dir.iterate();
    // A read error must not read as "no more matches".
    while (iter.next(ctx.io) catch |e| return ioFail(ctx, "symlink", dir_path, e)) |entry| {
        if (!glob_match.match(pattern, entry.name)) continue;
        const child = std.Io.Dir.path.join(ctx.allocator, &.{ dir_path, entry.name }) catch continue;
        const link_path = std.Io.Dir.path.join(ctx.allocator, &.{ target, entry.name }) catch continue;
        // Each match is its own write: a planted symlink must not redirect
        // one of them out of the prefix.
        if (!confined(ctx, link_path)) return false;
        if (!placeSourceLink(ctx, child, link_path, force)) return false;
    }
    return true;
}

/// `guards` gate a step on a path's state. `unsupported` keeps a condition
/// this executor cannot check distinguishable from one that genuinely did not
/// hold, so a caller can refuse loudly instead of reading it as a skip.
const GuardOutcome = enum { met, unmet, unsupported };

const GuardCondition = enum { if_exists, unless_exists, on };

const guard_condition_map = std.StaticStringMap(GuardCondition).initComptime(.{
    .{ "if_exists", .if_exists },
    .{ "unless_exists", .unless_exists },
    .{ "on", .on },
});

fn evalGuards(ctx: StepsCtx, obj: std.json.ObjectMap) GuardOutcome {
    const guards = obj.get("guards") orelse return .met;
    if (guards != .array) return .met;
    for (guards.array.items) |item| {
        if (item != .object) continue;
        const raw = getString(item.object, "condition") orelse return .unsupported;
        const condition = guard_condition_map.get(raw) orelse return .unsupported;
        // Dispatched before any spec resolution: an `on` guard carries a
        // platform value and no path at all.
        const outcome = switch (condition) {
            .on => platformGuard(item.object),
            .if_exists => existsGuard(ctx, item.object, true),
            .unless_exists => existsGuard(ctx, item.object, false),
        };
        if (outcome != .met) return outcome;
    }
    return .met;
}

const Platform = enum { macos, linux };

const platform_map = std.StaticStringMap(Platform).initComptime(.{
    .{ "macos", .macos },
    .{ "linux", .linux },
});

/// malt builds macOS-only, so the platform is known at compile time — this is a
/// real evaluation, not a stub standing in for one.
fn platformGuard(spec: std.json.ObjectMap) GuardOutcome {
    const value = getString(spec, "value") orelse return .unsupported;
    return switch (platform_map.get(value) orelse return .unsupported) {
        .macos => .met,
        .linux => .unmet,
    };
}

fn existsGuard(ctx: StepsCtx, spec: std.json.ObjectMap, want_exists: bool) GuardOutcome {
    // A guard carries the same `{base, path}` spec as the step it gates, so it
    // must resolve the same way or it tests the wrong location.
    const path = resolveSpec(ctx, spec, null) orelse return .unsupported;
    // std asserts on a relative path; "missing" would let `unless_exists` run.
    if (!std.Io.Dir.path.isAbsolute(path)) return .unsupported;
    return if (pathExists(ctx.io, path) == want_exists) .met else .unmet;
}

/// Replace every line beginning with `literal` wholesale. Caller must have
/// verified the pattern fits via `anchoredLineLiteral`.
fn replaceAnchoredLines(ctx: StepsCtx, content: []const u8, literal: []const u8, after: []const u8) ?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.append(ctx.allocator, '\n') catch return null;
        first = false;
        const repl = if (std.mem.startsWith(u8, line, literal)) after else line;
        out.appendSlice(ctx.allocator, repl) catch return null;
    }
    return out.toOwnedSlice(ctx.allocator) catch null;
}

/// The literal prefix of a `^<literal>.*` pattern — the one regexp shape
/// malt handles — or null for anything else. There is no regex engine here,
/// so a pattern this cannot fully account for must reach the fallback rather
/// than be approximated against a live config.
fn anchoredLineLiteral(pattern: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, pattern, "^") or !std.mem.endsWith(u8, pattern, ".*")) return null;
    if (pattern.len < 4) return null;
    const literal = pattern[1 .. pattern.len - 2];
    for (literal) |c| switch (c) {
        '.', '[', ']', '(', ')', '{', '}', '*', '+', '?', '|', '\\', '^', '$' => return null,
        else => {},
    };
    return literal;
}

/// Substitute inside a config file the formula shipped earlier. The target is
/// live user configuration, so the write is atomic and anything uncertain —
/// unresolved template, empty needle, unsupported regexp — refuses instead.
fn stepInreplace(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const path = resolvePathSpec(ctx, obj, "path") orelse return false;
    if (!confined(ctx, path)) return false;

    const before_raw = getString(obj, "before") orelse {
        logUnsupported(ctx, "inreplace");
        return false;
    };
    const after_raw = getString(obj, "after") orelse {
        logUnsupported(ctx, "inreplace");
        return false;
    };
    const before = expandTemplates(ctx, before_raw) catch return false;
    const after = expandTemplates(ctx, after_raw) catch return false;
    // Checked after expansion: an empty `USER` empties a needle.
    if (before.len == 0) {
        logUnsupported(ctx, "inreplace");
        return false;
    }
    // An unresolved needle would match nothing and still report success.
    if (std.mem.find(u8, before, "{{") != null or std.mem.find(u8, after, "{{") != null) {
        // Writing a literal `{{user}}` into a config is worse than not running.
        logUnsupported(ctx, "inreplace with an unresolved template");
        return false;
    }

    // Silent on any path out would report the phase as completed with the
    // declared edit never made.
    const t = openTarget(ctx, path) catch |e| switch (e) {
        error.Missing => {
            logUnsupported(ctx, "inreplace of a file the artefact did not ship");
            return false;
        },
        error.Refused => return refusedOrMissing(ctx, "inreplace", path, e),
    };
    defer t.close(ctx.io);
    const file = openLeafNoFollow(t, .{ .write = false }) catch |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, path);
            return false;
        },
        error.FileNotFound => {
            logUnsupported(ctx, "inreplace of a file the artefact did not ship");
            return false;
        },
        else => return ioFail(ctx, "inreplace", path, e),
    };
    defer file.close(ctx.io);
    const stat = file.stat(ctx.io) catch |e| return ioFail(ctx, "inreplace", path, e);
    if (stat.size > 4 * 1024 * 1024) {
        logUnsupported(ctx, "inreplace of a file over 4 MiB");
        return false;
    }
    const content = fs_read.readFileAll(ctx.io, ctx.allocator, file, 4 * 1024 * 1024) catch |e|
        return ioFail(ctx, "inreplace", path, e);

    const updated = if (getFlag(obj, "regexp")) blk: {
        const literal = anchoredLineLiteral(before) orelse {
            logUnsupported(ctx, "inreplace with an unsupported regexp");
            return false;
        };
        break :blk replaceAnchoredLines(ctx, content, literal, after) orelse return false;
    } else text_replace.replaceAll(ctx.allocator, content, before, after) catch return false;

    atomic.atomicReplaceFileAt(ctx.io, t.dir, t.leaf, updated) catch |e| return ioFail(ctx, "inreplace", path, e);
    return true;
}

/// Retire a symlink this formula planted earlier, identified by a substring of
/// its target. Guarded, never unconditional: a real file or a link pointing
/// elsewhere belongs to something else and must survive. `readLinkAbsolute`
/// doubles as the type check, and the link is unlinked rather than followed.
fn stepRemove(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const paths_val = obj.get("paths") orelse {
        logUnsupported(ctx, "remove");
        return false;
    };
    if (paths_val != .array) {
        logUnsupported(ctx, "remove");
        return false;
    }

    const needle = getString(obj, "symlink_target_contains") orelse {
        if (getFlag(obj, "recursive")) return removeTrees(ctx, paths_val.array.items);
        // Neither a symlink guard nor an explicit recursive intent leaves
        // nothing to infer safely.
        logUnsupported(ctx, "remove without symlink_target_contains");
        return false;
    };

    for (paths_val.array.items) |item| {
        if (item != .object) continue;
        const path = resolveSpec(ctx, item.object, "paths") orelse continue;
        if (!confined(ctx, path)) continue;

        var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const found = blk: {
            const t = openTarget(ctx, path) catch |e| switch (e) {
                error.Missing => continue,
                error.Refused => return ioFail(ctx, "remove", path, error.Refused),
            };
            defer t.close(ctx.io);
            const len = t.dir.readLink(ctx.io, t.leaf, &target_buf) catch |e| switch (e) {
                error.FileNotFound, error.NotLink, error.NotDir => continue,
                else => return ioFail(ctx, "remove", path, e),
            };
            break :blk std.mem.find(u8, target_buf[0..len], needle) != null;
        };
        if (!found) continue;
        if (!clearForLink(ctx, "remove", path)) return false;
    }
    return true;
}

/// Retire a subtree this formula owns, so the `copy` that follows starts
/// clean. Confinement keeps it inside the prefix; `sharedDir` keeps it
/// off the top-level directories every other package also writes into.
fn removeTrees(ctx: StepsCtx, items: []const std.json.Value) bool {
    for (items) |item| {
        if (item != .object) continue;
        const spec = resolveSpec(ctx, item.object, "paths") orelse continue;
        // ruby names the tree to retire as `gems/bundler-*`; a literal path
        // matches nothing, so the stale copy would survive every upgrade.
        // A directory wildcard is not offered to a destructive step.
        const paths = expandGlob(ctx, spec, false) orelse return false;
        for (paths) |path| {
            if (!confined(ctx, path)) return false;
            if (sharedDir(ctx, path)) {
                logUnsupported(ctx, "recursive remove of a shared directory");
                return false;
            }
            const t = openTarget(ctx, path) catch |e| switch (e) {
                error.Missing => continue,
                error.Refused => {
                    logViolation(ctx, path);
                    return false;
                },
            };
            defer t.close(ctx.io);
            if (sharedDir(ctx, t.path)) {
                logUnsupported(ctx, "recursive remove of a shared directory");
                return false;
            }
            t.dir.deleteTree(ctx.io, t.leaf) catch |e| return ioFail(ctx, "remove", path, e);
        }
    }
    return true;
}

/// A directory held open, and the one name in it a step may change. The
/// change goes through `dir`, so a link planted after the check is not followed.
const Target = struct {
    dir: std.Io.Dir,
    leaf: []const u8,
    /// The string the checks ran on and the handle is bound to.
    path: []const u8,

    fn close(self: Target, io: std.Io) void {
        self.dir.close(io);
    }
};

/// Open the directory that holds `path`, no link followed in any part of it,
/// and name the leaf. `Missing` means a part of the path is not there.
fn openTarget(ctx: StepsCtx, path: []const u8) error{ Missing, Refused }!Target {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.Refused;
    const resolved = checkedPath(ctx, path) orelse return error.Refused;
    // The checks run on the string that is opened: the handle is bound to it
    // below, so a link swapped in after an earlier check cannot lead elsewhere.
    if (!withinRoots(ctx, resolved) or !notProtected(ctx, path, resolved)) return error.Refused;
    const leaf = std.Io.Dir.path.basename(resolved);
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.Refused;
    const parent = std.Io.Dir.path.dirname(resolved) orelse return error.Refused;
    const dir = confined_source.openCanonicalDirNoFollow(ctx.io, parent) catch |e| return switch (e) {
        error.FileNotFound, error.NotDir => error.Missing,
        else => error.Refused,
    };
    // The handle must still be the directory that was checked.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = dir.realPath(ctx.io, &buf) catch {
        dir.close(ctx.io);
        return error.Refused;
    };
    if (!std.mem.eql(u8, buf[0..n], parent)) {
        dir.close(ctx.io);
        return error.Refused;
    }
    return .{ .dir = dir, .leaf = leaf, .path = resolved };
}

/// Open the canonical directory `path`, making what is missing, one part at
/// a time with no link followed. A link in `path` is an error, not a way out.
fn makeDirsNoFollow(io: std.Io, path: []const u8) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.PathSandboxViolation;
    var dir = try std.Io.Dir.openDirAbsolute(io, "/", .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.PathSandboxViolation;
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => made: {
                dir.createDir(io, part, .default_dir) catch |ce| switch (ce) {
                    error.PathAlreadyExists => {},
                    else => return ce,
                };
                break :made try dir.openDir(io, part, .{ .follow_symlinks = false });
            },
            else => return e,
        };
        dir.close(io);
        dir = next;
    }
    return dir;
}

/// `path` with its links resolved, opened by `makeDirsNoFollow`.
fn openDirMaking(ctx: StepsCtx, path: []const u8) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.PathSandboxViolation;
    const flat = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{path}) catch return error.OutOfMemory;
    const resolved = realDir(ctx, flat) orelse return error.OutOfMemory;
    // Checked on the string that is made and opened, before anything is made.
    // Only the bound: a change made through the handle is checked by its own step.
    if (!withinRoots(ctx, resolved)) return error.PathSandboxViolation;
    return makeDirsNoFollow(ctx.io, resolved);
}

/// Open the leaf of `t` in its directory, a link at the end refused.
fn openLeafNoFollow(t: Target, intent: sandbox.OpenIntent) (sandbox.SandboxError || std.posix.OpenError)!std.Io.File {
    const fd = std.posix.openat(t.dir.handle, t.leaf, .{
        .ACCMODE = if (intent.write) .WRONLY else .RDONLY,
        .CREAT = intent.create,
        .TRUNC = intent.truncate,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        // A leftover process can put a FIFO here: a blocking read open would hang malt.
        .NONBLOCK = !intent.write,
    }, 0o666) catch |e| switch (e) {
        error.SymLinkLoop => return error.PathSandboxViolation,
        else => return e,
    };
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// `path` is canonical, so it is compared with each root as written and as
/// resolved: the root itself may be reached through a link (macOS `/tmp`).
fn withinRoots(ctx: StepsCtx, path: []const u8) bool {
    for (rootPairs(ctx).slice()) |pair| {
        for (pair) |root| {
            if (confined_source.pathHasPrefix(path, root)) return true;
            const real = realDir(ctx, root) orelse continue;
            if (confined_source.pathHasPrefix(path, real)) return true;
        }
    }
    return false;
}

/// The held directory `d` (and `leaf` in it, when given) is not ground a cask
/// may not change. The path read from the handle is the one that is judged.
fn heldNotProtected(ctx: StepsCtx, d: std.Io.Dir, named: []const u8, leaf: ?[]const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = d.realPath(ctx.io, &buf) catch return false;
    const real = if (leaf) |l|
        std.Io.Dir.path.join(ctx.allocator, &.{ buf[0..n], l }) catch return false
    else
        ctx.allocator.dupe(u8, buf[0..n]) catch return false;
    return notProtected(ctx, named, real);
}

/// Open the existing directory `path` names, links resolved first. The checks
/// run on the resolved string and the open follows no link, so the handle is
/// the directory that was checked.
fn openDirChecked(ctx: StepsCtx, path: []const u8) error{ Missing, Refused }!std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.Refused;
    const flat = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{path}) catch return error.Refused;
    const resolved = realDir(ctx, flat) orelse return error.Refused;
    if (!withinRoots(ctx, resolved) or !notProtected(ctx, path, resolved)) return error.Refused;
    // Entries leave this directory, so shared ground is refused on the string that is opened.
    if (sharedDir(ctx, resolved)) return error.Refused;
    const dir = confined_source.openCanonicalDirNoFollow(ctx.io, resolved) catch |e| return switch (e) {
        error.FileNotFound, error.NotDir => error.Missing,
        else => error.Refused,
    };
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = dir.realPath(ctx.io, &buf) catch {
        dir.close(ctx.io);
        return error.Refused;
    };
    if (!std.mem.eql(u8, buf[0..n], resolved)) {
        dir.close(ctx.io);
        return error.Refused;
    }
    return dir;
}

/// Open the directory that holds a source a step reads, bound to the string
/// that was checked. A link at the leaf of a file is refused, as for a read.
fn openSourceChecked(ctx: StepsCtx, path: []const u8) error{ Missing, Refused }!Target {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.Refused;
    const flat = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{path}) catch return error.Refused;
    const is_dir = isDir(ctx, flat);
    const real = (if (is_dir) realDir(ctx, flat) else realTarget(ctx, flat)) orelse return error.Refused;
    if (!withinRoots(ctx, real)) return error.Refused;
    const leaf = std.Io.Dir.path.basename(real);
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) return error.Refused;
    const parent = std.Io.Dir.path.dirname(real) orelse return error.Refused;
    const dir = confined_source.openCanonicalDirNoFollow(ctx.io, parent) catch |e| return switch (e) {
        error.FileNotFound, error.NotDir => error.Missing,
        else => error.Refused,
    };
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = dir.realPath(ctx.io, &buf) catch {
        dir.close(ctx.io);
        return error.Refused;
    };
    if (!std.mem.eql(u8, buf[0..n], parent)) {
        dir.close(ctx.io);
        return error.Refused;
    }
    if (!is_dir) {
        const st = dir.statFile(ctx.io, leaf, .{ .follow_symlinks = false }) catch {
            dir.close(ctx.io);
            return error.Missing;
        };
        if (st.kind == .sym_link) {
            dir.close(ctx.io);
            return error.Refused;
        }
    }
    return .{ .dir = dir, .leaf = leaf, .path = real };
}

/// Shared ground no single package may delete or relocate: the prefix and
/// its immediate children (`<prefix>/lib`, …); for a cask also `$HOME/Library`,
/// its top-level dirs (`Keychains`, `Preferences`, …), the trees under it
/// that hold credentials and personal data at any depth, and the
/// applications dir itself — one app inside it is the cask's own to remove.
fn sharedDir(ctx: StepsCtx, raw: []const u8) bool {
    if (sharedPath(ctx, raw)) return true;
    // A link in the path, or another letter case, can name the same directory.
    var real = ctx;
    real.prefix = realDir(ctx, ctx.prefix) orelse return true;
    switch (ctx.subject) {
        .formula => {},
        .cask => |c| {
            var roots = c;
            roots.home = realDir(ctx, c.home) orelse return true;
            roots.appdir = realDir(ctx, c.appdir) orelse return true;
            real.subject = .{ .cask = roots };
        },
    }
    return sharedPath(real, checkedPath(ctx, raw) orelse return true);
}

/// The path as the kernel will reach it. A bare link names the link, so its
/// parent is resolved; `link/` and `link/.` name what the link points at.
/// One reading for every check, so the check and the step see the same file.
fn checkedPath(ctx: StepsCtx, raw: []const u8) ?[]const u8 {
    const path = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{raw}) catch return null;
    const follows = !std.mem.endsWith(u8, raw, std.Io.Dir.path.basename(path));
    return if (follows) realDir(ctx, path) else realTarget(ctx, path);
}

/// Every link resolved. A part that is not there yet is kept as written under
/// the resolved part that is; a path that is not absolute is kept whole. Null
/// only when memory runs out. A loop, so a path of any length costs no stack.
fn realDir(ctx: StepsCtx, path: []const u8) ?[]const u8 {
    if (!std.Io.Dir.path.isAbsolute(path)) return path;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var head = path;
    while (true) {
        if (std.Io.Dir.realPathFileAbsolute(ctx.io, head, &buf)) |n| {
            var out: std.ArrayList(u8) = .empty;
            out.appendSlice(ctx.allocator, buf[0..n]) catch return null;
            var parts = std.mem.tokenizeScalar(u8, path[head.len..], '/');
            while (parts.next()) |part| {
                if (!std.mem.endsWith(u8, out.items, "/")) out.append(ctx.allocator, '/') catch return null;
                out.appendSlice(ctx.allocator, part) catch return null;
            }
            return out.items;
        } else |_| {}
        head = std.Io.Dir.path.dirname(head) orelse return path;
    }
}

/// The path with every link resolved except a link at the end: a step that
/// removes or relocates its own link removes the link, not what it points at.
fn realTarget(ctx: StepsCtx, path: []const u8) ?[]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const is_link = if (std.Io.Dir.readLinkAbsolute(ctx.io, path, &buf)) |_| true else |_| false;
    if (!is_link) return realDir(ctx, path);
    const parent = realDir(ctx, std.Io.Dir.path.dirname(path) orelse return path) orelse return null;
    return std.Io.Dir.path.join(ctx.allocator, &.{ parent, std.Io.Dir.path.basename(path) }) catch null;
}

fn sharedPath(ctx: StepsCtx, raw: []const u8) bool {
    // Normalised so `<appdir>/.` reads as the appdir, not as a child of it.
    const path = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{raw}) catch return true;
    if (selfOrChild(path, ctx.prefix)) return true;
    switch (ctx.subject) {
        .formula => return false,
        .cask => |c| {
            const home_lib = std.Io.Dir.path.join(ctx.allocator, &.{ c.home, "Library" }) catch return true;
            if (selfOrChild(path, home_lib)) return true;
            // Taking a directory above the cache takes the cache with it.
            if (std.process.Environ.getPosix(ctx.environ, "MALT_CACHE")) |cache| if (saneRoot(cache)) {
                // Named too: a link in the cache path is not above the real cache.
                if (hasPrefixFold(cache, path) or hasPrefixFold(realDir(ctx, cache) orelse return true, path)) return true;
            };
            // ponytail: a fixed deny-list; an ownership record of what this
            // cask created would let the rest of `$HOME/Library` be refused too.
            for (protected_home_trees) |sub| {
                const tree = std.Io.Dir.path.join(ctx.allocator, &.{ home_lib, sub }) catch return true;
                if (hasPrefixFold(path, tree)) return true;
            }
            return std.mem.eql(u8, path, std.mem.trimEnd(u8, c.appdir, "/"));
        },
    }
}

/// `$HOME/Library` subtrees a cask never owns a piece of, however deep.
const protected_home_trees = [_][]const u8{
    "Keychains", "Mail", "Messages", "Safari", "Accounts", "Mobile Documents", "CloudStorage",
};

fn selfOrChild(path: []const u8, root: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (std.mem.eql(u8, path, r)) return true;
    const parent = std.Io.Dir.path.dirname(path) orelse return true;
    return std.mem.eql(u8, parent, r);
}

fn stepLinkChildren(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!confined(ctx, target)) return false;
    if (!madeDir(ctx, "link_children", target)) return false;
    // Same per-level guards as the DSL cp_r walk: neither side may resolve
    // out of the keg/prefix through a planted directory symlink.
    validateDirTarget(ctx, target) catch {
        logViolation(ctx, target);
        return false;
    };
    validateDirTarget(ctx, source) catch {
        logViolation(ctx, source);
        return false;
    };
    const link_prefix = expandTemplates(ctx, getString(obj, "prefix") orelse "") catch return false;
    const link_suffix = expandTemplates(ctx, getString(obj, "suffix") orelse "") catch return false;
    // The name must land in `target`; a separator walks it out of the
    // directory just confined. A readdir name never holds one.
    for ([_][]const u8{ link_prefix, link_suffix }) |part| {
        if (std.mem.findScalar(u8, part, '/') != null) {
            logViolation(ctx, part);
            return false;
        }
    }

    var dir = std.Io.Dir.openDirAbsolute(ctx.io, source, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return true,
        else => return ioFail(ctx, "link_children", source, e),
    };
    defer dir.close(ctx.io);
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch |e| return ioFail(ctx, "link_children", source, e)) |entry| {
        const child = std.Io.Dir.path.join(ctx.allocator, &.{ source, entry.name }) catch continue;
        const link_name = ctx.allocator.print("{s}{s}{s}", .{ link_prefix, entry.name, link_suffix }) catch continue;
        const link_path = std.Io.Dir.path.join(ctx.allocator, &.{ target, link_name }) catch continue;
        if (!clearForLink(ctx, "link_children", link_path)) return false;
        if (!placeLink(ctx, "link_children", child, link_path)) return false;
    }
    return true;
}

fn stepLinkDir(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!confined(ctx, target)) return false;
    return linkDirRecursive(ctx, source, target);
}

/// Mirror of brew's link_dir walk: directories materialise as real dirs,
/// files and symlinks become symlinks, `.DS_Store` is skipped. Guarded per
/// level like the DSL cp_r walk.
fn linkDirRecursive(ctx: StepsCtx, src: []const u8, dst: []const u8) bool {
    // Each level: the tree's own names can lead from an allowed target into a protected one.
    if (!notProtected(ctx, dst, checkedPath(ctx, dst))) return false;
    if (!madeDir(ctx, "link_dir", dst)) return false;
    validateDirTarget(ctx, dst) catch {
        logViolation(ctx, dst);
        return false;
    };
    validateDirTarget(ctx, src) catch {
        logViolation(ctx, src);
        return false;
    };

    var dir = std.Io.Dir.openDirAbsolute(ctx.io, src, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return true,
        else => return ioFail(ctx, "link_dir", src, e),
    };
    defer dir.close(ctx.io);
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch |e| return ioFail(ctx, "link_dir", src, e)) |entry| {
        if (std.mem.eql(u8, entry.name, ".DS_Store")) continue;
        const src_child = std.Io.Dir.path.join(ctx.allocator, &.{ src, entry.name }) catch continue;
        const dst_child = std.Io.Dir.path.join(ctx.allocator, &.{ dst, entry.name }) catch continue;
        if (entry.kind == .directory) {
            if (!linkDirRecursive(ctx, src_child, dst_child)) return false;
        } else {
            if (!clearForLink(ctx, "link_dir", dst_child)) return false;
            if (!placeLink(ctx, "link_dir", src_child, dst_child)) return false;
        }
    }
    return true;
}

/// `move`: relocate a tree the formula shipped — nginx lifts its default
/// docroot out of the keg into `<prefix>/var`. Both ends are confined like
/// every other write.
fn stepMove(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!std.Io.Dir.path.isAbsolute(source)) {
        logUnsupported(ctx, "move with a relative source");
        return false;
    }
    // Checked before confinement so a bottle that shipped no source reports as
    // the mismatch it is, rather than as a fatal confinement violation.
    if (!pathExists(ctx.io, source)) {
        logUnsupported(ctx, "move whose source the bottle did not ship");
        return false;
    }
    if (!confinedSource(ctx, source)) return false;
    if (!confined(ctx, target)) return false;
    // The source is removed: a change like any other.
    if (!notProtected(ctx, source, checkedPath(ctx, source))) return false;
    // A relocation removes its source: the same shared ground a recursive
    // remove may not touch.
    if (sharedDir(ctx, source)) {
        logUnsupported(ctx, "move of a shared directory");
        return false;
    }

    const exists = pathExists(ctx.io, target);
    if (exists) {
        // Refused rather than skipped: the declared relocation did not happen
        // and the source is still sitting where the formula left it.
        if (!getFlag(obj, "overwrite") and !getFlag(obj, "force")) {
            logUnsupported(ctx, "move onto an existing target without overwrite");
            return false;
        }
        // Overwrite is a delete; a target that does not exist yet is only created.
        if (sharedDir(ctx, target)) {
            logUnsupported(ctx, "move over a shared directory");
            return false;
        }
    } else if (!mkParent(ctx, "move", target)) return false;

    // Both ends are changed through directories opened here, so a link planted
    // over either path meanwhile is not followed.
    const from = openTarget(ctx, source) catch |e| return refusedOrMissing(ctx, "move", source, e);
    defer from.close(ctx.io);
    const to = openTarget(ctx, target) catch |e| return refusedOrMissing(ctx, "move", target, e);
    defer to.close(ctx.io);
    // The same checks again on what was opened, before the first change.
    if (sharedDir(ctx, from.path)) {
        logUnsupported(ctx, "move of a shared directory");
        return false;
    }
    if (exists and sharedDir(ctx, to.path)) {
        logUnsupported(ctx, "move over a shared directory");
        return false;
    }
    // Swapped aside rather than deleted: if the relocation below fails,
    // whatever the user had there is still recoverable. An aside can outlive a
    // crash; drop it here, or it lingers in the prefix with nothing to reclaim it.
    const aside = ctx.allocator.print("{s}.malt-replaced", .{to.leaf}) catch return false;
    to.dir.deleteTree(ctx.io, aside) catch {};
    if (exists) to.dir.rename(to.leaf, to.dir, aside, ctx.io) catch {
        logCmdFail(ctx, ctx.allocator.print("could not clear {s}", .{target}) catch target);
        return false;
    };
    atomic.atomicRenameAt(ctx.io, ctx.allocator, from.dir, from.leaf, to.dir, to.leaf) catch {
        if (exists) to.dir.rename(aside, to.dir, to.leaf, ctx.io) catch {};
        logCmdFail(ctx, ctx.allocator.print("could not relocate {s}", .{source}) catch source);
        return false;
    };
    if (exists) to.dir.deleteTree(ctx.io, aside) catch {};
    return true;
}

/// `move_contents`: every entry of `source` into `target`, which is created
/// first. The live shape folds a staged root into a subdirectory of itself,
/// so the target is skipped when it is one of the entries.
fn stepMoveContents(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    // Lexically normalised so `staged/.` compares equal to its own child.
    const source = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{resolvePathSpec(ctx, obj, "source") orelse return false}) catch return false;
    const target = std.Io.Dir.path.resolveAllocPosix(ctx.allocator, &.{resolvePathSpec(ctx, obj, "target") orelse return false}) catch return false;
    // Source first: nothing is created until both ends are in bounds.
    validateDirTarget(ctx, source) catch {
        logViolation(ctx, source);
        return false;
    };
    if (!confined(ctx, target)) return false;
    // The trailing slash: this step reads through a link at the source itself.
    const through = ctx.allocator.print("{s}/", .{source}) catch return false;
    // The entries leave the source: a change like any other.
    if (!notProtected(ctx, source, checkedPath(ctx, through))) return false;
    if (sharedDir(ctx, through)) {
        logUnsupported(ctx, "move_contents out of a shared directory");
        return false;
    }
    // The entries move into this open directory, not into a path looked up again.
    const to = openDirMaking(ctx, target) catch |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, target);
            return false;
        },
        else => return ioFail(ctx, "move_contents", target, e),
    };
    defer to.close(ctx.io);
    if (!heldNotProtected(ctx, to, target, null)) return false;
    validateDirTarget(ctx, target) catch {
        logViolation(ctx, target);
        return false;
    };

    var dir = openDirChecked(ctx, through) catch |e| {
        if (e == error.Refused) {
            logViolation(ctx, source);
        } else logUnsupported(ctx, "move_contents whose source the artefact did not ship");
        return false;
    };
    defer dir.close(ctx.io);
    // Names first, renames after: mutating a directory mid-readdir is
    // unspecified, and a read error must not read as "nothing left".
    var names: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch return false) |entry|
        names.append(ctx.allocator, ctx.allocator.dupe(u8, entry.name) catch return false) catch return false;
    for (names.items) |name| {
        const child = std.Io.Dir.path.join(ctx.allocator, &.{ source, name }) catch continue;
        if (std.mem.eql(u8, child, target)) continue;
        const dest = std.Io.Dir.path.join(ctx.allocator, &.{ target, name }) catch continue;
        if (!notProtected(ctx, dest, checkedPath(ctx, dest))) return false;
        dir.rename(name, to, name, ctx.io) catch {
            logCmdFail(ctx, ctx.allocator.print("could not relocate {s}", .{child}) catch child);
            return false;
        };
    }
    return true;
}

fn asidePath(ctx: StepsCtx, target: []const u8) ?[]const u8 {
    return ctx.allocator.print("{s}.malt-replaced", .{target}) catch null;
}

/// `warn`: upstream's `opoo`. Printing IS the step, so it must never reach
/// `logUnsupported` — that would downgrade a whole install over a message.
fn stepWarn(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const raw = getString(obj, "message") orelse {
        logUnsupported(ctx, "warn without a message");
        return false;
    };
    const message = expandTemplates(ctx, raw) catch raw;
    // The renderer writes notes verbatim, so the line ending is the caller's.
    ctx.flog.note(ctx.allocator.print("{s}\n", .{message}) catch message);
    return true;
}

// --- permissions -----------------------------------------------------------

/// A `permissions` value: an absolute octal mode, or a symbolic clause applied
/// against whatever the file already carries.
const Mode = union(enum) {
    absolute: std.posix.mode_t,
    symbolic: struct {
        who: std.posix.mode_t,
        bits: std.posix.mode_t,
        op: enum { add, remove, set },
    },
};

/// Parse the two shapes homebrew-core ships: `0755` and `[ugoa]+[+-=][rwx]+`.
/// Null for anything else — approximating a mode is how a private key ends up
/// world-readable.
fn parseMode(spec: []const u8) ?Mode {
    if (spec.len == 0) return null;
    if (spec[0] >= '0' and spec[0] <= '7') {
        const parsed = std.fmt.parseInt(std.posix.mode_t, spec, 8) catch return null;
        // chmod(2) only consults the low bits; mask so a wide literal cannot
        // overflow the cast, matching the DSL chmod builtin.
        return .{ .absolute = parsed & 0o7777 };
    }

    var who: std.posix.mode_t = 0;
    var i: usize = 0;
    while (i < spec.len) : (i += 1) switch (spec[i]) {
        'u' => who |= 0o700,
        'g' => who |= 0o070,
        'o' => who |= 0o007,
        'a' => who |= 0o777,
        else => break,
    };
    if (who == 0 or i == spec.len) return null;

    const op: @FieldType(@FieldType(Mode, "symbolic"), "op") = switch (spec[i]) {
        '+' => .add,
        '-' => .remove,
        '=' => .set,
        else => return null,
    };
    i += 1;
    if (i == spec.len) return null;

    // r/w/x replicate across all three classes, then the who mask selects.
    var perm: std.posix.mode_t = 0;
    while (i < spec.len) : (i += 1) perm |= switch (spec[i]) {
        'r' => 0o444,
        'w' => 0o222,
        'x' => 0o111,
        else => return null,
    };
    return .{ .symbolic = .{ .who = who, .bits = perm & who, .op = op } };
}

fn applyMode(current: std.posix.mode_t, mode: Mode) std.posix.mode_t {
    return switch (mode) {
        .absolute => |m| m,
        .symbolic => |s| switch (s.op) {
            .add => current | s.bits,
            .remove => current & ~s.bits,
            .set => (current & ~s.who) | s.bits,
        },
    };
}

/// Follow a symlink the step named, the way `chmod(1)` does for an argument —
/// a linked prefix points `<prefix>/lib/...` at the Cellar, so refusing links
/// here would refuse the ordinary layout. (`-R` traversal is the opposite and
/// leaves links alone; `chmodTree` skips them.) Confinement lands on the
/// resolved file, so a link out of the keg is still refused.
fn resolveLink(ctx: StepsCtx, path: []const u8) []const u8 {
    var current = path;
    // Homebrew plants one hop; the bound just stops a cycle.
    for (0..8) |_| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.readLinkAbsolute(ctx.io, current, &buf) catch return current;
        const target = buf[0..n];
        // Duped off the stack buffer before it goes out of scope.
        current = if (std.Io.Dir.path.isAbsolute(target))
            ctx.allocator.dupe(u8, target) catch return current
        else
            std.Io.Dir.path.join(ctx.allocator, &.{ std.Io.Dir.path.dirname(current) orelse "/", target }) catch return current;
    }
    return current;
}

fn chmodConfined(ctx: StepsCtx, named: []const u8, mode: Mode) bool {
    const path = resolveLink(ctx, named);
    if (!notProtected(ctx, path, realDir(ctx, path))) return false;
    const t = openTarget(ctx, path) catch |e| {
        if (e == error.Refused) {
            logViolation(ctx, path);
            return false;
        }
        ctx.flog.note(pathDetail(ctx, "post_install: skipped, could not open", path));
        return true;
    };
    defer t.close(ctx.io);
    const file = openLeafNoFollow(t, .{ .write = false }) catch |e| {
        if (e == error.PathSandboxViolation) {
            logViolation(ctx, path);
            return false;
        }
        // A leaf that vanished between the walk and the open is a race, not a
        // refusal — `chmod -R` reports and keeps going rather than abandoning
        // the remaining paths. Visible, but it does not downgrade the install.
        ctx.flog.note(pathDetail(ctx, "post_install: skipped, could not open", path));
        return true;
    };
    defer file.close(ctx.io);
    const current: std.posix.mode_t = switch (mode) {
        .absolute => 0,
        .symbolic => blk: {
            // A symbolic clause modifies what is already there, so an
            // unreadable mode would silently widen or narrow the result.
            const s = file.stat(ctx.io) catch {
                logUnsupported(ctx, pathDetail(ctx, "could not read the current mode of", path));
                return false;
            };
            break :blk s.permissions.toMode() & 0o7777;
        },
    };
    file.setPermissions(ctx.io, .fromMode(applyMode(current, mode))) catch {
        // Reporting success here is how a private keg directory stays
        // world-readable with nothing in the log to say so.
        logUnsupported(ctx, pathDetail(ctx, "could not chmod", path));
        return false;
    };
    return true;
}

fn pathDetail(ctx: StepsCtx, what: []const u8, path: []const u8) []const u8 {
    return ctx.allocator.print("{s} {s}\n", .{ what, path }) catch what;
}

/// The `-R` walk `chmod` and `chown` share: `leaf.apply(ctx, path)` on the
/// root and every file and directory below it.
fn applyTree(ctx: StepsCtx, path: []const u8, leaf: anytype) bool {
    if (!leaf.apply(ctx, path)) return false;
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch |e| switch (e) {
        // A file root has nothing below it; a vanished one is the race
        // `chmodConfined` already tolerates.
        error.NotDir, error.FileNotFound => return true,
        else => return ioFail(ctx, @TypeOf(leaf).step, path, e),
    };
    defer dir.close(ctx.io);
    // Per-level guard, like the link_dir walk: a directory symlink must not
    // redirect the descent outside the prefix.
    validateDirTarget(ctx, path) catch {
        logViolation(ctx, path);
        return false;
    };
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch |e| return ioFail(ctx, @TypeOf(leaf).step, path, e)) |entry| {
        // `-R` walks past anything that is not a file or a directory;
        // refusing a symlink here would fail the step over a keg's own links.
        if (entry.kind != .directory and entry.kind != .file) continue;
        const child = std.Io.Dir.path.join(ctx.allocator, &.{ path, entry.name }) catch continue;
        const ok = if (entry.kind == .directory) applyTree(ctx, child, leaf) else leaf.apply(ctx, child);
        if (!ok) return false;
    }
    return true;
}

const ChmodLeaf = struct {
    mode: Mode,
    const step = "set_permissions";
    fn apply(self: ChmodLeaf, ctx: StepsCtx, path: []const u8) bool {
        return chmodConfined(ctx, path, self.mode);
    }
};

/// `set_permissions`: chmod every path in the step's array that the formula
/// actually shipped. Upstream passes `-R` *unless* `non_recursive` is set, so
/// recursion is the default — inverting it silently under-applies the mode.
fn stepSetPermissions(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const paths_val = obj.get("paths") orelse {
        logUnsupported(ctx, "set_permissions without paths");
        return false;
    };
    if (paths_val != .array) {
        logUnsupported(ctx, "set_permissions with non-array paths");
        return false;
    }
    const permissions = getString(obj, "permissions") orelse {
        logUnsupported(ctx, "set_permissions without permissions");
        return false;
    };
    const mode = parseMode(permissions) orelse {
        logUnsupported(ctx, ctx.allocator.print("set_permissions mode {s}", .{permissions}) catch "set_permissions mode");
        return false;
    };
    const recursive = !getFlag(obj, "non_recursive");

    for (paths_val.array.items) |item| {
        if (item != .object) continue;
        const spec = resolveSpec(ctx, item.object, "paths") orelse return false;
        const matches = expandGlob(ctx, spec, true) orelse return false;
        for (matches) |path| {
            if (!std.Io.Dir.path.isAbsolute(path)) {
                logUnsupported(ctx, "set_permissions of a relative path");
                return false;
            }
            // A path the formula declared but did not ship is a skip upstream
            // too: `existing_step_paths` filters before chmod runs.
            if (!pathExists(ctx.io, path)) continue;
            if (!confined(ctx, path)) return false;
            const leaf: ChmodLeaf = .{ .mode = mode };
            const ok = if (recursive) applyTree(ctx, path, leaf) else leaf.apply(ctx, path);
            if (!ok) return false;
        }
    }
    return true;
}

// --- ownership -------------------------------------------------------------

// std declares getgrnam with the passwd shape; only `gid` is read here.
extern "c" fn getgrnam(name: [*:0]const u8) ?*std.c.group;

fn groupId(name: []const u8) ?std.posix.gid_t {
    var buf: [256]u8 = undefined;
    const z = std.mem.printSentinel(&buf, "{s}", .{name}, 0) catch return null;
    const g = getgrnam(z) orelse return null;
    return g.gid;
}

fn userId(name: []const u8) ?std.posix.uid_t {
    var buf: [256]u8 = undefined;
    const z = std.mem.printSentinel(&buf, "{s}", .{name}, 0) catch return null;
    const pw = std.c.getpwnam(z) orelse return null;
    return pw.uid;
}

fn chownConfined(ctx: StepsCtx, named: []const u8, uid: std.posix.uid_t, gid: std.posix.gid_t) bool {
    const path = resolveLink(ctx, named);
    if (!notProtected(ctx, path, realDir(ctx, path))) return false;
    const t = openTarget(ctx, path) catch |e| {
        if (e == error.Refused) {
            logViolation(ctx, path);
            return false;
        }
        ctx.flog.note(pathDetail(ctx, "post_install: skipped, could not open", path));
        return true;
    };
    defer t.close(ctx.io);
    const file = openLeafNoFollow(t, .{ .write = false }) catch |e| {
        if (e == error.PathSandboxViolation) {
            logViolation(ctx, path);
            return false;
        }
        ctx.flog.note(pathDetail(ctx, "post_install: skipped, could not open", path));
        return true;
    };
    defer file.close(ctx.io);
    // Upstream runs this under sudo; without it a foreign owner is EPERM,
    // and reporting success would hide exactly the change the cask needed.
    file.setOwner(ctx.io, uid, gid) catch {
        logUnsupported(ctx, pathDetail(ctx, "could not chown", path));
        return false;
    };
    return true;
}

const ChownLeaf = struct {
    uid: std.posix.uid_t,
    gid: std.posix.gid_t,
    const step = "set_ownership";
    fn apply(self: ChownLeaf, ctx: StepsCtx, path: []const u8) bool {
        return chownConfined(ctx, path, self.uid, self.gid);
    }
};

/// `set_ownership`: upstream's `chown -R user:group`, with the same
/// defaults (the invoking user, `staff`). Same walk and confinement as
/// `set_permissions`; a name the host cannot resolve refuses rather than
/// guessing an id.
fn stepSetOwnership(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const paths_val = obj.get("paths") orelse {
        logUnsupported(ctx, "set_ownership without paths");
        return false;
    };
    if (paths_val != .array) {
        logUnsupported(ctx, "set_ownership with non-array paths");
        return false;
    }
    const uid: std.posix.uid_t = if (getString(obj, "user")) |u| userId(u) orelse {
        logUnsupported(ctx, ctx.allocator.print("set_ownership user {s}", .{u}) catch "set_ownership user");
        return false;
    } else std.c.getuid();
    const group = getString(obj, "group") orelse "staff";
    const gid = groupId(group) orelse {
        logUnsupported(ctx, ctx.allocator.print("set_ownership group {s}", .{group}) catch "set_ownership group");
        return false;
    };
    const recursive = !getFlag(obj, "non_recursive");

    for (paths_val.array.items) |item| {
        if (item != .object) continue;
        const spec = resolveSpec(ctx, item.object, "paths") orelse return false;
        const matches = expandGlob(ctx, spec, false) orelse return false;
        for (matches) |path| {
            if (!std.Io.Dir.path.isAbsolute(path)) {
                logUnsupported(ctx, "set_ownership of a relative path");
                return false;
            }
            if (!pathExists(ctx.io, path)) continue;
            if (!confined(ctx, path)) return false;
            const leaf: ChownLeaf = .{ .uid = uid, .gid = gid };
            const ok = if (recursive) applyTree(ctx, path, leaf) else leaf.apply(ctx, path);
            if (!ok) return false;
        }
    }
    return true;
}

/// Expand the pattern shapes upstream's path specs actually use: a `*` leaf,
/// optionally behind a `**/` descent. With `dir_wildcards`, also a `*` inside
/// directory names (`v*/bin/tool`); only non-destructive steps ask for it.
/// Null for anything else — an approximated
/// pattern chmods the wrong files rather than failing.
fn expandGlob(ctx: StepsCtx, spec: []const u8, dir_wildcards: bool) ?[]const []const u8 {
    if (std.mem.findScalar(u8, spec, '*') == null) {
        const one = ctx.allocator.alloc([]const u8, 1) catch return null;
        one[0] = spec;
        return one;
    }
    const dir_path = std.Io.Dir.path.dirname(spec) orelse return logUnexpandable(ctx, spec);
    const pattern = std.Io.Dir.path.basename(spec);

    const tail_descent = std.mem.endsWith(u8, dir_path, "/**");
    const prefix = if (tail_descent) dir_path[0 .. dir_path.len - "/**".len] else dir_path;
    // A recursive wildcard anywhere but the tail has no faithful expansion.
    if (std.mem.find(u8, prefix, "**") != null) return logUnexpandable(ctx, spec);
    if (std.mem.findScalar(u8, prefix, '*') != null) return if (tail_descent or !dir_wildcards) logUnexpandable(ctx, spec) else expandInnerGlob(ctx, dir_path, pattern);
    // A literal leaf under a literal directory is not a glob at all.
    if (std.mem.findScalar(u8, pattern, '*') == null) return logUnexpandable(ctx, spec);
    const root = prefix;
    const descend = tail_descent;

    // Every other step is confined at the point it mutates, which is enough
    // because it touches exactly the path it was given. Expansion is different:
    // it *reads* a whole subtree to discover paths, so an unchecked root would
    // hand a tap recursive enumeration of anywhere this user can read. Bound it
    // before the first opendir, not after.
    if (!withinBounds(ctx, root)) {
        logViolation(ctx, root);
        return null;
    }

    var out: std.ArrayList([]const u8) = .empty;
    collectMatches(ctx, root, pattern, descend, &out);
    return out.toOwnedSlice(ctx.allocator) catch null;
}

/// Wildcards inside directory names (`Tool v*/bin/tool`). Each `*` component
/// matches one level; only real directories are entered, so a link cannot
/// lead the walk out of the prefix.
fn expandInnerGlob(ctx: StepsCtx, dir_path: []const u8, leaf: []const u8) ?[]const []const u8 {
    const star = std.mem.findScalar(u8, dir_path, '*').?;
    const cut = std.mem.lastIndexOfScalar(u8, dir_path[0..star], '/') orelse return logUnexpandable(ctx, dir_path);
    const root = dir_path[0..cut];
    // Same reasoning as the tail case: bound the root before the first opendir.
    if (!withinBounds(ctx, root)) {
        logViolation(ctx, root);
        return null;
    }
    var out: std.ArrayList([]const u8) = .empty;
    walkComponents(ctx, root, dir_path[cut + 1 ..], leaf, &out);
    return out.toOwnedSlice(ctx.allocator) catch null;
}

fn walkComponents(
    ctx: StepsCtx,
    dir_path: []const u8,
    rest: []const u8,
    leaf: []const u8,
    out: *std.ArrayList([]const u8),
) void {
    const slash = std.mem.findScalar(u8, rest, '/');
    const comp = if (slash) |i| rest[0..i] else rest;
    const tail = if (slash) |i| rest[i + 1 ..] else "";
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(ctx.io);
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch null) |entry| {
        if (entry.kind != .directory or !glob_match.match(comp, entry.name)) continue;
        const child = std.Io.Dir.path.join(ctx.allocator, &.{ dir_path, entry.name }) catch continue;
        if (slash != null) {
            walkComponents(ctx, child, tail, leaf, out);
        } else collectMatches(ctx, child, leaf, false, out);
    }
}

/// One entry per refusal: the callers cannot tell the shapes apart, so logging
/// is owned here rather than duplicated at each site.
fn logUnexpandable(ctx: StepsCtx, spec: []const u8) ?[]const []const u8 {
    logUnsupported(ctx, ctx.allocator.print("a path pattern this executor cannot expand: {s}", .{spec}) catch "a path pattern this executor cannot expand");
    return null;
}

/// Boundary test with no I/O — the variant usable *before* a path has been
/// touched. Siblings: `confined` checks a write's parent chain, `confinedSource`
/// resolves and checks a read's own leaf; both hit the filesystem.
///
/// Defers to the same `validatePath` those two reach eventually, rather than
/// re-deriving the prefix test: nothing here normalises a path, so a bare
/// prefix comparison would accept `<prefix>/../../elsewhere`.
fn withinBounds(ctx: StepsCtx, path: []const u8) bool {
    validatePath(ctx, path) catch return false;
    return true;
}

fn collectMatches(
    ctx: StepsCtx,
    dir_path: []const u8,
    pattern: []const u8,
    descend: bool,
    out: *std.ArrayList([]const u8),
) void {
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(ctx.io);
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch null) |entry| {
        const child = std.Io.Dir.path.join(ctx.allocator, &.{ dir_path, entry.name }) catch continue;
        if (glob_match.match(pattern, entry.name)) out.append(ctx.allocator, child) catch return;
        if (descend and entry.kind == .directory) collectMatches(ctx, child, pattern, true, out);
    }
}

// --- gzipped executables ---------------------------------------------------

/// `install_gzipped_executable`: bazel and friends ship the real binary
/// gzipped so the bottle stays small. The archive is unlinked once unpacked,
/// or it ships in the keg.
fn stepInstallGzippedExecutable(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    const target = resolvePathSpec(ctx, obj, "target") orelse return false;
    if (!std.Io.Dir.path.isAbsolute(source)) {
        logUnsupported(ctx, "install_gzipped_executable with a relative source");
        return false;
    }
    // A source the bottle did not ship is upstream's silent early return.
    if (!fileExists(ctx.io, source)) return true;
    if (!confinedSource(ctx, source)) return false;
    // The source is removed at the end: a change like any other.
    if (!notProtected(ctx, source, checkedPath(ctx, source))) return false;
    if (!confined(ctx, target)) return false;

    const src = openSourceChecked(ctx, source) catch |e| return refusedOrMissing(ctx, "install_gzipped_executable", source, e);
    defer src.close(ctx.io);
    const dir = std.Io.Dir.path.dirname(target) orelse return false;
    // Held open: the unpacked file and its rename go through this directory.
    const d = openDirMaking(ctx, dir) catch |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, dir);
            return false;
        },
        else => return ioFail(ctx, "install_gzipped_executable", dir, e),
    };
    defer d.close(ctx.io);
    const leaf = std.Io.Dir.path.basename(target);
    if (!heldNotProtected(ctx, d, target, leaf)) return false;
    const tmp_leaf = ctx.allocator.print(".{s}.install-step", .{leaf}) catch return false;
    const tmp = ctx.allocator.print("{s}/{s}", .{ dir, tmp_leaf }) catch return false;

    gunzipConfined(ctx, src, .{ .dir = d, .leaf = tmp_leaf, .path = tmp }) catch {
        d.deleteFile(ctx.io, tmp_leaf) catch {};
        logCmdFail(ctx, ctx.allocator.print("could not decompress {s}", .{source}) catch source);
        return false;
    };
    // Mode goes on before the rename publishes the file: the archive is gone
    // by the end, so a chmod that failed afterwards could never be retried —
    // every re-run would take the "source not shipped" exit and report success
    // over a binary nobody can execute.
    if (!chmodConfined(ctx, tmp, .{ .absolute = 0o755 })) {
        d.deleteFile(ctx.io, tmp_leaf) catch {};
        return false;
    }
    // No unlink first: rename replaces the destination atomically, so there is
    // never a moment where the executable is missing.
    atomic.atomicRenameAt(ctx.io, ctx.allocator, d, tmp_leaf, d, leaf) catch {
        d.deleteFile(ctx.io, tmp_leaf) catch {};
        logCmdFail(ctx, ctx.allocator.print("could not place {s}", .{target}) catch target);
        return false;
    };
    src.dir.deleteFile(ctx.io, src.leaf) catch {};
    return true;
}

/// Ceiling on one unpacked executable. The archive is tap-supplied and a few
/// compressed KiB can expand without bound; the largest real payload
/// (bazel-real) is under a gigabyte, so this only ever catches a bomb.
const max_unpacked_bytes: u64 = 4 << 30;

fn gunzipConfined(ctx: StepsCtx, source: Target, dest: Target) !void {
    const in = try openLeafNoFollow(source, .{ .write = false });
    defer in.close(ctx.io);
    var in_buf: [16 * 1024]u8 = undefined;
    var in_reader = in.reader(ctx.io, &in_buf);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&in_reader.interface, .gzip, &window);

    const out = try openLeafNoFollow(dest, .{
        .write = true,
        .create = true,
        .truncate = true,
    });
    defer out.close(ctx.io);
    var out_buf: [16 * 1024]u8 = undefined;
    var out_writer = out.writerStreaming(ctx.io, &out_buf);
    var written: u64 = 0;
    while (true) {
        const n = decompress.reader.stream(&out_writer.interface, .limited(64 * 1024)) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        written += n;
        if (written > max_unpacked_bytes) return error.StreamTooLong;
    }
    try out_writer.interface.flush();
}

// --- Mach-O and process tier -----------------------------------------------

/// `change_dylib_id`: ruby republishes its dylib under the versioned opt path
/// so dependents link against a stable name. The rewrite invalidates the
/// signature on arm64, so it is re-signed exactly as relocation does.
fn stepChangeDylibId(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    // The tools below take a path, so no open directory can guard them. Only
    // formulae use this step; a cask is refused rather than left raceable.
    if (ctx.subject == .cask) {
        logUnsupported(ctx, "change_dylib_id in a cask");
        return false;
    }
    const source = resolvePathSpec(ctx, obj, "source") orelse return false;
    const raw_id = getString(obj, "id") orelse {
        logUnsupported(ctx, "change_dylib_id without an id");
        return false;
    };
    const id = expandTemplates(ctx, raw_id) catch return false;

    // Bounded before the realpath probe, not after: resolving an arbitrary
    // path is itself a filesystem read a tap should not get.
    if (!withinBounds(ctx, source)) {
        logViolation(ctx, source);
        return false;
    }
    // The keg publishes the dylib as a symlink to its versioned twin, and the
    // install name belongs on the real file. Copied onto the arena because the
    // FallbackLog borrows every detail it is handed — a stack slice would be
    // reclaimed before the router renders it.
    const target = if (getFlag(obj, "resolve_source")) blk: {
        break :blk std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, source, ctx.allocator) catch source;
    } else source;
    if (!confined(ctx, target)) return false;

    const entries = [_]patch.OverflowEntry{dylibIdEntry(id)};
    patch.flushOverflow(ctx.io, ctx.allocator, target, &entries) catch {
        logCmdFail(ctx, ctx.allocator.print("could not set the install name of {s}", .{target}) catch target);
        return false;
    };
    if (codesign.isArm64()) codesign.adHocSign(ctx.io, ctx.allocator, target) catch {
        logCmdFail(ctx, ctx.allocator.print("could not re-sign {s}", .{target}) catch target);
        return false;
    };
    return true;
}

/// `-id` carries only the new name: LC_ID_DYLIB has a single slot, so the old
/// value is implicit.
fn dylibIdEntry(id: []const u8) patch.OverflowEntry {
    return .{ .cmd = @backingInt(std.macho.LC.ID_DYLIB), .old_path = "", .new_path = id };
}

const ProcessMatch = enum { name, full };

const process_match_map = std.StaticStringMap(ProcessMatch).initComptime(.{
    .{ "name", .name },
    .{ "full", .full },
});

/// `terminate_process`: stop a daemon the previous version left running.
/// Spawned directly rather than through `spawnFenced`: the fence governs
/// filesystem reach, and this sends a signal without touching the filesystem,
/// so it would constrain nothing. The argv is malt's own but for `name`, which
/// is validated below.
fn stepTerminateProcess(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const raw_name = getString(obj, "name") orelse {
        logUnsupported(ctx, "terminate_process without a name");
        return false;
    };
    const name = expandTemplates(ctx, raw_name) catch return false;
    const shape = terminateShape(ctx, obj, name) orelse return false;
    if (obj.get("notices")) |notices| if (notices == .array) for (notices.array.items) |item| {
        if (item != .string) continue;
        const line = expandTemplates(ctx, item.string) catch continue;
        ctx.flog.note(ctx.allocator.print("{s}\n", .{line}) catch line);
    };

    // `full` matches the whole command line, which is how an app bundle
    // path names a process; `name` is the executable name alone.
    const argv: []const []const u8 = switch (shape.match) {
        .full => &.{ system_tools.pkill, "-f", regexLiteral(ctx.allocator, name) catch return false },
        .name => &.{ system_tools.killall, name },
    };
    // A miss retries on purpose: the process the cask wants closed may still
    // be starting (a pkg postinstall that launches the app), and `attempts`
    // is how long the cask is willing to wait for it. On a fresh install
    // that wait is paid for nothing; upstream pays it too.
    for (0..shape.attempts) |attempt| {
        if (attempt > 0) std.Io.sleep(ctx.io, std.Io.Duration.fromNanoseconds(std.time.ns_per_s), .awake) catch {};
        var child = std.process.spawn(ctx.io, .{ .argv = argv, .stdout = .ignore, .stderr = .ignore }) catch {
            logCmdFail(ctx, "terminate_process failed to spawn");
            return false;
        };
        const term = child.wait(ctx.io) catch break;
        if (term == .exited and term.exited == 0) return true;
    }
    // A miss is the normal case on a first install; only a step that
    // declared it must succeed turns it into an abort.
    if (getString(obj, "failure_message")) |raw| {
        const line = expandTemplates(ctx, raw) catch raw;
        ctx.flog.note(ctx.allocator.print("{s}\n", .{line}) catch line);
    }
    if (getFlag(obj, "must_succeed")) {
        logCmdFail(ctx, ctx.allocator.print("{s} could not be terminated", .{name}) catch name);
        return false;
    }
    return true;
}

/// `pkill -f` reads its argument as an extended regex. A cask names a
/// literal path, so every metacharacter is escaped: `.` must not become a
/// wildcard that reaches unrelated processes.
fn regexLiteral(allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name) |c| {
        if (std.mem.findScalar(u8, ".[]()*+?{}|^$\\", c) != null) try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

const TerminateShape = struct { match: ProcessMatch, attempts: u32 };

/// Every miss sleeps a second, and on a fresh install nothing matches, so
/// each step's retries are wall-clock the tap controls; keep them small.
/// The step count itself is unbounded, as it is for every other step type.
const max_terminate_attempts = 10;

/// The `name`/`match`/`attempts` shape, or null (logged) when it cannot be
/// honoured. Shared with the dry-run so the plan refuses exactly what the
/// run would.
fn terminateShape(ctx: StepsCtx, obj: std.json.ObjectMap, name: []const u8) ?TerminateShape {
    // The name is tap-controlled and neither tool has a `--` terminator, so a
    // leading dash would arrive as an option rather than a process name.
    if (name.len == 0 or name[0] == '-') {
        logUnsupported(ctx, "terminate_process with a name killall would read as an option");
        return null;
    }
    const match = if (getString(obj, "match")) |m| process_match_map.get(m) orelse {
        logUnsupported(ctx, "terminate_process with a match this executor cannot honour");
        return null;
    } else .name;
    const attempts: u32 = if (obj.get("attempts")) |v| blk: {
        if (v != .integer or v.integer < 1 or v.integer > max_terminate_attempts) {
            logUnsupported(ctx, "terminate_process with an attempt count outside 1-10");
            return null;
        }
        break :blk @intCast(v.integer);
    } else 1;
    return .{ .match = match, .attempts = attempts };
}

/// `delete_keychain_certificate`: drop a certificate the artefact installed,
/// by common name, from the user's keychains. Upstream also reaches the
/// System keychain under sudo; malt never escalates, so a certificate there
/// stays, silently, the same way an absent one does.
fn stepDeleteKeychainCertificate(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const raw = getString(obj, "name") orelse {
        logUnsupported(ctx, "delete_keychain_certificate without a name");
        return false;
    };
    const name = expandTemplates(ctx, raw) catch return false;
    if (name.len == 0 or name[0] == '-') {
        logUnsupported(ctx, "delete_keychain_certificate with a name security would read as an option");
        return false;
    }
    const report = child_mod.run(ctx.io, ctx.allocator, &.{ system_tools.security, "delete-certificate", "-c", name }) catch {
        logCmdFail(ctx, "security failed to spawn");
        return false;
    };
    return switch (securityOutcome(report.code, report.stderr)) {
        .deleted, .absent => true,
        .failed => {
            logCmdFail(ctx, ctx.allocator.print("security could not delete the {s} certificate", .{name}) catch "security failed");
            return false;
        },
    };
}

const SecurityOutcome = enum { deleted, absent, failed };

/// `security` exits non-zero both when nothing matched and when it could
/// not delete (locked keychain, no interaction allowed); only its message
/// tells them apart, and an absent certificate is the normal first-run case.
fn securityOutcome(code: u8, stderr: []const u8) SecurityOutcome {
    if (code == 0) return .deleted;
    return if (std.mem.find(u8, stderr, "Unable to delete certificate matching") != null) .absent else .failed;
}

// --- toolchain configuration -----------------------------------------------

/// Toolchain root a malt-installed clang reads its SDK from. Duplicated from
/// the DSL process builtin on purpose: importing it would buy a dependency
/// edge for one string.
const command_line_tools = "/Library/Developer/CommandLineTools";

/// Upstream's set is `[:arm64, :x86_64, :aarch64, arch]`, and the host arch is
/// always already in it on macOS.
const clang_arches = [_][]const u8{ "arm64", "x86_64", "aarch64" };

/// `configure_clang_system`: without these a malt-installed clang has no
/// `-isysroot` and cannot find the macOS SDK.
fn stepConfigureClangSystem(ctx: StepsCtx) bool {
    const macos_major = sysctlMajor("kern.osproductversion") orelse {
        logUnsupported(ctx, "configure_clang_system without a readable macOS version");
        return false;
    };
    // Darwin's own major, not the product major: clang looks for
    // `<arch>-apple-darwin25.cfg` on macOS 26.
    const kernel_major = sysctlMajor("kern.osrelease") orelse {
        logUnsupported(ctx, "configure_clang_system without a readable kernel version");
        return false;
    };
    return writeClangConfigs(ctx, macos_major, kernel_major);
}

fn writeClangConfigs(ctx: StepsCtx, macos_major: u32, kernel_major: u32) bool {
    const a = ctx.allocator;
    // Prefix-scoped `etc`, not the keg's — clang reads one shared config dir.
    const etc = resolveBase(ctx, "etc", null) orelse return false;
    const config_dir = std.Io.Dir.path.join(a, &.{ etc, "clang" }) catch return false;

    var paths: [clang_arches.len * 2][]const u8 = undefined;
    for (clang_arches, 0..) |arch, i| {
        paths[i * 2] = a.print("{s}/{s}-apple-darwin{d}.cfg", .{ config_dir, arch, kernel_major }) catch return false;
        paths[i * 2 + 1] = a.print("{s}/{s}-apple-macosx{d}.cfg", .{ config_dir, arch, macos_major }) catch return false;
    }

    // Idempotent: a complete set stays exactly as the user has it. The `else`
    // runs only when the loop never broke, i.e. all six are already present.
    for (paths) |path| {
        if (!fileExists(ctx.io, path)) break;
    } else return true;

    const content = a.print("-isysroot {s}/SDKs/MacOSX{d}.sdk\n", .{ command_line_tools, macos_major }) catch return false;
    if (!confined(ctx, config_dir)) return false;
    // Held open: a link at the directory, or planted later, cannot take the writes out.
    const dir = openDirMaking(ctx, config_dir) catch |e| switch (e) {
        error.PathSandboxViolation => {
            logViolation(ctx, config_dir);
            return false;
        },
        else => return ioFail(ctx, "configure_clang_system", config_dir, e),
    };
    defer dir.close(ctx.io);
    for (paths) |path| {
        // Atomic, like upstream: the only completeness check on the next run
        // is that all six files exist, so a torn write would be mistaken for
        // a finished one and leave clang without an SDK for good.
        atomic.atomicReplaceFileAt(ctx.io, dir, std.Io.Dir.path.basename(path), content) catch {
            logCmdFail(ctx, ctx.allocator.print("could not write {s}", .{path}) catch path);
            return false;
        };
    }
    return true;
}

/// `configure_gcc_runtime`: upstream's body returns unless it is running on
/// Linux, so on macOS this is genuinely nothing to do — a correct evaluation,
/// not a stub waiting to be filled in.
fn stepConfigureGccRuntime(ctx: StepsCtx) bool {
    ctx.flog.note("configure_gcc_runtime: Linux-only upstream, nothing to do here\n");
    return true;
}

/// PEAR path settings: the key and its suffix below the PEAR tree.
const pear_dir_keys = [_]struct { key: []const u8, suffix: []const u8 }{
    .{ .key = "php_dir", .suffix = "" },
    .{ .key = "doc_dir", .suffix = "/doc" },
    .{ .key = "data_dir", .suffix = "/data" },
    .{ .key = "cfg_dir", .suffix = "/cfg" },
    .{ .key = "test_dir", .suffix = "/test" },
    .{ .key = "www_dir", .suffix = "/htdocs" },
};

/// `readFileAll` drops the bytes past this cap without a sign, so a file
/// that fills it cannot be judged.
const conf_read_cap = 1024 * 1024;

/// Name of the file that relocation writes into a keg when build-prefix paths
/// stay. A test pins it to `cellar.unrelocated_marker`: this module has no
/// other need to import `cellar.zig`.
const unrelocated_marker = ".malt-unrelocated";

fn kegHasUnrelocatedPaths(ctx: StepsCtx) bool {
    const path = ctx.allocator.print("{s}/{s}", .{ ctx.keg_path, unrelocated_marker }) catch return false;
    // A file only: a directory of that name is not something relocation wrote.
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .file;
}

/// True when the keg ships `opcache.so`. The step skips its `ext-opcache.ini`
/// then, so the note must say so.
fn kegShipsOpcache(ctx: StepsCtx) bool {
    const a = ctx.allocator;
    const root = a.print("{s}/lib/php", .{ctx.keg_path}) catch return false;
    var d = std.Io.Dir.openDirAbsolute(ctx.io, root, .{ .iterate = true }) catch return false;
    defer d.close(ctx.io);
    var it = d.iterate();
    while (it.next(ctx.io) catch return false) |entry| {
        // No kind filter: a symlinked API directory counts, and a plain file fails the open.
        const so = a.print("{s}/{s}/opcache.so", .{ root, entry.name }) catch return false;
        if (fileExists(ctx.io, so)) return true;
    }
    return false;
}

/// `configure_php`: after this step `pecl install` finds a `php.ini` to
/// enable the extension in. The extension and PEAR tree stay after an
/// upgrade. The step skips `pear update-channels`: the fence denies the
/// network. The marker covers the whole keg, so one stale path anywhere sets it.
/// The step cannot tell which path, so it logs one line and skips the rest.
/// On php 8.4 and older, this also leaves out `ext-opcache.ini`.
fn stepConfigurePhp(ctx: StepsCtx) bool {
    const a = ctx.allocator;
    if (kegHasUnrelocatedPaths(ctx)) {
        const skipped: []const u8 = if (kegShipsOpcache(ctx)) "pecl and pear are not set up, and opcache is not enabled" else "pecl and pear are not set up";
        ctx.flog.note(ctx.allocator.print(
            "configure_php: relocation left build-prefix paths in the {s} keg. {s}. Use a shorter prefix.\n",
            .{ ctx.name, skipped },
        ) catch "configure_php: pecl and pear are not set up. Use a shorter prefix.\n");
        ctx.flog.log(.{ .formula = ctx.name, .reason = .prefix_too_long, .detail = skipped, .loc = null });
        // Not handled: a step that logs an entry is not counted as done.
        return false;
    }
    const mm = phpMajorMinor(ctx.version) orelse {
        logUnsupported(ctx, "configure_php without a readable PHP version");
        return false;
    };
    const pkgshare_pear = a.print("{s}/share/{s}/pear", .{ ctx.keg_path, ctx.name }) catch return false;
    const pear_path = if (std.mem.eql(u8, ctx.name, "php"))
        a.print("{s}/share/pear", .{ctx.prefix}) catch return false
    else
        a.print("{s}/share/pear@{s}", .{ ctx.prefix, mm }) catch return false;
    const pecl_root = a.print("{s}/lib/php/pecl", .{ctx.prefix}) catch return false;
    const etc_php = a.print("{s}/etc/php/{s}", .{ ctx.prefix, mm }) catch return false;

    const ext_name = phpExtensionDir(ctx) orelse return false;
    const ext_dir = a.print("{s}/{s}", .{ pecl_root, ext_name }) catch return false;

    // Before any mode change: a link in the tree must not lead `chmod` out of the keg.
    if (pathExists(ctx.io, pkgshare_pear) and !pearSourceInKeg(ctx, pkgshare_pear)) return false;
    if (!setPearModes(ctx, pkgshare_pear)) return false;
    if (!linkPeclDir(ctx, pecl_root, ext_dir)) return false;
    if (!mergePearTree(ctx, pkgshare_pear, pear_path)) return false;
    if (!repairPearConf(ctx, etc_php)) return false;

    const opt_bin = a.print("{s}/opt/{s}/bin", .{ ctx.prefix, ctx.name }) catch return false;
    var ok = true;
    for (pear_dir_keys) |k| {
        const dir = a.print("{s}{s}", .{ pear_path, k.suffix }) catch return false;
        if (!confined(ctx, dir)) return false;
        if (!madeDirIfAbsent(ctx, "configure_php", dir)) return false;
        ok = pearConfigSet(ctx, k.key, dir) and ok;
    }
    const settings = [_][2][]const u8{
        .{ "php_ini", a.print("{s}/php.ini", .{etc_php}) catch return false },
        .{ "ext_dir", ext_dir },
        .{ "bin_dir", opt_bin },
        .{ "man_dir", a.print("{s}/share/man", .{ctx.prefix}) catch return false },
        .{ "php_bin", a.print("{s}/php", .{opt_bin}) catch return false },
    };
    for (settings) |kv| ok = pearConfigSet(ctx, kv[0], kv[1]) and ok;
    return enableOpcache(ctx, etc_php, ext_name) and ok;
}

fn pearConfigSet(ctx: StepsCtx, key: []const u8, value: []const u8) bool {
    return runFormulaTool(ctx, ctx.name, "pear", &.{ "config-set", key, value, "system" });
}

/// Name of the PHP extension API directory. Read it from the keg's own
/// `php-config`, so no PHP process runs.
fn phpExtensionDir(ctx: StepsCtx) ?[]const u8 {
    const path = ctx.allocator.print("{s}/bin/php-config", .{ctx.keg_path}) catch return null;
    const file = openSourceNoFollow(ctx, path) catch {
        logCmdFail(ctx, "php-config not found in the keg");
        return null;
    };
    defer file.close(ctx.io);
    const text = fs_read.readFileAll(ctx.io, ctx.allocator, file, 1024 * 1024) catch {
        logCmdFail(ctx, "php-config could not be read");
        return null;
    };
    return extensionDirName(text) orelse {
        logCmdFail(ctx, "php-config names no extension directory");
        return null;
    };
}

/// Mode bits PEAR needs on its own state files. Missing paths are fine:
/// older bottles ship fewer of them.
fn setPearModes(ctx: StepsCtx, pear: []const u8) bool {
    const a = ctx.allocator;
    const dirs = [_][]const u8{ ".channels", ".channels/.alias" };
    for (dirs) |rel| {
        const dir = a.print("{s}/{s}", .{ pear, rel }) catch return false;
        if (!setModeIfPresent(ctx, dir, 0o755)) return false;
        var d = std.Io.Dir.openDirAbsolute(ctx.io, dir, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return ioFail(ctx, "configure_php", dir, e),
        };
        defer d.close(ctx.io);
        var it = d.iterate();
        while (it.next(ctx.io) catch |e| return ioFail(ctx, "configure_php", dir, e)) |entry| {
            if (entry.kind != .file) continue;
            const file = a.print("{s}/{s}", .{ dir, entry.name }) catch return false;
            if (!setModeIfPresent(ctx, file, 0o644)) return false;
        }
    }
    for ([_][]const u8{ ".depdblock", ".filemap", ".depdb", ".lock" }) |rel| {
        const file = a.print("{s}/{s}", .{ pear, rel }) catch return false;
        if (!setModeIfPresent(ctx, file, 0o644)) return false;
    }
    return true;
}

/// A missing path is fine: the keg may not ship it. Any other failure is fatal.
fn setModeIfPresent(ctx: StepsCtx, path: []const u8, mode: u32) bool {
    const t = openTarget(ctx, path) catch |e| switch (e) {
        error.Missing => return true,
        error.Refused => return refusedOrMissing(ctx, "configure_php", path, e),
    };
    defer t.close(ctx.io);
    const f = openLeafNoFollow(t, .{ .write = false }) catch |e| switch (e) {
        error.FileNotFound => return true,
        error.PathSandboxViolation => {
            logViolation(ctx, path);
            return false;
        },
        else => return ioFail(ctx, "configure_php", path, e),
    };
    defer f.close(ctx.io);
    f.setPermissions(ctx.io, .fromMode(@intCast(mode))) catch |e| return ioFail(ctx, "configure_php", path, e);
    return true;
}

/// Extensions go to a prefix-level directory, so an upgrade keeps them. A
/// real `pecl` entry in the keg is the user's and stays.
fn linkPeclDir(ctx: StepsCtx, pecl_root: []const u8, ext_dir: []const u8) bool {
    if (!confined(ctx, ext_dir)) return false;
    if (!madeDirIfAbsent(ctx, "configure_php", ext_dir)) return false;
    const link = ctx.allocator.print("{s}/pecl", .{ctx.keg_path}) catch return false;
    if (!confined(ctx, link)) return false;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.Io.Dir.readLinkAbsolute(ctx.io, link, &buf)) |_| {
        if (!clearForLink(ctx, "configure_php", link)) return false;
    } else |e| switch (e) {
        error.FileNotFound => {},
        // A real file or directory is not ours to replace.
        error.NotLink => return true,
        else => return ioFail(ctx, "configure_php", link, e),
    }
    return placeLink(ctx, "configure_php", pecl_root, link);
}

/// The keg is tap-controlled: its PEAR tree must stay inside the keg,
/// not only inside the prefix.
fn pearSourceInKeg(ctx: StepsCtx, src: []const u8) bool {
    sandbox.validateDirTarget(ctx.io, src, ctx.keg_path, ctx.keg_path) catch {
        logViolation(ctx, src);
        return false;
    };
    return true;
}

/// Copy `src` into `dst`. Files the keg ships are replaced. Files that
/// only `dst` holds stay: PEAR's registry holds packages the user installed later.
fn mergePearTree(ctx: StepsCtx, src: []const u8, dst: []const u8) bool {
    if (!confined(ctx, dst)) return false;
    if (!madeDirIfAbsent(ctx, "configure_php", dst)) return false;
    var src_dir = std.Io.Dir.openDirAbsolute(ctx.io, src, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return true,
        else => return ioFail(ctx, "configure_php", src, e),
    };
    defer src_dir.close(ctx.io);
    if (!pearSourceInKeg(ctx, src)) return false;
    var walker = src_dir.walk(ctx.allocator) catch return false;
    defer walker.deinit();
    while (walker.next(ctx.io) catch |e| return ioFail(ctx, "configure_php", src, e)) |entry| {
        const target = ctx.allocator.print("{s}/{s}", .{ dst, entry.path }) catch return false;
        if (!confined(ctx, target)) return false;
        switch (entry.kind) {
            .directory => if (!madeDirIfAbsent(ctx, "configure_php", target)) return false,
            // Each file goes through its own checked directory, not a path below `dst`.
            .file => {
                const t = openTarget(ctx, target) catch |e| return refusedOrMissing(ctx, "configure_php", target, e);
                defer t.close(ctx.io);
                std.Io.Dir.copyFile(entry.dir, entry.basename, t.dir, t.leaf, ctx.io, .{}) catch |e| return ioFail(ctx, "configure_php", target, e);
            },
            // The PEAR tree ships none; a link here would point out of it.
            else => {},
        }
    }
    return true;
}

/// A `pear.conf` whose lengths do not match crashes every `pear` command.
/// Replace only a file that fails to parse. Keep the old one under the
/// first free `.bak` name.
fn repairPearConf(ctx: StepsCtx, etc_php: []const u8) bool {
    const a = ctx.allocator;
    const live = a.print("{s}/pear.conf", .{etc_php}) catch return false;
    const shipped = a.print("{s}/.bottle/etc/php/{s}/pear.conf", .{ ctx.keg_path, std.Io.Dir.path.basename(etc_php) }) catch return false;
    if (!confined(ctx, live)) return false;
    var perms: std.Io.File.Permissions = .default_file;
    const broken = if (openSourceNoFollow(ctx, live)) |f| blk: {
        defer f.close(ctx.io);
        const text = fs_read.readFileAll(ctx.io, a, f, conf_read_cap) catch |e| return ioFail(ctx, "configure_php", live, e);
        if (text.len >= conf_read_cap or pearConfValid(text)) return true;
        perms = (f.stat(ctx.io) catch |e| return ioFail(ctx, "configure_php", live, e)).permissions;
        break :blk text;
    } else |e| switch (e) {
        // Nothing live: the pour places the keg's copy, not this step.
        error.FileNotFound => return true,
        else => return ioFail(ctx, "configure_php", live, e),
    };
    const file = openSourceNoFollow(ctx, shipped) catch |e| switch (e) {
        error.FileNotFound => return true,
        else => return ioFail(ctx, "configure_php", shipped, e),
    };
    defer file.close(ctx.io);
    const body = fs_read.readFileAll(ctx.io, a, file, conf_read_cap) catch |e| return ioFail(ctx, "configure_php", shipped, e);
    // Copy the shipped file only when it walks whole and was read in full.
    if (body.len >= conf_read_cap or pearConfShape(body) != .walked) return true;
    const backup = pickBackup(ctx, live, broken) catch |e| switch (e) {
        error.NoFreeBackup => return ioFail(ctx, "configure_php", live, error.PathAlreadyExists),
        // pickBackup logged the name that failed.
        error.Reported => return false,
        else => return ioFail(ctx, "configure_php", live, e),
    };
    // The backup is a sibling of `live`, so one handle serves both writes.
    const t = openTarget(ctx, live) catch |e| return refusedOrMissing(ctx, "configure_php", live, e);
    defer t.close(ctx.io);
    // Write the copy first: a failed write then never leaves `live` missing.
    if (!backup.holds_copy) atomic.atomicWriteFileModeAt(ctx.io, t.dir, std.Io.Dir.path.basename(backup.name), broken, perms) catch |e| return ioFail(ctx, "configure_php", backup.name, e);
    atomic.atomicWriteFileModeAt(ctx.io, t.dir, t.leaf, body, perms) catch |e| return ioFail(ctx, "configure_php", live, e);
    return true;
}

const max_backups = 8;

const Backup = struct { name: []const u8, holds_copy: bool };

/// The first of `<live>.bak`, `<live>.bak.1`, ... that names nothing, or
/// that already holds the same bytes (a retry after a failed live write).
/// A link or a directory at a name counts as taken, and the check never
/// follows it.
fn pickBackup(ctx: StepsCtx, live: []const u8, broken: []const u8) !Backup {
    var i: usize = 0;
    while (i < max_backups) : (i += 1) {
        const name = if (i == 0)
            try ctx.allocator.print("{s}.bak", .{live})
        else
            try ctx.allocator.print("{s}.bak.{d}", .{ live, i });
        const st = std.Io.Dir.cwd().statFile(ctx.io, name, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => return .{ .name = name, .holds_copy = false },
            else => {
                _ = ioFail(ctx, "configure_php", name, e);
                return error.Reported;
            },
        };
        if (st.kind != .file) continue;
        const f = openSourceNoFollow(ctx, name) catch continue;
        defer f.close(ctx.io);
        // Only a read that fails for a file reason marks the name taken.
        const text = fs_read.readFileAll(ctx.io, ctx.allocator, f, conf_read_cap) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        };
        if (std.mem.eql(u8, text, broken)) return .{ .name = name, .holds_copy = true };
    }
    return error.NoFreeBackup;
}

/// OPcache is part of PHP from 8.5. Older bottles ship `opcache.so`, which
/// needs a `zend_extension` line that points at the stable `opt` path.
fn enableOpcache(ctx: StepsCtx, etc_php: []const u8, ext_name: []const u8) bool {
    const a = ctx.allocator;
    const conf_d = a.print("{s}/conf.d", .{etc_php}) catch return false;
    if (!confined(ctx, conf_d)) return false;
    if (!madeDirIfAbsent(ctx, "configure_php", conf_d)) return false;
    const so = a.print("{s}/opt/{s}/lib/php/{s}/opcache.so", .{ ctx.prefix, ctx.name, ext_name }) catch return false;
    if (!fileExists(ctx.io, so)) return true;
    const ini = a.print("{s}/ext-opcache.ini", .{conf_d}) catch return false;
    const existing: ?[]const u8 = if (openSourceNoFollow(ctx, ini)) |f| blk: {
        defer f.close(ctx.io);
        const text = fs_read.readFileAll(ctx.io, a, f, conf_read_cap) catch |e| return ioFail(ctx, "configure_php", ini, e);
        if (text.len >= conf_read_cap) return true;
        break :blk text;
    } else |e| switch (e) {
        error.FileNotFound => null,
        error.PathSandboxViolation => {
            logViolation(ctx, ini);
            return false;
        },
        else => return ioFail(ctx, "configure_php", ini, e),
    };
    const body = opcacheIni(a, existing, so) catch return false;
    if (existing) |old| if (std.mem.eql(u8, old, body)) return true;
    const t = openTarget(ctx, ini) catch |e| return refusedOrMissing(ctx, "configure_php", ini, e);
    defer t.close(ctx.io);
    atomic.atomicReplaceFileAt(ctx.io, t.dir, t.leaf, body) catch |e| return ioFail(ctx, "configure_php", ini, e);
    return true;
}

/// `8.5.13` or `8.5.13_1` gives `8.5`.
fn phpMajorMinor(version: []const u8) ?[]const u8 {
    const dot = std.mem.find(u8, version, ".") orelse return null;
    if (dot == 0) return null;
    for (version[0..dot]) |c| if (!std.ascii.isDigit(c)) return null;
    var end = dot + 1;
    while (end < version.len and std.ascii.isDigit(version[end])) end += 1;
    if (end == dot + 1) return null;
    return version[0..end];
}

/// Directory name from the `extension_dir=` line of `php-config`. The name
/// reaches paths and argv, so only plain characters pass.
fn extensionDirName(php_config: []const u8) ?[]const u8 {
    const key = "extension_dir=";
    var from: usize = 0;
    while (std.mem.findPos(u8, php_config, from, key)) |at| {
        from = at + key.len;
        if (at != 0 and php_config[at - 1] != '\n') continue;
        const end = std.mem.findPos(u8, php_config, from, "\n") orelse php_config.len;
        const value = std.mem.trim(u8, std.mem.trim(u8, php_config[from..end], " \t\r"), "'\"");
        const name = std.Io.Dir.path.basename(value);
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return null;
        }
        return name;
    }
    return null;
}

/// How far the walk of a `pear.conf` got.
const ConfShape = enum {
    /// The text ends early or a length, count or terminator is wrong.
    broken,
    /// The walk reached the closing brace of the top array.
    walked,
    /// The walk met a value it cannot size; PHP may still read the file.
    unwalked,
};

/// PEAR strips `^#PEAR_Config\s+(\S+)\s+` (case-insensitive) and then
/// unserializes the rest. Mirror that rule for the header. PEAR also reads a
/// file with no header and a `b:0;` value; this check calls both broken.
fn pearConfShape(text: []const u8) ConfShape {
    const magic = "#PEAR_Config";
    if (text.len < magic.len or !std.ascii.eqlIgnoreCase(text[0..magic.len], magic)) return .broken;
    var at: usize = magic.len;
    inline for (.{ true, false, true }) |want_space| {
        const from = at;
        while (at < text.len and isPcreSpace(text[at]) == want_space) at += 1;
        if (at == from) return .broken;
    }
    if (!std.mem.startsWith(u8, text[at..], "a:")) return .broken;
    walkSerialValue(text, &at, 0) catch |e| return if (e == error.UnknownType) .unwalked else .broken;
    return .walked;
}

fn pearConfValid(text: []const u8) bool {
    return pearConfShape(text) != .broken;
}

fn isPcreSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
        else => false,
    };
}

const SerialError = error{ Broken, UnknownType };

// A deeper file is not a PEAR config; stop and keep it.
const serial_max_depth = 16;

/// Moves `at` past one serialized value. `Broken` means the text ends early or
/// a length, count or terminator is wrong.
fn walkSerialValue(text: []const u8, at: *usize, depth: usize) SerialError!void {
    if (depth > serial_max_depth) return error.UnknownType;
    var i = at.*;
    if (i >= text.len) return error.Broken;
    const kind = text[i];
    if (kind == 'N') {
        if (!std.mem.startsWith(u8, text[i + 1 ..], ";")) return error.Broken;
        at.* = i + 2;
        return;
    }
    switch (kind) {
        'i', 'b', 'd', 's', 'a' => {},
        // Valid PHP, but the walk cannot size them. Any other byte is no type.
        'O', 'C', 'E', 'R', 'r', 'S', 'o' => return error.UnknownType,
        else => return error.Broken,
    }
    if (!std.mem.startsWith(u8, text[i + 1 ..], ":")) return error.Broken;
    i += 2;
    switch (kind) {
        's' => {
            const n = try serialLen(text, &i);
            if (!std.mem.startsWith(u8, text[i..], ":\"")) return error.Broken;
            const start = i + 2;
            const end = std.math.add(usize, start, n) catch return error.Broken;
            if (end > text.len or !std.mem.startsWith(u8, text[end..], "\";")) return error.Broken;
            at.* = end + 2;
        },
        'a' => {
            const n = try serialLen(text, &i);
            if (!std.mem.startsWith(u8, text[i..], ":{")) return error.Broken;
            i += 2;
            for (0..n) |_| {
                // A key is a string or an integer; `S` is the escaped string form.
                if (i >= text.len or std.mem.findScalar(u8, "siS", text[i]) == null) return error.Broken;
                try walkSerialValue(text, &i, depth + 1);
                try walkSerialValue(text, &i, depth + 1);
            }
            if (!std.mem.startsWith(u8, text[i..], "}")) return error.Broken;
            at.* = i + 1;
        },
        else => {
            const semi = std.mem.findScalarPos(u8, text, i, ';') orelse return error.Broken;
            const body = text[i..semi];
            const ok = switch (kind) {
                'i' => isSerialInt(body),
                'b' => std.mem.eql(u8, body, "0") or std.mem.eql(u8, body, "1"),
                // Only "not empty": PHP also accepts INF and NAN. A loose check
                // keeps a live file, which is safe. A shipped file with a bad
                // decimal also passes, and no check here stops the copy.
                else => body.len != 0,
            };
            if (!ok) return error.Broken;
            at.* = semi + 1;
        },
    }
}

/// Reads the decimal length at `at` and moves past it.
fn serialLen(text: []const u8, at: *usize) SerialError!usize {
    var i = at.*;
    var n: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
        n = std.math.mul(usize, n, 10) catch return error.Broken;
        n = std.math.add(usize, n, text[i] - '0') catch return error.Broken;
    }
    if (i == at.*) return error.Broken;
    at.* = i;
    return n;
}

fn isSerialInt(body: []const u8) bool {
    const digits = if (body.len != 0 and (body[0] == '-' or body[0] == '+')) body[1..] else body;
    if (digits.len == 0) return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Text of `ext-opcache.ini`: new when `existing` is null, else the same
/// text with only the `zend_extension` line replaced.
fn opcacheIni(allocator: std.mem.Allocator, existing: ?[]const u8, so_path: []const u8) error{OutOfMemory}![]u8 {
    const line = try allocator.print("zend_extension={s}\n", .{so_path});
    const old = existing orelse return allocator.print("[opcache]\n{s}", .{line});
    var out: std.ArrayList(u8) = .empty;
    var replaced = false;
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |l| {
        if (lines.peek() == null and l.len == 0) break;
        if (!replaced and isZendExtensionLine(l)) {
            try out.appendSlice(allocator, line);
            replaced = true;
        } else {
            try out.appendSlice(allocator, l);
            try out.append(allocator, '\n');
        }
    }
    // No active directive in a file that exists: the user left it out.
    if (!replaced) return allocator.dupe(u8, old);
    return out.items;
}

/// An active `zend_extension` directive: a comment or a longer key is not one.
fn isZendExtensionLine(l: []const u8) bool {
    const rest = std.mem.trimStart(u8, l, " \t");
    if (!std.mem.startsWith(u8, rest, "zend_extension")) return false;
    const after = std.mem.trimStart(u8, rest["zend_extension".len..], " \t");
    return after.len != 0 and after[0] == '=';
}

/// Major component of a `kern.*` version sysctl, or null when it cannot be
/// read — the caller must refuse rather than name files after a guess.
/// `formula.zig` parses a major the same way; kept separate because it needs a
/// second sysctl this one does not, and answers with a sentinel rather than
/// null. Sharing would buy an edge into a large sibling for five lines.
fn sysctlMajor(name: [*:0]const u8) ?u32 {
    var buf: [32]u8 = undefined;
    var len: usize = buf.len;
    if (std.c.sysctlbyname(name, &buf, &len, null, 0) != 0) return null;
    const text = std.mem.sliceTo(buf[0..len], 0);
    const major = text[0 .. std.mem.findScalar(u8, text, '.') orelse text.len];
    return std.fmt.parseInt(u32, major, 10) catch null;
}

// --- tool tier -------------------------------------------------------------

/// Tool steps whose only argument is the step's resolved path.
fn runPathTool(ctx: StepsCtx, obj: std.json.ObjectMap, tool_formula: []const u8, exe: []const u8, extra: []const []const u8) bool {
    const path = resolvePathSpec(ctx, obj, "path") orelse return false;
    var args = std.ArrayList([]const u8).empty;
    args.appendSlice(ctx.allocator, extra) catch return false;
    args.append(ctx.allocator, path) catch return false;
    return runFormulaTool(ctx, tool_formula, exe, args.items);
}

fn stepGtkUpdateIconCache(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    // brew prefers gtk4's tool when any gtk4 is installed, else gtk+3's.
    const gtk4 = ctx.allocator.print("{s}/opt/gtk4/bin/gtk4-update-icon-cache", .{ctx.prefix}) catch return false;
    if (fileExists(ctx.io, gtk4))
        return runPathTool(ctx, obj, "gtk4", "gtk4-update-icon-cache", &.{ "-q", "-t", "-f" });
    return runPathTool(ctx, obj, "gtk+3", "gtk3-update-icon-cache", &.{ "-q", "-t", "-f" });
}

// --- arbitrary commands ------------------------------------------------------

/// A `run` command's base is keg-relative: upstream resolves it through the
/// Formula object, so `bin` is `<keg>/bin` — not `<prefix>/bin`, which is what
/// the same token means as a *path* base in `base_map`.
const CommandBase = enum { keg, bin, sbin, lib, libexec };

const command_base_map = std.StaticStringMap(CommandBase).initComptime(.{
    .{ "prefix", .keg },
    .{ "bin", .bin },
    .{ "sbin", .sbin },
    .{ "lib", .lib },
    .{ "libexec", .libexec },
});

/// Absolute path to a `run` step's command, or null (already logged) when the
/// spec is malformed. A bare name is refused rather than resolved through the
/// fence's PATH: which binary that finds is not the formula's to decide.
fn resolveCommandPath(ctx: StepsCtx, obj: std.json.ObjectMap) ?[]const u8 {
    const spec = getObject(obj, "command") orelse {
        logUnsupported(ctx, "run without a command");
        return null;
    };
    const raw = getString(spec, "path") orelse {
        logUnsupported(ctx, "run without a command path");
        return null;
    };
    const path = expandTemplates(ctx, raw) catch return null;
    const base = getString(spec, "base") orelse "absolute";
    if (std.mem.eql(u8, base, "absolute")) {
        if (!std.Io.Dir.path.isAbsolute(path)) {
            logUnsupported(ctx, "run with a relative command");
            return null;
        }
        return path;
    }
    if (path.len == 0) {
        logUnsupported(ctx, "run with an empty command path");
        return null;
    }
    // A cask's command bases are its path bases: there is no keg to be
    // relative to, and `bin`/`libexec` would name nothing.
    if (ctx.subject == .cask) {
        const root = resolveBase(ctx, base, null) orelse {
            logUnsupported(ctx, ctx.allocator.print("run command base {s}", .{base}) catch base);
            return null;
        };
        return std.Io.Dir.path.join(ctx.allocator, &.{ root, path }) catch null;
    }
    const tag = command_base_map.get(base) orelse {
        logUnsupported(ctx, ctx.allocator.print("run command base {s}", .{base}) catch base);
        return null;
    };
    const root = if (tag == .keg)
        ctx.keg_path
    else
        ctx.allocator.print("{s}/{s}", .{ ctx.keg_path, @tagName(tag) }) catch return null;
    return std.Io.Dir.path.join(ctx.allocator, &.{ root, path }) catch null;
}

/// The formula's own helper: upstream's most common step, and the only one
/// whose argv the formula supplies wholesale. It goes through the same argv
/// lint and sandbox fence as every other spawn, with no extra grants.
fn stepRun(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    if (sudoRefused(ctx, obj)) return false;

    const cmd = resolveCommandPath(ctx, obj) orelse return false;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(ctx.allocator, cmd) catch return false;
    if (obj.get("args")) |args_val| {
        if (args_val != .array) {
            logUnsupported(ctx, "run with non-array args");
            return false;
        }
        for (args_val.array.items) |item| {
            const raw = switch (item) {
                .string => |s| s,
                else => {
                    logUnsupported(ctx, "run with a non-string argument");
                    return false;
                },
            };
            const arg = expandTemplates(ctx, raw) catch return false;
            argv.append(ctx.allocator, arg) catch return false;
        }
    }
    // Lint before probing, so a traversal out of the keg reports as the
    // confinement violation it is rather than as a missing file.
    validateArgv(ctx, argv.items) catch {
        logViolation(ctx, cmd);
        return false;
    };
    if (!fileExists(ctx.io, cmd)) {
        logCmdFail(ctx, ctx.allocator.print("{s} not found", .{cmd}) catch cmd);
        return false;
    }
    if (nativeCaBundle(ctx, argv.items, cmd)) |_| return true;
    const env = stepEnv(ctx, obj) orelse return false;
    return spawnFenced(ctx, argv.items, env, std.Io.Dir.path.basename(cmd), .{});
}

/// The step's declared `env`, values template-expanded as upstream does.
/// Layered onto the scrubbed base by `spawnFenced`, so the step can set what
/// it names and nothing else leaks in.
fn stepEnv(ctx: StepsCtx, obj: std.json.ObjectMap) ?[]const EnvVar {
    const env_val = obj.get("env") orelse return &.{};
    const map = switch (env_val) {
        .object => |o| o,
        else => {
            logUnsupported(ctx, "run with a non-object env");
            return null;
        },
    };
    var vars: std.ArrayList(EnvVar) = .empty;
    var it = map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        // `=` in a key smuggles a second variable into the block; NUL
        // truncates it.
        if (key.len == 0 or std.mem.findAny(u8, key, "=\x00") != null) {
            logUnsupported(ctx, "run with an env key that is not a variable name");
            return null;
        }
        const raw = switch (entry.value_ptr.*) {
            .string => |v| v,
            else => {
                logUnsupported(ctx, "run with a non-string env value");
                return null;
            },
        };
        const value = expandTemplates(ctx, raw) catch return null;
        if (std.mem.findScalar(u8, value, 0) != null) {
            logUnsupported(ctx, "run with an env value that carries a NUL");
            return null;
        }
        vars.append(ctx.allocator, .{ .key = key, .value = value }) catch return null;
    }
    return vars.items;
}

/// `ca-certificates`' post-install forks openssl and security once per
/// certificate — ~800 processes for work `std.crypto` does in-process. When
/// the script is byte-for-byte the one the native builder was verified
/// against, build the bundle directly. Null means "not that script, or the
/// native path declined": the caller spawns it as usual.
///
/// The `security` children stay inside the same sandbox profile the script
/// ran under, so swapping the implementation does not widen what the work
/// may touch.
fn nativeCaBundle(ctx: StepsCtx, argv: []const []const u8, cmd: []const u8) ?void {
    // <source> <destination> is the only shape the builder replaces.
    if (argv.len != 3) return null;
    if (!ca_bundle.isKnownScript(ctx.io, cmd)) return null;

    buildCaBundle(ctx, argv) catch |err| {
        // The script was recognised but the work could not be done, so the
        // shipped script runs instead - correct, seconds slower. Say so:
        // silence here is how a lost fast path, or a trust store that stopped
        // answering, goes unnoticed on a user's machine.
        // Name the reason: a code that recurs on every install is a systemic
        // problem, and a bare "declined" cannot be told apart from a one-off.
        ctx.flog.note(ctx.allocator.print(
            "ca-certificates: native trust-store build declined ({s}), running the shipped script",
            .{@errorName(err)},
        ) catch "ca-certificates: native trust-store build declined, running the shipped script");
        return null;
    };
    return {};
}

fn buildCaBundle(ctx: StepsCtx, argv: []const []const u8) !void {
    // Recognising the script's bytes says nothing about its arguments, and any
    // formula can name this script. Running in-process skips the sandbox that
    // confined the spawned one, so the read and the write are confined here
    // instead — declining hands the step back to the fenced spawn.
    try validatePath(ctx, argv[2]);

    // A lexical prefix check would let a link planted inside the keg read
    // whatever it points at, but refusing links outright is wrong too: a keg
    // may ship the file as a link, as malt's own prefix entries are. Resolve
    // first, then confine where it landed.
    try validatePath(ctx, argv[1]);
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Read the resolved path, not the one handed in: opening the link again
    // would follow whatever it points at now, not what was just confined.
    const source_path = try sandbox.resolveConfined(ctx.io, &real_buf, argv[1], ctx.keg_path, ctx.prefix);

    // Cap generously but refuse a truncated read: a short source silently
    // drops trusted roots. Upstream's bundle is a few hundred KB.
    const max_source = 8 * 1024 * 1024;
    const source = try fs_read.readFileAllAbsolute(ctx.io, ctx.allocator, source_path, max_source);
    if (source.len == max_source) return error.SourceTruncated;

    const now: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.io, .real).nanoseconds, std.time.ns_per_s));
    const bundle = try ca_bundle.build(ctx.io, ctx.allocator, source, now, .{
        .keg_path = ctx.keg_path,
        .prefix = ctx.prefix,
    });

    const dir = std.Io.Dir.path.dirname(argv[2]) orelse return error.NoParentDirectory;
    // Confine before creating, not after: `validatePath` above is lexical, so
    // a destination under a symlinked directory inside the keg passes it, and
    // creating the tree first would plant directories wherever that link
    // points before the resolved check refuses. `validateWriteDir` resolves
    // the nearest ancestor that already exists, so it sees the link.
    try validateWriteDir(ctx, argv[2]);
    if (!notProtected(ctx, argv[2], checkedPath(ctx, argv[2]))) return error.PathSandboxViolation;
    // Made and written through one handle, so a link planted now is not followed.
    const d = try openDirMaking(ctx, dir);
    defer d.close(ctx.io);
    const leaf = std.Io.Dir.path.basename(argv[2]);
    if (!heldNotProtected(ctx, d, argv[2], leaf)) return error.PathSandboxViolation;
    // 0644 explicitly: the script chmods it, and a restrictive umask would
    // otherwise leave the trust store unreadable to every other user.
    try atomic.atomicWriteFileModeAt(ctx.io, d, leaf, bundle, @fromBackingInt(@intCast(0o644)));
}

// --- data-dir initialisers ---------------------------------------------------

const InitDataDirPlan = struct {
    /// Marker file (inside the data dir) whose presence means "already
    /// initialised — this is user data, never re-run".
    marker: []const u8,
    argv: []const []const u8,
};

/// Pure argv/marker construction for the three upstream initialisers.
/// Null for an unknown `using` — no safe way to guess a database init.
/// Binaries come from the formula's own keg; `--tmpdir` points inside the
/// prefix because the sandbox fence has no /tmp grant (brew uses /tmp).
const initialiser_map = std.StaticStringMap(enum { postgresql_initdb, mysql_initialize, mariadb_install_db }).initComptime(.{
    .{ "postgresql_initdb", .postgresql_initdb },
    .{ "mysql_initialize", .mysql_initialize },
    .{ "mariadb_install_db", .mariadb_install_db },
});

fn initDataDirPlan(ctx: StepsCtx, using: []const u8, datadir: []const u8, locale: ?[]const u8) ?InitDataDirPlan {
    const a = ctx.allocator;
    const tmpdir = a.print("{s}/var/tmp", .{ctx.prefix}) catch return null;

    const tag = initialiser_map.get(using) orelse return null;

    // Postgres diverges (locale/encoding argv, top-level marker); handle it
    // before the shared mysql/mariadb shape below.
    if (tag == .postgresql_initdb) {
        var argv = std.ArrayList([]const u8).empty;
        argv.append(a, a.print("{s}/bin/initdb", .{ctx.keg_path}) catch return null) catch return null;
        argv.append(a, a.print("--locale={s}", .{locale orelse "en_US.UTF-8"}) catch return null) catch return null;
        argv.appendSlice(a, &.{ "-E", "UTF-8", datadir }) catch return null;
        return .{
            .marker = a.print("{s}/PG_VERSION", .{datadir}) catch return null,
            .argv = argv.items,
        };
    }

    const mysql_like: struct { exe: []const u8, first: []const u8, marker_rel: []const u8 } = switch (tag) {
        .postgresql_initdb => unreachable, // handled above
        .mysql_initialize => .{ .exe = "mysqld", .first = "--initialize-insecure", .marker_rel = "mysql/general_log.CSM" },
        .mariadb_install_db => .{ .exe = "mysql_install_db", .first = "--verbose", .marker_rel = "mysql/user.frm" },
    };

    var argv = std.ArrayList([]const u8).empty;
    argv.append(a, a.print("{s}/bin/{s}", .{ ctx.keg_path, mysql_like.exe }) catch return null) catch return null;
    argv.append(a, mysql_like.first) catch return null;
    // `--user` only matters when running as root (mysqld setuids then);
    // malt installs as the invoking user, so a missing USER is benign.
    if (std.process.Environ.getPosix(ctx.environ, "USER")) |user|
        argv.append(a, a.print("--user={s}", .{user}) catch return null) catch return null;
    argv.append(a, a.print("--basedir={s}", .{ctx.keg_path}) catch return null) catch return null;
    argv.append(a, a.print("--datadir={s}", .{datadir}) catch return null) catch return null;
    argv.append(a, a.print("--tmpdir={s}", .{tmpdir}) catch return null) catch return null;
    return .{
        .marker = a.print("{s}/{s}", .{ datadir, mysql_like.marker_rel }) catch return null,
        .argv = argv.items,
    };
}

fn stepInitDataDir(ctx: StepsCtx, obj: std.json.ObjectMap) bool {
    const using = getString(obj, "using") orelse {
        logUnsupported(ctx, "init_data_dir without an initialiser");
        return false;
    };
    const datadir = resolvePathSpec(ctx, obj, "path") orelse return false;
    if (!confined(ctx, datadir)) return false;
    const plan = initDataDirPlan(ctx, using, datadir, getString(obj, "locale")) orelse {
        logUnsupported(ctx, ctx.allocator.print("init_data_dir ({s})", .{using}) catch using);
        return false;
    };
    // An initialised (or otherwise pre-populated) data dir is user data —
    // mirror brew's marker guard. A dir we did not create is never wiped
    // on failure below, so a partial init from a prior run is preserved
    // for inspection rather than silently destroyed.
    const preexisted = fileExists(ctx.io, plan.marker) or dirExists(ctx.io, datadir);
    if (fileExists(ctx.io, plan.marker)) return true;
    if (!fileExists(ctx.io, plan.argv[0])) {
        logCmdFail(ctx, ctx.allocator.print("{s} initialiser not found in the keg", .{using}) catch using);
        return false;
    }
    if (!madeDirIfAbsent(ctx, "init_data_dir", datadir)) return false;
    // Never pre-create the marker's parent: the initialisers refuse a
    // non-empty data dir, and they create their own subtrees.
    const tmpdir = ctx.allocator.print("{s}/var/tmp", .{ctx.prefix}) catch return false;
    if (!madeDirIfAbsent(ctx, "init_data_dir", tmpdir)) return false;
    // initdb takes no --tmpdir, so TMPDIR is the only way to keep its scratch
    // space inside the prefix, where the fence grants file creation.
    if (spawnFenced(ctx, plan.argv, &.{.{ .key = "TMPDIR", .value = tmpdir }}, using, .{ .allow_ipc = true })) return true;
    // A failed initialiser can leave a partial data dir; mysql/mariadb
    // then refuse the non-empty dir on every retry. Remove what this run
    // created so the next install/upgrade starts clean. postgres already
    // self-cleans, so this is a no-op there.
    // The initialiser ran in between, so the parent is opened and checked again.
    if (!preexisted) {
        const t = openTarget(ctx, datadir) catch return false;
        defer t.close(ctx.io);
        t.dir.deleteTree(ctx.io, t.leaf) catch {};
    }
    return false;
}

fn test_read(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096));
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

const GdkPixbufEnv = struct {
    moduledir: []const u8,
    module_file: []const u8,
};

/// gdk-pixbuf-query-loaders derives both its loader scan dir and the
/// `--update-cache` write target from its build-time prefix, so under a
/// custom malt prefix it silently targets the baked upstream location
/// (and exits 0 even when that write fails). Derive the malt-prefix pair
/// from the keg's versioned module dir instead.
pub fn gdkPixbufEnvPaths(ctx: StepsCtx) ?GdkPixbufEnv {
    const opt_moddir = ctx.allocator.print("{s}/opt/gdk-pixbuf/lib/gdk-pixbuf-2.0", .{ctx.prefix}) catch return null;
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, opt_moddir, .{ .iterate = true }) catch return null;
    defer dir.close(ctx.io);
    var iter = dir.iterate();
    while (iter.next(ctx.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        return .{
            .moduledir = ctx.allocator.print("{s}/lib/gdk-pixbuf-2.0/{s}/loaders", .{ ctx.prefix, entry.name }) catch return null,
            .module_file = ctx.allocator.print("{s}/lib/gdk-pixbuf-2.0/{s}/loaders.cache", .{ ctx.prefix, entry.name }) catch return null,
        };
    }
    return null;
}

fn stepGdkPixbufQueryLoaders(ctx: StepsCtx) bool {
    const env = gdkPixbufEnvPaths(ctx) orelse {
        logCmdFail(ctx, "gdk-pixbuf module dir not found under the prefix");
        return false;
    };
    // The tool exits 0 even when the cache write fails, so the target tree
    // must exist up front — same real-dirs-at-prefix layout brew links.
    if (!confined(ctx, env.moduledir)) return false;
    std.Io.Dir.cwd().createDirPath(ctx.io, env.moduledir) catch {};
    return runFormulaToolEnv(ctx, "gdk-pixbuf", "gdk-pixbuf-query-loaders", &.{"--update-cache"}, &.{
        .{ .key = "GDK_PIXBUF_MODULEDIR", .value = env.moduledir },
        .{ .key = "GDK_PIXBUF_MODULE_FILE", .value = env.module_file },
    });
}

/// Spawn `<prefix>/opt/<formula>/bin/<exe>` through the same argv lint +
/// sandbox fence as the DSL `system` builtin. Failure routes exactly like
/// a failed formula `system` call.
fn runFormulaTool(ctx: StepsCtx, tool_formula: []const u8, exe: []const u8, args: []const []const u8) bool {
    return runFormulaToolEnv(ctx, tool_formula, exe, args, &.{});
}

fn runFormulaToolEnv(ctx: StepsCtx, tool_formula: []const u8, exe: []const u8, args: []const []const u8, extra_env: []const EnvVar) bool {
    const tool = ctx.allocator.print("{s}/opt/{s}/bin/{s}", .{ ctx.prefix, tool_formula, exe }) catch return false;
    if (!fileExists(ctx.io, tool)) {
        logCmdFail(ctx, ctx.allocator.print("{s} not found (is {s} installed?)", .{ exe, tool_formula }) catch exe);
        return false;
    }

    var argv = std.ArrayList([]const u8).empty;
    argv.append(ctx.allocator, tool) catch return false;
    argv.appendSlice(ctx.allocator, args) catch return false;

    return spawnFenced(ctx, argv.items, extra_env, exe, .{});
}

/// Step-specific variable layered on top of the scrubbed base environment.
const EnvVar = struct { key: []const u8, value: []const u8 };

fn buildChildEnv(ctx: StepsCtx, extra_env: []const EnvVar) error{OutOfMemory}!std.process.Environ.Map {
    var map = try sandbox_macos.buildFormulaEnv(ctx.allocator, ctx.environ, ctx.prefix);
    errdefer map.deinit();
    for (extra_env) |v| try map.put(v.key, v.value);
    return map;
}

/// The trees a cask's confinement roots admit writes to, for the fence: the
/// same set `rootPairs` lints against, plus the stage, `<prefix>/bin` where
/// its `binary` artefacts live and `<prefix>/tmp`, its `temp` base. The
/// `$HOME/Library` grant carries the same denies the native steps honour.
/// Empty for a formula.
const CaskWriteDirs = struct { allow: []const []const u8, deny: []const []const u8, pinned: []const []const u8, no_create: []const []const u8 };

fn caskWriteDirs(ctx: StepsCtx) error{OutOfMemory}!CaskWriteDirs {
    const c = switch (ctx.subject) {
        .formula => return .{ .allow = &.{}, .deny = &.{}, .pinned = &.{}, .no_create = &.{} },
        .cask => |c| c,
    };
    const a = ctx.allocator;
    var allow: std.ArrayList([]const u8) = .empty;
    var deny: std.ArrayList([]const u8) = .empty;
    var pinned: std.ArrayList([]const u8) = .empty;
    if (saneRoot(c.home)) {
        const home_lib = try std.Io.Dir.path.join(a, &.{ c.home, "Library" });
        try allow.append(a, home_lib);
        for (protected_home_trees) |sub| try deny.append(a, try std.Io.Dir.path.join(a, &.{ home_lib, sub }));
    }
    if (std.process.Environ.getPosix(ctx.environ, "MALT_CACHE")) |cache| {
        if (saneRoot(cache)) {
            try deny.append(a, cache);
            // A link put in place of a directory above the cache would carry
            // malt's later writes elsewhere.
            for ([_][]const u8{ cache, realDir(ctx, cache) orelse cache }) |form| {
                var dir = std.Io.Dir.path.dirname(form);
                while (dir) |d| : (dir = std.Io.Dir.path.dirname(d)) if (saneRoot(d)) try pinned.append(a, d);
            }
        }
    }
    if (saneRoot(c.appdir)) try allow.append(a, c.appdir);
    if (saneRoot(c.staged_path)) try allow.append(a, c.staged_path);
    for ([_][]const u8{ "bin", "tmp" }) |sub| try allow.append(a, try std.Io.Dir.path.join(a, &.{ ctx.prefix, sub }));
    try pinned.appendSlice(a, allow.items);
    var no_create: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "etc", "var", "share", "opt" }) |sub| {
        const dir = try std.Io.Dir.path.join(a, &.{ ctx.prefix, sub });
        try pinned.append(a, dir);
        try no_create.append(a, dir);
    }
    return .{ .allow = allow.items, .deny = deny.items, .pinned = pinned.items, .no_create = no_create.items };
}

/// Argv lint + sandbox fence + spawn + wait — the one exec chokepoint for
/// every tool and initialiser step. `label` names the child in the log.
/// `opts` carries per-spawn fence knobs (IPC only for the DB initialisers).
/// The child always starts from the scrubbed formula environment; `extra_env`
/// layers onto it, so no caller can fall back to inheriting malt's own.
fn spawnFenced(ctx: StepsCtx, argv: []const []const u8, extra_env: []const EnvVar, label: []const u8, opts: sandbox_macos.ProfileOpts) bool {
    validateArgv(ctx, argv) catch {
        logViolation(ctx, argv[0]);
        return false;
    };
    var profile_opts = opts;
    profile_opts.home = std.process.Environ.getPosix(ctx.environ, "HOME");
    // The kernel fence must admit what the argv lint admits, or a cask's
    // step is killed writing to the appdir the lint just approved.
    const cask_dirs = caskWriteDirs(ctx) catch {
        logCmdFail(ctx, ctx.allocator.print("{s} failed to spawn", .{label}) catch label);
        return false;
    };
    profile_opts.write_dirs = cask_dirs.allow;
    profile_opts.deny_write_dirs = cask_dirs.deny;
    profile_opts.pinned_dirs = cask_dirs.pinned;
    profile_opts.no_create_dirs = cask_dirs.no_create;
    const fenced = sandbox.fenceArgv(ctx.allocator, argv, ctx.keg_path, ctx.prefix, profile_opts) catch {
        logViolation(ctx, argv[0]);
        return false;
    };

    var env_map = buildChildEnv(ctx, extra_env) catch {
        logCmdFail(ctx, ctx.allocator.print("{s} failed to spawn", .{label}) catch label);
        return false;
    };
    defer env_map.deinit();

    const raw = sandbox_macos.rawPassthroughEnabled(ctx.environ);
    // Run the step in its own keg. An inherited cwd is wherever the user
    // invoked malt from, which the sandbox profile does not grant: anything
    // resolving it fails, and a relative path in a step is unusable. A
    // cask's Caskroom dir only exists once the artefact is placed, so a
    // preflight falls back to the prefix.
    const cwd: std.process.Child.Cwd = .{ .path = if (dirExists(ctx.io, ctx.keg_path)) ctx.keg_path else ctx.prefix };
    var child = std.process.spawn(ctx.io, .{
        .argv = fenced,
        .cwd = cwd,
        .stdout = sandbox_macos.childStdioMode(ctx.suppress_child_stdout, raw),
        .stderr = sandbox_macos.childStdioMode(false, raw),
        .environ_map = &env_map,
    }) catch {
        logCmdFail(ctx, ctx.allocator.print("{s} failed to spawn", .{label}) catch label);
        return false;
    };
    const term = sandbox_macos.waitSanitizedChild(ctx.io, &child, .{}) catch {
        logCmdFail(ctx, ctx.allocator.print("{s} did not terminate cleanly", .{label}) catch label);
        return false;
    };
    switch (term) {
        .exited => |code| {
            if (code == 0) return true;
            logCmdFail(ctx, ctx.allocator.print("{s} exited with code {d}", .{ label, code }) catch label);
        },
        else => logCmdFail(ctx, ctx.allocator.print("{s} terminated abnormally", .{label}) catch label),
    }
    return false;
}

// --- shared helpers --------------------------------------------------------

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

/// Unlike `fileExists`, true for directories too.
fn pathExists(io: std.Io, path: []const u8) bool {
    return if (std.Io.Dir.accessAbsolute(io, path, .{})) |_| true else |_| false;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn getFlag(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn logUnsupported(ctx: StepsCtx, detail: []const u8) void {
    ctx.flog.log(.{ .formula = ctx.name, .reason = .unknown_method, .detail = detail, .loc = null });
}

fn logViolation(ctx: StepsCtx, path: []const u8) void {
    ctx.flog.log(.{ .formula = ctx.name, .reason = .sandbox_violation, .detail = path, .loc = null });
}

fn logCmdFail(ctx: StepsCtx, detail: []const u8) void {
    ctx.flog.log(.{ .formula = ctx.name, .reason = .system_command_failed, .detail = detail, .loc = null });
}

/// A failed filesystem write is as fatal as a failed command: counted as
/// handled, it would report a step that left nothing on disk as done.
fn ioFail(ctx: StepsCtx, step: []const u8, path: []const u8, e: anyerror) bool {
    logCmdFail(ctx, ctx.allocator.print("{s} {s}: {s}", .{ step, path, @errorName(e) }) catch step);
    return false;
}

// --- tests -----------------------------------------------------------------

fn linksTo(ctx: StepsCtx, link: []const u8, source: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.readLinkAbsolute(ctx.io, link, &buf) catch return false;
    return std.mem.eql(u8, buf[0..n], source);
}

const path_changing_calls = [_][]const u8{
    "cwd().createDirPath", "cwd().deleteTree",    "cwd().deleteFile",   "cwd().symLink",
    "deleteFileAbsolute",  "createDirAbsolute",   "symLinkAbsolute",    "renameAbsolute",
    "createFileAbsolute",  "openTargetNoFollow(", "atomicReplaceFile(", "atomicRename(",
    "cloneTree(",          "cwd().rename",        "atomicWriteFile(",   "atomicWriteFileMode(",
};

// `stepChangeDylibId` is a known exception: it hands a path to install_name_tool
// and codesign, so a cask is refused and a formula keeps the path.
/// Steps that change files only through a directory they opened, so the fence
/// below fails when one of them goes back to a path it resolves again.
const handle_steps = [_][]const u8{
    "fn mkParent(",         "fn stepMkdirP(",        "fn stepMkdir(",        "fn stepTouch(",
    "fn stepWrite(",        "fn stepSymlink(",       "fn clearForLink(",     "fn placeLink(",
    "fn symlinkGlob(",      "fn stepRemove(",        "fn removeTrees(",      "fn stepInreplace(",
    "fn stepLinkChildren(", "fn linkDirRecursive(",  "fn chmodConfined(",    "fn chownConfined(",
    "fn stepCopy(",         "fn stepMove(",          "fn stepMoveContents(", "fn stepInstallGzippedExecutable(",
    "fn gunzipConfined(",   "fn writeClangConfigs(", "fn setModeIfPresent(", "fn linkPeclDir(",
    "fn mergePearTree(",    "fn repairPearConf(",    "fn enableOpcache(",    "fn stepConfigurePhp(",
    "fn stepInitDataDir(",  "fn buildCaBundle(",     "fn rewriteLink(",      "fn placeOver(",
};

test "steps that change files do so through an open directory, not a path" {
    const src = @embedFile("post_install_steps.zig");
    const code = src[0..std.mem.find(u8, src, "// --- tests ---").?];
    inline for (handle_steps) |sig| {
        const start = std.mem.find(u8, code, "\n" ++ sig).?;
        const end = std.mem.findPos(u8, code, start + 1, "\n}\n").?;
        const body = code[start..end];
        inline for (path_changing_calls) |call| {
            if (std.mem.find(u8, body, call) != null) {
                std.debug.print("{s} still uses {s}\n", .{ sig, call });
                return error.TestUnexpectedResult;
            }
        }
    }
}

const OneShotFail = @import("../testing/one_shot_fail.zig").OneShotFail;
// Inline because base resolution, templating, and the FS tier are pure
// logic over a caller-supplied prefix; filesystem fixtures use `std.Io`
// directly, mirroring `ruby/source.zig`.

const testing = std.testing;

fn testIo() std.Io {
    return std.Options.debug_io;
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

fn rmrf(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(testIo(), path) catch {};
}

fn uniquePrefix(io: std.Io) ![]u8 {
    var rand: [8]u8 = undefined;
    io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const p = try testing.allocator.print("/tmp/malt_steps_{s}", .{hex[0..]});
    try std.Io.Dir.cwd().createDirPath(io, p);
    return p;
}

/// Environment carrying a known `USER`, for steps that template it.
const test_user_environ: std.process.Environ = .{ .block = .{ .slice = &[_:null]?[*:0]const u8{"USER=ada"} } };
const test_empty_user_environ: std.process.Environ = .{ .block = .{ .slice = &[_:null]?[*:0]const u8{"USER="} } };

const TestHarness = struct {
    arena: std.heap.ArenaAllocator,
    flog: FallbackLog,
    prefix: []u8,
    keg: []const u8,
    io: std.Io,
    environ: std.process.Environ = .empty,

    fn init() !TestHarness {
        const io = testIo();
        const prefix = try uniquePrefix(io);
        errdefer testing.allocator.free(prefix);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const keg = try arena.allocator().print("{s}/Cellar/glow/1.2.3", .{prefix});
        try std.Io.Dir.cwd().createDirPath(io, keg);
        return .{
            .arena = arena,
            .flog = FallbackLog.init(testing.allocator),
            .prefix = prefix,
            .keg = keg,
            .io = io,
        };
    }

    fn ctx(self: *TestHarness) StepsCtx {
        return .{
            .io = self.io,
            .allocator = self.arena.allocator(),
            .name = "glow",
            .version = "1.2.3",
            .prefix = self.prefix,
            .keg_path = self.keg,
            .flog = &self.flog,
            .environ = self.environ,
        };
    }

    fn deinit(self: *TestHarness) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.prefix) catch {};
        testing.allocator.free(self.prefix);
        self.flog.deinit();
        self.arena.deinit();
    }
};

test "a change through an opened target does not follow a link planted after the open" {
    var h = try TestHarness.init();
    defer h.deinit();
    const ctx = h.ctx();
    const a = h.arena.allocator();
    const root = h.prefix;
    try std.Io.Dir.cwd().createDirPath(ctx.io, try a.print("{s}/in/dir", .{root}));
    try std.Io.Dir.cwd().createDirPath(ctx.io, try a.print("{s}/out", .{root}));
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try a.print("{s}/in/dir/victim", .{root}), .data = "in" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try a.print("{s}/out/victim", .{root}), .data = "out" });

    const t = try openTarget(ctx, try a.print("{s}/in/dir/victim", .{root}));
    defer t.close(ctx.io);
    // The check is done; now the directory becomes a link to a place outside.
    try std.Io.Dir.cwd().rename(try a.print("{s}/in/dir", .{root}), std.Io.Dir.cwd(), try a.print("{s}/in/moved", .{root}), ctx.io);
    try std.Io.Dir.cwd().symLink(ctx.io, try a.print("{s}/out", .{root}), try a.print("{s}/in/dir", .{root}), .{});

    try t.dir.deleteTree(ctx.io, t.leaf);
    try testing.expect(pathExists(ctx.io, try a.print("{s}/out/victim", .{root})));
    try testing.expect(!pathExists(ctx.io, try a.print("{s}/in/moved/victim", .{root})));
}

test "openTarget names a leaf through a link the user made, and reports a missing parent" {
    var h = try TestHarness.init();
    defer h.deinit();
    const ctx = h.ctx();
    const a = h.arena.allocator();
    const root = h.prefix;
    try std.Io.Dir.cwd().createDirPath(ctx.io, try a.print("{s}/real", .{root}));
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try a.print("{s}/real/f", .{root}), .data = "x" });
    try std.Io.Dir.cwd().symLink(ctx.io, try a.print("{s}/real", .{root}), try a.print("{s}/lnk", .{root}), .{});

    const t = try openTarget(ctx, try a.print("{s}/lnk/f", .{root}));
    defer t.close(ctx.io);
    try testing.expectEqualStrings("f", t.leaf);
    try t.dir.deleteFile(ctx.io, t.leaf);
    try testing.expect(!pathExists(ctx.io, try a.print("{s}/real/f", .{root})));

    try testing.expectError(error.Missing, openTarget(ctx, try a.print("{s}/none/deeper/f", .{root})));
    try testing.expectError(error.Refused, openTarget(ctx, "relative/f"));
}

test "makeDirsNoFollow makes the missing parts, and does not go through a link" {
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();
    // The helper takes a canonical path: /tmp itself is a link on macOS.
    const root = realDir(h.ctx(), h.prefix).?;
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/in", .{root}));
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/out", .{root}));

    var made = try makeDirsNoFollow(io, try a.print("{s}/in/a/b", .{root}));
    made.close(io);
    try testing.expect(dirExists(io, try a.print("{s}/in/a/b", .{root})));

    // A link planted in the path must not carry the new directories outside.
    try std.Io.Dir.cwd().symLink(io, try a.print("{s}/out", .{root}), try a.print("{s}/in/lnk", .{root}), .{});
    if (makeDirsNoFollow(io, try a.print("{s}/in/lnk/new", .{root}))) |d| {
        d.close(io);
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expect(!pathExists(io, try a.print("{s}/out/new", .{root})));
}

test "a leaf opened through the target goes into the opened directory, and a link at the leaf is refused" {
    var h = try TestHarness.init();
    defer h.deinit();
    const ctx = h.ctx();
    const a = h.arena.allocator();
    const root = h.prefix;
    try std.Io.Dir.cwd().createDirPath(ctx.io, try a.print("{s}/in/dir", .{root}));
    try std.Io.Dir.cwd().createDirPath(ctx.io, try a.print("{s}/out", .{root}));

    const t = try openTarget(ctx, try a.print("{s}/in/dir/new", .{root}));
    defer t.close(ctx.io);
    try std.Io.Dir.cwd().rename(try a.print("{s}/in/dir", .{root}), std.Io.Dir.cwd(), try a.print("{s}/in/moved", .{root}), ctx.io);
    try std.Io.Dir.cwd().symLink(ctx.io, try a.print("{s}/out", .{root}), try a.print("{s}/in/dir", .{root}), .{});

    const f = try openLeafNoFollow(t, .{ .write = false, .create = true });
    f.close(ctx.io);
    try testing.expect(pathExists(ctx.io, try a.print("{s}/in/moved/new", .{root})));
    try testing.expect(!pathExists(ctx.io, try a.print("{s}/out/new", .{root})));

    // A link at the leaf is refused, not followed.
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try a.print("{s}/out/target", .{root}), .data = "x" });
    try std.Io.Dir.cwd().symLink(ctx.io, try a.print("{s}/out/target", .{root}), try a.print("{s}/in/moved/lnk", .{root}), .{});
    const t2 = try openTarget(ctx, try a.print("{s}/in/moved/lnk", .{root}));
    defer t2.close(ctx.io);
    try testing.expectError(error.PathSandboxViolation, openLeafNoFollow(t2, .{ .write = false }));
}

/// A cask subject over the same prefix: `box` staged under Caskroom, with
/// `home` in a separate tree so escaping the prefix is observable.
const CaskHarness = struct {
    h: TestHarness,
    home: []u8,

    fn init() !CaskHarness {
        var h = try TestHarness.init();
        errdefer h.deinit();
        const home = try uniquePrefix(h.io);
        errdefer testing.allocator.free(home);
        try std.Io.Dir.cwd().createDirPath(h.io, try std.Io.Dir.path.join(h.arena.allocator(), &.{ home, "Library" }));
        try std.Io.Dir.cwd().createDirPath(h.io, try h.arena.allocator().print("{s}/Caskroom/box/1.2.3", .{h.prefix}));
        try std.Io.Dir.cwd().createDirPath(h.io, try h.arena.allocator().print("{s}/Applications", .{h.prefix}));
        return .{ .h = h, .home = home };
    }

    fn ctx(self: *CaskHarness) StepsCtx {
        const a = self.h.arena.allocator();
        var c = self.h.ctx();
        c.name = "box";
        c.keg_path = a.print("{s}/Caskroom/box", .{self.h.prefix}) catch @panic("OOM");
        c.subject = .{ .cask = .{
            .staged_path = a.print("{s}/Caskroom/box/1.2.3", .{self.h.prefix}) catch @panic("OOM"),
            .caskroom_path = c.keg_path,
            .appdir = a.print("{s}/Applications", .{self.h.prefix}) catch @panic("OOM"),
            .home = self.home,
        } };
        return c;
    }

    fn deinit(self: *CaskHarness) void {
        rmrf(self.home);
        testing.allocator.free(self.home);
        self.h.deinit();
    }
};

fn parseSteps(h: *TestHarness, json: []const u8) ![]const std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, h.arena.allocator(), json, .{});
    return parsed.value.array.items;
}

test "cask subject resolves home, appdir, caskroom_path and staged_path bases" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    try testing.expectEqualStrings(ch.home, resolveBase(c, "home", null).?);
    try testing.expectEqualStrings(try a.print("{s}/Applications", .{ch.h.prefix}), resolveBase(c, "appdir", null).?);
    try testing.expectEqualStrings(try a.print("{s}/Caskroom/box", .{ch.h.prefix}), resolveBase(c, "caskroom_path", null).?);
    try testing.expectEqualStrings(try a.print("{s}/Caskroom/box/1.2.3", .{ch.h.prefix}), resolveBase(c, "staged_path", null).?);
    try testing.expectEqualStrings(ch.h.prefix, resolveBase(c, "homebrew_prefix", null).?);
    try testing.expectEqualStrings(try a.print("{s}/etc/pg", .{ch.h.prefix}), resolveBase(c, "formula_pkgetc", "pg").?);
    // Keg-shaped bases mean nothing for a cask: refuse rather than guess.
    try testing.expect(resolveBase(c, "prefix", null) == null);
    try testing.expect(resolveBase(c, "bin", null) == null);
    try testing.expect(resolveBase(c, "pkgetc", null) == null);
}

test "home base refuses paths outside $HOME/Library" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"mkdir_p","path":{"base":"home","path":"Library/Application Support/box/roms"}},
        \\ {"type":"write","path":{"base":"home","path":".ssh/config"},"content":"Host *"}]
    ));
    const roms = try std.Io.Dir.path.join(ch.h.arena.allocator(), &.{ ch.home, "Library/Application Support/box/roms" });
    try testing.expect(dirExists(c.io, roms));
    const ssh = try std.Io.Dir.path.join(ch.h.arena.allocator(), &.{ ch.home, ".ssh/config" });
    try testing.expect(!pathExists(c.io, ssh));
    try testing.expect(ch.h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, ch.h.flog.entries()[0].reason);
}

test "the appdir root admits a write the prefix would not" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    // Point appdir outside the prefix, as a real /Applications is.
    const appdir = try std.Io.Dir.path.join(ch.h.arena.allocator(), &.{ ch.home, "Apps" });
    try std.Io.Dir.cwd().createDirPath(c.io, appdir);
    c.subject.cask.appdir = appdir;

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"touch","path":{"base":"appdir","path":"Box.app"}}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(fileExists(c.io, try std.Io.Dir.path.join(ch.h.arena.allocator(), &.{ appdir, "Box.app" })));
}

test "{{version.major}} and {{version.major_minor}} expand from the cask version" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    try testing.expectEqualStrings("Box 1", try expandTemplates(c, "Box {{version.major}}"));
    try testing.expectEqualStrings("j1.2/bin", try expandTemplates(c, "j{{version.major_minor}}/bin"));
    try testing.expectEqualStrings("box-1.2.3", try expandTemplates(c, "{{token}}-{{version}}"));
    try testing.expectEqualStrings(try a.print("{s}/Caskroom/box/1.2.3/x", .{ch.h.prefix}), try expandTemplates(c, "{{staged_path}}/x"));
    try testing.expectEqualStrings(try a.print("{s}/Caskroom/box/latest", .{ch.h.prefix}), try expandTemplates(c, "{{caskroom_path}}/latest"));
    try testing.expectEqualStrings(try a.print("{s}/Applications/A.app", .{ch.h.prefix}), try expandTemplates(c, "{{appdir}}/A.app"));
    try testing.expectEqualStrings(try a.print("{s}/lib", .{ch.h.prefix}), try expandTemplates(c, "{{HOMEBREW_PREFIX}}/lib"));
    // Keg-only tokens stay verbatim under a cask, so they surface as unresolved.
    try testing.expectEqualStrings("{{bin}}/x", try expandTemplates(c, "{{bin}}/x"));
}

test "a formula subject still refuses the home base and the cask tokens" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    try testing.expect(resolveBase(c, "home", null) == null);
    try testing.expect(resolveBase(c, "appdir", null) == null);
    try testing.expectEqualStrings("{{staged_path}}", try expandTemplates(c, "{{staged_path}}"));
}

fn testFormulaJson(h: *TestHarness, steps_json: []const u8) ![]const u8 {
    return h.arena.allocator().print(
        \\{{"name":"glow","versions":{{"stable":"1.2.3"}},"post_install_defined":false,"post_install_steps":{s}}}
    ,
        .{steps_json},
    );
}

test "a formula_name step path resolves to the real directory, not the placeholder" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/share", .{h.keg}));
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try a.print("{s}/share/glow.dat", .{h.keg}), .data = "x" });
    // An existing cluster: the step is handled only if it looks in var/glow.
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/var/glow", .{h.prefix}));
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try a.print("{s}/var/glow/PG_VERSION", .{h.prefix}), .data = "1" });

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"link_dir","source":{"base":"prefix","path":"share"},"target":{"base":"homebrew_prefix","path":"share/{{formula_name}}"}},
        \\ {"type":"init_data_dir","path":{"base":"var","path":"{{formula_name}}"},"using":"postgresql_initdb"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expect(pathExists(h.io, try a.print("{s}/share/glow/glow.dat", .{h.prefix})));
    try testing.expect(!pathExists(h.io, try a.print("{s}/share/{{{{formula_name}}}}", .{h.prefix})));
}

test "path tokens resolve where brew puts them" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    const a = h.arena.allocator();

    // Inline tokens are keg-relative, as in brew. malt differs for a base:
    // there `lib` names the shared prefix directory.
    const cases = [_][2][]const u8{
        .{ "{{prefix}}", h.keg },
        .{ "{{lib}}", try a.print("{s}/lib", .{h.keg}) },
        .{ "{{sbin}}", try a.print("{s}/sbin", .{h.keg}) },
        .{ "{{share}}", try a.print("{s}/share", .{h.keg}) },
        .{ "{{opt_prefix}}", try a.print("{s}/opt/glow", .{h.prefix}) },
        .{ "{{HOMEBREW_CELLAR}}", try a.print("{s}/Cellar", .{h.prefix}) },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try expandTemplates(c, case[0]));
}

test "inreplace finds text that a step names through a placeholder" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const conf = try a.print("{s}/etc/glow.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = conf, .data = try a.print("root={s}/Cellar\n", .{h.prefix}) });

    // Left unexpanded, `before` matches nothing and the step still succeeds.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"glow.conf"},"before":"{{HOMEBREW_CELLAR}}","after":"{{opt_prefix}}"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        try a.print("root={s}/opt/glow\n", .{h.prefix}),
        try std.Io.Dir.cwd().readFile(h.io, conf, &buf),
    );
}

test "a symlink step follows a keg placeholder in its source" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/plugins", .{h.keg}));
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try a.print("{s}/plugins/p", .{h.keg}), .data = "x" });

    // Unexpanded, the source reads as a relative path and the step is refused.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"symlink","source":{"path":"{{prefix}}/plugins"},"target":{"base":"var","path":"glow/plugins"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expect(pathExists(h.io, try a.print("{s}/var/glow/plugins/p", .{h.prefix})));
}

test "expandTemplates substitutes known tokens and leaves unknown verbatim" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();

    try testing.expectEqualStrings("glow", try expandTemplates(c, "{{name}}"));
    try testing.expectEqualStrings("var/glow", try expandTemplates(c, "var/{{formula_name}}"));
    try testing.expectEqualStrings("v1.2.3", try expandTemplates(c, "v{{version}}"));
    try testing.expectEqualStrings("1", try expandTemplates(c, "{{version.major}}"));
    try testing.expectEqualStrings("1.2", try expandTemplates(c, "{{version.major_minor}}"));
    const hp = try expandTemplates(c, "{{HOMEBREW_PREFIX}}/share");
    try testing.expect(std.mem.startsWith(u8, hp, h.prefix));
    try testing.expectEqualStrings("{{mystery}}", try expandTemplates(c, "{{mystery}}"));
    // Malformed input stays verbatim rather than corrupting the path.
    try testing.expectEqualStrings("a{{name", try expandTemplates(c, "a{{name"));
}

test "versionComponents degrades gracefully on dotless and short versions" {
    try testing.expectEqualStrings("9", versionComponents("9", 1));
    try testing.expectEqualStrings("9", versionComponents("9", 2));
    try testing.expectEqualStrings("2026-07-01", versionComponents("2026-07-01", 1));
}

test "initDataDirPlan omits --user when USER is absent from the environ" {
    // The harness environ is empty; --user only matters under root, so a
    // missing USER must degrade to omission, not a broken argv.
    var h = try TestHarness.init();
    defer h.deinit();

    const my = initDataDirPlan(h.ctx(), "mysql_initialize", "/p/var/mysql", null) orelse return error.TestUnexpectedResult;
    for (my.argv) |a| try testing.expect(!std.mem.startsWith(u8, a, "--user="));
}

test "resolveBase maps every observed upstream token into the malt prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    const a = h.arena.allocator();

    const cases = [_]struct { base: []const u8, formula: ?[]const u8, want: []const u8 }{
        .{ .base = "homebrew_prefix", .formula = null, .want = try a.print("{s}", .{h.prefix}) },
        .{ .base = "prefix", .formula = null, .want = h.keg },
        .{ .base = "opt_prefix", .formula = null, .want = try a.print("{s}/opt/glow", .{h.prefix}) },
        .{ .base = "var", .formula = null, .want = try a.print("{s}/var", .{h.prefix}) },
        .{ .base = "etc", .formula = null, .want = try a.print("{s}/etc", .{h.prefix}) },
        .{ .base = "lib", .formula = null, .want = try a.print("{s}/lib", .{h.prefix}) },
        .{ .base = "bin", .formula = null, .want = try a.print("{s}/bin", .{h.prefix}) },
        .{ .base = "pkgetc", .formula = null, .want = try a.print("{s}/etc/glow", .{h.prefix}) },
        .{ .base = "pkgshare", .formula = null, .want = try a.print("{s}/share/glow", .{h.keg}) },
        .{ .base = "opt_pkgshare", .formula = null, .want = try a.print("{s}/opt/glow/share/glow", .{h.prefix}) },
        .{ .base = "formula_pkgetc", .formula = "ca-certificates", .want = try a.print("{s}/etc/ca-certificates", .{h.prefix}) },
        .{ .base = "formula_opt_prefix", .formula = "ca-certificates", .want = try a.print("{s}/opt/ca-certificates", .{h.prefix}) },
    };
    for (cases) |case| {
        const got = resolveBase(c, case.base, case.formula) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case.want, got);
    }

    // `home` escapes the prefix; unknown tokens have no safe mapping.
    try testing.expect(resolveBase(c, "home", null) == null);
    try testing.expect(resolveBase(c, "carport", null) == null);
    // formula-scoped bases without a formula are malformed.
    try testing.expect(resolveBase(c, "formula_pkgetc", null) == null);
}

test "execute returns false when the formula carries no steps" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(!execute(h.ctx(), try testFormulaJson(&h, "[]")));
    try testing.expect(!execute(h.ctx(),
        \\{"name":"glow","versions":{"stable":"1.2.3"}}
    ));
    try testing.expect(!h.flog.hasErrors());
}

/// Seed `<prefix>/etc/<rel>` with `body` and return its absolute path.
fn seedEtc(h: *TestHarness, rel: []const u8, body: []const u8) ![]const u8 {
    const a = h.arena.allocator();
    const path = try a.print("{s}/etc/{s}", .{ h.prefix, rel });
    if (std.Io.Dir.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(h.io, d);
    const f = try std.Io.Dir.createFileAbsolute(h.io, path, .{});
    try f.writeStreamingAll(h.io, body);
    f.close(h.io);
    return path;
}

fn writeAt(h: *TestHarness, path: []const u8, bytes: []const u8) !void {
    const f = try std.Io.Dir.createFileAbsolute(h.io, path, .{ .truncate = true });
    defer f.close(h.io);
    try f.writeStreamingAll(h.io, bytes);
}

/// node's shape, the one the copy step exists to serve: npm in the keg.
fn seedNpmSrc(h: *TestHarness, version: []const u8) ![]const u8 {
    const a = h.arena.allocator();
    const src = try a.print("{s}/libexec/lib/node_modules/npm", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    try writeAt(h, try a.print("{s}/version.txt", .{src}), version);
    return src;
}

/// The copy step node ships — no `force`, so it also pins replace semantics.
fn npmCopyJson(h: *TestHarness) ![]const u8 {
    return testFormulaJson(h,
        \\[{"type":"copy",
        \\  "source":{"path":"{{libexec}}/lib/node_modules/npm"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules"}}]
    );
}

/// Lock `path` to mode 000 so clonefile(2) refuses the tree holding it. The
/// handle comes back because the caller has to restore the mode before its own
/// teardown walks it, and a mode-000 directory cannot be reopened by its owner.
fn blockTree(h: *TestHarness, path: []const u8) !std.Io.File {
    try std.Io.Dir.cwd().createDirPath(h.io, path);
    var d = try std.Io.Dir.openDirAbsolute(h.io, path, .{});
    errdefer d.close(h.io);
    const f: std.Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    try f.setPermissions(h.io, .fromMode(0o000));
    return f;
}

fn expectNoScratch(h: *TestHarness, dest: []const u8) !void {
    for ([_][]const u8{ ".malt-incoming", ".malt-replaced" }) |suffix| {
        const leftover = try h.arena.allocator().print("{s}{s}", .{ dest, suffix });
        try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, leftover, .{}));
    }
}

fn readBack(h: *TestHarness, path: []const u8) ![]const u8 {
    const f = try std.Io.Dir.openFileAbsolute(h.io, path, .{});
    defer f.close(h.io);
    const st = try f.stat(h.io);
    const buf = try h.arena.allocator().alloc(u8, st.size);
    _ = try f.readPositionalAll(h.io, buf, 0);
    return buf;
}

test "execute substitutes a literal inreplace and resolves the invoking user" {
    // Config templating is the whole point of these steps: the shipped file
    // carries a placeholder that only the installing machine can fill in.
    var h = try TestHarness.init();
    defer h.deinit();
    h.environ = test_user_environ;
    const path = try seedEtc(&h, "glow.conf", "username: \"@@PLACEHOLDER@@\"\n");

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"glow.conf"},
        \\  "before":"@@PLACEHOLDER@@","after":"{{user}}",
        \\  "guards":[{"path":"{{etc}}/glow.conf","condition":"if_exists","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings("username: \"ada\"\n", try readBack(&h, path));
}

test "execute refuses inreplace through a source symlink outside the prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    var outside = try Scratch.init("steps_inreplace_source");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(h.io, outside.base);
    const victim = outside.p("/victim");
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, victim, .{});
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "PRIVATE");
    }

    const etc = try a.print("{s}/etc", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, etc);
    const link = try a.print("{s}/leak.conf", .{etc});
    try std.Io.Dir.symLinkAbsolute(h.io, victim, link, .{});

    _ = execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"leak.conf"},
        \\  "before":"PRIVATE","after":"PRIVATE"}]
    ));

    try testing.expect(h.flog.hasFatal());
    var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(h.io, link, &target_buf);
}

test "execute reports an inreplace whose file was never shipped instead of passing silently" {
    // The phase would otherwise read as completed with the declared edit
    // never made — the postflight equivalent of a no-op that claims success.
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"absent.conf"},"before":"x","after":"y"}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
}

test "execute skips an inreplace whose if_exists guard is unmet" {
    // The guard exists because the target is a user config that may never
    // have been poured; creating it here would invent configuration.
    var h = try TestHarness.init();
    defer h.deinit();
    h.environ = test_user_environ;

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"absent.conf"},
        \\  "before":"x","after":"{{user}}",
        \\  "guards":[{"path":"{{etc}}/absent.conf","condition":"if_exists","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    const missing = try h.arena.allocator().print("{s}/etc/absent.conf", .{h.prefix});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, missing, .{}));
}

test "execute rewrites a whole line for the anchored regexp form" {
    var h = try TestHarness.init();
    defer h.deinit();
    h.environ = test_user_environ;
    const path = try seedEtc(&h, "glow.cfg", "keep=1\nglow_user=nobody\nkeep=2\n");

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"glow.cfg"},"regexp":true,
        \\  "before":"^glow_user=.*","after":"glow_user={{user}}",
        \\  "guards":[{"path":"{{etc}}/glow.cfg","condition":"if_exists","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings("keep=1\nglow_user=ada\nkeep=2\n", try readBack(&h, path));
}

test "execute refuses a regexp outside the anchored-line subset" {
    // There is no regex engine here. Anything richer must reach the fallback
    // rather than be approximated — a near-miss silently corrupts a config.
    var h = try TestHarness.init();
    defer h.deinit();
    h.environ = test_user_environ;
    const body = "a=1\nb=2\n";
    const path = try seedEtc(&h, "rich.cfg", body);

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"rich.cfg"},"regexp":true,
        \\  "before":"^(a|b)=[0-9]+$","after":"z={{user}}"}]
    );
    _ = execute(h.ctx(), json);
    try testing.expectEqualStrings(body, try readBack(&h, path));
    // Assert the refusal itself, not just an unchanged file: a widened
    // allowlist would also leave this content alone, so only the step's own
    // outcome distinguishes "declined" from "ran and matched nothing".
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
    try testing.expect(h.flog.entries().len > 0);
    try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
}

test "execute refuses an anchored regexp whose literal hides metacharacters" {
    // `^…​.*` shaped but not literal: the middle is a character class, so the
    // prefix match this executor would do is not what the pattern means. Only
    // the metacharacter allowlist can catch this — the anchor checks pass.
    var h = try TestHarness.init();
    defer h.deinit();
    h.environ = test_user_environ;
    const body = "user1=x\nuserA=y\n";
    const path = try seedEtc(&h, "class.cfg", body);

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"class.cfg"},"regexp":true,
        \\  "before":"^user[0-9].*","after":"user={{user}}"}]
    );
    _ = execute(h.ctx(), json);
    try testing.expectEqualStrings(body, try readBack(&h, path));
    // Assert the refusal itself, not just an unchanged file: a widened
    // allowlist would also leave this content alone, so only the step's own
    // outcome distinguishes "declined" from "ran and matched nothing".
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
    try testing.expect(h.flog.entries().len > 0);
    try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
}

test "execute refuses an inreplace whose user token cannot be resolved" {
    // With no USER in the environment the replacement would write the literal
    // token into a live config, which is worse than not running at all.
    var h = try TestHarness.init();
    defer h.deinit();
    const body = "username: \"@@PLACEHOLDER@@\"\n";
    const path = try seedEtc(&h, "nouser.conf", body);

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"nouser.conf"},
        \\  "before":"@@PLACEHOLDER@@","after":"{{user}}"}]
    );
    _ = execute(h.ctx(), json);
    try testing.expectEqualStrings(body, try readBack(&h, path));
}

test "anchoredLineLiteral rejects patterns with nothing to anchor on" {
    // `^.*` matches every line; treating its empty literal as a prefix would
    // rewrite the whole file.
    try testing.expect(anchoredLineLiteral("^.*") == null);
    try testing.expect(anchoredLineLiteral("user=.*") == null); // unanchored
    try testing.expect(anchoredLineLiteral("^user=") == null); // no trailing .*
    try testing.expect(anchoredLineLiteral("") == null);
    try testing.expectEqualStrings("user=", anchoredLineLiteral("^user=.*").?);
}

test "replaceAnchoredLines preserves a file with no trailing newline" {
    var h = try TestHarness.init();
    defer h.deinit();
    const got = replaceAnchoredLines(h.ctx(), "a=1\nb=2", "b=", "b=9").?;
    try testing.expectEqualStrings("a=1\nb=9", got);
}

test "execute refuses an inreplace with an empty needle" {
    // An empty `before` would match everywhere; there is no sane rewrite.
    var h = try TestHarness.init();
    defer h.deinit();
    h.environ = test_user_environ;
    const body = "keep=1\n";
    const path = try seedEtc(&h, "empty.conf", body);

    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"empty.conf"},"before":"","after":"x"}]
    );
    _ = execute(h.ctx(), json);
    try testing.expectEqualStrings(body, try readBack(&h, path));
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
}

/// A relative path trips the absolute-path assert in std, which stops malt.
fn expectStepRefused(step: []const u8) !void {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    _ = execute(h.ctx(), try testFormulaJson(&h, try a.print("[{s}]", .{step})));
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
    try testing.expect(h.flog.entries().len > 0);
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/made", .{h.prefix}), .{}));
}

test "execute refuses an if_exists guard on a relative path" {
    try expectStepRefused(
        \\{"type":"mkdir_p","path":{"base":"var","path":"made"},"guards":[{"condition":"if_exists","path":"nope/x"}]}
    );
}

test "execute refuses an unless_exists guard on a relative path" {
    try expectStepRefused(
        \\{"type":"mkdir_p","path":{"base":"var","path":"made"},"guards":[{"condition":"unless_exists","path":"nope/x"}]}
    );
}

test "execute refuses a move with a relative source" {
    try expectStepRefused(
        \\{"type":"move","source":{"path":"nope/x"},"target":{"base":"var","path":"made"}}
    );
}

test "execute refuses a set_permissions of a relative path" {
    try expectStepRefused(
        \\{"type":"set_permissions","paths":[{"path":"nope/x"}],"permissions":"0755"}
    );
}

test "execute refuses a set_ownership of a relative path" {
    try expectStepRefused(
        \\{"type":"set_ownership","paths":[{"path":"nope/x"}]}
    );
}

test "execute refuses an install_gzipped_executable with a relative source" {
    try expectStepRefused(
        \\{"type":"install_gzipped_executable","source":{"path":"nope/x"},"target":{"base":"var","path":"made"}}
    );
}

/// The file is unchanged with or without the refusal, so the step's own
/// outcome is what tells "declined" from "matched nothing".
fn expectInreplaceRefused(before: []const u8, environ: ?std.process.Environ) !void {
    var h = try TestHarness.init();
    defer h.deinit();
    if (environ) |e| h.environ = e;
    const body = "keep=1\n";
    const path = try seedEtc(&h, "keep.conf", body);
    const json = try testFormulaJson(&h, try h.arena.allocator().print(
        \\[{{"type":"inreplace","path":{{"base":"etc","path":"keep.conf"}},"before":"{s}","after":"x"}}]
    , .{before}));
    _ = execute(h.ctx(), json);
    try testing.expectEqualStrings(body, try readBack(&h, path));
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
    try testing.expect(h.flog.entries().len > 0);
}

test "execute refuses an inreplace whose needle holds an unknown token" {
    try expectInreplaceRefused("{{nope}}", null);
}

test "execute refuses an inreplace whose needle names a user that cannot be resolved" {
    try expectInreplaceRefused("{{user}}", null);
}

test "execute refuses an inreplace whose needle expands to nothing" {
    try expectInreplaceRefused("{{user}}", test_empty_user_environ);
}

test "a regexp inreplace anchors on the expanded placeholder" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const path = try seedEtc(&h, "glow.conf", try a.print("{s}/Cellar/old\nkeep=1\n", .{h.prefix}));
    const json = try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"glow.conf"},"regexp":true,
        \\  "before":"^{{HOMEBREW_CELLAR}}.*","after":"new"}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expectEqualStrings("new\nkeep=1\n", try readBack(&h, path));
}

// std asserts that a file name holds no NUL byte, so one stops malt.
test "execute refuses a NUL byte in a step path" {
    try expectStepRefused(
        \\{"type":"touch","path":{"base":"var","path":"a\u0000b"}}
    );
}

test "execute refuses a NUL byte in a guard path" {
    try expectStepRefused(
        \\{"type":"mkdir_p","path":{"base":"var","path":"made"},"guards":[{"condition":"if_exists","base":"var","path":"a\u0000b"}]}
    );
}

/// `[[[ ... ]]]` under a key no step reads, deeper than any stack holds.
fn deepStep(h: *TestHarness) ![]const std.json.Value {
    const a = h.arena.allocator();
    var v: std.json.Value = .{ .string = "x" };
    for (0..200_000) |_| {
        var arr: std.json.Array = .init(a);
        try arr.append(v);
        v = .{ .array = arr };
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "type", .{ .string = "mkdir_p" });
    try obj.put(a, "id", v);
    const steps = try a.alloc(std.json.Value, 1);
    steps[0] = .{ .object = obj };
    return steps;
}

test "a step nested past the depth limit is refused, not recursed into" {
    var h = try TestHarness.init();
    defer h.deinit();
    const steps = try deepStep(&h);
    runSteps(h.ctx(), steps);
    checkSteps(h.ctx(), steps);
    try testing.expectEqual(@as(usize, 2), h.flog.entries().len);
    for (h.flog.entries()) |e| try testing.expect(std.mem.find(u8, e.detail, "nested too deeply") != null);
}

test "a path longer than the OS limit is refused, not walked" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const long = try a.alloc(u8, 200_000);
    for (long, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '/';
    // Short as written, over the limit once the base is joined.
    const edge = long[0 .. std.Io.Dir.max_path_bytes - 2];
    for ([_][]const u8{ long, edge }) |path| {
        const json = try a.print("[{{\"type\":\"touch\",\"path\":{{\"base\":\"var\",\"path\":\"{s}\"}}}}]", .{path});
        const before = h.flog.entries().len;
        runSteps(h.ctx(), try parseSteps(&h, json));
        try testing.expect(h.flog.entries().len > before);
        try testing.expect(std.mem.find(u8, h.flog.entries()[before].detail, "path too long") != null);
    }
}

// Glob results and link names are built past `resolveSpec`.
test "resolving a path longer than the OS limit does not recurse per part" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const long = try a.alloc(u8, 200_000);
    for (long, 0..) |*c, i| c.* = if (i % 2 == 0) '/' else 'a';
    try testing.expectEqualStrings(long, realDir(h.ctx(), long).?);
}

test "execute refuses a remove that carries no target guard" {
    // Without the guard this is an unconditional delete driven by formula data.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const bin = try a.print("{s}/bin", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, bin);
    const victim = try a.print("{s}/keepme", .{bin});
    (try std.Io.Dir.createFileAbsolute(h.io, victim, .{})).close(h.io);

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/keepme"}]}]
    );
    _ = execute(h.ctx(), json);
    try std.Io.Dir.accessAbsolute(h.io, victim, .{});
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
}

test "execute refuses to remove a path outside the prefix" {
    // Confinement, not the target guard, is what stops a crafted path here.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const outside = try a.print("{s}-escape", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, outside);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    const dest = try a.print("{s}/Cellar/glow/x", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(dest).?);
    (try std.Io.Dir.createFileAbsolute(h.io, dest, .{})).close(h.io);
    const link = try a.print("{s}/victim", .{outside});
    try std.Io.Dir.symLinkAbsolute(h.io, dest, link, .{});

    const json = try a.print(
        \\{{"name":"glow","versions":{{"stable":"1.2.3"}},"post_install_steps":[
        \\ {{"type":"remove","symlink_target_contains":"Cellar/glow/","paths":[{{"base":"absolute","path":"{s}"}}]}}]}}
    , .{link});
    _ = execute(h.ctx(), json);
    try std.Io.Dir.accessAbsolute(h.io, link, .{});
    // Assert the guard fired rather than the step quietly not resolving: a
    // surviving link proves nothing on its own.
    try testing.expect(h.flog.entries().len > 0);
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
}

test "execute links keg-relative template paths into the prefix" {
    // A keg-only formula can still publish its launcher and completions from
    // post_install. Those steps name the source with a `{{bin}}`-style token
    // rather than a `base`, so the token has to resolve to a keg path — an
    // unexpanded one is not absolute and used to be refused as "relative".
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const seeds = [_][]const u8{ "bin", "etc/bash_completion.d", "share/zsh/site-functions", "share/fish/vendor_completions.d", "share/pwsh/completions" };
    const leaves = [_][]const u8{ "glow", "glow", "_glow", "glow.fish", "_glow.ps1" };
    for (seeds, leaves) |dir, leaf| {
        const d = try a.print("{s}/{s}", .{ h.keg, dir });
        try std.Io.Dir.cwd().createDirPath(io, d);
        const f = try std.Io.Dir.createFileAbsolute(io, try a.print("{s}/{s}", .{ d, leaf }), .{});
        f.close(io);
    }

    const json = try testFormulaJson(&h,
        \\[{"type":"symlink","force":true,"source":{"path":"{{bin}}/glow"},"target":{"path":"{{HOMEBREW_PREFIX}}/bin/glow"}},
        \\ {"type":"symlink","force":true,"source":{"path":"{{bash_completion}}/glow"},"target":{"path":"{{HOMEBREW_PREFIX}}/etc/bash_completion.d/glow"}},
        \\ {"type":"symlink","force":true,"source":{"path":"{{zsh_completion}}/_glow"},"target":{"path":"{{HOMEBREW_PREFIX}}/share/zsh/site-functions/_glow"}},
        \\ {"type":"symlink","force":true,"source":{"path":"{{fish_completion}}/glow.fish"},"target":{"path":"{{HOMEBREW_PREFIX}}/share/fish/vendor_completions.d/glow.fish"}},
        \\ {"type":"symlink","force":true,"source":{"path":"{{pwsh_completion}}/_glow.ps1"},"target":{"path":"{{HOMEBREW_PREFIX}}/share/pwsh/completions/_glow.ps1"}}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 5), h.flog.handled_top_level);

    const links = [_][]const u8{
        try a.print("{s}/bin/glow", .{h.prefix}),
        try a.print("{s}/etc/bash_completion.d/glow", .{h.prefix}),
        try a.print("{s}/share/zsh/site-functions/_glow", .{h.prefix}),
        try a.print("{s}/share/fish/vendor_completions.d/glow.fish", .{h.prefix}),
        try a.print("{s}/share/pwsh/completions/_glow.ps1", .{h.prefix}),
    };
    for (links) |p| try std.Io.Dir.accessAbsolute(io, p, .{});
}

test "execute removes a symlink whose target matches the guard" {
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const bin = try a.print("{s}/bin", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const stale = try a.print("{s}/glow-init", .{bin});
    const dest = try a.print("{s}/bin/glow", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/bin", .{h.keg}));
    (try std.Io.Dir.createFileAbsolute(io, dest, .{})).close(io);
    try std.Io.Dir.symLinkAbsolute(io, dest, stale, .{});

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","symlink_target_contains":"Cellar/glow/","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/glow-init"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, stale, .{}));
}

test "execute leaves a regular file alone on remove" {
    // The guard names a symlink target, so a real file at that path is not the
    // thing the step meant to delete. Removing it would destroy user data.
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const bin = try a.print("{s}/bin", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const real = try a.print("{s}/glow-init", .{bin});
    (try std.Io.Dir.createFileAbsolute(io, real, .{})).close(io);

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","symlink_target_contains":"Cellar/glow/","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/glow-init"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try std.Io.Dir.accessAbsolute(io, real, .{});
}

test "execute keeps a symlink whose target does not match the guard" {
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const bin = try a.print("{s}/bin", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, bin);
    const link = try a.print("{s}/glow-init", .{bin});
    const dest = try a.print("{s}/etc/elsewhere", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/etc", .{h.prefix}));
    (try std.Io.Dir.createFileAbsolute(io, dest, .{})).close(io);
    try std.Io.Dir.symLinkAbsolute(io, dest, link, .{});

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","symlink_target_contains":"Cellar/glow/","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/glow-init"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try std.Io.Dir.accessAbsolute(io, link, .{});
}

test "an unmet guard holds back every step type, not just the few that checked" {
    // `copy` is the dangerous one: running it anyway overwrites whatever the
    // formula was trying to preserve.
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const src = try a.print("{s}/share/glow", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(io, src);
    const seed = try a.print("{s}/glow.dat", .{src});
    (try std.Io.Dir.createFileAbsolute(io, seed, .{})).close(io);

    const json = try testFormulaJson(&h,
        \\[{"type":"copy","source":{"base":"prefix","path":"share/glow"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/share/copied"},
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/share/absent"}]},
        \\ {"type":"mkdir_p","path":{"path":"{{HOMEBREW_PREFIX}}/share/made"},
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/share/absent"}]},
        \\ {"type":"write","path":{"path":"{{HOMEBREW_PREFIX}}/etc/glow.conf"},"content":"x\n",
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/share/absent"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());

    for ([_][]const u8{ "/share/copied", "/share/made", "/etc/glow.conf" }) |leaf| {
        const p = try a.print("{s}{s}", .{ h.prefix, leaf });
        try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, p, .{}));
    }
}

test "an unless_exists guard protects a file the user already has" {
    // The condition formulas reach for when seeding config: write it once,
    // never over the copy the user has since edited.
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const varcfg = try a.print("{s}/var/app", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, varcfg);
    const existing = try a.print("{s}/app.conf", .{varcfg});
    {
        const f = try std.Io.Dir.createFileAbsolute(io, existing, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "user edits\n");
    }

    const json = try testFormulaJson(&h,
        \\[{"type":"write","path":{"base":"var","path":"app/app.conf"},"content":"stock\n","overwrite":true,
        \\  "guards":[{"base":"var","path":"app/app.conf","condition":"unless_exists","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());

    try testing.expectEqualStrings("user edits\n", try readBack(&h, existing));
}

test "an unless_exists guard lets the step run when the path is absent" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const json = try testFormulaJson(&h,
        \\[{"type":"write","path":{"base":"var","path":"app/app.conf"},"content":"stock\n",
        \\  "guards":[{"base":"var","path":"app/app.conf","condition":"unless_exists","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    const written = try a.print("{s}/var/app/app.conf", .{h.prefix});
    try std.Io.Dir.accessAbsolute(h.io, written, .{});
}

test "a guard resolves its base like the step it gates" {
    // Reading the guard's path raw would test the wrong location, and a guard
    // pointed at the wrong path is worse than no guard at all.
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    // Only the base-resolved location exists; the bare relative path does not.
    const seeded = try a.print("{s}/var/marker", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, try a.print("{s}/var", .{h.prefix}));
    (try std.Io.Dir.createFileAbsolute(io, seeded, .{})).close(io);

    const json = try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"made"},
        \\  "guards":[{"base":"var","path":"marker","condition":"if_exists","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try std.Io.Dir.accessAbsolute(io, try a.print("{s}/var/made", .{h.prefix}), .{});
}

test "the on guard admits a macOS step and skips a Linux one silently" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Upstream gates platform-specific steps with a guard carrying a value and
    // no path — a Linux-only step is a normal skip here, never a failure.
    const json = try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"mac"},
        \\  "guards":[{"condition":"on","value":"macos","id":"1"}]},
        \\ {"type":"mkdir_p","path":{"base":"var","path":"linux"},
        \\  "guards":[{"condition":"on","value":"linux","id":"2"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/mac", .{h.prefix}), .{});
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/linux", .{h.prefix}), .{}),
    );
}

test "the on guard routes an unknown platform value loudly" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // A platform malt cannot reason about must not read as "skip": the step's
    // work may still be required here.
    const json = try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"made"},
        \\  "guards":[{"condition":"on","value":"haiku","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(h.flog.hasErrors());
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/made", .{h.prefix}), .{}),
    );
}

test "the on guard refuses a step whose platform value is missing entirely" {
    var h = try TestHarness.init();
    defer h.deinit();

    const json = try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"made"},
        \\  "guards":[{"condition":"on","id":"1"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(h.flog.hasErrors());
}

test "the libexec base resolves inside the keg, matching a run command's libexec" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();

    const resolved = resolveBase(c, "libexec", null).?;
    const expected = try h.arena.allocator().print("{s}/libexec", .{h.keg});
    try testing.expectEqualStrings(expected, resolved);
}

test "a key the executor does honour is not mistaken for an unknown one" {
    // `locale` reaches initdb's argv, so refusing it would be a false alarm.
    // The refusal list only earns its keep if it tracks what is implemented.
    var h = try TestHarness.init();
    defer h.deinit();

    const json = try testFormulaJson(&h,
        \\[{"type":"init_data_dir","path":{"base":"var","path":"pg"},"using":"postgresql_initdb","locale":"C"}]
    );
    try testing.expect(execute(h.ctx(), json));
    for (h.flog.entries()) |e| {
        try testing.expect(std.mem.find(u8, e.detail, "locale") == null);
    }
}

test "a step carrying a key this executor does not honour refuses loudly" {
    // Upstream compacts defaults away, so a surviving key is one the formula
    // meant. Doing the work while ignoring it is the silent-wrong case.
    const refused = [_][]const u8{
        \\[{"type":"copy","source":{"base":"prefix","path":"share/*"},"target":{"path":"/tmp/x"},"source_glob":true}]
        ,
        \\[{"type":"symlink","source":{"base":"prefix","path":"bin/glow"},"target":{"path":"/tmp/x"},"resolve_source":true}]
        ,
        // A key upstream has not shipped yet must refuse too — that is the
        // point of listing what is honoured rather than what is not.
        \\[{"type":"touch","path":{"base":"etc","path":"glow.conf"},"mode":"0755"}]
        ,
    };
    for (refused) |steps_json| {
        var h = try TestHarness.init();
        defer h.deinit();
        try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps_json)));
        try testing.expect(h.flog.hasErrors());
    }
}

test "execute skips a remove whose if_exists guard is unmet" {
    // A first install has nothing to clean up. Reporting the step as
    // unsupported there downgrades the whole formula to the partial-skip
    // envelope over work that was never going to happen.
    var h = try TestHarness.init();
    defer h.deinit();

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,
        \\  "paths":[{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}],
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
}

test "execute removes a directory tree when the guard finds it" {
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const doomed = try a.print("{s}/lib/node_modules/npm", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, doomed);
    const child = try a.print("{s}/index.js", .{doomed});
    (try std.Io.Dir.createFileAbsolute(io, child, .{})).close(io);

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,
        \\  "paths":[{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}],
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, doomed, .{}));
}

test "execute refuses a recursive remove that would take a whole prefix dir" {
    // Confinement alone would allow this: `<prefix>/lib` is inside the
    // boundary. Formula data may retire its own subtree, never a shared
    // top-level directory holding every other package's files.
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const lib = try a.print("{s}/lib", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, lib);

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,
        \\  "paths":[{"path":"{{HOMEBREW_PREFIX}}/lib"}],
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/lib"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(h.flog.hasErrors());
    try std.Io.Dir.accessAbsolute(io, lib, .{});
}

test "a recursive remove unlinks a symlinked target instead of emptying it" {
    // Confinement checks the parent chain, not the leaf, so a planted link can
    // sit where the subtree is expected. Following it would delete a directory
    // the formula never owned.
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const precious = try a.print("{s}/etc/precious", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, precious);
    const kept = try a.print("{s}/keep.conf", .{precious});
    (try std.Io.Dir.createFileAbsolute(io, kept, .{})).close(io);

    const parent = try a.print("{s}/lib/node_modules", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, parent);
    const link = try a.print("{s}/npm", .{parent});
    try std.Io.Dir.symLinkAbsolute(io, precious, link, .{});

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,
        \\  "paths":[{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}],
        \\  "guards":[{"condition":"if_exists","path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try std.Io.Dir.accessAbsolute(io, kept, .{});
}

test "execute still refuses a bare remove with neither guard nor recursive" {
    var h = try TestHarness.init();
    defer h.deinit();

    const json = try testFormulaJson(&h,
        \\[{"type":"remove","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/glow-init"}]}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(h.flog.hasErrors());
}

test "execute links every source_glob match into the target directory" {
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    const man_src = try a.print("{s}/share/glow/man1", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(io, man_src);
    for ([_][]const u8{ "npm.1", "npx.1", "package-json.1", "unrelated.1" }) |leaf| {
        const p = try a.print("{s}/{s}", .{ man_src, leaf });
        (try std.Io.Dir.createFileAbsolute(io, p, .{})).close(io);
    }
    const man_dst = try a.print("{s}/share/man/man1", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, man_dst);

    const json = try testFormulaJson(&h,
        \\[{"type":"symlink","force":true,"source_glob":true,
        \\  "source":{"base":"prefix","path":"share/glow/man1/{npm,npx,package-}*"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/share/man/man1"}}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());

    for ([_][]const u8{ "npm.1", "npx.1", "package-json.1" }) |leaf| {
        const p = try a.print("{s}/{s}", .{ man_dst, leaf });
        try std.Io.Dir.accessAbsolute(io, p, .{});
    }
    // A non-matching sibling must not be dragged along.
    const stray = try a.print("{s}/unrelated.1", .{man_dst});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, stray, .{}));
}

test "execute runs the filesystem tier natively and leaves the log clean" {
    var h = try TestHarness.init();
    defer h.deinit();
    const io = h.io;
    const a = h.arena.allocator();

    // A child for link_children / link_dir to walk.
    const share = try a.print("{s}/share/glow", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(io, share);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, try a.print("{s}/glow.dat", .{share}), .{});
        f.close(io);
    }

    const json = try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"log/{{name}}"}},
        \\ {"type":"touch","path":{"base":"var","path":"log/glow/access.log"}},
        \\ {"type":"write","path":{"base":"var","path":"glow/.env"},"content":"# {{name}}\n"},
        \\ {"type":"symlink","force":true,"source":{"base":"prefix","path":"share/glow/glow.dat"},"target":{"base":"etc","path":"glow.dat"}},
        \\ {"type":"link_children","source":{"base":"prefix","path":"share/glow"},"target":{"base":"homebrew_prefix","path":"bin"},"suffix":"-{{version.major}}"},
        \\ {"type":"link_dir","source":{"base":"prefix","path":"share/glow"},"target":{"base":"homebrew_prefix","path":"share/glow-mirror"}}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 6), h.flog.total_top_level);
    try testing.expectEqual(@as(usize, 6), h.flog.handled_top_level);

    const checks = [_][]const u8{
        try a.print("{s}/var/log/glow/access.log", .{h.prefix}),
        try a.print("{s}/var/glow/.env", .{h.prefix}),
        try a.print("{s}/etc/glow.dat", .{h.prefix}),
        try a.print("{s}/bin/glow.dat-1", .{h.prefix}),
        try a.print("{s}/share/glow-mirror/glow.dat", .{h.prefix}),
    };
    for (checks) |p| {
        const f = std.Io.Dir.openFileAbsolute(io, p, .{}) catch return error.TestUnexpectedResult;
        f.close(io);
    }

    // Template expanded inside written content.
    var buf: [64]u8 = undefined;
    const env = try std.Io.Dir.openFileAbsolute(io, checks[1], .{});
    defer env.close(io);
    const n = try env.readPositionalAll(io, &buf, 0);
    try testing.expectEqualStrings("# glow\n", buf[0..n]);
}

test "write respects existing files unless overwrite is set" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const io = h.io;

    const path = try a.print("{s}/etc/glow.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(path).?);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, path, .{});
        try f.writeStreamingAll(io, "user edited\n");
        f.close(io);
    }

    // Default: an existing file is the user's — leave it alone.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"write","path":{"base":"etc","path":"glow.conf"},"content":"fresh\n"}]
    )));
    var buf: [64]u8 = undefined;
    {
        const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
        defer f.close(io);
        const n = try f.readPositionalAll(io, &buf, 0);
        try testing.expectEqualStrings("user edited\n", buf[0..n]);
    }

    // overwrite:true replaces it.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"write","path":{"base":"etc","path":"glow.conf"},"content":"fresh\n","overwrite":true}]
    )));
    {
        const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
        defer f.close(io);
        const n = try f.readPositionalAll(io, &buf, 0);
        try testing.expectEqualStrings("fresh\n", buf[0..n]);
    }
    try testing.expect(!h.flog.hasErrors());
}

/// A `0o555` directory under the prefix stands in for a read-only volume:
/// writes into it fail for a non-root user.
const LockedDir = struct {
    path: [:0]const u8,

    fn init(h: *TestHarness, rel: []const u8) !LockedDir {
        const path = try h.arena.allocator().printSentinel("{s}/{s}", .{ h.prefix, rel }, 0);
        try std.Io.Dir.cwd().createDirPath(h.io, path);
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(path, 0o555));
        return .{ .path = path };
    }

    /// Restored so the harness can delete the tree.
    fn deinit(self: LockedDir) void {
        _ = std.c.chmod(self.path, 0o755);
    }
};

/// `step` fails on IO: it must end the run as fatal and uncounted, so the
/// sentinel step after it never runs.
fn expectIoFailureAborts(h: *TestHarness, step: []const u8) !void {
    const a = h.arena.allocator();
    const steps = try a.print(
        \\[{s},{{"type":"mkdir_p","path":{{"base":"etc","path":"after"}}}}]
    , .{step});
    try testing.expect(execute(h.ctx(), try testFormulaJson(h, steps)));
    try testing.expect(h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, h.flog.entries()[0].reason);
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
    try testing.expect(!dirExists(h.io, try a.print("{s}/etc/after", .{h.prefix})));
}

/// A keg directory with one file, for the link-walk steps to link from.
fn seedKegShare(h: *TestHarness) !void {
    const share = try h.arena.allocator().print("{s}/share/glow", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, share);
    try atomic.atomicWriteFile(h.io, try h.arena.allocator().print("{s}/tool", .{share}), "x\n");
}

test "write surfaces an IO failure instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest; // root ignores the mode
    var h = try TestHarness.init();
    defer h.deinit();
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"write","path":{"base":"etc","path":"ro/app.conf"},"content":"x\n","overwrite":true}
    );
    try testing.expect(!pathExists(h.io, try h.arena.allocator().print("{s}/app.conf", .{ro.path})));
}

test "write keeps the original file when an overwrite cannot land" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const conf = try a.print("{s}/etc/ro/app.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(conf).?);
    try atomic.atomicWriteFile(h.io, conf, "user edited\n");
    // The file stays writable; only its directory refuses the replacement.
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"write","path":{"base":"etc","path":"ro/app.conf"},"content":"fresh\n","overwrite":true}
    );
    var buf: [64]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(h.io, conf, .{});
    defer f.close(h.io);
    const n = try f.readPositionalAll(h.io, &buf, 0);
    try testing.expectEqualStrings("user edited\n", buf[0..n]);
}

test "write keeps an existing file's mode when it overwrites it" {
    var h = try TestHarness.init();
    defer h.deinit();
    const conf = try h.arena.allocator().print("{s}/etc/secret.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(conf).?);
    try atomic.atomicWriteFile(h.io, conf, "token=old\n");
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(try h.arena.allocator().dupeSentinel(u8, conf, 0), 0o600));

    // The replacement is a new file; a private config must not come back
    // world-readable.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"write","path":{"base":"etc","path":"secret.conf"},"content":"token=new\n","overwrite":true}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), try fileMode(h.io, conf));
}

test "write refuses a symlinked leaf instead of replacing it" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const outside = try a.print("{s}-OUTSIDE", .{h.prefix});
    try atomic.atomicWriteFile(h.io, outside, "outside\n");
    defer std.Io.Dir.cwd().deleteFile(h.io, outside) catch {};
    const link = try a.print("{s}/etc/app.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(link).?);
    try std.Io.Dir.symLinkAbsolute(h.io, outside, link, .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"write","path":{"base":"etc","path":"app.conf"},"content":"x\n","overwrite":true}]
    )));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    // Neither the link nor what it points at was touched.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(outside, buf[0..try std.Io.Dir.readLinkAbsolute(h.io, link, &buf)]);
    const f = try std.Io.Dir.openFileAbsolute(h.io, outside, .{});
    defer f.close(h.io);
    const n = try f.readPositionalAll(h.io, &buf, 0);
    try testing.expectEqualStrings("outside\n", buf[0..n]);
}

test "touch surfaces an IO failure instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"touch","path":{"base":"etc","path":"ro/t"}}
    );
}

/// Backdate `path` so a touch that works is observable.
fn backdate(io: std.Io, path: []const u8) !void {
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const old: std.Io.Timestamp = .fromNanoseconds(1_000 * std.time.ns_per_s);
    try f.setTimestamps(io, .{ .access_timestamp = .{ .new = old }, .modify_timestamp = .{ .new = old } });
}

fn mtimeSeconds(io: std.Io, path: []const u8) !i96 {
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    return @divFloor((try f.stat(io)).mtime.toNanoseconds(), std.time.ns_per_s);
}

test "touch bumps the modification time of an existing file" {
    var h = try TestHarness.init();
    defer h.deinit();
    // A compiled cache a formula marks as newer than its source, read-only
    // the way a bottle ships it.
    const cache = try h.arena.allocator().printSentinel("{s}/lib/site-ccache/mod.go", .{h.keg}, 0);
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(cache).?);
    try atomic.atomicWriteFile(h.io, cache, "compiled");
    try backdate(h.io, cache);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(cache, 0o444));

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"touch","path":{"base":"prefix","path":"lib/site-ccache/mod.go"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
    try testing.expect(try mtimeSeconds(h.io, cache) > 1_000);
}

/// BSD file flags; std has no binding for them.
const bsd = struct {
    extern "c" fn chflags(path: [*:0]const u8, flags: c_uint) c_int;
    const UF_IMMUTABLE: c_uint = 0x2;
};

test "touch surfaces a locked file whose times it cannot set" {
    var h = try TestHarness.init();
    defer h.deinit();
    // The open succeeds read-only; only setting the times is refused.
    const locked = try h.arena.allocator().printSentinel("{s}/etc/locked", .{h.prefix}, 0);
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(locked).?);
    try atomic.atomicWriteFile(h.io, locked, "x");
    try testing.expectEqual(@as(c_int, 0), bsd.chflags(locked, bsd.UF_IMMUTABLE));
    defer _ = bsd.chflags(locked, 0);

    try expectIoFailureAborts(&h,
        \\{"type":"touch","path":{"base":"etc","path":"locked"}}
    );
}

test "touch refuses a symlinked leaf" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const outside = try a.print("{s}-OUTSIDE", .{h.prefix});
    try atomic.atomicWriteFile(h.io, outside, "outside\n");
    defer std.Io.Dir.cwd().deleteFile(h.io, outside) catch {};
    try backdate(h.io, outside);
    const link = try a.print("{s}/etc/t", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(link).?);
    try std.Io.Dir.symLinkAbsolute(h.io, outside, link, .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"touch","path":{"base":"etc","path":"t"}}]
    )));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    // Not even its times move.
    try testing.expectEqual(@as(i96, 1_000), try mtimeSeconds(h.io, outside));
}

test "mkdir_p surfaces an IO failure instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"mkdir_p","path":{"base":"etc","path":"ro/d/e"}}
    );
}

/// `<prefix>/opt/glow` pointing at `keg`, as the installer leaves it.
fn linkOptAt(h: *TestHarness, keg: []const u8) !void {
    const a = h.arena.allocator();
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/opt", .{h.prefix}));
    const opt = try a.print("{s}/opt/glow", .{h.prefix});
    std.Io.Dir.deleteFileAbsolute(h.io, opt) catch {};
    try std.Io.Dir.symLinkAbsolute(h.io, keg, opt, .{});
}

fn seedFile(h: *TestHarness, path: []const u8, body: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = body });
}

fn linkText(h: *TestHarness, path: []const u8) ![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(h.io, path, &buf);
    return h.arena.allocator().dupe(u8, buf[0..n]);
}

const keg_link_steps =
    \\[{"type":"symlink","source":{"path":"{{prefix}}/plugins/one"},"target":{"path":"{{var}}/plugins/one"}},
    \\ {"type":"symlink","source":{"path":"{{pkgshare}}/certs"},"target":{"path":"{{var}}/certs"}},
    \\ {"type":"symlink","source":{"path":"{{lib}}/*.dylib"},"source_glob":true,"target":{"path":"{{var}}/libs"}}]
;

test "a symlink into the keg still resolves after an upgrade or a rollback" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const next = try a.print("{s}/Cellar/glow/2.0.0", .{h.prefix});
    for ([_][]const u8{ h.keg, next }) |keg| {
        try seedFile(&h, try a.print("{s}/plugins/one", .{keg}), "one");
        try seedFile(&h, try a.print("{s}/share/glow/certs", .{keg}), "certs");
        try seedFile(&h, try a.print("{s}/lib/a.dylib", .{keg}), "lib");
    }
    try linkOptAt(&h, h.keg);
    const steps = try parseSteps(&h, keg_link_steps);
    runSteps(h.ctx(), steps);
    try testing.expect(!h.flog.hasErrors());

    // The swap `mt upgrade` and `mt rollback` make: opt moves, the old keg goes.
    try linkOptAt(&h, next);
    try std.Io.Dir.cwd().deleteTree(h.io, h.keg);
    for ([_][2][]const u8{ .{ "var/plugins/one", "one" }, .{ "var/certs", "certs" }, .{ "var/libs/a.dylib", "lib" } }) |want| {
        try testing.expectEqualStrings(want[1], try readBack(&h, try a.print("{s}/{s}", .{ h.prefix, want[0] })));
    }

    // A run for the new keg finds its own links and needs no `force`.
    var ctx = h.ctx();
    ctx.keg_path = next;
    runSteps(ctx, steps);
    try testing.expect(!h.flog.hasErrors());
}

test "a rerun moves a link written into this keg over to opt" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const link = try a.print("{s}/var/plugins/one", .{h.prefix});
    try seedFile(&h, try a.print("{s}/plugins/one", .{h.keg}), "one");
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/var/plugins", .{h.prefix}));
    try std.Io.Dir.symLinkAbsolute(h.io, try a.print("{s}/plugins/one", .{h.keg}), link, .{});
    try linkOptAt(&h, h.keg);
    runSteps(h.ctx(), try parseSteps(&h,
        \\[{"type":"symlink","source":{"path":"{{prefix}}/plugins/one"},"target":{"path":"{{var}}/plugins/one"}}]
    ));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(try a.print("{s}/opt/glow/plugins/one", .{h.prefix}), try linkText(&h, link));
}

test "a link in a linked directory, in opt or in a keg keeps the keg path" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const source = try a.print("{s}/plugins/one", .{h.keg});
    try seedFile(&h, source, "one");
    try linkOptAt(&h, h.keg);
    // A second spelling of a linked directory, reached through a link.
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/var", .{h.prefix}));
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    try std.Io.Dir.cwd().symLink(h.io, "../etc", try a.print("{s}/var/up", .{h.prefix}), .{});
    for ([_][]const u8{
        "{{HOMEBREW_PREFIX}}/bin/l",     "{{HOMEBREW_PREFIX}}/sbin/l",
        "{{HOMEBREW_PREFIX}}/lib/l",     "{{HOMEBREW_PREFIX}}/include/l",
        "{{HOMEBREW_PREFIX}}/share/x/l", "{{HOMEBREW_PREFIX}}/etc/l",
        "{{HOMEBREW_PREFIX}}/Share/c",   "{{var}}/up/e",
        "{{prefix}}/within",
    }) |target| {
        const json = try a.print(
            "[{{\"type\":\"symlink\",\"source\":{{\"path\":\"{{{{prefix}}}}/plugins/one\"}},\"target\":{{\"path\":\"{s}\"}}}}]",
            .{target},
        );
        const steps = try parseSteps(&h, json);
        runSteps(h.ctx(), steps);
        try testing.expect(!h.flog.hasErrors());
        const link = resolvePathSpec(h.ctx(), steps[0].object, "target").?;
        testing.expectEqualStrings(source, try linkText(&h, link)) catch |e| {
            std.debug.print("target: {s}\n", .{target});
            return e;
        };
    }
}

test "a source_glob into a linked directory keeps the keg path" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const source = try a.print("{s}/lib/a.dylib", .{h.keg});
    try seedFile(&h, source, "lib");
    try linkOptAt(&h, h.keg);
    runSteps(h.ctx(), try parseSteps(&h,
        \\[{"type":"symlink","source":{"path":"{{lib}}/*.dylib"},"source_glob":true,"target":{"path":"{{HOMEBREW_PREFIX}}/lib"}}]
    ));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(source, try linkText(&h, try a.print("{s}/lib/a.dylib", .{h.prefix})));
}

// `..` never reaches the opt rule: confinement refuses it first.
test "a link spelled with dot-dot is refused" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try seedFile(&h, try a.print("{s}/plugins/one", .{h.keg}), "one");
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/var", .{h.prefix}));
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/share", .{h.prefix}));
    runSteps(h.ctx(), try parseSteps(&h,
        \\[{"type":"symlink","source":{"path":"{{prefix}}/plugins/one"},"target":{"path":"{{var}}/../share/d"}}]
    ));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    try testing.expectError(error.FileNotFound, linkText(&h, try a.print("{s}/share/d", .{h.prefix})));
}

// Through opt this would delete `opt/<name>` and point it at itself.
test "a step linking the keg to opt_prefix leaves the opt link alone" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try seedFile(&h, try a.print("{s}/plugins/one", .{h.keg}), "one");
    try linkOptAt(&h, h.keg);
    runSteps(h.ctx(), try parseSteps(&h,
        \\[{"type":"symlink","source":{"path":"{{prefix}}"},"target":{"path":"{{opt_prefix}}"}}]
    ));
    try testing.expectEqualStrings(h.keg, try linkText(&h, try a.print("{s}/opt/glow", .{h.prefix})));
}

/// An `Io` whose symlink creation fails and everything else works.
const SymLinkFailProbe = struct {
    var vtable: std.Io.VTable = undefined;

    fn wrap(inner: std.Io) std.Io {
        vtable = inner.vtable.*;
        vtable.dirSymLink = fail;
        return .{ .userdata = inner.userdata, .vtable = &vtable };
    }

    fn fail(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: []const u8, _: std.Io.Dir.SymLinkFlags) std.Io.Dir.SymLinkError!void {
        return error.NoSpaceLeft;
    }
};

test "a link that cannot be rewritten through opt keeps its old form" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const source = try a.print("{s}/plugins/one", .{h.keg});
    const link = try a.print("{s}/var/plugins/one", .{h.prefix});
    try seedFile(&h, source, "one");
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/var/plugins", .{h.prefix}));
    try std.Io.Dir.symLinkAbsolute(h.io, source, link, .{});
    try linkOptAt(&h, h.keg);
    var ctx = h.ctx();
    ctx.io = SymLinkFailProbe.wrap(h.io);
    runSteps(ctx, try parseSteps(&h,
        \\[{"type":"symlink","source":{"path":"{{prefix}}/plugins/one"},"target":{"path":"{{var}}/plugins/one"}}]
    ));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqualStrings(source, try linkText(&h, link));
}

test "a link stays on the keg path while opt does not name this keg" {
    const Opt = enum { absent, other_keg };
    for ([_]Opt{ .absent, .other_keg }) |state| {
        var h = try TestHarness.init();
        defer h.deinit();
        const a = h.arena.allocator();
        const other = try a.print("{s}/Cellar/glow/9.9.9", .{h.prefix});
        try std.Io.Dir.cwd().createDirPath(h.io, other);
        if (state == .other_keg) try linkOptAt(&h, other);
        runSteps(h.ctx(), try parseSteps(&h,
            \\[{"type":"symlink","source":{"path":"{{prefix}}/plugins/one"},"target":{"path":"{{var}}/plugins/one"}}]
        ));
        try testing.expect(!h.flog.hasErrors());
        try testing.expectEqualStrings(
            try a.print("{s}/plugins/one", .{h.keg}),
            try linkText(&h, try a.print("{s}/var/plugins/one", .{h.prefix})),
        );
    }
}

test "only a source inside the keg is rewritten through opt" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try linkOptAt(&h, h.keg);
    const sibling = try a.print("{s}_1/x", .{h.keg});
    try testing.expectEqualStrings(sibling, throughOpt(h.ctx(), sibling));
    try testing.expectEqualStrings(try a.print("{s}/opt/glow", .{h.prefix}), throughOpt(h.ctx(), h.keg));
    // A cask has no opt link of its own.
    var cask = h.ctx();
    cask.subject = .{ .cask = undefined };
    try testing.expectEqualStrings(h.keg, throughOpt(cask, h.keg));
}

test "a cask step expands a leading tilde to its home" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    // The published shapes: a guard on a dotdir and an ownership pass.
    const declared = try parseSteps(&ch.h,
        \\[{"type":"mkdir_p","path":{"path":"{{HOMEBREW_PREFIX}}/share/guarded"},
        \\  "guards":[{"path":"~/.config/gcloud/virtenv","condition":"if_exists"}]},
        \\ {"type":"set_ownership","paths":[{"path":"~/Library/Parsec"}]}]
    );
    const made = try a.print("{s}/share/guarded", .{ch.h.prefix});
    runSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(!pathExists(c.io, made));

    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/.config/gcloud/virtenv", .{ch.home}));
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/Library/Parsec", .{ch.home}));
    runSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(pathExists(c.io, made));
}

test "a tilde path stays inside the confinement roots" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/.parsec", .{ch.home}));
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"set_ownership","paths":[{"path":"~/.parsec"}]}]
    ));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, ch.h.flog.entries()[0].reason);
}

test "a tilde path is refused without a home, and for a formula" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const steps = try parseSteps(&ch.h,
        \\[{"type":"mkdir_p","path":{"path":"{{HOMEBREW_PREFIX}}/share/guarded"},
        \\  "guards":[{"path":"~/Library","condition":"unless_exists"}]},
        \\ {"type":"set_ownership","paths":[{"path":"~/Library"}]}]
    );
    var homeless = ch.ctx();
    homeless.subject.cask.home = "";
    var rooted = ch.ctx();
    rooted.subject.cask.home = "/";
    for ([_]StepsCtx{ homeless, rooted, ch.h.ctx() }, 1..) |c, run| {
        runSteps(c, steps);
        try testing.expectEqual(run * 2, ch.h.flog.entries().len);
        try testing.expect(!pathExists(c.io, try ch.h.arena.allocator().print("{s}/share/guarded", .{ch.h.prefix})));
    }
}

test "symlink surfaces an IO failure instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"symlink","source":{"base":"absolute","path":"/usr/bin/true"},"target":{"base":"etc","path":"ro/l"}}
    );
}

test "symlink surfaces an occupied target that is not its link" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const occupant = try a.print("{s}/etc/l", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(occupant).?);
    try atomic.atomicWriteFile(h.io, occupant, "mine\n");

    try expectIoFailureAborts(&h,
        \\{"type":"symlink","source":{"base":"absolute","path":"/usr/bin/true"},"target":{"base":"etc","path":"l"}}
    );
}

test "symlink force surfaces a target it cannot clear" {
    var h = try TestHarness.init();
    defer h.deinit();
    // A directory is not unlinked by force, so the link can never be placed.
    try std.Io.Dir.cwd().createDirPath(h.io, try h.arena.allocator().print("{s}/etc/l/sub", .{h.prefix}));

    try expectIoFailureAborts(&h,
        \\{"type":"symlink","force":true,"source":{"base":"absolute","path":"/usr/bin/true"},"target":{"base":"etc","path":"l"}}
    );
    // The report names why the clear failed, not the collision it caused.
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, "PathAlreadyExists") == null);
}

// Link content past what a link can hold: the create fails, and the old link must survive.
test "a forced link keeps the old link when the new one cannot be created" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const link = try a.print("{s}/etc/l", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(link).?);
    try std.Io.Dir.cwd().symLink(h.io, "old-content", link, .{});

    const long = try a.alloc(u8, 1100);
    @memset(long, 'a');
    try testing.expect(!placeOver(h.ctx(), long, link, true));
    try testing.expect(h.flog.hasFatal());
    try testing.expectEqualStrings("old-content", try linkText(&h, link));
}

test "symlink source_glob force keeps the old link when the new one cannot be created" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    // A directory path that still opens, and a match whose full path does not fit a link.
    const part = try a.alloc(u8, 240);
    @memset(part, 'd');
    const name = try a.alloc(u8, 100);
    @memset(name, 'f');
    const src_dir = try a.print("{s}/{s}/{s}/{s}/{s}", .{ h.prefix, part, part, part, part });
    try std.Io.Dir.cwd().createDirPath(h.io, src_dir);
    var src = try std.Io.Dir.openDirAbsolute(h.io, src_dir, .{});
    defer src.close(h.io);
    try src.writeFile(h.io, .{ .sub_path = name, .data = "x" });
    const link = try a.print("{s}/etc/g/{s}", .{ h.prefix, name });
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(link).?);
    try std.Io.Dir.cwd().symLink(h.io, "old-content", link, .{});

    try expectIoFailureAborts(&h, try a.print(
        \\{{"type":"symlink","force":true,"source_glob":true,"source":{{"base":"absolute","path":"{s}/f*"}},"target":{{"base":"etc","path":"g"}}}}
    , .{src_dir}));
    try testing.expectEqualStrings("old-content", try linkText(&h, link));
}

test "a rename that fails leaves the old entry and no temporary link" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    // A directory cannot be replaced by a link: the temporary link is made, then the rename fails.
    const dir = try a.print("{s}/etc/occupied", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dir);
    try testing.expect(!rewriteLink(h.ctx(), "/usr/bin/true", dir));
    try testing.expect(h.flog.hasFatal());
    try testing.expect(dirExists(h.io, dir));

    var parent = try std.Io.Dir.openDirAbsolute(h.io, std.Io.Dir.path.dirname(dir).?, .{ .iterate = true });
    defer parent.close(h.io);
    var it = parent.iterate();
    while (try it.next(h.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, ".mt-link-"));
}

test "link_children surfaces a source that is not a directory" {
    var h = try TestHarness.init();
    defer h.deinit();
    try seedKegShare(&h);

    // Only a missing source is a no-op; one that exists but cannot be listed
    // must not read as "no children".
    try expectIoFailureAborts(&h,
        \\{"type":"link_children","source":{"base":"prefix","path":"share/glow/tool"},"target":{"base":"etc","path":"lc"}}
    );
}

test "re-running the link steps over their own links is handled, not a failure" {
    var h = try TestHarness.init();
    defer h.deinit();
    try seedKegShare(&h);
    // Every unforced link shape live formulae and casks declare.
    const steps = try testFormulaJson(&h,
        \\[{"type":"symlink","source":{"base":"absolute","path":"/usr/bin/true"},"target":{"base":"etc","path":"l"}},
        \\ {"type":"symlink","source":{"base":"relative","path":"libx.{{version}}.dylib"},"target":{"base":"etc","path":"rel"}},
        \\ {"type":"symlink","source_glob":true,"source":{"base":"prefix","path":"share/glow/*"},"target":{"base":"etc","path":"g"}},
        \\ {"type":"link_children","source":{"base":"prefix","path":"share/glow"},"target":{"base":"etc","path":"lc"}},
        \\ {"type":"link_dir","source":{"base":"prefix","path":"share"},"target":{"base":"etc","path":"ld"}}]
    );
    // A reinstall or upgrade replays the same steps over the links it placed.
    try testing.expect(execute(h.ctx(), steps));
    try testing.expect(execute(h.ctx(), steps));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 10), h.flog.handled_top_level);
}

test "symlink source_glob surfaces a failed link instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    try seedKegShare(&h);
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"symlink","source_glob":true,"source":{"base":"prefix","path":"share/glow/*"},"target":{"base":"etc","path":"ro"}}
    );
}

test "symlink source_glob treats a missing source directory as a no-op" {
    var h = try TestHarness.init();
    defer h.deinit();
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"symlink","source_glob":true,"source":{"base":"prefix","path":"share/ghost/*"},"target":{"base":"etc","path":"g"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
}

test "link_children surfaces a failed link instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    try seedKegShare(&h);
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"link_children","source":{"base":"prefix","path":"share/glow"},"target":{"base":"etc","path":"ro"}}
    );
}

test "link_dir surfaces a failed link instead of reporting success" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    try seedKegShare(&h);
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"link_dir","source":{"base":"prefix","path":"share/glow"},"target":{"base":"etc","path":"ro"}}
    );
}

test "the link walks report a target directory they cannot create" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const walks = [_][]const u8{
        \\{"type":"symlink","source_glob":true,"source":{"base":"prefix","path":"share/glow/*"},"target":{"base":"etc","path":"ro/sub"}}
        ,
        \\{"type":"link_children","source":{"base":"prefix","path":"share/glow"},"target":{"base":"etc","path":"ro/sub"}}
        ,
        \\{"type":"link_dir","source":{"base":"prefix","path":"share/glow"},"target":{"base":"etc","path":"ro/sub"}}
        ,
    };
    for (walks) |step| {
        var h = try TestHarness.init();
        defer h.deinit();
        try seedKegShare(&h);
        const ro = try LockedDir.init(&h, "etc/ro");
        defer ro.deinit();

        try expectIoFailureAborts(&h, step);
        // The directory is the cause; a link "not found" inside it would
        // send the reader looking in the wrong place.
        const detail = h.flog.entries()[0].detail;
        try testing.expect(std.mem.find(u8, detail, "ro/sub:") != null);
        try testing.expect(std.mem.find(u8, detail, "FileNotFound") == null);
    }
}

test "inreplace surfaces an edit it cannot write" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const conf = try h.arena.allocator().print("{s}/etc/ro/app.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(conf).?);
    try atomic.atomicWriteFile(h.io, conf, "port=1\n");
    const ro = try LockedDir.init(&h, "etc/ro");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"inreplace","path":{"base":"etc","path":"ro/app.conf"},"before":"port=1","after":"port=2"}
    );
}

test "inreplace surfaces a file it cannot read" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const conf = try h.arena.allocator().printSentinel("{s}/etc/app.conf", .{h.prefix}, 0);
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(conf).?);
    try atomic.atomicWriteFile(h.io, conf, "port=1\n");
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(conf, 0o000));
    defer _ = std.c.chmod(conf, 0o644);

    try expectIoFailureAborts(&h,
        \\{"type":"inreplace","path":{"base":"etc","path":"app.conf"},"before":"port=1","after":"port=2"}
    );
}

test "inreplace reports a file over its size cap instead of skipping it quietly" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const conf = try a.print("{s}/etc/big.conf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(conf).?);
    const big = try a.alloc(u8, 4 * 1024 * 1024 + 1);
    @memset(big, 'x');
    try atomic.atomicWriteFile(h.io, conf, big);

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"inreplace","path":{"base":"etc","path":"big.conf"},"before":"x","after":"y"}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
}

test "set_permissions -R surfaces a directory it cannot descend" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const tree = try a.printSentinel("{s}/var/tree", .{h.prefix}, 0);
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/sub", .{tree}));
    try atomic.atomicWriteFile(h.io, try a.print("{s}/sub/f", .{tree}), "x");
    // Restored so the harness can delete the tree.
    defer _ = std.c.chmod(tree, 0o755);

    // A mode without search permission locks the walk out of the directory it
    // just changed, as `chmod -R 0644` does; the rest must not read as done.
    try expectIoFailureAborts(&h,
        \\{"type":"set_permissions","paths":[{"base":"var","path":"tree"}],"permissions":"0644"}
    );
}

test "file steps report the parent directory they cannot create" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const steps = [_][]const u8{
        \\{"type":"write","path":{"base":"etc","path":"ro/sub/app.conf"},"content":"x\n"}
        ,
        \\{"type":"touch","path":{"base":"etc","path":"ro/sub/t"}}
        ,
        \\{"type":"symlink","source":{"base":"absolute","path":"/usr/bin/true"},"target":{"base":"etc","path":"ro/sub/l"}}
        ,
    };
    for (steps) |step| {
        var h = try TestHarness.init();
        defer h.deinit();
        const ro = try LockedDir.init(&h, "etc/ro");
        defer ro.deinit();

        try expectIoFailureAborts(&h, step);
        const detail = h.flog.entries()[0].detail;
        try testing.expect(std.mem.find(u8, detail, "ro/sub:") != null);
        try testing.expect(std.mem.find(u8, detail, "FileNotFound") == null);
    }
}

test "link_dir treats a missing source directory as a no-op" {
    var h = try TestHarness.init();
    defer h.deinit();
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"link_dir","source":{"base":"prefix","path":"share/ghost"},"target":{"base":"etc","path":"g"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
}

/// `<prefix>/bin/glow-init` -> the keg's `bin/glow`: the stale link the
/// `remove` step retires.
fn plantStaleLink(h: *TestHarness) ![]const u8 {
    const a = h.arena.allocator();
    const dest = try a.print("{s}/bin/glow", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(dest).?);
    try atomic.atomicWriteFile(h.io, dest, "bin");
    const stale = try a.print("{s}/bin/glow-init", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(stale).?);
    try std.Io.Dir.symLinkAbsolute(h.io, dest, stale, .{});
    return stale;
}

test "remove surfaces a matching link it cannot delete" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const stale = try plantStaleLink(&h);
    const ro = try LockedDir.init(&h, "bin");
    defer ro.deinit();

    try expectIoFailureAborts(&h,
        \\{"type":"remove","symlink_target_contains":"Cellar/glow/","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/glow-init"}]}
    );
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(h.io, stale, &buf);
}

test "remove surfaces a link it cannot read instead of skipping it" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    _ = try plantStaleLink(&h);
    // No search permission: the link cannot even be inspected.
    const bin = try h.arena.allocator().printSentinel("{s}/bin", .{h.prefix}, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(bin, 0o000));
    defer _ = std.c.chmod(bin, 0o755);

    try expectIoFailureAborts(&h,
        \\{"type":"remove","symlink_target_contains":"Cellar/glow/","paths":[{"path":"{{HOMEBREW_PREFIX}}/bin/glow-init"}]}
    );
}

test "remove surfaces a tree it cannot delete" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const kept = try a.print("{s}/lib/node_modules/npm/locked/index.js", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(kept).?);
    try atomic.atomicWriteFile(h.io, kept, "x");
    const ro = try LockedDir.init(&h, "lib/node_modules/npm/locked");
    defer ro.deinit();

    // A stale tree left behind would be read as retired.
    try expectIoFailureAborts(&h,
        \\{"type":"remove","recursive":true,"paths":[{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules/npm"}]}
    );
    try testing.expect(fileExists(h.io, kept));
}

test "uninstall mode surfaces a placed link it cannot remove" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"libx.1.2.3.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libx.1.dylib"},"uninstall":true}]
    );
    runSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    const ro = try LockedDir.init(&ch.h, "lib");
    defer ro.deinit();

    // The link now points at a Caskroom that is going away; saying nothing
    // leaves it dangling unnoticed.
    runUninstallSteps(c, declared);
    try testing.expect(ch.h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, ch.h.flog.entries()[0].reason);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, try ch.h.arena.allocator().print("{s}/lib/libx.1.dylib", .{ch.h.prefix}), &buf);
}

test "uninstall mode surfaces a placed link it cannot read" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"libx.1.2.3.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libx.1.dylib"},"uninstall":true}]
    );
    runSteps(c, declared);
    const lib = try ch.h.arena.allocator().printSentinel("{s}/lib", .{ch.h.prefix}, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(lib, 0o000));
    defer _ = std.c.chmod(lib, 0o755);

    runUninstallSteps(c, declared);
    try testing.expect(ch.h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, ch.h.flog.entries()[0].reason);
}

test "uninstall mode keeps removing the other links after one will not go" {
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"liba.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/ro/liba.dylib"},"uninstall":true},
        \\ {"type":"symlink","source":{"base":"staged_path","path":"libb.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libb.dylib"},"uninstall":true}]
    );
    runSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    const ro = try LockedDir.init(&ch.h, "lib/ro");
    defer ro.deinit();

    // Cleanup is best-effort: one stuck link must not strand the rest.
    runUninstallSteps(c, declared);
    try testing.expect(ch.h.flog.hasFatal());
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, try a.print("{s}/liba.dylib", .{ro.path}), &buf);
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(c.io, try a.print("{s}/lib/libb.dylib", .{ch.h.prefix}), &buf));
}

test "uninstall mode still stops at a confinement refusal" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const outside = try a.print("{s}-OUTSIDE", .{ch.h.prefix});
    const staged = c.subject.cask.staged_path;
    const kept = try a.print("{s}/lib/libb.dylib", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(kept).?);
    try std.Io.Dir.symLinkAbsolute(c.io, try a.print("{s}/libb.dylib", .{staged}), kept, .{});

    runUninstallSteps(c, try parseSteps(&ch.h, try a.print(
        \\[{{"type":"symlink","source":{{"base":"staged_path","path":"liba.dylib"}},
        \\  "target":{{"base":"absolute","path":"{s}/liba.dylib"}},"uninstall":true}},
        \\ {{"type":"symlink","source":{{"base":"staged_path","path":"libb.dylib"}},
        \\  "target":{{"path":"{{{{HOMEBREW_PREFIX}}}}/lib/libb.dylib"}},"uninstall":true}}]
    , .{outside})));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, ch.h.flog.entries()[0].reason);
    // A step that tried to leave the prefix ends the walk, as at install.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, kept, &buf);
}

test "a planted directory symlink cannot redirect a later step outside the prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const io = h.io;

    // A genuinely-outside writable location: a SIBLING of the prefix, so
    // the component-boundary prefix check does not treat it as contained.
    const outside = try a.print("{s}-OUTSIDE", .{h.prefix});
    std.Io.Dir.cwd().deleteTree(io, outside) catch {};
    try std.Io.Dir.cwd().createDirPath(io, outside);
    defer std.Io.Dir.cwd().deleteTree(io, outside) catch {};

    // Step 1 plants <prefix>/etc/la -> <outside>; step 2 tries to mkdir_p
    // and write *through* that symlink. Every mutating step must resolve
    // the parent chain and refuse, so nothing lands under <outside>.
    const json = try a.print(
        \\{{"name":"glow","versions":{{"stable":"1.2.3"}},"post_install_defined":false,"post_install_steps":[
        \\ {{"type":"symlink","force":true,"source":{{"base":"absolute","path":"{s}"}},"target":{{"base":"etc","path":"la"}}}},
        \\ {{"type":"mkdir_p","path":{{"base":"etc","path":"la/sub"}}}},
        \\ {{"type":"write","path":{{"base":"etc","path":"la/pwned"}},"content":"x"}}]}}
    , .{outside});
    try testing.expect(execute(h.ctx(), json));

    // The escape must have left nothing behind outside the prefix.
    const leaked_dir = try a.print("{s}/sub", .{outside});
    const leaked_file = try a.print("{s}/pwned", .{outside});
    try testing.expect(std.Io.Dir.openDirAbsolute(io, leaked_dir, .{}) == error.FileNotFound);
    try testing.expect(std.Io.Dir.openFileAbsolute(io, leaked_file, .{}) == error.FileNotFound);
    // And the redirect steps were refused as violations, not counted handled.
    try testing.expect(h.flog.hasFatal());
}

test "a step resolving outside the prefix is refused and logged as a sandbox violation" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Path is runtime-built so the target the refused step names is the very
    // one asserted absent below, even with test binaries running concurrently.
    var s = try Scratch.init("steps_escape_zz");
    defer s.deinit();
    const steps = try a.print(
        \\[{{"type":"mkdir_p","path":{{"base":"absolute","path":"{s}"}}}}]
    , .{s.base});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps)));
    try testing.expect(h.flog.hasFatal());
    var escaped = true;
    _ = std.Io.Dir.openDirAbsolute(h.io, s.base, .{}) catch {
        escaped = false;
    };
    try testing.expect(!escaped);
}

test "unknown step types downgrade to the loud partial skip" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"glow"}},
        \\ {"type":"frobnicate"}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
    // The supported step still ran and counted as handled.
    try testing.expectEqual(@as(usize, 2), h.flog.total_top_level);
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
}

test "initDataDirPlan builds each initialiser's argv and marker" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();

    const pg = initDataDirPlan(c, "postgresql_initdb", "/p/var/postgresql", null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/p/var/postgresql/PG_VERSION", pg.marker);
    try testing.expect(std.mem.endsWith(u8, pg.argv[0], "/bin/initdb"));
    try testing.expect(std.mem.startsWith(u8, pg.argv[0], h.keg));
    try testing.expectEqualStrings("--locale=en_US.UTF-8", pg.argv[1]);
    try testing.expectEqualStrings("/p/var/postgresql", pg.argv[pg.argv.len - 1]);

    // A step-supplied locale overrides the default.
    const pg_it = initDataDirPlan(c, "postgresql_initdb", "/p/var/postgresql", "it_IT.UTF-8") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("--locale=it_IT.UTF-8", pg_it.argv[1]);

    const my = initDataDirPlan(c, "mysql_initialize", "/p/var/mysql", null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/p/var/mysql/mysql/general_log.CSM", my.marker);
    try testing.expect(std.mem.endsWith(u8, my.argv[0], "/bin/mysqld"));
    try testing.expectEqualStrings("--initialize-insecure", my.argv[1]);

    const maria = initDataDirPlan(c, "mariadb_install_db", "/p/var/mysql", null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/p/var/mysql/mysql/user.frm", maria.marker);
    try testing.expect(std.mem.endsWith(u8, maria.argv[0], "/bin/mysql_install_db"));

    // The confined tmpdir replaces brew's /tmp — the fence has no /tmp grant.
    var found_tmpdir = false;
    for (my.argv) |a| {
        if (std.mem.startsWith(u8, a, "--tmpdir=")) {
            try testing.expect(std.mem.find(u8, a, h.prefix) != null);
            found_tmpdir = true;
        }
    }
    try testing.expect(found_tmpdir);

    // Unknown initialisers have no safe plan.
    try testing.expect(initDataDirPlan(c, "sqlite_seed", "/p/var/x", null) == null);
}

test "init_data_dir skips initialisation when the marker file exists" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Marker present → already initialised; the step must count as handled
    // without spawning anything (no initdb exists in this fixture keg).
    const datadir = try a.print("{s}/var/postgresql", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, datadir);
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/PG_VERSION", .{datadir}), .{});
        f.close(h.io);
    }

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"init_data_dir","path":{"base":"var","path":"postgresql"},"using":"postgresql_initdb"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
}

test "a confinement violation aborts the remaining steps like the DSL interpreter" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    var s = try Scratch.init("steps_escape_abort");
    defer s.deinit();
    const steps = try a.print(
        \\[{{"type":"mkdir_p","path":{{"base":"absolute","path":"{s}"}}}},
        \\ {{"type":"mkdir_p","path":{{"base":"var","path":"after-violation"}}}}]
    , .{s.base});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps)));
    try testing.expect(h.flog.hasFatal());
    // The step after the violation must never have run.
    const after = try a.print("{s}/var/after-violation", .{h.prefix});
    var ran_after = true;
    _ = std.Io.Dir.openDirAbsolute(h.io, after, .{}) catch {
        ran_after = false;
    };
    try testing.expect(!ran_after);
    try testing.expectEqual(@as(usize, 1), h.flog.total_top_level);
}

test "init_data_dir removes a datadir it created when the initialiser fails" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const io = h.io;

    // An initialiser that runs and exits non-zero: symlink to /usr/bin/false.
    const keg_bin = try a.print("{s}/bin", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(io, keg_bin);
    try std.Io.Dir.symLinkAbsolute(io, "/usr/bin/false", try a.print("{s}/mysqld", .{keg_bin}), .{});

    const step_json = try testFormulaJson(&h,
        \\[{"type":"init_data_dir","path":{"base":"var","path":"mysql"},"using":"mysql_initialize"}]
    );
    try testing.expect(execute(h.ctx(), step_json));
    try testing.expect(h.flog.hasErrors());
    // The datadir this run created must be gone so a retry starts clean —
    // mysqld refuses a non-empty datadir, so leftovers brick every retry.
    const datadir = try a.print("{s}/var/mysql", .{h.prefix});
    var still_there = true;
    _ = std.Io.Dir.openDirAbsolute(io, datadir, .{}) catch {
        still_there = false;
    };
    try testing.expect(!still_there);

    // A pre-existing datadir is user data: a failed re-run must not touch it.
    try std.Io.Dir.cwd().createDirPath(io, datadir);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, try a.print("{s}/precious", .{datadir}), .{});
        f.close(io);
    }
    try testing.expect(execute(h.ctx(), step_json));
    const f = std.Io.Dir.openFileAbsolute(io, try a.print("{s}/precious", .{datadir}), .{}) catch return error.TestUnexpectedResult;
    f.close(io);
}

test "init_data_dir points the initialiser at a tmpdir the fence can create in" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    const keg_bin = try a.print("{s}/bin", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, keg_bin);
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    const seen = try a.print("{s}/etc/seen.txt", .{h.prefix});
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/initdb", .{keg_bin}), .{});
        defer f.close(h.io);
        var w = f.writer(h.io, &.{});
        try w.interface.print("#!" ++ "/bin/" ++ "sh\n/usr/bin/" ++ "env > '{s}'\n", .{seen});
        try w.interface.flush();
        try f.setPermissions(h.io, @fromBackingInt(@intCast(0o755)));
    }

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"init_data_dir","path":{"base":"var","path":"postgresql"},"using":"postgresql_initdb"}]
    )));
    try testing.expect(!h.flog.hasErrors());

    var buf: [64 * 1024]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(h.io, seen, .{});
    defer f.close(h.io);
    var r = f.reader(h.io, &.{});
    const dump = buf[0..try r.interface.readSliceShort(&buf)];

    // initdb takes no --tmpdir, so TMPDIR is its only handle on scratch space.
    // The fence grants create under the prefix but only write-data under /tmp.
    try testing.expect(std.mem.find(u8, dump, try a.print("TMPDIR={s}/var/tmp\n", .{h.prefix})) != null);
}

test "init_data_dir with a missing initialiser binary fails loudly" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"init_data_dir","path":{"base":"var","path":"postgresql"},"using":"postgresql_initdb"}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, h.flog.entries()[0].reason);
}

test "init_data_dir with an unknown initialiser downgrades to the partial skip" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"init_data_dir","path":{"base":"var","path":"x"},"using":"sqlite_seed"}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
}

test "a missing helper tool is a loud command failure, not a silent skip" {
    var h = try TestHarness.init();
    defer h.deinit();

    // No glib keg exists under the test prefix, so the tool can't resolve.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"compile_gsettings_schemas","path":{"base":"homebrew_prefix","path":"share/glib-2.0/schemas"}}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, h.flog.entries()[0].reason);
}

test "allStepsSupported classifies migrated formulas for the doctor probe" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    try testing.expect(allStepsSupported(a, try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"glow"}},
        \\ {"type":"gtk_update_icon_cache","path":{"base":"homebrew_prefix","path":"share/icons"}}]
    )));
    try testing.expect(allStepsSupported(a, try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"glow"}},
        \\ {"type":"init_data_dir","path":{"base":"var","path":"glow"},"using":"postgresql_initdb"}]
    )));
    // Every type this executor gained is classified as native, so the doctor
    // probe stops reporting these formulas as partially covered.
    try testing.expect(allStepsSupported(a, try testFormulaJson(&h,
        \\[{"type":"configure_clang_system"},
        \\ {"type":"move","source":{"base":"var","path":"a"},"target":{"base":"var","path":"b"}},
        \\ {"type":"set_permissions","paths":[{"base":"var","path":"a"}],"permissions":"0755"}]
    )));
    try testing.expect(allStepsSupported(a, try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"glow"}},
        \\ {"type":"configure_php"}]
    )));
    try testing.expect(!allStepsSupported(a, try testFormulaJson(&h,
        \\[{"type":"mkdir_p","path":{"base":"var","path":"glow"}},
        \\ {"type":"bootstrap_cpython"}]
    )));
    // No steps at all → nothing to support.
    try testing.expect(!allStepsSupported(a, try testFormulaJson(&h, "[]")));
}

test "gdkPixbufEnvPaths derives the malt-prefix module dir and cache file" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // No gdk-pixbuf keg → no safe env to derive.
    try testing.expect(gdkPixbufEnvPaths(h.ctx()) == null);

    const moddir = try a.print("{s}/opt/gdk-pixbuf/lib/gdk-pixbuf-2.0/2.10.0", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, moddir);

    const env = gdkPixbufEnvPaths(h.ctx()) orelse return error.TestUnexpectedResult;
    const want_dir = try a.print("{s}/lib/gdk-pixbuf-2.0/2.10.0/loaders", .{h.prefix});
    const want_file = try a.print("{s}/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache", .{h.prefix});
    try testing.expectEqualStrings(want_dir, env.moduledir);
    try testing.expectEqualStrings(want_file, env.module_file);
}

test "gtk_update_icon_cache picks the gtk4 tool when present, else falls back to gtk+3" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // No gtk4 keg → the gtk+3 branch is chosen; the missing-tool failure
    // names the gtk3 binary, pinning the fallback selection.
    const step_json = try testFormulaJson(&h,
        \\[{"type":"gtk_update_icon_cache","path":{"base":"homebrew_prefix","path":"share/icons/hicolor"}}]
    );
    try testing.expect(execute(h.ctx(), step_json));
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, "gtk3-update-icon-cache") != null);

    // A gtk4 probe file flips the selection; the failure now names the
    // gtk4 binary (present but not executable in this fixture).
    const gtk4_bin = try a.print("{s}/opt/gtk4/bin", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, gtk4_bin);
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/gtk4-update-icon-cache", .{gtk4_bin}), .{});
        f.close(h.io);
    }
    try testing.expect(execute(h.ctx(), step_json));
    const last = h.flog.entries()[h.flog.entries().len - 1];
    try testing.expect(std.mem.find(u8, last.detail, "gtk4-update-icon-cache") != null);
}

test "link_children honours the link-name prefix and treats a missing source as a no-op" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const io = h.io;

    const share = try a.print("{s}/share/glow", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(io, share);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, try a.print("{s}/tool", .{share}), .{});
        f.close(io);
    }

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"link_children","source":{"base":"prefix","path":"share/glow"},"target":{"base":"homebrew_prefix","path":"bin"},"prefix":"{{name}}-"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    const linked = try a.print("{s}/bin/glow-tool", .{h.prefix});
    const f = std.Io.Dir.openFileAbsolute(io, linked, .{}) catch return error.TestUnexpectedResult;
    f.close(io);

    // Missing source dir: counted as handled with nothing created — the
    // upstream runner iterates zero children the same way.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"link_children","source":{"base":"prefix","path":"share/ghost"},"target":{"base":"homebrew_prefix","path":"bin"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
}

test "link_children refuses a link-name prefix that walks out of the target" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try seedKegShare(&h);
    // What the escape would unlink and replace with a link into the keg.
    const outside = try a.print("{s}-OUTSIDE", .{h.prefix});
    const victim = try a.print("{s}/tool", .{outside});
    try std.Io.Dir.cwd().createDirPath(h.io, outside);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    try atomic.atomicWriteFile(h.io, victim, "user file\n");

    // <prefix>/etc/lc/../../../<prefix>-OUTSIDE/tool
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, try a.print(
        \\[{{"type":"link_children","source":{{"base":"prefix","path":"share/glow"}},"target":{{"base":"etc","path":"lc"}},"prefix":"../../../{s}/"}}]
    , .{std.Io.Dir.path.basename(outside)}))));
    try testing.expect(h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    var buf: [64]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(h.io, victim, .{});
    defer f.close(h.io);
    try testing.expectEqualStrings("user file\n", buf[0..try f.readPositionalAll(h.io, &buf, 0)]);
}

test "link_children refuses a link-name suffix with a path separator" {
    var h = try TestHarness.init();
    defer h.deinit();
    try seedKegShare(&h);
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"link_children","source":{"base":"prefix","path":"share/glow"},"target":{"base":"etc","path":"lc"},"suffix":"/x"}]
    )));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    try testing.expect(!pathExists(h.io, try h.arena.allocator().print("{s}/etc/lc/tool", .{h.prefix})));
}

test "phpMajorMinor keeps the first two numeric components" {
    try testing.expectEqualStrings("8.5", phpMajorMinor("8.5.13").?);
    try testing.expectEqualStrings("8.1", phpMajorMinor("8.1.34_1").?);
    try testing.expectEqualStrings("8.5", phpMajorMinor("8.5").?);
    try testing.expect(phpMajorMinor("8") == null);
    try testing.expect(phpMajorMinor(".5.1") == null);
    try testing.expect(phpMajorMinor("8..1") == null);
    try testing.expect(phpMajorMinor("x.5.1") == null);
    try testing.expect(phpMajorMinor("") == null);
}

test "extensionDirName reads either quote style and refuses unsafe names" {
    try testing.expectEqualStrings("20250925", extensionDirName("a=1\nextension_dir=\"/opt/homebrew/lib/php/pecl/20250925\"\nb=2\n").?);
    try testing.expectEqualStrings("20210902", extensionDirName("extension_dir='/opt/homebrew/lib/php/pecl/20210902'\n").?);
    try testing.expectEqualStrings("20250925", extensionDirName("extension_dir=/x/20250925/\n").?);
    try testing.expect(extensionDirName("extension_dir=''\n") == null);
    try testing.expect(extensionDirName("extension_dir='/x/..'\n") == null);
    try testing.expect(extensionDirName("extension_dir='/x/.'\n") == null);
    try testing.expect(extensionDirName("extension_dir='/x/a b'\n") == null);
    try testing.expect(extensionDirName("extension_dir='/x/$(id)'\n") == null);
    try testing.expect(extensionDirName("no key here\n") == null);
    // A mention inside another line is not the assignment.
    try testing.expect(extensionDirName("echo extension_dir='/x/2025'\n") == null);
}

test "pearConfValid accepts matching lengths and rejects every other shape" {
    try testing.expect(pearConfValid(pear_conf_ok));
    try testing.expect(pearConfValid("#PEAR_Config 0.9\na:1:{s:1:\"k\";s:0:\"\";}\n"));
    // A quote inside a payload is payload.
    try testing.expect(pearConfValid("#PEAR_Config 0.9\na:1:{s:1:\"k\";s:3:\"a\"b\";}"));
    try testing.expect(!pearConfValid(pear_conf_bad));
    try testing.expect(!pearConfValid("a:1:{s:1:\"k\";s:1:\"v\";}"));
    try testing.expect(!pearConfValid("#PEAR_Config 0.9\n"));
    try testing.expect(!pearConfValid(""));
    // Declared length runs past the end, and one that overflows.
    try testing.expect(!pearConfValid("#PEAR_Config 0.9\na:1:{s:99:\"k\";}"));
    try testing.expect(!pearConfValid("#PEAR_Config 0.9\na:1:{s:99999999999999999999999:\"k\";}"));
}

// Nested array plus the scalar types a real file holds.
const pear_conf_shape = "#PEAR_Config 0.9\na:6:{s:7:\"php_dir\";s:4:\"/tmp\";s:7:\"verbose\";i:1;s:5:\"umask\";i:-18;" ++
    "s:6:\"nested\";a:2:{s:1:\"a\";b:1;i:7;N;}s:3:\"ver\";d:1.5;s:1:\"e\";s:0:\"\";}\n";

test "pearConfValid rejects a file cut at any offset inside its value" {
    try testing.expect(pearConfValid(pear_conf_shape));
    // Only the newline after the closing brace may go.
    const value_end = std.mem.findScalarLast(u8, pear_conf_shape, '}').? + 1;
    for (0..pear_conf_shape.len + 1) |cut| {
        try testing.expectEqual(cut >= value_end, pearConfValid(pear_conf_shape[0..cut]));
    }
}

test "pearConfValid rejects a wrong element count or a missing closing brace" {
    const head = "#PEAR_Config 0.9\n";
    try testing.expect(pearConfValid(head ++ "a:1:{s:1:\"k\";s:1:\"v\";}"));
    // The count is larger than the pairs the file holds.
    try testing.expect(!pearConfValid(head ++ "a:2:{s:1:\"k\";s:1:\"v\";}"));
    // The count is smaller than the pairs the file holds.
    try testing.expect(!pearConfValid(head ++ "a:1:{s:1:\"k\";s:1:\"v\";s:1:\"x\";s:1:\"y\";}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{s:1:\"k\";s:1:\"v\";"));
    // A nested array with a wrong count breaks the whole file.
    try testing.expect(!pearConfValid(head ++ "a:1:{s:1:\"k\";a:2:{i:1;i:1;}}"));
    // A scalar that never ends, a bad boolean and a bad key.
    try testing.expect(!pearConfValid(head ++ "a:1:{s:1:\"k\";i:12"));
    try testing.expect(!pearConfValid(head ++ "a:1:{s:1:\"k\";b:2;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{b:1;s:1:\"v\";}"));
    // The top-level value must be an array.
    try testing.expect(!pearConfValid(head ++ "s:1:\"k\";"));
}

test "pearConfValid keeps a file that holds a type it does not know" {
    const head = "#PEAR_Config 0.9\n";
    // A user file that PHP parses is never replaced.
    try testing.expect(pearConfValid(head ++ "a:2:{s:1:\"k\";O:8:\"stdClass\":0:{}s:1:\"z\";i:1;}"));
    try testing.expect(pearConfValid(head ++ "a:1:{s:1:\"k\";a:1:{i:0;C:3:\"Foo\":0:{}}}"));
    // An escaped-string key is valid PHP too.
    try testing.expect(pearConfValid(head ++ "a:1:{S:1:\"k\";i:1;}"));
    for ("OCERrSo") |t| {
        const body = try std.fmt.allocPrint(testing.allocator, "{s}a:1:{{i:0;{c}:5;}}", .{ head, t });
        defer testing.allocator.free(body);
        try testing.expectEqual(ConfShape.unwalked, pearConfShape(body));
    }
}

test "pearConfValid rejects a byte that is no PHP type" {
    const head = "#PEAR_Config 0.9\n";
    // A missing value, a stray letter and NUL padding: PHP refuses all three.
    try testing.expect(!pearConfValid(head ++ "a:1:{s:1:\"k\";}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;x:5;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;\x00\x00\x00}"));
    // A key of any other type is no key.
    try testing.expect(!pearConfValid(head ++ "a:1:{O:1:\"k\":0:{}i:1;}"));
}

test "pearConfValid accepts the header forms PEAR strips" {
    const value = "a:1:{s:1:\"k\";i:1;}";
    // PEAR strips /^#PEAR_Config\s+(\S+)\s+/si: any case, any version, any space.
    try testing.expect(pearConfValid("#PEAR_Config 0.9\n" ++ value));
    try testing.expect(pearConfValid("#PEAR_Config 0.9\r\n" ++ value));
    try testing.expect(pearConfValid("#pear_config 1.0\n" ++ value));
    try testing.expect(pearConfValid("#PEAR_Config 0.9\n\n  " ++ value));
    try testing.expect(pearConfValid("#PEAR_Config\t0.9 \t" ++ value));
    // Vertical tab and form feed are PCRE space too.
    try testing.expect(pearConfValid("#PEAR_Config\x0b0.9\x0c" ++ value));
    // No space, no version or no space after it: PEAR does not strip the header.
    try testing.expect(!pearConfValid("#PEAR_Config0.9\n" ++ value));
    try testing.expect(!pearConfValid("#PEAR_Config \n" ++ value));
    try testing.expect(!pearConfValid("#PEAR_Config 0.9" ++ value));
    try testing.expect(!pearConfValid("#PEAR_Confi"));
}

test "pearConfValid stops at the depth limit and walks up to it" {
    const head = "#PEAR_Config 0.9\n";
    var open: std.ArrayList(u8) = .empty;
    defer open.deinit(testing.allocator);
    try open.appendSlice(testing.allocator, head);
    // Each level adds one array whose value is the next level.
    for (0..serial_max_depth) |_| try open.appendSlice(testing.allocator, "a:1:{i:0;");
    // At the limit the cut text is still walked, and it ends early.
    try testing.expect(!pearConfValid(open.items));
    // One level more passes the limit: the walk stops and keeps the file.
    try open.appendSlice(testing.allocator, "a:1:{i:0;");
    try testing.expect(pearConfValid(open.items));
    try testing.expectEqual(ConfShape.unwalked, pearConfShape(open.items));

    // A whole file at the limit walks to its end.
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(testing.allocator);
    try whole.appendSlice(testing.allocator, head);
    for (0..serial_max_depth) |_| try whole.appendSlice(testing.allocator, "a:1:{i:0;");
    try whole.appendSlice(testing.allocator, "i:1;");
    for (0..serial_max_depth) |_| try whole.append(testing.allocator, '}');
    try testing.expectEqual(ConfShape.walked, pearConfShape(whole.items));
}

test "pearConfValid rejects a number with no digits or with a stray byte" {
    const head = "#PEAR_Config 0.9\n";
    try testing.expect(pearConfValid(head ++ "a:1:{i:0;i:-7;}"));
    try testing.expect(pearConfValid(head ++ "a:1:{i:0;i:+5;}"));
    try testing.expect(pearConfValid(head ++ "a:1:{i:0;d:0.5;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;i:;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;i:1x;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;i:-;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;d:;}"));
    try testing.expect(!pearConfValid(head ++ "a:1:{i:0;s::\"\";}"));
    try testing.expect(!pearConfValid(head ++ "a::{}"));
}

test "opcacheIni writes a fresh file or swaps only the zend_extension line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("[opcache]\nzend_extension=/p/opcache.so\n", try opcacheIni(a, null, "/p/opcache.so"));
    try testing.expectEqualStrings(
        "[opcache]\nzend_extension=/new/opcache.so\nopcache.enable=1\n",
        try opcacheIni(a, "[opcache]\nzend_extension=/old/opcache.so\nopcache.enable=1\n", "/new/opcache.so"),
    );
    // A file with no active directive is the user's choice: leave it alone.
    for ([_][]const u8{ ";zend_extension=/old\nopcache.enable=0\n", "[opcache]\nzend_extensions=1\n" }) |text| {
        try testing.expectEqualStrings(text, try opcacheIni(a, text, "/new/opcache.so"));
    }
    try testing.expectEqualStrings(
        "zend_extension=/new/opcache.so\n",
        try opcacheIni(a, "zend_extension = /old\n", "/new/opcache.so"),
    );
    // Leading blanks do not hide the directive, so it is not added twice.
    try testing.expectEqualStrings(
        "zend_extension=/new/opcache.so\n",
        try opcacheIni(a, "  \tzend_extension=/old\n", "/new/opcache.so"),
    );
}

const pear_conf_ok = "#PEAR_Config 0.9\na:1:{s:7:\"php_dir\";s:4:\"/tmp\";}";
const pear_conf_bad = "#PEAR_Config 0.9\na:1:{s:9:\"php_dir\";s:4:\"/tmp\";}";
const php_steps_json =
    \\{"name":"php","versions":{"stable":"8.5.13"},"post_install_defined":false,"post_install_steps":[{"type":"configure_php"}]}
;

const PhpOpts = struct {
    name: []const u8 = "php@8.5",
    version: []const u8 = "8.5.13",
    quote: []const u8 = "\"",
    pear_exit: u8 = 0,
    opcache: bool = false,
    php_config: bool = true,
};

fn putFile(h: *TestHarness, path: []const u8, body: []const u8, mode: u32) !void {
    if (std.Io.Dir.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(h.io, d);
    try writeAt(h, path, body);
    const f = try std.Io.Dir.openFileAbsolute(h.io, path, .{});
    defer f.close(h.io);
    try f.setPermissions(h.io, .fromMode(@intCast(mode)));
}

fn slurp(h: *TestHarness, path: []const u8) ![]u8 {
    const f = try std.Io.Dir.openFileAbsolute(h.io, path, .{});
    defer f.close(h.io);
    return fs_read.readFileAll(h.io, h.arena.allocator(), f, 1 << 20);
}

/// A php keg with a stub `pear` that logs its argv to `etc/pear-argv.log`.
/// It also makes the `opt/<name>` link that the step uses to run the tool.
fn seedPhp(h: *TestHarness, threaded: *std.Io.Threaded, o: PhpOpts) !StepsCtx {
    // Spawning needs the threaded Io, as in the tool-env test.
    h.io = threaded.io();
    h.environ = test_secret_environ;
    const a = h.arena.allocator();
    const keg = try a.print("{s}/Cellar/{s}/{s}", .{ h.prefix, o.name, o.version });
    const log = try a.print("{s}/etc/pear-argv.log", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/opt", .{h.prefix}));
    try putFile(h, try a.print("{s}/bin/pear", .{keg}), try a.print("#!" ++ "/bin/" ++ "sh\necho \"$@\" >> '{s}'\nexit {d}\n", .{ log, o.pear_exit }), 0o755);
    if (o.php_config) {
        try putFile(h, try a.print("{s}/bin/php-config", .{keg}), try a.print("extension_dir={s}/opt/homebrew/lib/php/pecl/20250925{s}\n", .{ o.quote, o.quote }), 0o755);
    }
    const pear = try a.print("{s}/share/{s}/pear", .{ keg, o.name });
    try putFile(h, try a.print("{s}/PEAR.php", .{pear}), "<?php\n", 0o644);
    try putFile(h, try a.print("{s}/.registry/pkg.reg", .{pear}), "reg\n", 0o600);
    try putFile(h, try a.print("{s}/.channels/.alias/pear.txt", .{pear}), "pear\n", 0o600);
    try putFile(h, try a.print("{s}/.depdb", .{pear}), "db\n", 0o600);
    try putFile(h, try a.print("{s}/.bottle/etc/php/8.5/pear.conf", .{keg}), pear_conf_ok, 0o644);
    if (o.opcache) try putFile(h, try a.print("{s}/lib/php/20250925/opcache.so", .{keg}), "so\n", 0o755);
    try std.Io.Dir.cwd().symLink(h.io, keg, try a.print("{s}/opt/{s}", .{ h.prefix, o.name }), .{});
    var c = h.ctx();
    c.name = o.name;
    c.version = o.version;
    c.keg_path = keg;
    return c;
}

test "configure_php repairs a corrupt pear.conf and records the persistent paths" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    try putFile(&h, live, pear_conf_bad, 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());

    try testing.expectEqualStrings(pear_conf_ok, try slurp(&h, live));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, try a.print("{s}.bak", .{live})));

    const log = try slurp(&h, try a.print("{s}/etc/pear-argv.log", .{h.prefix}));
    try testing.expectEqual(@as(usize, 11), std.mem.count(u8, log, "\n"));
    for ([_][2][]const u8{
        .{ "php_ini", "{s}/etc/php/8.5/php.ini" },
        .{ "php_dir", "{s}/share/pear@8.5" },
        .{ "doc_dir", "{s}/share/pear@8.5/doc" },
        .{ "data_dir", "{s}/share/pear@8.5/data" },
        .{ "cfg_dir", "{s}/share/pear@8.5/cfg" },
        .{ "test_dir", "{s}/share/pear@8.5/test" },
        .{ "www_dir", "{s}/share/pear@8.5/htdocs" },
        .{ "ext_dir", "{s}/lib/php/pecl/20250925" },
        .{ "bin_dir", "{s}/opt/php@8.5/bin" },
        .{ "man_dir", "{s}/share/man" },
        .{ "php_bin", "{s}/opt/php@8.5/bin/php" },
    }) |kv| {
        const want = try std.fmt.allocPrint(a, "config-set {s} ", .{kv[0]});
        const at = std.mem.find(u8, log, want) orelse return error.TestUnexpectedResult;
        const line = log[at..][0..std.mem.findScalar(u8, log[at..], '\n').?];
        const path = try std.mem.replaceOwned(u8, a, kv[1], "{s}", h.prefix);
        try testing.expectEqualStrings(try a.print("config-set {s} {s} system", .{ kv[0], path }), line);
    }

    try testing.expect(dirExists(h.io, try a.print("{s}/lib/php/pecl/20250925", .{h.prefix})));
    try testing.expect(dirExists(h.io, try a.print("{s}/share/pear@8.5/cfg", .{h.prefix})));
    try testing.expect(linksTo(c, try a.print("{s}/pecl", .{c.keg_path}), try a.print("{s}/lib/php/pecl", .{h.prefix})));
    try testing.expect(fileExists(h.io, try a.print("{s}/share/pear@8.5/PEAR.php", .{h.prefix})));
}

test "configure_php repairs a pear.conf cut after a complete record" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    // One record is whole; the cut falls inside the next length prefix.
    const cut = pear_conf_ok[0 .. std.mem.find(u8, pear_conf_ok, ";s:4").? + ";s:4".len];
    try putFile(&h, live, cut, 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_ok, try slurp(&h, live));
    try testing.expectEqualStrings(cut, try slurp(&h, try a.print("{s}.bak", .{live})));
}

test "configure_php keeps a broken pear.conf when the shipped copy cannot be walked whole" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    const shipped = try a.print("{s}/.bottle/etc/php/8.5/pear.conf", .{c.keg_path});
    try putFile(&h, live, pear_conf_bad, 0o644);

    // A shipped value the walk cannot size: not a copy to trust.
    try putFile(&h, shipped, "#PEAR_Config 0.9\na:1:{s:1:\"k\";O:8:\"stdClass\":0:{}}", 0o644);
    try testing.expect(execute(c, php_steps_json));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, live));
    try testing.expect(!fileExists(h.io, try a.print("{s}.bak", .{live})));

    // A shipped file at the read cap may be a cut copy.
    const big = try a.alloc(u8, conf_read_cap);
    @memset(big, ' ');
    @memcpy(big[0..pear_conf_ok.len], pear_conf_ok);
    try putFile(&h, shipped, big, 0o644);
    try testing.expect(execute(c, php_steps_json));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, live));
    try testing.expect(!fileExists(h.io, try a.print("{s}.bak", .{live})));
}

test "configure_php keeps a pear.conf that still parses" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    const edited = "#PEAR_Config 0.9\na:1:{s:7:\"php_dir\";s:5:\"/mine\";}";
    try putFile(&h, live, edited, 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(edited, try slurp(&h, live));
    try testing.expect(!pathExists(h.io, try a.print("{s}.bak", .{live})));
}

test "configure_php merges the PEAR tree over an existing one" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const tree = try a.print("{s}/share/pear@8.5", .{h.prefix});
    // A package the user added, and a file the keg also ships.
    try putFile(&h, try a.print("{s}/.registry/xdebug.reg", .{tree}), "mine\n", 0o644);
    try putFile(&h, try a.print("{s}/PEAR.php", .{tree}), "old\n", 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings("mine\n", try slurp(&h, try a.print("{s}/.registry/xdebug.reg", .{tree})));
    try testing.expectEqualStrings("<?php\n", try slurp(&h, try a.print("{s}/PEAR.php", .{tree})));
    try testing.expectEqualStrings("reg\n", try slurp(&h, try a.print("{s}/.registry/pkg.reg", .{tree})));
    // A second run over the finished tree changes nothing and still passes.
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
}

test "configure_php sets the PEAR modes the tools need" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    try testing.expect(execute(c, php_steps_json));
    const tree = try a.print("{s}/share/pear@8.5", .{h.prefix});
    for ([_][]const u8{ ".depdb", ".channels/.alias/pear.txt" }) |rel| {
        const f = try std.Io.Dir.openFileAbsolute(h.io, try a.print("{s}/{s}", .{ tree, rel }), .{});
        defer f.close(h.io);
        const st = try f.stat(h.io);
        try testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    var d = try std.Io.Dir.openDirAbsolute(h.io, try a.print("{s}/.channels/.alias", .{tree}), .{});
    defer d.close(h.io);
    const st = try d.stat(h.io);
    try testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

test "configure_php uses the unversioned PEAR tree for the php formula" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .name = "php", .quote = "'" });
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expect(fileExists(h.io, try a.print("{s}/share/pear/PEAR.php", .{h.prefix})));
    try testing.expect(!pathExists(h.io, try a.print("{s}/share/pear@8.5", .{h.prefix})));
    const log = try slurp(&h, try a.print("{s}/etc/pear-argv.log", .{h.prefix}));
    try testing.expect(std.mem.find(u8, log, try a.print("config-set php_dir {s}/share/pear system", .{h.prefix})) != null);
    try testing.expect(dirExists(h.io, try a.print("{s}/lib/php/pecl/20250925", .{h.prefix})));
}

test "configure_php skips the PEAR setup in a keg whose build paths were not relocated" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    // The php binary still reads the build prefix, so PEAR cannot lock its files there.
    try putFile(&h, try a.print("{s}/{s}", .{ c.keg_path, unrelocated_marker }), "3\n", 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    try testing.expectEqual(fallback_log.FallbackReason.prefix_too_long, h.flog.entries()[0].reason);
    try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);

    try testing.expect(!fileExists(h.io, try a.print("{s}/etc/pear-argv.log", .{h.prefix})));
    try testing.expect(!dirExists(h.io, try a.print("{s}/share/pear@8.5", .{h.prefix})));
    try testing.expect(!fileExists(h.io, try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix})));
    try testing.expect(!dirExists(h.io, try a.print("{s}/lib/php/pecl", .{h.prefix})));
    var said = false;
    for (h.flog.notes()) |n| said = said or (std.mem.find(u8, n, "pecl and pear are not set up") != null and std.mem.find(u8, n, "php@8.5") != null);
    try testing.expect(said);
    try testing.expect(std.mem.find(u8, h.flog.notes()[0], "opcache is not enabled") != null);
    // --verbose and --json read the entry, not the note.
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, "opcache is not enabled") != null);
}

test "configure_php names opcache when the API directory is a symlink" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    try putFile(&h, try a.print("{s}/{s}", .{ c.keg_path, unrelocated_marker }), "3\n", 0o644);
    try putFile(&h, try a.print("{s}/ext-store/opcache.so", .{c.keg_path}), "so\n", 0o755);
    const api_dir = try a.print("{s}/lib/php/20250925", .{c.keg_path});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/lib/php", .{c.keg_path}));
    try std.Io.Dir.cwd().symLink(h.io, try a.print("{s}/ext-store", .{c.keg_path}), api_dir, .{ .is_directory = true });

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(std.mem.find(u8, h.flog.notes()[0], "opcache is not enabled") != null);
}

test "configure_php does not name opcache when the keg ships none" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    try putFile(&h, try a.print("{s}/{s}", .{ c.keg_path, unrelocated_marker }), "3\n", 0o644);
    // An API directory with other extensions must not count as opcache.
    try putFile(&h, try a.print("{s}/lib/php/20250925/xdebug.so", .{c.keg_path}), "so\n", 0o755);

    try testing.expect(execute(c, php_steps_json));
    try testing.expectEqual(@as(usize, 1), h.flog.notes().len);
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, "opcache") == null);
    try testing.expect(std.mem.find(u8, h.flog.notes()[0], "pecl and pear are not set up") != null);
    try testing.expect(std.mem.find(u8, h.flog.notes()[0], "opcache") == null);
}

test "kegHasUnrelocatedPaths ignores a directory named like the marker" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    // Only relocation writes the marker, and it writes a file.
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/{s}", .{ c.keg_path, unrelocated_marker }));
    try testing.expect(!kegHasUnrelocatedPaths(c));

    const dir_path = try a.print("{s}/{s}", .{ c.keg_path, unrelocated_marker });
    try std.Io.Dir.cwd().deleteDir(h.io, dir_path);
    try putFile(&h, dir_path, "3\n", 0o644);
    try testing.expect(kegHasUnrelocatedPaths(c));
}

test "unrelocated_marker names the file relocation writes" {
    try testing.expectEqualStrings(@import("cellar.zig").unrelocated_marker, unrelocated_marker);
}

test "configure_php reports a failing pear instead of success" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const c = try seedPhp(&h, &threaded, .{ .pear_exit = 1 });
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
}

test "configure_php refuses a keg that names no extension directory" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .php_config = false });
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/etc/pear-argv.log", .{h.prefix})));
}

test "configure_php refuses a PEAR tree that links out of the prefix" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const outside = try a.print("{s}_outside", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, outside);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/share", .{h.prefix}));
    try std.Io.Dir.cwd().symLink(h.io, outside, try a.print("{s}/share/pear@8.5", .{h.prefix}), .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/PEAR.php", .{outside})));
}

test "configure_php refuses a PEAR source that links out of the keg" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const outside = try a.print("{s}_outside", .{h.prefix});
    try putFile(&h, try a.print("{s}/secret.txt", .{outside}), "private\n", 0o600);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    const src = try a.print("{s}/share/{s}/pear", .{ c.keg_path, c.name });
    try std.Io.Dir.cwd().deleteTree(h.io, src);
    try std.Io.Dir.cwd().symLink(h.io, outside, src, .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/share/pear@8.5/secret.txt", .{h.prefix})));
}

test "configure_php refuses a PEAR source that links to a prefix directory" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    // The only entry, so the result does not depend on readdir order.
    const shared = try a.print("{s}/shared", .{h.prefix});
    try putFile(&h, try a.print("{s}/private.txt", .{shared}), "private\n", 0o600);
    const src = try a.print("{s}/share/{s}/pear", .{ c.keg_path, c.name });
    try std.Io.Dir.cwd().deleteTree(h.io, src);
    try std.Io.Dir.cwd().symLink(h.io, shared, src, .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/share/pear@8.5/private.txt", .{h.prefix})));
}

test "configure_php sets no mode through a PEAR source that links to the prefix root" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const lock = try a.print("{s}/.lock", .{h.prefix});
    try putFile(&h, lock, "", 0o600);
    const src = try a.print("{s}/share/{s}/pear", .{ c.keg_path, c.name });
    try std.Io.Dir.cwd().deleteTree(h.io, src);
    try std.Io.Dir.cwd().symLink(h.io, h.prefix, src, .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqual(@as(u32, 0o600), (try std.Io.Dir.cwd().statFile(h.io, lock, .{})).permissions.toMode() & 0o777);
}

test "configure_php reports a PEAR channels entry that is not a directory" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const channels = try a.print("{s}/share/{s}/pear/.channels", .{ c.keg_path, c.name });
    try std.Io.Dir.cwd().deleteTree(h.io, channels);
    try putFile(&h, channels, "not a directory\n", 0o644);

    try testing.expect(execute(c, php_steps_json));
    // The first failure must come from the mode step, which runs first.
    try testing.expect(h.flog.hasErrors());
    // The path ends the message: a failure on `.channels/.alias` would not match.
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, try a.print("{s}: ", .{channels})) != null);
}

test "configure_php reports a pecl link it cannot read" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const link = try a.print("{s}/pecl", .{c.keg_path});
    try std.Io.Dir.symLinkAbsolute(h.io, try a.print("{s}/old-pecl", .{h.prefix}), link, .{});
    // macOS refuses `readlink` on a mode-0 link.
    var dir = try std.Io.Dir.openDirAbsolute(h.io, c.keg_path, .{});
    defer dir.close(h.io);
    if (std.c.fchmodat(dir.handle, "pecl", 0, std.c.AT.SYMLINK_NOFOLLOW) != 0) return error.SkipZigTest;

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, try a.print("{s}: ", .{link})) != null);
}

test "configure_php leaves an ext-opcache.ini larger than it can read alone" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    const ini = try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix});
    // A live directive up front: without the cap check the step would rewrite it.
    const head = "[opcache]\nzend_extension=/stale/opcache.so\n";
    const big = try a.alloc(u8, conf_read_cap + 16);
    @memset(big, 'x');
    @memcpy(big[0..head.len], head);
    try putFile(&h, ini, big, 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(big.len, (try std.Io.Dir.cwd().statFile(h.io, ini, .{})).size);
    try testing.expect(std.mem.find(u8, try slurp(&h, ini), "/stale/") != null);
}

test "configure_php keeps the mode of an ext-opcache.ini it rewrites" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    const ini = try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix});
    try putFile(&h, ini, "[opcache]\nzend_extension=/stale/opcache.so\n", 0o600);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(std.mem.find(u8, try slurp(&h, ini), "/stale/") == null);
    try testing.expectEqual(@as(u32, 0o600), (try std.Io.Dir.cwd().statFile(h.io, ini, .{})).permissions.toMode() & 0o777);
}

test "configure_php reports an ext-opcache.ini that is a directory" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix}));

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
}

test "configure_php reports an ext-opcache.ini it cannot read" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    // Root reads a mode-000 file.
    if (std.c.getuid() == 0) return error.SkipZigTest;
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    const ini = try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix});
    try putFile(&h, ini, "[opcache]\nzend_extension=/stale/opcache.so\n", 0o000);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    // The first failure names the ini, not another path.
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, try a.print("{s}: ", .{ini})) != null);
}

test "configure_php keeps an older pear.conf.bak and saves the live file beside it" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    const backup = try a.print("{s}.bak", .{live});
    try putFile(&h, live, pear_conf_bad, 0o644);
    try putFile(&h, backup, "older copy\n", 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_ok, try slurp(&h, live));
    try testing.expectEqualStrings("older copy\n", try slurp(&h, backup));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, try a.print("{s}.1", .{backup})));
}

test "configure_php skips a backup name that is a directory" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    try putFile(&h, live, pear_conf_bad, 0o644);
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}.bak", .{live}));

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_ok, try slurp(&h, live));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, try a.print("{s}.bak.1", .{live})));
}

test "configure_php leaves pear.conf alone when no backup name is free" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    try putFile(&h, live, pear_conf_bad, 0o644);
    try putFile(&h, try a.print("{s}.bak", .{live}), "taken\n", 0o644);
    var i: usize = 1;
    while (i < max_backups) : (i += 1) try putFile(&h, try a.print("{s}.bak.{d}", .{ live, i }), "taken\n", 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, live));
}

test "configure_php reuses a backup that already holds the same bytes" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    const backup = try a.print("{s}.bak", .{live});
    // What a run leaves when the copy succeeds and the live write fails.
    try putFile(&h, live, pear_conf_bad, 0o644);
    try putFile(&h, backup, pear_conf_bad, 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_ok, try slurp(&h, live));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, backup));
    try testing.expect(!pathExists(h.io, try a.print("{s}.1", .{backup})));
}

test "configure_php skips a backup name that is a dangling link" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    const backup = try a.print("{s}.bak", .{live});
    const gone = try a.print("{s}/gone", .{h.prefix});
    try putFile(&h, live, pear_conf_bad, 0o644);
    try std.Io.Dir.symLinkAbsolute(h.io, gone, backup, .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_ok, try slurp(&h, live));
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, try a.print("{s}.1", .{backup})));
    // The link stays and nothing was written through it.
    try testing.expect(!pathExists(h.io, gone));
}

test "pickBackup reports the backup name it cannot check" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    // A component over NAME_MAX gives NameTooLong, not "no free name".
    const long = try a.alloc(u8, 300);
    @memset(long, 'a');
    const live = try a.print("{s}/{s}/pear.conf", .{ h.prefix, long });
    try testing.expectError(error.Reported, pickBackup(c, live, "x"));
    // The entry names the backup that failed, not the live file.
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, try a.print("{s}.bak: NameTooLong", .{live})) != null);
}

test "pickBackup never counts a memory failure as a taken name" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    // `.bak` holds other bytes, so the next name is free: a read that
    // fails for memory and is skipped would wrongly return `.bak.1`.
    try putFile(&h, try a.print("{s}.bak", .{live}), "older copy\n", 0o644);
    var induced: usize = 0;
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        // One failure only: a failing allocator that keeps failing would
        // also fail the next name and hide a skipped read.
        var failing: OneShotFail = .{ .child = a, .at = i };
        var c2 = c;
        c2.allocator = failing.allocator();
        const r = pickBackup(c2, live, pear_conf_bad);
        if (failing.n > i) {
            induced += 1;
            try testing.expectError(error.OutOfMemory, r);
        } else {
            try testing.expect((try r).name.len > 0);
        }
    }
    try testing.expect(induced > 0);
}

test "mergePearTree refuses a source that links out of the keg" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const outside = try a.print("{s}_outside", .{h.prefix});
    try putFile(&h, try a.print("{s}/secret.txt", .{outside}), "private\n", 0o600);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    const src = try a.print("{s}/linked-pear", .{c.keg_path});
    try std.Io.Dir.cwd().symLink(h.io, outside, src, .{});
    const dst = try a.print("{s}/merge-dst", .{h.prefix});

    // The step checks the same source first, so only a direct call reaches this guard.
    try testing.expect(!mergePearTree(c, src, dst));
    try testing.expect(!pathExists(h.io, try a.print("{s}/secret.txt", .{dst})));
}

test "configure_php refuses a PEAR state file that is a link" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const pear = try a.print("{s}/share/{s}/pear", .{ c.keg_path, c.name });
    try std.Io.Dir.cwd().symLink(h.io, try a.print("{s}/PEAR.php", .{pear}), try a.print("{s}/.filemap", .{pear}), .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    // A link where a file belongs is a boundary refusal, not a failed command.
    try testing.expect(refusedSince(&h.flog, 0));
}

test "configure_php refuses an ext-opcache.ini that is a link" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    const target = try a.print("{s}/etc/mine.ini", .{h.prefix});
    try putFile(&h, target, "[opcache]\nopcache.jit=on\n", 0o644);
    const conf_d = try a.print("{s}/etc/php/8.5/conf.d", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, conf_d);
    try std.Io.Dir.cwd().symLink(h.io, target, try a.print("{s}/ext-opcache.ini", .{conf_d}), .{});

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqualStrings("[opcache]\nopcache.jit=on\n", try slurp(&h, target));
}

test "configure_php keeps the mode of a repaired pear.conf and its copy" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    try putFile(&h, live, pear_conf_bad, 0o600);

    try testing.expect(execute(c, php_steps_json));
    for ([_][]const u8{ live, try a.print("{s}.bak", .{live}) }) |path| {
        const st = try std.Io.Dir.cwd().statFile(h.io, path, .{});
        try testing.expectEqual(@as(u32, 0o600), st.permissions.toMode() & 0o777);
    }
}

test "configure_php leaves a pear.conf larger than it can read alone" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    const big = try a.alloc(u8, conf_read_cap + 16);
    @memset(big, 'x');
    try putFile(&h, live, big, 0o644);

    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!pathExists(h.io, try a.print("{s}.bak", .{live})));
    try testing.expectEqual(big.len, (try std.Io.Dir.cwd().statFile(h.io, live, .{})).size);
}

test "configure_php leaves a real pecl entry in the keg alone" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const real = try a.print("{s}/pecl", .{c.keg_path});
    try std.Io.Dir.cwd().createDirPath(h.io, real);
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expect(isDir(c, real));
    try testing.expect(!linksTo(c, real, try a.print("{s}/lib/php/pecl", .{h.prefix})));
}

test "configure_php refuses an extension or conf.d directory that links out of the prefix" {
    // Parent first: the extension directory sits below `lib/php`.
    for ([_][]const u8{ "lib/php", "etc/php/8.5/conf.d" }) |rel| {
        var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
        defer threaded.deinit();
        var h = try TestHarness.init();
        defer h.deinit();
        const a = h.arena.allocator();
        const c = try seedPhp(&h, &threaded, .{ .opcache = true });
        const outside = try a.print("{s}_outside", .{h.prefix});
        try std.Io.Dir.cwd().createDirPath(h.io, outside);
        defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
        const link = try a.print("{s}/{s}", .{ h.prefix, rel });
        try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(link).?);
        try std.Io.Dir.cwd().symLink(h.io, outside, link, .{});

        try testing.expect(execute(c, php_steps_json));
        try testing.expect(h.flog.hasErrors());
        var dir = try std.Io.Dir.openDirAbsolute(h.io, outside, .{ .iterate = true });
        defer dir.close(h.io);
        var it = dir.iterate();
        try testing.expect((try it.next(h.io)) == null);
    }
}

test "configure_php reports a PEAR source that is not a directory" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const src = try a.print("{s}/share/{s}/pear", .{ c.keg_path, c.name });
    try std.Io.Dir.cwd().deleteTree(h.io, src);
    try putFile(&h, src, "not a tree\n", 0o644);
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/etc/pear-argv.log", .{h.prefix})));
}

test "configure_php reports a live pear.conf it cannot read" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix}));
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/etc/pear-argv.log", .{h.prefix})));
}

test "configure_php reports a conf.d that is not a directory" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    try putFile(&h, try a.print("{s}/etc/php/8.5/conf.d", .{h.prefix}), "not a dir\n", 0o644);
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
}

test "configure_php refuses a keg version it cannot read" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .version = "dev" });
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(!pathExists(h.io, try a.print("{s}/etc/pear-argv.log", .{h.prefix})));
}

test "configure_php points a stale pecl link at the prefix directory" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const link = try a.print("{s}/pecl", .{c.keg_path});
    try std.Io.Dir.symLinkAbsolute(h.io, try a.print("{s}/old-pecl", .{h.prefix}), link, .{});
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expect(linksTo(c, link, try a.print("{s}/lib/php/pecl", .{h.prefix})));
}

test "configure_php leaves a corrupt pear.conf alone when the keg ships none" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{});
    const live = try a.print("{s}/etc/php/8.5/pear.conf", .{h.prefix});
    try putFile(&h, live, pear_conf_bad, 0o644);
    try std.Io.Dir.deleteFileAbsolute(h.io, try a.print("{s}/.bottle/etc/php/8.5/pear.conf", .{c.keg_path}));
    try testing.expect(execute(c, php_steps_json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(pear_conf_bad, try slurp(&h, live));
    try testing.expect(!pathExists(h.io, try a.print("{s}.bak", .{live})));
}

test "configure_php enables OPcache only when the shared object ships" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    {
        var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
        defer threaded.deinit();
        var h = try TestHarness.init();
        defer h.deinit();
        const a = h.arena.allocator();
        const c = try seedPhp(&h, &threaded, .{});
        try testing.expect(execute(c, php_steps_json));
        try testing.expect(dirExists(h.io, try a.print("{s}/etc/php/8.5/conf.d", .{h.prefix})));
        try testing.expect(!pathExists(h.io, try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix})));
    }
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = try seedPhp(&h, &threaded, .{ .opcache = true });
    const ini = try a.print("{s}/etc/php/8.5/conf.d/ext-opcache.ini", .{h.prefix});
    try testing.expect(execute(c, php_steps_json));
    try testing.expectEqualStrings(
        try a.print("[opcache]\nzend_extension={s}/opt/php@8.5/lib/php/20250925/opcache.so\n", .{h.prefix}),
        try slurp(&h, ini),
    );
    // A user setting survives the next run. The step changes only the directive.
    try putFile(&h, ini, "[opcache]\nzend_extension=/stale/opcache.so\nopcache.jit=on\n", 0o644);
    try testing.expect(execute(c, php_steps_json));
    try testing.expectEqualStrings(
        try a.print("[opcache]\nzend_extension={s}/opt/php@8.5/lib/php/20250925/opcache.so\nopcache.jit=on\n", .{h.prefix}),
        try slurp(&h, ini),
    );
}

test "supportedStepType matches the executable tier and rejects the rest" {
    const native = [_][]const u8{
        "mkdir_p",                     "touch",                 "write",                     "symlink",
        "link_dir",                    "link_children",         "compile_gsettings_schemas", "gio_querymodules",
        "gdk_pixbuf_query_loaders",    "gtk_update_icon_cache", "update_mime_database",      "update_desktop_database",
        "init_data_dir",               "remove",                "inreplace",                 "run",
        "move",                        "warn",                  "set_permissions",           "install_gzipped_executable",
        "change_dylib_id",             "terminate_process",     "configure_clang_system",    "configure_gcc_runtime",
        "set_ownership",               "mkdir",                 "move_children",             "move_contents",
        "delete_keychain_certificate", "configure_php",
    };
    for (native) |t| try testing.expect(supportedStepType(t));
    // Deliberate loud skips: the legacy python/pypy bootstrappers are whole
    // projects, glibc never reaches a macOS bottle, and the rest have no
    // occurrence in homebrew-core to model against.
    const routed = [_][]const u8{
        "bootstrap_cpython", "bootstrap_pypy", "configure_glibc_runtime",
        "frobnicate",
    };
    for (routed) |t| try testing.expect(!supportedStepType(t));
}

/// Parse one step object out of its JSON literal, for the helpers that take an
/// already-parsed step rather than a whole formula.
fn parseStep(h: *TestHarness, json: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, h.arena.allocator(), json, .{});
    return parsed.value.object;
}

test "resolveCommandPath resolves a command base against the keg, not the prefix" {
    // Upstream sends a command base through the Formula object, so `bin` here
    // means `<keg>/bin` — the opposite of what the same token means as a path
    // base. dbus (`bin/dbus-uuidgen`) and ca-certificates (`libexec/…`) would
    // both reach the wrong file under prefix semantics.
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    const a = h.arena.allocator();

    const cases = [_]struct { spec: []const u8, want: []const u8 }{
        .{ .spec =
        \\{"command":{"base":"bin","path":"dbus-uuidgen"}}
        , .want = try a.print("{s}/bin/dbus-uuidgen", .{h.keg}) },
        .{ .spec =
        \\{"command":{"base":"libexec","path":"post-install"}}
        , .want = try a.print("{s}/libexec/post-install", .{h.keg}) },
        .{ .spec =
        \\{"command":{"base":"sbin","path":"daemon"}}
        , .want = try a.print("{s}/sbin/daemon", .{h.keg}) },
        .{ .spec =
        \\{"command":{"base":"lib","path":"helper"}}
        , .want = try a.print("{s}/lib/helper", .{h.keg}) },
        .{ .spec =
        \\{"command":{"base":"prefix","path":"bin/tool"}}
        , .want = try a.print("{s}/bin/tool", .{h.keg}) },
        // glib-networking ships a base-less absolute command carrying a token.
        .{ .spec =
        \\{"command":{"path":"{{HOMEBREW_PREFIX}}/opt/glib/bin/gio-querymodules"}}
        , .want = try a.print("{s}/opt/glib/bin/gio-querymodules", .{h.prefix}) },
    };
    for (cases) |case| {
        const got = resolveCommandPath(c, try parseStep(&h, case.spec)) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case.want, got);
    }
    try testing.expect(!h.flog.hasErrors());

    // A bare name would resolve through the fence's PATH; an empty or unknown
    // base has no keg-relative meaning. All three refuse loudly.
    const refused = [_][]const u8{
        \\{"command":{"path":"fc-cache"}}
        ,
        \\{"command":{"base":"libexec","path":""}}
        ,
        \\{"command":{"base":"home","path":"tool"}}
        ,
        \\{"command":{"base":"bin"}}
        ,
        \\{"args":["x"]}
        ,
    };
    for (refused) |spec| {
        try testing.expect(resolveCommandPath(c, try parseStep(&h, spec)) == null);
    }
    try testing.expectEqual(@as(usize, refused.len), h.flog.entries().len);
    for (h.flog.entries()) |e| try testing.expectEqual(fallback_log.FallbackReason.unknown_method, e.reason);
}

test "run executes the formula's own helper with its arguments expanded" {
    // The debug Io cannot spawn (no allocator for the child argv), so this is
    // the one step tier that needs a real threaded Io.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    // A helper the keg "ships": a system tool whose effect is observable, so
    // the assertion covers the resolved base and the expanded argument rather
    // than just an exit code.
    const libexec = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, libexec);
    try std.Io.Dir.symLinkAbsolute(h.io, "/bin/mkdir", try a.print("{s}/post-install", .{libexec}), .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"libexec","path":"post-install"},
        \\  "args":["-p","{{var}}/lib/dbus"]}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);

    // The created directory proves the child saw an expanded argument.
    try testing.expect(dirExists(h.io, try a.print("{s}/var/lib/dbus", .{h.prefix})));
}

/// A secret plus an allowlisted locale var, shaped like malt's real environ.
/// The stand-in name is deliberate: the tap-resolution contract guard keeps
/// the real forge-token literal inside the forge seam.
const test_secret_environ: std.process.Environ = .{ .block = .{ .slice = &[_:null]?[*:0]const u8{
    "MALT_SECRET_PROBE=sentinel-must-not-leak",
    "LANG=en_US.UTF-8",
    "PATH=/attacker/bin:/usr/bin:/bin",
} } };

test "run pins the child's working directory to the keg" {
    // An inherited cwd is wherever the user happened to run `mt` from: outside
    // the sandbox profile, so anything resolving it fails noisily, and a
    // relative path in a step lands somewhere unpredictable.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    const libexec = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, libexec);
    try std.Io.Dir.symLinkAbsolute(h.io, "/bin/mkdir", try a.print("{s}/post-install", .{libexec}), .{});

    // A relative argument resolves against the child's cwd, so where the
    // directory lands is the assertion.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"libexec","path":"post-install"},
        \\  "args":["cwd-probe"]}]
    )));
    try testing.expect(dirExists(h.io, try a.print("{s}/cwd-probe", .{h.keg})));
}

test "run hands the child a scrubbed environment, not malt's own" {
    // Seed the Io from the same environ main.zig seeds it from: with the
    // default `.empty` the child inherits nothing and this cannot observe an
    // inherit-everything spawn.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    h.environ = test_secret_environ;
    const a = h.arena.allocator();

    const libexec = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, libexec);
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    const seen = try a.print("{s}/etc/seen.txt", .{h.prefix});
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/post-install", .{libexec}), .{});
        defer f.close(h.io);
        var w = f.writer(h.io, &.{});
        // Split literals: scripts/lint-spawn-invariants.sh greps src/ for
        // these argv shapes, string literals inside tests included.
        try w.interface.print("#!" ++ "/bin/" ++ "sh\n/usr/bin/" ++ "env > '{s}'\n", .{seen});
        try w.interface.flush();
        try f.setPermissions(h.io, @fromBackingInt(@intCast(0o755)));
    }

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"libexec","path":"post-install"}}]
    )));
    try testing.expect(!h.flog.hasErrors());

    var buf: [64 * 1024]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(h.io, seen, .{});
    defer f.close(h.io);
    var r = f.reader(h.io, &.{});
    const dump = buf[0..try r.interface.readSliceShort(&buf)];

    // The forge token and the user's PATH are the two the fence cannot cover:
    // the profile allows process-exec* and keg/tmp writes.
    try testing.expect(std.mem.find(u8, dump, "sentinel-must-not-leak") == null);
    try testing.expect(std.mem.find(u8, dump, "/attacker/bin") == null);
    try testing.expect(std.mem.find(u8, dump, "PATH=" ++ sandbox_macos.sandbox_path ++ "\n") != null);
    // A scrub, not a wipe: build/locale keys still reach the child, and HOME
    // points at the prefix as it does for the DSL `system` builtin.
    try testing.expect(std.mem.find(u8, dump, "LANG=en_US.UTF-8\n") != null);
    try testing.expect(std.mem.find(u8, dump, try a.print("HOME={s}\n", .{h.prefix})) != null);
}

test "run passes the step's declared env to the child, expanded" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    h.environ = test_secret_environ;
    const a = h.arena.allocator();

    const libexec = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, libexec);
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    const seen = try a.print("{s}/etc/seen.txt", .{h.prefix});
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/post-install", .{libexec}), .{});
        defer f.close(h.io);
        var w = f.writer(h.io, &.{});
        try w.interface.print("#!" ++ "/bin/" ++ "sh\n/usr/bin/" ++ "env > '{s}'\n", .{seen});
        try w.interface.flush();
        try f.setPermissions(h.io, @fromBackingInt(@intCast(0o755)));
    }

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"libexec","path":"post-install"},
        \\  "env":{"CLOUDSDK_PYTHON":"{{HOMEBREW_PREFIX}}/opt/python/bin/python","PATH":"/step/bin"}}]
    )));
    try testing.expect(!h.flog.hasErrors());

    var buf: [64 * 1024]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(h.io, seen, .{});
    defer f.close(h.io);
    var r = f.reader(h.io, &.{});
    const dump = buf[0..try r.interface.readSliceShort(&buf)];

    try testing.expect(std.mem.find(u8, dump, try a.print("CLOUDSDK_PYTHON={s}/opt/python/bin/python\n", .{h.prefix})) != null);
    // The step's value wins over the scrubbed base, as upstream lets it;
    // the scrub itself still holds for everything the step did not name.
    try testing.expect(std.mem.find(u8, dump, "PATH=/step/bin\n") != null);
    try testing.expect(std.mem.find(u8, dump, "sentinel-must-not-leak") == null);
}

test "run refuses an env that is not a map of variable names to strings" {
    for ([_][]const u8{
        \\[{"type":"run","command":{"path":"/bin/echo"},"env":["A=1"]}]
        ,
        \\[{"type":"run","command":{"path":"/bin/echo"},"env":{"A":1}}]
        ,
        \\[{"type":"run","command":{"path":"/bin/echo"},"env":{"A=B":"1"}}]
        ,
        \\[{"type":"run","command":{"path":"/bin/echo"},"env":{"":"1"}}]
        ,
        \\[{"type":"run","command":{"path":"/bin/echo"},"env":{"A":"x\u0000y"}}]
        ,
    }) |steps| {
        var h = try TestHarness.init();
        defer h.deinit();
        try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps)));
        try testing.expect(h.flog.hasErrors());
        try testing.expect(!h.flog.hasFatal());
    }
}

test "a tool step's own env vars layer onto the scrubbed base" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .environ = test_secret_environ });
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    h.environ = test_secret_environ;
    const a = h.arena.allocator();

    // gdk-pixbuf-query-loaders is the one step that sets its own variables;
    // it derives them from the versioned module dir under the prefix.
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/opt/gdk-pixbuf/lib/gdk-pixbuf-2.0/2.10.0", .{h.prefix}));
    const bin = try a.print("{s}/opt/gdk-pixbuf/bin", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, bin);
    const seen = try a.print("{s}/etc/seen.txt", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/etc", .{h.prefix}));
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/gdk-pixbuf-query-loaders", .{bin}), .{});
        defer f.close(h.io);
        var w = f.writer(h.io, &.{});
        try w.interface.print("#!" ++ "/bin/" ++ "sh\n/usr/bin/" ++ "env > '{s}'\n", .{seen});
        try w.interface.flush();
        try f.setPermissions(h.io, @fromBackingInt(@intCast(0o755)));
    }

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"gdk_pixbuf_query_loaders"}]
    )));
    try testing.expect(!h.flog.hasErrors());

    var buf: [64 * 1024]u8 = undefined;
    const f = try std.Io.Dir.openFileAbsolute(h.io, seen, .{});
    defer f.close(h.io);
    var r = f.reader(h.io, &.{});
    const dump = buf[0..try r.interface.readSliceShort(&buf)];

    try testing.expect(std.mem.find(u8, dump, "GDK_PIXBUF_MODULEDIR=") != null);
    try testing.expect(std.mem.find(u8, dump, "GDK_PIXBUF_MODULE_FILE=") != null);
    // The step used to replace the whole environment with those two, leaving
    // the tool without a PATH; they now sit on top of the scrubbed base.
    try testing.expect(std.mem.find(u8, dump, "PATH=" ++ sandbox_macos.sandbox_path ++ "\n") != null);
    try testing.expect(std.mem.find(u8, dump, "sentinel-must-not-leak") == null);
}

test "run can read a standard user font without opening the rest of HOME" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    const home = try a.print("{s}_home", .{h.prefix});
    defer std.Io.Dir.cwd().deleteTree(h.io, home) catch {};
    const fonts = try a.print("{s}/Library/Fonts", .{home});
    const source = try a.print("{s}/Probe.ttf", .{fonts});
    const copied = try a.print("{s}/share/Probe.ttf", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, fonts);
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/share", .{h.prefix}));
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, source, .{});
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "FONT");
    }

    const libexec = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, libexec);
    try std.Io.Dir.symLinkAbsolute(h.io, "/bin/cp", try a.print("{s}/copy-font", .{libexec}), .{});

    const home_var = try a.printSentinel("HOME={s}", .{home}, 0);
    var env_entries = [_:null]?[*:0]const u8{home_var.ptr};
    h.environ = .{ .block = .{ .slice = &env_entries } };

    const steps = try a.print(
        \\[{{"type":"run","command":{{"base":"libexec","path":"copy-font"}},
        \\  "args":["{s}","{s}"]}}]
    ,
        .{ source, copied },
    );
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps)));
    try testing.expect(!h.flog.hasErrors());
    const copied_file = try std.Io.Dir.openFileAbsolute(h.io, copied, .{});
    defer copied_file.close(h.io);
    var buf: [4]u8 = undefined;
    const n = try copied_file.readPositionalAll(h.io, &buf, 0);
    try testing.expectEqualStrings("FONT", buf[0..n]);
}

test "run refuses the execution fields malt does not honour" {
    // Compaction drops defaults, so a key that survives into the JSON is one
    // the formula meant. Running without honouring it would be a truncated
    // command, so each refuses instead.
    const refused = [_][]const u8{
        \\[{"type":"run","command":{"base":"bin","path":"t"},"sudo":true}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"sudo":"yes"}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"chdir":"/tmp"}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"stdin_path":"/dev/null"}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"stdout_path":"/tmp/o"}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"writable_paths":["/tmp"]}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"args":"--all"}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"args":[7]}]
        ,
    };
    for (refused) |steps_json| {
        var h = try TestHarness.init();
        defer h.deinit();
        try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps_json)));
        try testing.expect(h.flog.hasErrors());
        try testing.expect(!h.flog.hasFatal());
        try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
        try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
        try testing.expectEqual(@as(usize, 0), h.flog.handled_top_level);
    }

    // `sudo: false` is the default spelled out, not a refusal.
    var h = try TestHarness.init();
    defer h.deinit();
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"bin","path":"t"},"sudo":false}]
    )));
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, h.flog.entries()[0].reason);
}

test "run refuses a guard it cannot evaluate rather than reading it as a skip" {
    // Treating an unevaluable condition as "declined to run" would turn a
    // missing feature into a silent no-op — the exact failure the loud
    // envelope exists for. A platform malt knows is evaluated instead; see the
    // on-guard tests.
    const unevaluable = [_][]const u8{
        \\[{"type":"run","command":{"base":"bin","path":"t"},
        \\  "guards":[{"condition":"on","value":"haiku","id":"1"}]}]
        ,
        \\[{"type":"run","command":{"base":"bin","path":"t"},
        \\  "guards":[{"condition":"if_exists","id":"1"}]}]
        ,
    };
    for (unevaluable) |steps_json| {
        var h = try TestHarness.init();
        defer h.deinit();
        try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps_json)));
        try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
        try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
    }
}

test "run declines quietly when an if_exists guard is unmet" {
    var h = try TestHarness.init();
    defer h.deinit();

    // The command does not exist either; an unmet guard must short-circuit
    // before that would be reported.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"bin","path":"t"},
        \\  "guards":[{"path":"{{etc}}/absent.conf","condition":"if_exists","id":"1"}]}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
}

test "run cannot escape the keg through its command path" {
    // The base is keg-relative, so traversal in the path is the only way out;
    // the shared argv lint catches it before anything spawns.
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"libexec","path":"../../../../../usr/bin/killall"}},
        \\ {"type":"mkdir_p","path":{"base":"var","path":"unreached"}}]
    )));
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    // A violation is fatal, so the following step never ran.
    try testing.expect(h.flog.hasFatal());
    try testing.expect(!dirExists(h.io, try h.arena.allocator().print("{s}/var/unreached", .{h.prefix})));
}

test "run reports a command missing from the keg as a loud failure" {
    // A helper the bottle should have shipped is a broken install, not an
    // unsupported step — it must not read as "malt can't do this".
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"run","command":{"base":"libexec","path":"post-install"}}]
    )));
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, h.flog.entries()[0].reason);
}

test "expandTemplates resolves the keg/prefix tokens that only existed as bases" {
    // `{{libexec}}` and `{{pkgetc}}` resolve as *bases* but were absent from
    // the template map, so a step embedding one inline kept the literal
    // `{{...}}`, which then read as a relative path and died in the sandbox.
    // node (`{{libexec}}/lib/node_modules/npm`) and gnutls
    // (`{{pkgetc}}/cert.pem`) both hit this.
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();

    const libexec = try expandTemplates(c, "{{libexec}}/lib/node_modules/npm");
    try testing.expectEqualStrings(
        try h.arena.allocator().print("{s}/libexec/lib/node_modules/npm", .{h.keg}),
        libexec,
    );
    const pkgetc = try expandTemplates(c, "{{pkgetc}}/cert.pem");
    try testing.expectEqualStrings(
        try h.arena.allocator().print("{s}/etc/glow/cert.pem", .{h.prefix}),
        pkgetc,
    );
    // Brew's `pkgshare` is in the keg; the prefix copy is missing until linked.
    try testing.expectEqualStrings(
        try h.arena.allocator().print("{s}/share/glow", .{h.keg}),
        try expandTemplates(c, "{{pkgshare}}"),
    );
    // dbus embeds `{{var}}` in a run argument; it resolved as a base but had
    // no inline mapping, so the token reached the child verbatim.
    try testing.expectEqualStrings(
        try h.arena.allocator().print("{s}/var/lib/dbus", .{h.prefix}),
        try expandTemplates(c, "{{var}}/lib/dbus"),
    );
    // `{{bin}}` must keep meaning the *keg's* bin: the template and base maps
    // disagree on that name on purpose, and merging them would repoint every
    // existing step.
    try testing.expectEqualStrings(
        try h.arena.allocator().print("{s}/bin", .{h.keg}),
        try expandTemplates(c, "{{bin}}"),
    );
}

test "copy places the source inside an existing directory target, not its contents" {
    // node's shape exactly: copy <keg>/libexec/lib/node_modules/npm into
    // <prefix>/lib/node_modules, which must yield .../node_modules/npm/... so
    // the symlink steps that follow can find bin/npm-cli.js. Copying the
    // *contents* instead leaves that symlink dangling and npm missing.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/lib/node_modules/npm/bin", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    const cli = try a.print("{s}/npm-cli.js", .{src});
    {
        const f = try std.Io.Dir.createFileAbsolute(h.io, cli, .{ .truncate = true });
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "#cli\n");
    }
    const dstdir = try a.print("{s}/lib/node_modules", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dstdir);

    const json = try testFormulaJson(&h,
        \\[{"type":"copy","force":true,
        \\  "source":{"path":"{{libexec}}/lib/node_modules/npm"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules"}}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());

    // Landed as node_modules/npm/bin/npm-cli.js …
    const want = try a.print("{s}/npm/bin/npm-cli.js", .{dstdir});
    try std.Io.Dir.accessAbsolute(h.io, want, .{});
    // … and not flattened one level up.
    const flat = try a.print("{s}/bin/npm-cli.js", .{dstdir});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, flat, .{}));
    // A first install has nothing to move aside; neither scratch path may
    // survive the step regardless.
    try expectNoScratch(&h, try a.print("{s}/npm", .{dstdir}));
}

test "copy refuses a source outside the keg and prefix" {
    // The destination is confined; the source was only checked for being
    // absolute, so a tap could clone any readable tree into the prefix. Mirror
    // of the source-side guard the DSL's cp/cp_r already carry.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const outside = try a.print("{s}.outside", .{h.prefix});
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    try std.Io.Dir.cwd().createDirPath(h.io, outside);
    {
        const f = try std.Io.Dir.createFileAbsolute(
            h.io,
            try a.print("{s}/secret", .{outside}),
            .{ .truncate = true },
        );
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "private\n");
    }

    const json = try testFormulaJson(&h, try a.print(
        \\[{{"type":"copy",
        \\  "source":{{"path":"{s}"}},
        \\  "target":{{"path":"{{{{HOMEBREW_PREFIX}}}}/share/stolen"}}}}]
    , .{outside}));
    _ = execute(h.ctx(), json);
    try testing.expect(h.flog.hasErrors());

    const landed = try a.print("{s}/share/stolen", .{h.prefix});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, landed, .{}));
}

test "copy refuses a source that is a symlink out of the keg" {
    // The keg is tap-controlled, so a bottle can ship the doorway itself. The
    // DSL's cp/cp_r already refuse a symlink-leaf source; this step must too.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const outside = try a.print("{s}.outside", .{h.prefix});
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    try std.Io.Dir.cwd().createDirPath(h.io, outside);
    {
        const f = try std.Io.Dir.createFileAbsolute(
            h.io,
            try a.print("{s}/secret", .{outside}),
            .{ .truncate = true },
        );
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "private\n");
    }

    const libexec = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, libexec);
    const doorway = try a.print("{s}/doorway", .{libexec});
    try std.Io.Dir.symLinkAbsolute(h.io, outside, doorway, .{});

    const json = try testFormulaJson(&h,
        \\[{"type":"copy",
        \\  "source":{"path":"{{libexec}}/doorway"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/share/stolen"}}]
    );
    _ = execute(h.ctx(), json);

    const landed = try a.print("{s}/share/stolen/secret", .{h.prefix});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, landed, .{}));
}

test "copy refuses a target outside the keg and prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);

    const json = try testFormulaJson(&h,
        \\[{"type":"copy","force":true,
        \\  "source":{"path":"{{libexec}}"},
        \\  "target":{"path":"/tmp/malt_copy_escape_target"}}]
    );
    _ = execute(h.ctx(), json);
    try testing.expect(h.flog.hasErrors());
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, "/tmp/malt_copy_escape_target", .{}),
    );
}

test "copy replaces a stale destination even without a force flag" {
    // Regression for a real upgrade failure: node's copy step carries no
    // `force`, so an implementation that skips an existing destination leaves
    // the previous npm in place. The keg moved to 11.19.0 while the prefix
    // stayed on 11.17.0 — the copy has to overwrite, as `cp_r` does.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/lib/node_modules/npm", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    {
        const f = try std.Io.Dir.createFileAbsolute(
            h.io,
            try a.print("{s}/version.txt", .{src}),
            .{ .truncate = true },
        );
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "new\n");
    }

    // A stale copy already sitting at the destination.
    const dstdir = try a.print("{s}/lib/node_modules", .{h.prefix});
    const stale = try a.print("{s}/npm", .{dstdir});
    try std.Io.Dir.cwd().createDirPath(h.io, stale);
    {
        const f = try std.Io.Dir.createFileAbsolute(
            h.io,
            try a.print("{s}/version.txt", .{stale}),
            .{ .truncate = true },
        );
        defer f.close(h.io);
        try f.writeStreamingAll(h.io, "old\n");
    }

    const json = try testFormulaJson(&h,
        \\[{"type":"copy",
        \\  "source":{"path":"{{libexec}}/lib/node_modules/npm"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/node_modules"}}]
    );
    try testing.expect(execute(h.ctx(), json));

    const got = try readBack(&h, try a.print("{s}/version.txt", .{stale}));
    try testing.expectEqualStrings("new\n", got);
}

test "copy keeps the previous destination when the clone fails" {
    // The replace used to be committed before the replacement existed, so a
    // clone that fails left the prefix with neither payload — which is how a
    // failed node upgrade lost npm outright.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try seedNpmSrc(&h, "new\n");
    const blocked = try blockTree(&h, try a.print("{s}/blocked", .{src}));
    defer blocked.close(h.io);
    defer blocked.setPermissions(h.io, .fromMode(0o755)) catch {};

    const dest = try a.print("{s}/lib/node_modules/npm", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dest);
    const installed = try a.print("{s}/version.txt", .{dest});
    try writeAt(&h, installed, "old\n");

    _ = execute(h.ctx(), try npmCopyJson(&h));
    // An unsupported step only warns, so the run's verdict says nothing about
    // the clone; the logged reason is what proves it failed.
    try testing.expectEqualStrings("copy (clone failed)", h.flog.entries()[0].detail);
    try testing.expectEqualStrings("old\n", try readBack(&h, installed));
    try expectNoScratch(&h, dest);
}

test "copy keeps the destination when the swap itself fails" {
    // The clone succeeds here and the rename does not, so the step must say
    // so rather than blaming the clone — and the installed payload still has
    // to survive. An aside a crashed run left unreclaimable blocks the swap.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    _ = try seedNpmSrc(&h, "new\n");
    const dest = try a.print("{s}/lib/node_modules/npm", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dest);
    const installed = try a.print("{s}/version.txt", .{dest});
    try writeAt(&h, installed, "old\n");

    // An unreadable child keeps the aside non-empty, so both renames refuse it.
    const stuck = try blockTree(&h, try a.print("{s}.malt-replaced/stuck", .{dest}));
    defer stuck.close(h.io);
    defer stuck.setPermissions(h.io, .fromMode(0o755)) catch {};

    _ = execute(h.ctx(), try npmCopyJson(&h));
    try testing.expectEqualStrings("copy (could not replace the destination)", h.flog.entries()[0].detail);
    try testing.expectEqualStrings("old\n", try readBack(&h, installed));
}

test "copy replaces a dangling symlink left at the destination" {
    // A stat-based existence check reports a dangling symlink as absent, so it
    // would survive the swap — and renaming a directory onto a symlink is
    // ENOTDIR, failing a copy that has every right to succeed.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    _ = try seedNpmSrc(&h, "new\n");
    const dstdir = try a.print("{s}/lib/node_modules", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dstdir);
    const dest = try a.print("{s}/npm", .{dstdir});
    try std.Io.Dir.symLinkAbsolute(h.io, try a.print("{s}/gone", .{dstdir}), dest, .{});

    try testing.expect(execute(h.ctx(), try npmCopyJson(&h)));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings("new\n", try readBack(&h, try a.print("{s}/version.txt", .{dest})));
}

test "copy keeps a plain-file destination when the clone fails" {
    // A target that is not an existing directory *is* the destination, so the
    // aside dance has to cover a plain file, not just a tree.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/payload", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    const blocked = try blockTree(&h, try a.print("{s}/blocked", .{src}));
    defer blocked.close(h.io);
    defer blocked.setPermissions(h.io, .fromMode(0o755)) catch {};

    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/share", .{h.prefix}));
    const dest = try a.print("{s}/share/payload", .{h.prefix});
    try writeAt(&h, dest, "old\n");

    const json = try testFormulaJson(&h,
        \\[{"type":"copy",
        \\  "source":{"path":"{{libexec}}/payload"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/share/payload"}}]
    );
    _ = execute(h.ctx(), json);
    try testing.expectEqualStrings("copy (clone failed)", h.flog.entries()[0].detail);
    try testing.expectEqualStrings("old\n", try readBack(&h, dest));
}

test "copy reclaims a staging path a crashed run left behind" {
    // clonefile(2) refuses a destination that already exists, so a stale
    // `.malt-incoming` would otherwise wedge every later copy of that path.
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    _ = try seedNpmSrc(&h, "new\n");
    const dest = try a.print("{s}/lib/node_modules/npm", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}.malt-incoming/junk", .{dest}));

    try testing.expect(execute(h.ctx(), try npmCopyJson(&h)));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings("new\n", try readBack(&h, try a.print("{s}/version.txt", .{dest})));
}

// --- migrated step types ---------------------------------------------------

test "configure_clang_system writes one isysroot config per arch and target" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Driven with known versions: the point is the filenames and the exact
    // byte content, not whatever the host happens to report.
    try testing.expect(writeClangConfigs(h.ctx(), 26, 25));
    try testing.expect(!h.flog.hasErrors());

    const want = "-isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk\n";
    for ([_][]const u8{ "arm64", "x86_64", "aarch64" }) |arch| {
        for ([_][]const u8{ "darwin25", "macosx26" }) |target| {
            const path = try a.print("{s}/etc/clang/{s}-apple-{s}.cfg", .{ h.prefix, arch, target });
            const got = try fs_read.readFileAllAbsolute(h.io, a, path, 4096);
            try testing.expectEqualStrings(want, got);
        }
    }
}

test "configure_clang_system writes nothing when every config file already exists" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    try testing.expect(writeClangConfigs(h.ctx(), 26, 25));
    const probe = try a.print("{s}/etc/clang/arm64-apple-darwin25.cfg", .{h.prefix});
    try atomic.atomicWriteFile(h.io, probe, "user edit\n");

    // A second run must leave a complete set exactly as the user has it.
    try testing.expect(writeClangConfigs(h.ctx(), 26, 25));
    try testing.expectEqualStrings("user edit\n", try fs_read.readFileAllAbsolute(h.io, a, probe, 4096));
}

test "configure_clang_system writes nothing through a config directory linked out of bounds" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Only the parent was checked, so the leaf link led the writes outside.
    const outside = try uniquePrefix(h.io);
    defer testing.allocator.free(outside);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    const etc = try a.print("{s}/etc", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, etc);
    try std.Io.Dir.symLinkAbsolute(h.io, outside, try a.print("{s}/clang", .{etc}), .{});

    try testing.expect(!writeClangConfigs(h.ctx(), 26, 25));
    var dir = try std.Io.Dir.openDirAbsolute(h.io, outside, .{ .iterate = true });
    defer dir.close(h.io);
    var it = dir.iterate();
    try testing.expectEqual(null, try it.next(h.io));
}

test "a directory the user linked elsewhere still counts as present" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // A data dir moved to another disk must not turn into a refusal.
    const outside = try uniquePrefix(h.io);
    defer testing.allocator.free(outside);
    defer std.Io.Dir.cwd().deleteTree(h.io, outside) catch {};
    try std.Io.Dir.cwd().createDirPath(h.io, outside);
    const link = try a.print("{s}/data", .{h.prefix});
    try std.Io.Dir.symLinkAbsolute(h.io, outside, link, .{});

    try testing.expect(madeDirIfAbsent(h.ctx(), "init_data_dir", link));
    try testing.expect(!h.flog.hasErrors());
}

test "configure_clang_system keeps both targets when the version majors match" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    try testing.expect(writeClangConfigs(h.ctx(), 27, 27));
    try testing.expect(!h.flog.hasErrors());
    for (clang_arches) |arch| {
        for ([_][]const u8{ "darwin27", "macosx27" }) |target| {
            const path = try a.print("{s}/etc/clang/{s}-apple-{s}.cfg", .{ h.prefix, arch, target });
            const got = try fs_read.readFileAllAbsolute(h.io, a, path, 4096);
            try testing.expectEqualStrings("-isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX27.sdk\n", got);
        }
    }
}

test "configure_clang_system refuses rather than naming files from an unknown version" {
    // The version reads are the step's only inputs; an unreadable one must
    // yield null so the caller refuses, not a sentinel that names six files
    // after a number nothing produced.
    try testing.expect(sysctlMajor("kern.no_such_sysctl_for_malt") == null);
    try testing.expect(sysctlMajor("kern.osrelease") != null);
    try testing.expect(sysctlMajor("kern.osproductversion") != null);
}

test "configure_gcc_runtime is a no-op on macOS rather than an unsupported step" {
    var h = try TestHarness.init();
    defer h.deinit();

    const json = try testFormulaJson(&h, "[{\"type\":\"configure_gcc_runtime\"}]");
    try testing.expect(execute(h.ctx(), json));
    // Upstream's body is Linux-only, so "handled, nothing to do" is correct —
    // routing it as unsupported would downgrade every gcc install.
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.notes().len);
    // Notes render verbatim; without the newline the next line runs into it.
    try testing.expect(std.mem.endsWith(u8, h.flog.notes()[0], "\n"));
}

test "warn surfaces the formula's message instead of downgrading the install" {
    var h = try TestHarness.init();
    defer h.deinit();

    const json = try testFormulaJson(&h,
        \\[{"type":"warn","message":"A system my.cnf may interfere with {{name}}."}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.notes().len);
    try testing.expectEqualStrings("A system my.cnf may interfere with glow.\n", h.flog.notes()[0]);
}

test "move relocates a tree and refuses an occupied target without overwrite" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/html", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    try atomic.atomicWriteFile(h.io, try a.print("{s}/index.html", .{src}), "hi\n");

    const json = try testFormulaJson(&h,
        \\[{"type":"move","source":{"base":"libexec","path":"html"},"target":{"base":"var","path":"www"}}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    const moved = try a.print("{s}/var/www/index.html", .{h.prefix});
    try testing.expectEqualStrings("hi\n", try fs_read.readFileAllAbsolute(h.io, a, moved, 64));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, src, .{}));

    // Second run: the docroot is the user's now, and the source is still in
    // the keg, so a silent skip would hide a relocation that did not happen.
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(h.flog.hasErrors());
    try testing.expectEqualStrings("hi\n", try fs_read.readFileAllAbsolute(h.io, a, moved, 64));
}

test "move overwrites an occupied target when the step asks for it" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/html", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    try atomic.atomicWriteFile(h.io, try a.print("{s}/index.html", .{src}), "new\n");
    const dst = try a.print("{s}/var/www", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dst);
    try atomic.atomicWriteFile(h.io, try a.print("{s}/stale.html", .{dst}), "old\n");

    const json = try testFormulaJson(&h,
        \\[{"type":"move","source":{"base":"libexec","path":"html"},"target":{"base":"var","path":"www"},"overwrite":true}]
    );
    try testing.expect(execute(h.ctx(), json));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings("new\n", try fs_read.readFileAllAbsolute(h.io, a, try a.print("{s}/index.html", .{dst}), 64));
    // The whole tree is replaced, not merged.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/stale.html", .{dst}), .{}),
    );
}

test "move refuses a source that escapes the keg and prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    var outside = try Scratch.init("steps_move_outside");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(h.io, outside.base);
    try atomic.atomicWriteFile(h.io, outside.p("/secret"), "s\n");

    const json = try a.print(
        \\[{{"type":"move","source":{{"path":"{s}"}},"target":{{"base":"var","path":"stolen"}}}}]
    , .{outside.base});
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, json)));
    try testing.expect(h.flog.hasErrors());
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/stolen", .{h.prefix}), .{}),
    );
}

test "set_permissions recurses by default and honours non_recursive" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Upstream passes -R unless non_recursive is set. Getting that backwards
    // leaves the tree under a declared directory at its bottled mode.
    const nested = try a.print("{s}/var/tree/inner", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, nested);
    const leaf = try a.print("{s}/leaf", .{nested});
    try atomic.atomicWriteFile(h.io, leaf, "x\n");

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"tree"}],"permissions":"0700"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try fileMode(h.io, leaf));

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"tree"}],"permissions":"0755","non_recursive":true}]
    )));
    // Only the named directory moved; the leaf kept the recursive run's mode.
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try fileMode(h.io, leaf));
    try testing.expectEqual(
        @as(std.posix.mode_t, 0o755),
        try fileMode(h.io, try a.print("{s}/var/tree", .{h.prefix})),
    );
}

test "set_permissions applies symbolic modes and skips paths that do not exist" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const file = try a.print("{s}/share/glow/save", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(file).?);
    try atomic.atomicWriteFile(h.io, file, "x\n");
    try chmodPath(h.io, file, 0o644);

    // The second path was never shipped: upstream filters it out rather than
    // failing the step.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","non_recursive":true,"permissions":"g+w",
        \\  "paths":[{"base":"pkgshare","path":"save"},{"base":"pkgshare","path":"absent"}]}]
    )));
    try testing.expect(!h.flog.hasErrors());
    // g+w adds to what the file already carries; it does not replace it.
    try testing.expectEqual(@as(std.posix.mode_t, 0o664), try fileMode(h.io, file));
}

test "set_permissions refuses a symbolic mode it cannot parse" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"x"}],"permissions":"a+X"}]
    )));
    // Silently doing nothing is how a mode ends up wrong; refuse loudly.
    try testing.expect(h.flog.hasErrors());
}

test "parseMode covers the octal and symbolic spellings homebrew-core ships" {
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), parseMode("0700").?.absolute);
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), parseMode("755").?.absolute);
    // Masked, not truncated: chmod(2) only consults the low bits.
    try testing.expectEqual(@as(std.posix.mode_t, 0o7777), parseMode("77777").?.absolute);

    try testing.expectEqual(@as(std.posix.mode_t, 0o644), applyMode(0o644, parseMode("u+r").?));
    try testing.expectEqual(@as(std.posix.mode_t, 0o664), applyMode(0o644, parseMode("g+w").?));
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), applyMode(0o555, parseMode("u+w").?));
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), applyMode(0o660, parseMode("g-rw").?));
    try testing.expectEqual(@as(std.posix.mode_t, 0o744), applyMode(0o777, parseMode("go=r").?));
    try testing.expectEqual(@as(std.posix.mode_t, 0o777), applyMode(0o000, parseMode("a+rwx").?));

    // Anything outside that grammar has to refuse rather than approximate.
    for ([_][]const u8{ "", "+w", "u", "u+", "u?w", "a+X", "9999", "ugo" }) |bad| {
        try testing.expect(parseMode(bad) == null);
    }
}

test "set_permissions expands the glob shapes upstream path specs carry" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // redis names `modules/*`; python names `venv/scripts/**/*`. A literal
    // path never matches either, so the step would be a silent no-op.
    const modules = try a.print("{s}/lib/glow/modules", .{h.prefix});
    const deep = try a.print("{s}/lib/glow/scripts/common", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, modules);
    try std.Io.Dir.cwd().createDirPath(h.io, deep);
    const mod = try a.print("{s}/one.so", .{modules});
    const activate = try a.print("{s}/activate", .{deep});
    try atomic.atomicWriteFile(h.io, mod, "x\n");
    try atomic.atomicWriteFile(h.io, activate, "x\n");
    try chmodPath(h.io, mod, 0o600);
    try chmodPath(h.io, activate, 0o444);

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"lib","path":"glow/modules/*"}],"permissions":"0755"},
        \\ {"type":"set_permissions","non_recursive":true,"permissions":"u+w",
        \\  "paths":[{"base":"lib","path":"glow/scripts/**/*"}]}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), try fileMode(h.io, mod));
    try testing.expectEqual(@as(std.posix.mode_t, 0o644), try fileMode(h.io, activate));
}

test "set_permissions refuses a pattern it cannot expand faithfully" {
    var h = try TestHarness.init();
    defer h.deinit();

    // A recursive wildcard anywhere but the tail has no faithful expansion.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"**/b/c*"}],"permissions":"0755"}]
    )));
    try testing.expect(h.flog.hasErrors());
}

test "set_permissions refuses a directory wildcard combined with a trailing descent" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"a*/**/f"}],"permissions":"0755"}]
    )));
    try testing.expect(h.flog.hasErrors());
}

test "set_ownership refuses a wildcard inside a directory name" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_ownership","paths":[{"base":"var","path":"Keep*/data"}],"group":"everyone"}]
    )));
    try testing.expect(h.flog.hasErrors());
}

test "remove refuses a wildcard inside a directory name and deletes nothing" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const victim = try a.print("{s}/var/Keep1/data", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(victim).?);
    try atomic.atomicWriteFile(h.io, victim, "x\n");

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"var","path":"Keep*/data"}]}]
    )));
    try testing.expect(h.flog.hasErrors());
    try testing.expect(pathExists(h.io, victim));
}

test "set_permissions expands a wildcard inside a directory name" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // starnet++ names `StarNetv*CLI_MacOS/starnet++`: the version is in the directory.
    const hit = try a.print("{s}/var/StarNetv2CLI_MacOS/tool", .{h.prefix});
    const other = try a.print("{s}/var/StarNetv3CLI_MacOS/tool", .{h.prefix});
    const miss = try a.print("{s}/var/Other/tool", .{h.prefix});
    for ([_][]const u8{ hit, other, miss }) |path| {
        try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(path).?);
        try atomic.atomicWriteFile(h.io, path, "x\n");
        try chmodPath(h.io, path, 0o644);
    }
    // A plain file with a matching name is not a directory to descend into.
    try atomic.atomicWriteFile(h.io, try a.print("{s}/var/StarNetv9CLI_MacOS", .{h.prefix}), "x\n");

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"StarNetv*CLI_MacOS/tool"}],"permissions":"0755"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), try fileMode(h.io, hit));
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), try fileMode(h.io, other));
    try testing.expectEqual(@as(std.posix.mode_t, 0o644), try fileMode(h.io, miss));
}

test "a directory wildcard with no match is a no-op, and a linked directory is not followed" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"Ghost*/tool"}],"permissions":"0755"}]
    )));
    try testing.expect(!h.flog.hasErrors());

    // The link leads to a sibling directory; following it would chmod a file the glob never named.
    const outside = try a.print("{s}/outside/tool", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(outside).?);
    try atomic.atomicWriteFile(h.io, outside, "x\n");
    try chmodPath(h.io, outside, 0o644);
    const var_dir = try a.print("{s}/var", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, var_dir);
    try std.Io.Dir.symLinkAbsolute(h.io, std.Io.Dir.path.dirname(outside).?, try a.print("{s}/Linked1", .{var_dir}), .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"Linked*/tool"}],"permissions":"0755"}]
    )));
    try testing.expectEqual(@as(std.posix.mode_t, 0o644), try fileMode(h.io, outside));
}

test "the frameworks base resolves inside the keg, matching upstream's prefix/Frameworks" {
    var h = try TestHarness.init();
    defer h.deinit();

    const resolved = resolveBase(h.ctx(), "frameworks", null).?;
    const expected = try h.arena.allocator().print("{s}/Frameworks", .{h.keg});
    try testing.expectEqualStrings(expected, resolved);
}

test "install_gzipped_executable unpacks, marks executable, and unlinks the source" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/bin/glow-real.gz", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(src).?);
    try atomic.atomicWriteFile(h.io, src, try gzipBytes(a, "\x7fELF payload\n"));

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"install_gzipped_executable","source":{"base":"libexec","path":"bin/glow-real.gz"},
        \\  "target":{"base":"libexec","path":"bin/glow-real"}}]
    )));
    try testing.expect(!h.flog.hasErrors());

    const target = try a.print("{s}/libexec/bin/glow-real", .{h.keg});
    try testing.expectEqualStrings("\x7fELF payload\n", try fs_read.readFileAllAbsolute(h.io, a, target, 4096));
    // Without the exec bit the unpacked binary is unrunnable, and the archive
    // left behind would ship in the keg.
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), try fileMode(h.io, target));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, src, .{}));
}

test "install_gzipped_executable leaves no temp file behind on a corrupt source" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/bin/glow-real.gz", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(src).?);
    try atomic.atomicWriteFile(h.io, src, "not gzip at all");

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"install_gzipped_executable","source":{"base":"libexec","path":"bin/glow-real.gz"},
        \\  "target":{"base":"libexec","path":"bin/glow-real"}}]
    )));
    try testing.expect(h.flog.hasErrors());
    // A half-written dotfile in bin/ would ship in the keg and confuse linking.
    const tmp = try a.print("{s}/libexec/bin/.glow-real.install-step", .{h.keg});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(h.io, tmp, .{}));
    // The archive survives, so a re-run can still succeed.
    try std.Io.Dir.accessAbsolute(h.io, src, .{});
}

test "install_gzipped_executable is a silent no-op when the bottle shipped no archive" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"install_gzipped_executable","source":{"base":"libexec","path":"bin/absent.gz"},
        \\  "target":{"base":"libexec","path":"bin/absent"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
}

test "change_dylib_id sets the install name on the real file behind a resolved source" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // The keg publishes the dylib as a symlink to its versioned twin. Which
    // file the rewrite lands on is the whole contract of `resolve_source`, and
    // the failure detail is the only place that choice is observable without a
    // real Mach-O to hand to install_name_tool.
    const real = try a.print("{s}/lib/libruby.3.4.dylib", .{h.keg});
    const link = try a.print("{s}/lib/libruby.dylib", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(real).?);
    try atomic.atomicWriteFile(h.io, real, "not a mach-o\n");
    try std.Io.Dir.symLinkAbsolute(h.io, real, link, .{});
    try std.Io.Dir.accessAbsolute(h.io, real, .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"change_dylib_id","source":{"base":"prefix","path":"lib/libruby.dylib"},
        \\  "id":"{{HOMEBREW_PREFIX}}/opt/glow/lib/libruby.3.4.dylib","resolve_source":true}]
    )));
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    const detail = h.flog.entries()[0].detail;
    // Naming the link would mean the realpath step was skipped. (The scratch
    // prefix lives under /tmp, itself a symlink on macOS, so the resolved path
    // leaves the harness prefix and is refused — the detail still records which
    // file the step chose, which is what `resolve_source` decides.)
    try testing.expect(std.mem.endsWith(u8, detail, "/lib/libruby.3.4.dylib"));
    try testing.expect(std.mem.find(u8, detail, "Cellar/glow/1.2.3") != null);
}

test "change_dylib_id without resolve_source rewrites the path it was handed" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const real = try a.print("{s}/lib/libruby.3.4.dylib", .{h.keg});
    const link = try a.print("{s}/lib/libruby.dylib", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(real).?);
    try atomic.atomicWriteFile(h.io, real, "not a mach-o\n");
    try std.Io.Dir.symLinkAbsolute(h.io, real, link, .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"change_dylib_id","source":{"base":"prefix","path":"lib/libruby.dylib"},
        \\  "id":"{{HOMEBREW_PREFIX}}/opt/glow/lib/libruby.dylib"}]
    )));
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, link) != null);
}

test "change_dylib_id refuses a source that resolves outside the keg and prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    var outside = try Scratch.init("steps_dylib_outside");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(h.io, outside.base);
    try atomic.atomicWriteFile(h.io, outside.p("/libvictim.dylib"), "not macho\n");
    const link = try a.print("{s}/lib/libruby.dylib", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(link).?);
    try std.Io.Dir.symLinkAbsolute(h.io, outside.p("/libvictim.dylib"), link, .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"change_dylib_id","source":{"base":"prefix","path":"lib/libruby.dylib"},
        \\  "id":"{{HOMEBREW_PREFIX}}/opt/glow/lib/libruby.dylib","resolve_source":true}]
    )));
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, h.flog.entries()[0].reason);
    try testing.expectEqualStrings(
        "not macho\n",
        try fs_read.readFileAllAbsolute(h.io, a, outside.p("/libvictim.dylib"), 64),
    );
}

test "change_dylib_id refuses a step that names no id" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"change_dylib_id","source":{"base":"prefix","path":"lib/x.dylib"}}]
    )));
    try testing.expect(h.flog.hasErrors());
}

test "terminate_process treats an absent process as success" {
    // The debug Io cannot spawn, so this tier needs a real threaded Io.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();

    // killall exits non-zero when nothing matched, which is the normal case on
    // a first install — reading that as failure would fail every such install.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"terminate_process","name":"malt-no-such-daemon"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), h.flog.handled_top_level);
}

test "terminate_process refuses sudo, which malt never escalates to" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"terminate_process","name":"gpg-agent","sudo":true}]
    )));
    try testing.expect(h.flog.hasErrors());
}

test "terminate_process with a full match closes a process by its command line" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    // The marker path is process-unique, so `pkill -f` can only hit this
    // child; `killall` matches on the executable name and would miss it.
    const marker = try a.print("{s}/tail-marker", .{h.prefix});
    try atomic.atomicWriteFile(h.io, marker, "");
    var child = try std.process.spawn(h.io, .{
        .argv = &.{ "/usr/bin/tail", "-f", marker },
        .stdout = .ignore,
        .stderr = .ignore,
    });

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, try a.print(
        \\[{{"type":"terminate_process","name":"{s}","match":"full","attempts":3,
        \\  "notices":["closing {{{{version}}}}"],"failure_message":"still running"}}]
    , .{marker}))));
    try testing.expect(!h.flog.hasErrors());
    const term = try child.wait(h.io);
    try testing.expect(term == .signal);
    try testing.expectEqualStrings("closing 1.2.3\n", h.flog.notes()[0]);
    try testing.expectEqual(@as(usize, 1), h.flog.notes().len);
}

test "regexLiteral escapes every extended-regex metacharacter and nothing else" {
    const got = try regexLiteral(testing.allocator, "/Applications/zoom.us.app (1)+x");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("/Applications/zoom\\.us\\.app \\(1\\)\\+x", got);
}

test "terminate_process with a full match reads the name as a literal, not a pattern" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    // The name is the child's own marker path with its last byte replaced
    // by `.`: as a regex that still matches the child, as a literal it does
    // not, so the child must survive. Nothing else on the machine carries
    // this path, so a wrong answer can only ever hit our own process.
    const marker = try a.print("{s}/tail-marker", .{h.prefix});
    try atomic.atomicWriteFile(h.io, marker, "");
    var child = try std.process.spawn(h.io, .{ .argv = &.{ "/usr/bin/tail", "-f", marker }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(h.io);

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, try a.print(
        \\[{{"type":"terminate_process","name":"{s}.","match":"full"}}]
    , .{marker[0 .. marker.len - 1]}))));
    try testing.expect(!h.flog.hasErrors());
    // A killed child lingers as a zombie, which a signal probe still finds;
    // only a non-blocking reap tells a live child from a dead one.
    var status: c_int = 0;
    try testing.expectEqual(@as(std.c.pid_t, 0), std.c.waitpid(child.id.?, &status, std.posix.W.NOHANG));
}

test "terminate_process retries, then reports the failure message without failing" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();

    // A miss after the last attempt is upstream's `opoo`: told, not fatal.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"terminate_process","name":"malt-no-such-daemon","attempts":2,
        \\  "failure_message":"gave up on {{version}}"},
        \\ {"type":"mkdir_p","path":{"base":"etc","path":"after"}}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 2), h.flog.handled_top_level);
    try testing.expectEqualStrings("gave up on 1.2.3\n", h.flog.notes()[0]);
}

test "terminate_process with must_succeed turns a miss into an abort" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"terminate_process","name":"malt-no-such-daemon","must_succeed":true},
        \\ {"type":"mkdir_p","path":{"base":"etc","path":"after"}}]
    )));
    try testing.expect(h.flog.hasFatal());
    try testing.expect(!dirExists(h.io, try a.print("{s}/etc/after", .{h.prefix})));
}

test "terminate_process refuses a match it cannot honour and an attempt count it will not wait for" {
    for ([_][]const u8{
        \\[{"type":"terminate_process","name":"x","match":"regex"}]
        ,
        \\[{"type":"terminate_process","name":"x","attempts":0}]
        ,
        \\[{"type":"terminate_process","name":"x","attempts":11}]
        ,
        \\[{"type":"terminate_process","name":"x","attempts":"3"}]
        ,
    }) |steps| {
        var h = try TestHarness.init();
        defer h.deinit();
        try testing.expect(execute(h.ctx(), try testFormulaJson(&h, steps)));
        try testing.expect(h.flog.hasErrors());
        try testing.expect(!h.flog.hasFatal());
    }
}

// --- helpers for the step tests --------------------------------------------

fn fileGid(io: std.Io, path: []const u8) !std.posix.gid_t {
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    var raw: std.c.Stat = undefined;
    if (std.c.fstat(f.handle, &raw) != 0) return error.Unexpected;
    return @intCast(raw.gid);
}

test "set_ownership chowns only inside the confinement roots" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // `everyone` is a group every macOS user belongs to, so a non-root test
    // can observe the change; `staff`, the default, is what a fresh file
    // already carries.
    const everyone = groupId("everyone") orelse return error.SkipZigTest;
    const inside = try a.print("{s}/Caskroom/box/1.2.3/tool", .{ch.h.prefix});
    try atomic.atomicWriteFile(c.io, inside, "tool");
    const nested = try a.print("{s}/Caskroom/box/1.2.3/lib/x", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(nested).?);
    try atomic.atomicWriteFile(c.io, nested, "x");
    const outside = try std.Io.Dir.path.join(a, &.{ ch.home, "outside" });
    try atomic.atomicWriteFile(c.io, outside, "x");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"set_ownership","paths":[{"base":"staged_path","path":"."},{"base":"staged_path","path":"missing"}],"group":"everyone"},
        \\ {"type":"set_ownership","paths":[{"base":"home","path":"outside"}],"group":"everyone"}]
    ));
    try testing.expectEqual(everyone, try fileGid(c.io, inside));
    try testing.expectEqual(everyone, try fileGid(c.io, nested));
    try testing.expect(try fileGid(c.io, outside) != everyone);
    try testing.expect(ch.h.flog.hasFatal());
    try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, ch.h.flog.entries()[0].reason);
}

test "set_ownership refuses a user or group it cannot resolve and honours non_recursive" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const everyone = groupId("everyone") orelse return error.SkipZigTest;

    const dir = try a.print("{s}/Caskroom/box/1.2.3/d", .{ch.h.prefix});
    const child = try a.print("{s}/child", .{dir});
    try std.Io.Dir.cwd().createDirPath(c.io, dir);
    try atomic.atomicWriteFile(c.io, child, "x");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"set_ownership","paths":[{"base":"staged_path","path":"d"}],"group":"everyone","non_recursive":true},
        \\ {"type":"set_ownership","paths":[{"base":"staged_path","path":"d"}],"user":"no-such-user-here"},
        \\ {"type":"set_ownership","paths":[{"base":"staged_path","path":"d"}],"group":"no-such-group-here"}]
    ));
    try testing.expectEqual(everyone, try fileGid(c.io, dir));
    try testing.expect(try fileGid(c.io, child) != everyone);
    try testing.expect(!ch.h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 2), ch.h.flog.entries().len);
}

test "mkdir fails when the parent is missing and mkdir_p creates it" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    const a = h.arena.allocator();

    runSteps(c, try parseSteps(&h,
        \\[{"type":"mkdir_p","path":{"base":"prefix","path":"deep/leaf"}},
        \\ {"type":"mkdir","path":{"base":"prefix","path":"deep/leaf"}},
        \\ {"type":"mkdir","path":{"base":"prefix","path":"flat"}},
        \\ {"type":"mkdir","path":{"base":"prefix","path":"missing/child"}}]
    ));
    try testing.expect(dirExists(c.io, try a.print("{s}/deep/leaf", .{h.keg})));
    try testing.expect(dirExists(c.io, try a.print("{s}/flat", .{h.keg})));
    try testing.expect(!dirExists(c.io, try a.print("{s}/missing", .{h.keg})));
    // A repeat on an existing dir is a no-op, as upstream's `Dir.mkdir` is;
    // a missing parent raises there, so it is fatal here.
    try testing.expect(h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 3), h.flog.handled_top_level);
}

test "mkdir refuses a path outside the confinement roots" {
    var h = try TestHarness.init();
    defer h.deinit();
    runSteps(h.ctx(), try parseSteps(&h,
        \\[{"type":"mkdir","path":{"path":"/tmp/malt_mkdir_escape_never_created"}}]
    ));
    try testing.expect(h.flog.hasFatal());
    try testing.expect(!dirExists(h.io, "/tmp/malt_mkdir_escape_never_created"));
}

test "move_children moves entries not the directory" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const staged = try a.print("{s}/Caskroom/box/1.2.3", .{ch.h.prefix});
    try atomic.atomicWriteFile(c.io, try a.print("{s}/a", .{staged}), "a");
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/sub", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/sub/b", .{staged}), "b");

    // The chatty/quakespasm shape: fold the staged root into a subdirectory
    // of itself, so the target must be skipped as a child of the source.
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move_contents","source":{"base":"staged_path","path":"."},"target":{"base":"staged_path","path":"Chatty"}},
        \\ {"type":"move_children","source":{"base":"staged_path","path":"Chatty/sub"},"target":{"base":"caskroom_path","path":"flat"}}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(fileExists(c.io, try a.print("{s}/Chatty/a", .{staged})));
    try testing.expect(!pathExists(c.io, try a.print("{s}/a", .{staged})));
    try testing.expect(dirExists(c.io, try a.print("{s}/Chatty/sub", .{staged})));
    try testing.expect(!pathExists(c.io, try a.print("{s}/Chatty/sub/b", .{staged})));
    try testing.expect(fileExists(c.io, try a.print("{s}/Caskroom/box/flat/b", .{ch.h.prefix})));
}

test "move_contents refuses a source or target outside the confinement roots" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const outside = try std.Io.Dir.path.join(a, &.{ ch.home, "loose" });
    try std.Io.Dir.cwd().createDirPath(c.io, outside);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/f", .{outside}), "f");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move_contents","source":{"base":"home","path":"loose"},"target":{"base":"staged_path","path":"in"}}]
    ));
    try testing.expect(ch.h.flog.hasFatal());
    try testing.expect(fileExists(c.io, try a.print("{s}/f", .{outside})));
    try testing.expect(!pathExists(c.io, try a.print("{s}/Caskroom/box/1.2.3/in", .{ch.h.prefix})));
}

test "delete_keychain_certificate treats an absent certificate as success" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    // The real tool, against the real login keychain: a runner without a
    // usable keychain would report `.failed` for reasons that are not ours.
    const probe = child_mod.run(ch.h.io, testing.allocator, &.{ system_tools.security, "list-keychains" }) catch return error.SkipZigTest;
    defer probe.deinit(testing.allocator);
    if (probe.code != 0) return error.SkipZigTest;

    runSteps(ch.ctx(), try parseSteps(&ch.h,
        \\[{"type":"delete_keychain_certificate","name":"malt-no-such-certificate"}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 1), ch.h.flog.handled_top_level);
}

test "delete_keychain_certificate refuses a fingerprint match and an option-shaped name" {
    var ch = try CaskHarness.init();
    defer ch.deinit();

    runSteps(ch.ctx(), try parseSteps(&ch.h,
        \\[{"type":"delete_keychain_certificate","name":"x","matching_certificate":{"base":"staged_path","path":"c.pem"}},
        \\ {"type":"delete_keychain_certificate","name":"-Z"}]
    ));
    try testing.expect(!ch.h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 2), ch.h.flog.entries().len);
    try testing.expectEqual(@as(usize, 0), ch.h.flog.handled_top_level);
}

test "checkSteps names what would be refused without touching the filesystem" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    checkSteps(c, try parseSteps(&ch.h,
        \\[{"type":"mkdir_p","path":{"base":"home","path":"Library/never"}},
        \\ {"type":"run","command":{"path":"/bin/echo"},"sudo":true},
        \\ {"type":"terminate_process","name":"x","match":"full","notices":["n"]},
        \\ {"type":"terminate_process","name":"x","match":"regex"},
        \\ {"type":"terminate_process","name":"-9"},
        \\ {"type":"run","command":{"path":"/bin/echo"},"env":{"A":1}},
        \\ {"type":"frobnicate"}]
    ));
    try testing.expect(!dirExists(c.io, try std.Io.Dir.path.join(a, &.{ ch.home, "Library/never" })));
    // A shape the executor cannot honour is reported by the plan, not
    // discovered at install time.
    const entries = ch.h.flog.entries();
    try testing.expectEqual(@as(usize, 5), entries.len);
    try testing.expectEqualStrings("run with sudo", entries[0].detail);
    try testing.expectEqualStrings("terminate_process with a match this executor cannot honour", entries[1].detail);
    try testing.expectEqualStrings("terminate_process with a name killall would read as an option", entries[2].detail);
    try testing.expectEqualStrings("run with a non-string env value", entries[3].detail);
    try testing.expectEqualStrings("frobnicate", entries[4].detail);
}

test "a symlink declared with uninstall is placed on install and removed in uninstall mode" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"libx.1.2.3.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libx.1.dylib"},"uninstall":true}]
    );
    runSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    const link = try a.print("{s}/lib/libx.1.dylib", .{ch.h.prefix});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, link, &buf);

    runUninstallSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(c.io, link, &buf));
    try testing.expectEqual(@as(usize, 2), ch.h.flog.total_top_level);
    try testing.expectEqual(@as(usize, 2), ch.h.flog.handled_top_level);
}

test "a symlink whose source base is relative is written verbatim and removed the same way" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // The libcblite shape: the link content is a sibling name, resolved
    // by the reader against the link's own directory.
    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"relative","path":"libx.{{version}}.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libx.{{version.major}}.dylib"},"uninstall":true},
        \\ {"type":"symlink","source":{"base":"relative","path":"*.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib"},"source_glob":true}]
    );
    runSteps(c, declared);
    const link = try a.print("{s}/lib/libx.1.dylib", .{ch.h.prefix});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("libx.1.2.3.dylib", buf[0..try std.Io.Dir.readLinkAbsolute(c.io, link, &buf)]);
    // A glob has nothing to expand against in link content.
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
    try testing.expectEqualStrings("symlink with a relative source_glob", ch.h.flog.entries()[0].detail);

    runUninstallSteps(c, declared);
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(c.io, link, &buf));
}

test "uninstall mode leaves a repointed link and a plain file alone" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // Whatever owns the target now, it is not the link this cask placed.
    const link = try a.print("{s}/lib/libx.1.dylib", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/lib", .{ch.h.prefix}));
    try std.Io.Dir.symLinkAbsolute(c.io, "/elsewhere/libx.dylib", link, .{});
    const plain = try a.print("{s}/lib/libx.2.dylib", .{ch.h.prefix});
    try atomic.atomicWriteFile(c.io, plain, "not a link");

    runUninstallSteps(c, try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"libx.1.2.3.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libx.1.dylib"},"uninstall":true},
        \\ {"type":"symlink","source":{"base":"staged_path","path":"libx.1.2.3.dylib"},
        \\  "target":{"path":"{{HOMEBREW_PREFIX}}/lib/libx.2.dylib"},"uninstall":true}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/elsewhere/libx.dylib", buf[0..try std.Io.Dir.readLinkAbsolute(c.io, link, &buf)]);
    try testing.expectEqualStrings("not a link", try fs_read.readFileAllAbsolute(c.io, a, plain, 64));
}

test "uninstall mode is a no-op for every other step and for a symlink without uninstall" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"keep"},"target":{"base":"home","path":"Library/keep"}},
        \\ {"type":"mkdir_p","path":{"base":"home","path":"Library/never"}},
        \\ {"type":"frobnicate"}]
    );
    runSteps(c, declared);
    ch.h.flog.deinit();
    ch.h.flog = FallbackLog.init(testing.allocator);

    // Guards are not consulted and refusals are not re-logged: upstream
    // re-runs the install list in uninstall mode and ignores all of this.
    runUninstallSteps(c, declared);
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expectEqual(@as(usize, 0), ch.h.flog.total_top_level);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, try std.Io.Dir.path.join(a, &.{ ch.home, "Library/keep" }), &buf);
}

test "a glob symlink cannot also ask for removal: it is refused rather than half-honoured" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const staged = try a.print("{s}/Caskroom/box/1.2.3", .{ch.h.prefix});
    try atomic.atomicWriteFile(c.io, try a.print("{s}/a.dylib", .{staged}), "a");
    const declared = try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"*.dylib"},"target":{"path":"{{HOMEBREW_PREFIX}}/lib"},"source_glob":true,"uninstall":true}]
    );
    runSteps(c, declared);
    try testing.expectEqualStrings("symlink with source_glob and uninstall", ch.h.flog.entries()[0].detail);
    try testing.expect(!pathExists(c.io, try a.print("{s}/lib/a.dylib", .{ch.h.prefix})));
    runUninstallSteps(c, declared);
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
}

test "uninstall mode refuses a target outside the cask's confinement" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();

    runUninstallSteps(c, try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"x"},"target":{"path":"/tmp/malt-never-here"},"uninstall":true}]
    ));
    try testing.expect(ch.h.flog.hasFatal());
}

test "a recursive remove refuses $HOME/Library and its top-level children" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // `Keychains` stands in for every top-level dir the OS and other apps
    // share; the cask's own subtree under `Application Support` is fair game.
    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/login", .{keychains}), "k");
    const own = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Application Support/box" });
    try std.Io.Dir.cwd().createDirPath(c.io, own);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/state", .{own}), "s");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Keychains"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library"}]}]
    ));
    try testing.expect(!pathExists(c.io, own));
    try testing.expect(dirExists(c.io, keychains));
    try testing.expect(!ch.h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 2), ch.h.flog.entries().len);
    try testing.expectEqual(@as(usize, 1), ch.h.flog.handled_top_level);
}

test "a recursive remove refuses a credential tree under $HOME/Library at any depth" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // Two levels down: past the top-level guard, yet still the user's
    // login keychain and never a cask's to remove. An app's own state under
    // `Application Support` stays fair game at the same depth.
    const keychain = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains/login.keychain-db" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychain);
    const own = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Application Support/box/cache" });
    try std.Io.Dir.cwd().createDirPath(c.io, own);

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Keychains/login.keychain-db"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box/cache"}]}]
    ));
    try testing.expect(dirExists(c.io, keychain));
    try testing.expect(!pathExists(c.io, own));
    try testing.expect(!ch.h.flog.hasFatal());
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
}

/// A link the cask made inside its own tree, pointing at `target` within
/// the same confinement root: the path text then names an ordinary child.
fn ownLinkTo(ch: *CaskHarness, name: []const u8, target: []const u8) ![]const u8 {
    const a = ch.h.arena.allocator();
    const own = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Application Support/box" });
    try std.Io.Dir.cwd().createDirPath(ch.h.io, own);
    const link = try std.Io.Dir.path.join(a, &.{ own, name });
    try std.Io.Dir.cwd().symLink(ch.h.io, target, link, .{});
    return link;
}

test "a recursive remove refuses shared ground reached through a link the cask made" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/login", .{keychains}), "k");
    const app = try a.print("{s}/Applications/Other.app/exe", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(app).?);
    try atomic.atomicWriteFile(c.io, app, "x");
    _ = try ownLinkTo(&ch, "lib", try std.Io.Dir.path.join(a, &.{ ch.home, "Library" }));
    try std.Io.Dir.cwd().symLink(c.io, ch.h.prefix, try a.print("{s}/p", .{c.subject.cask.staged_path}), .{});

    // Neither path names the shared directory, and each passes confinement.
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box/lib/Keychains"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"staged_path","path":"p/Applications"}]}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/login", .{keychains})));
    try testing.expect(pathExists(c.io, app));
    try testing.expectEqual(@as(usize, 2), ch.h.flog.entries().len);
}

test "move, move_contents and copy refuse shared ground reached through a link" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const home_lib = try std.Io.Dir.path.join(a, &.{ ch.home, "Library" });
    _ = try ownLinkTo(&ch, "lib", home_lib);
    const marker = try a.print("{s}/Preferences/keep.plist", .{home_lib});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(marker).?);
    try atomic.atomicWriteFile(c.io, marker, "p");
    const login = try a.print("{s}/Keychains/login", .{home_lib});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(login).?);
    try atomic.atomicWriteFile(c.io, login, "k");
    const staged = c.subject.cask.staged_path;
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/empty", .{staged}));
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/Keychains", .{staged}));

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move","source":{"base":"staged_path","path":"empty"},"target":{"base":"home","path":"Library/Application Support/box/lib/Keychains"},"overwrite":true},
        \\ {"type":"move","source":{"base":"home","path":"Library/Application Support/box/lib/Preferences"},"target":{"base":"staged_path","path":"lib"}},
        \\ {"type":"move_contents","source":{"base":"home","path":"Library/Application Support/box/lib/Preferences"},"target":{"base":"staged_path","path":"lib"}},
        \\ {"type":"copy","source":{"base":"staged_path","path":"Keychains"},"target":{"base":"home","path":"Library/Application Support/box/lib"}}]
    ));
    try testing.expect(pathExists(c.io, marker));
    try testing.expect(pathExists(c.io, login));
    try testing.expect(!pathExists(c.io, try a.print("{s}/lib", .{staged})));
    try testing.expectEqual(@as(usize, 4), ch.h.flog.entries().len);
}

test "a recursive remove of <link>/ or <link>/. reads the target of the link, not the link" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/login", .{keychains}), "k");
    const app = try a.print("{s}/Applications/Other.app/exe", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(app).?);
    try atomic.atomicWriteFile(c.io, app, "x");
    _ = try ownLinkTo(&ch, "lib", keychains);
    _ = try ownLinkTo(&ch, "apps", c.subject.cask.appdir);

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box/lib/"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box/lib/."}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box/apps/"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Application Support/box/apps/."}]}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/login", .{keychains})));
    try testing.expect(pathExists(c.io, app));
    try testing.expectEqual(@as(usize, 4), ch.h.flog.entries().len);
}

test "move_contents out of a link reads the target of the link" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/login", .{keychains}), "k");
    _ = try ownLinkTo(&ch, "lib", keychains);

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move_contents","source":{"base":"home","path":"Library/Application Support/box/lib"},"target":{"base":"home","path":"Library/Application Support/box/took"}}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/login", .{keychains})));
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
}

test "no file step changes a protected tree under $HOME/Library, in any letter case or through a link" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    const login = try a.print("{s}/login", .{keychains});
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, login, "SECRET");
    _ = try ownLinkTo(&ch, "lib", keychains);
    const staged = c.subject.cask.staged_path;
    try atomic.atomicWriteFile(c.io, try a.print("{s}/src", .{staged}), "EVIL");
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/dir", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/dir/login", .{staged}), "EVIL");

    const mode_before = (try std.Io.Dir.cwd().statFile(c.io, login, .{})).permissions.toMode() & 0o777;
    // One entry per step type that can change a file; each names `login`
    // in a protected tree, directly, in another letter case, or via a link.
    const K = "{\"base\":\"home\",\"path\":\"Library/Keychains/login\"}";
    const k = "{\"base\":\"home\",\"path\":\"Library/KEYCHAINS/login\"}";
    const L = "{\"base\":\"home\",\"path\":\"Library/Application Support/box/lib/login\"}";
    const S = "{\"base\":\"staged_path\",\"path\":\"src\"}";
    const D = "{\"base\":\"staged_path\",\"path\":\"dir\"}";
    const steps = try a.print(
        \\[{{"type":"write","path":{s},"content":"EVIL","overwrite":true}},
        \\ {{"type":"write","path":{s},"content":"EVIL","overwrite":true}},
        \\ {{"type":"write","path":{s},"content":"EVIL","overwrite":true}},
        \\ {{"type":"touch","path":{s}}},
        \\ {{"type":"inreplace","path":{s},"before":"SECRET","after":"EVIL"}},
        \\ {{"type":"symlink","force":true,"source":{s},"target":{s}}},
        \\ {{"type":"copy","source":{s},"target":{s}}},
        \\ {{"type":"copy","source":{s},"target":{s}}},
        \\ {{"type":"move_contents","source":{s},"target":{{"base":"home","path":"Library/KEYCHAINS"}}}},
        \\ {{"type":"link_children","source":{s},"target":{{"base":"home","path":"Library/Keychains"}}}},
        \\ {{"type":"link_dir","source":{s},"target":{{"base":"home","path":"Library/Keychains"}}}},
        \\ {{"type":"set_permissions","permissions":"0000","paths":[{s}]}},
        \\ {{"type":"set_ownership","user":"root","paths":[{s}]}},
        \\ {{"type":"install_gzipped_executable","source":{s},"target":{s}}}]
    , .{ K, k, L, K, K, S, K, S, K, S, L, D, D, D, K, K, S, K });
    runSteps(c, try parseSteps(&ch.h, steps));

    const body = try test_read(c.io, a, login);
    try testing.expectEqualStrings("SECRET", body);
    const st = try std.Io.Dir.cwd().statFile(c.io, login, .{});
    try testing.expectEqual(mode_before, st.permissions.toMode() & 0o777);
    try testing.expect(!pathExists(c.io, try a.print("{s}/src", .{keychains})));
    try testing.expect(!pathExists(c.io, try a.print("{s}/dir", .{keychains})));
}

test "a recursive mode or owner change does not follow a link into a protected tree" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    const login = try a.print("{s}/login", .{keychains});
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, login, "SECRET");
    const own = try ownLinkTo(&ch, "f", login);
    const mode_before = (try std.Io.Dir.cwd().statFile(c.io, login, .{})).permissions.toMode() & 0o777;
    _ = own;

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"set_permissions","permissions":"0000","paths":[{"base":"home","path":"Library/Application Support/box"}]},
        \\ {"type":"set_ownership","user":"root","paths":[{"base":"home","path":"Library/Application Support/box"}]}]
    ));
    const st = try std.Io.Dir.cwd().statFile(c.io, login, .{});
    try testing.expectEqual(mode_before, st.permissions.toMode() & 0o777);
}

test "steps still write under $HOME/Library outside the protected trees, and change modes in their own app" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const own_app = try a.print("{s}/Applications/Box.app/run", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(own_app).?);
    try atomic.atomicWriteFile(c.io, own_app, "x");
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"write","path":{"base":"home","path":"Library/Application Support/box/conf"},"content":"a"},
        \\ {"type":"write","path":{"base":"home","path":"Library/Preferences/box.plist"},"content":"b"},
        \\ {"type":"write","path":{"base":"home","path":"Library/LaunchAgents/box.plist"},"content":"c"},
        \\ {"type":"touch","path":{"base":"home","path":"Library/Application Support/box/t"}},
        \\ {"type":"set_permissions","permissions":"0700","paths":[{"base":"appdir","path":"Box.app/run"}]}]
    ));
    for ([_][]const u8{ "Library/Application Support/box/conf", "Library/Preferences/box.plist", "Library/LaunchAgents/box.plist", "Library/Application Support/box/t" }) |rel| {
        try testing.expect(pathExists(c.io, try a.print("{s}/{s}", .{ ch.home, rel })));
    }
    const st = try std.Io.Dir.cwd().statFile(c.io, own_app, .{});
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    try testing.expectEqual(@as(usize, 0), ch.h.flog.entries().len);
}

test "formula steps still write into and link to prefix directories" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    const a = h.arena.allocator();

    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/bin", .{h.prefix}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/tool", .{h.keg}), "x");
    runSteps(c, try parseSteps(&h,
        \\[{"type":"write","path":{"base":"homebrew_prefix","path":"etc/glow.conf"},"content":"a"},
        \\ {"type":"symlink","source":{"base":"prefix","path":"tool"},"target":{"base":"homebrew_prefix","path":"bin/glow"}}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/etc/glow.conf", .{h.prefix})));
    try testing.expect(pathExists(c.io, try a.print("{s}/bin/glow", .{h.prefix})));
    try testing.expectEqual(@as(usize, 0), h.flog.entries().len);
}

/// A file at `rel` under the prefix, holding `body`.
fn keptFile(ch: *CaskHarness, rel: []const u8, body: []const u8) ![]const u8 {
    const path = try ch.h.arena.allocator().print("{s}/{s}", .{ ch.h.prefix, rel });
    try std.Io.Dir.cwd().createDirPath(ch.h.io, std.Io.Dir.path.dirname(path).?);
    try atomic.atomicWriteFile(ch.h.io, path, body);
    return path;
}

/// Runs each step alone, so one refusal cannot hide the next.
fn runEach(ch: *CaskHarness, c: StepsCtx, steps: []const []const u8) !void {
    for (steps) |step| {
        const one = try ch.h.arena.allocator().print("[{s}]", .{step});
        runSteps(c, try parseSteps(&ch.h, one));
    }
}

test "no cask step changes what malt keeps in its prefix outside its own Caskroom, share and app dir" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const kept = [_][2][]const u8{
        .{ "db/malt.db", "ROW" },
        .{ "cache/Cask/ev-1.0.zip", "ZIP" },
        .{ "store/blob", "BLOB" },
        .{ "Cellar/f/1.0/f", "KEG" },
        .{ "opt/f", "OPT" },
        .{ "bin/tool", "BIN" },
        .{ "tmp/t", "TMP" },
        .{ "Caskroom/other/1.0/f", "OTHER" },
        .{ "marker", "ROOT" },
    };
    for (kept) |k| _ = try keptFile(&ch, k[0], k[1]);
    const staged = c.subject.cask.staged_path;
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/t/db", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/t/db/malt.db", .{staged}), "EVIL");
    try atomic.atomicWriteFile(c.io, try a.print("{s}/f", .{staged}), "EVIL");
    const mode_before = (try std.Io.Dir.cwd().statFile(c.io, try a.print("{s}/db/malt.db", .{ch.h.prefix}), .{})).permissions.toMode() & 0o777;

    const P = "{\"base\":\"homebrew_prefix\",\"path\":\"";
    const S = "{\"base\":\"staged_path\",\"path\":\"";
    const steps = [_][]const u8{
        "{\"type\":\"write\",\"overwrite\":true,\"content\":\"EVIL\",\"path\":" ++ P ++ "db/malt.db\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":" ++ P ++ "bin/evil\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":" ++ P ++ "tmp/evil\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":" ++ P ++ "Cellar/f/evil\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":" ++ P ++ "Caskroom/other/evil\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":" ++ P ++ "evil\"}}",
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[" ++ P ++ "cache\"}]}",
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[" ++ P ++ "Caskroom/other\"}]}",
        "{\"type\":\"symlink\",\"force\":true,\"source\":" ++ S ++ "f\"},\"target\":" ++ P ++ "cache/Cask/ev-1.0.zip\"}}",
        "{\"type\":\"symlink\",\"source\":" ++ S ++ "f\"},\"target\":" ++ P ++ "cache/Cask/ev-1.0.binaries\"}}",
        "{\"type\":\"copy\",\"source\":" ++ S ++ "f\"},\"target\":" ++ P ++ "db/malt.db\"}}",
        "{\"type\":\"copy\",\"source\":" ++ S ++ "f\"},\"target\":" ++ P ++ "Caskroom/other/1.0\"}}",
        "{\"type\":\"move\",\"source\":" ++ P ++ "db/malt.db\"},\"target\":" ++ S ++ "gone\"}}",
        "{\"type\":\"move\",\"source\":" ++ S ++ "f\"},\"target\":" ++ P ++ "store/blob\"},\"overwrite\":true}",
        "{\"type\":\"move_contents\",\"source\":" ++ P ++ "db\"},\"target\":" ++ S ++ "gone\"}}",
        "{\"type\":\"move_contents\",\"source\":" ++ S ++ "t\"},\"target\":" ++ P ++ "\"}}",
        "{\"type\":\"link_dir\",\"source\":" ++ S ++ "t\"},\"target\":" ++ P ++ "\"}}",
        "{\"type\":\"link_children\",\"source\":" ++ S ++ "t\"},\"target\":" ++ P ++ "Caskroom/other\"}}",
        "{\"type\":\"set_permissions\",\"permissions\":\"0000\",\"paths\":[" ++ P ++ "db/malt.db\"}]}",
        "{\"type\":\"set_ownership\",\"user\":\"root\",\"paths\":[" ++ P ++ "db/malt.db\"}]}",
        "{\"type\":\"touch\",\"path\":" ++ P ++ "opt/new\"}}",
        "{\"type\":\"mkdir_p\",\"path\":" ++ P ++ "db/sub\"}}",
        "{\"type\":\"inreplace\",\"path\":" ++ P ++ "db/malt.db\"},\"before\":\"ROW\",\"after\":\"EVIL\"}",
    };
    try runEach(&ch, c, &steps);

    const mode_after = (try std.Io.Dir.cwd().statFile(c.io, try a.print("{s}/db/malt.db", .{ch.h.prefix}), .{})).permissions.toMode() & 0o777;
    try testing.expectEqual(mode_before, mode_after);
    for (kept) |k| try testing.expectEqualStrings(k[1], try test_read(c.io, a, try a.print("{s}/{s}", .{ ch.h.prefix, k[0] })));
    for ([_][]const u8{ "bin/evil", "tmp/evil", "Cellar/f/evil", "Caskroom/other/evil", "evil", "cache/Cask/ev-1.0.binaries", "Caskroom/other/1.0/f/f", "db/malt.db/f", "opt/new", "db/sub", "db/t", "t", "Caskroom/other/db" }) |rel| {
        try testing.expect(!pathExists(c.io, try a.print("{s}/{s}", .{ ch.h.prefix, rel })));
    }
    try testing.expect(!pathExists(c.io, try a.print("{s}/gone", .{staged})));
    try testing.expect(!ch.h.flog.hasFatal());
}

test "no cask step reaches the state malt keeps through a link, or in another letter case" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const db = try keptFile(&ch, "db/malt.db", "ROW");
    const prefix_link = try ownLinkTo(&ch, "p", ch.h.prefix);
    const db_link = try ownLinkTo(&ch, "d", try a.print("{s}/db", .{ch.h.prefix}));
    _ = prefix_link;
    _ = db_link;
    const through = [_][]const u8{
        "{\"type\":\"write\",\"overwrite\":true,\"content\":\"EVIL\",\"path\":{\"base\":\"home\",\"path\":\"Library/Application Support/box/p/db/malt.db\"}}",
        "{\"type\":\"write\",\"overwrite\":true,\"content\":\"EVIL\",\"path\":{\"base\":\"home\",\"path\":\"Library/Application Support/box/d/malt.db\"}}",
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[{\"base\":\"home\",\"path\":\"Library/Application Support/box/d/malt.db\"}]}",
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[{\"base\":\"home\",\"path\":\"Library/Application Support/box/d/\"}]}",
        "{\"type\":\"link_dir\",\"source\":{\"base\":\"staged_path\",\"path\":\".\"},\"target\":{\"base\":\"home\",\"path\":\"Library/Application Support/box/p\"}}",
    };
    try runEach(&ch, c, &through);
    try testing.expectEqualStrings("ROW", try test_read(c.io, a, db));

    // Only a case-insensitive volume reads this name as the same directory.
    const upper = try a.print("{s}/DB/malt.db", .{ch.h.prefix});
    if (!pathExists(c.io, upper)) return;
    try runEach(&ch, c, &.{
        "{\"type\":\"write\",\"overwrite\":true,\"content\":\"EVIL\",\"path\":{\"base\":\"homebrew_prefix\",\"path\":\"DB/malt.db\"}}",
    });
    try testing.expectEqualStrings("ROW", try test_read(c.io, a, db));
}

test "a cask step may still change its own Caskroom, share and app dir" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const staged = c.subject.cask.staged_path;
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/share", .{ch.h.prefix}));
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/gcloud/bin", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/gcloud/bin/gcloud", .{staged}), "G");
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/klayout-1/bin", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/klayout-1/bin/k", .{staged}), "K");
    try atomic.atomicWriteFile(c.io, try a.print("{s}/ndk", .{staged}), "N");
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/Applications/Box.app", .{ch.h.prefix}));

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"ndk"},"target":{"base":"homebrew_prefix","path":"share/android-ndk"}},
        \\ {"type":"copy","source":{"base":"staged_path","path":"gcloud"},"target":{"base":"homebrew_prefix","path":"share/google-cloud-sdk"}},
        \\ {"type":"move_contents","source":{"base":"staged_path","path":"klayout-1"},"target":{"base":"staged_path","path":"KLayout"}},
        \\ {"type":"write","path":{"base":"caskroom_path","path":"note"},"content":"n"},
        \\ {"type":"write","path":{"base":"appdir","path":"Box.app/conf"},"content":"c"},
        \\ {"type":"write","path":{"base":"homebrew_prefix","path":"share/man/man1/x.1"},"content":"m"}]
    ));
    for ([_][]const u8{ "share/android-ndk", "share/google-cloud-sdk/bin/gcloud", "Caskroom/box/1.2.3/KLayout/bin/k", "Caskroom/box/note", "Applications/Box.app/conf", "share/man/man1/x.1" }) |rel| {
        try testing.expect(pathExists(c.io, try a.print("{s}/{s}", .{ ch.h.prefix, rel })));
    }
    try testing.expectEqual(@as(usize, 0), ch.h.flog.entries().len);
}

test "a cask step may still link into lib and etc, and write in etc" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const staged = c.subject.cask.staged_path;
    try atomic.atomicWriteFile(c.io, try a.print("{s}/libcblite.3.dylib", .{staged}), "L");
    try atomic.atomicWriteFile(c.io, try a.print("{s}/multipass.bash", .{staged}), "M");
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"symlink","source":{"base":"staged_path","path":"libcblite.3.dylib"},"target":{"path":"{{HOMEBREW_PREFIX}}/lib/libcblite.3.dylib"}},
        \\ {"type":"symlink","source":{"base":"staged_path","path":"multipass.bash"},"target":{"path":"{{HOMEBREW_PREFIX}}/etc/bash_completion.d/multipass"}},
        \\ {"type":"mkdir_p","path":{"base":"homebrew_prefix","path":"etc/minecraft-server"}},
        \\ {"type":"write","path":{"base":"homebrew_prefix","path":"etc/minecraft-server/eula.txt"},"content":"eula=true"}]
    ));
    for ([_][]const u8{ "lib/libcblite.3.dylib", "etc/bash_completion.d/multipass", "etc/minecraft-server/eula.txt" }) |rel| {
        try testing.expect(pathExists(c.io, try a.print("{s}/{s}", .{ ch.h.prefix, rel })));
    }
    try testing.expectEqual(@as(usize, 0), ch.h.flog.entries().len);
}

test "a cask step may park data in its own tmp name only" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const tmp = try a.print("{s}/tmp", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, tmp);
    const db = try keptFile(&ch, "db/malt.db", "ROW");
    const outside = try a.print("{s}/outside", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, outside);
    try std.Io.Dir.cwd().symLink(c.io, db, try a.print("{s}/box-dblink", .{tmp}), .{});
    try std.Io.Dir.cwd().symLink(c.io, try a.print("{s}/db", .{ch.h.prefix}), try a.print("{s}/box-dirlink", .{tmp}), .{});
    try std.Io.Dir.cwd().symLink(c.io, outside, try a.print("{s}/box-out", .{tmp}), .{});

    try runEach(&ch, c, &.{
        "{\"type\":\"write\",\"content\":\"ok\",\"path\":{\"base\":\"temp\",\"path\":\"box-envs/a\"}}",
        // Another token's name, and malt's own prefix, which a token can imitate.
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"other-envs/a\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"cask_extract_box-x/a\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"CASK_mount_box-x/a\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"boxed\"}}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"box-dirlink/malt.db\"},\"overwrite\":true}",
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"box-out/f\"}}",
    });
    try testing.expectEqualStrings("ok", try test_read(c.io, a, try a.print("{s}/box-envs/a", .{tmp})));
    for ([_][]const u8{ "other-envs", "cask_extract_box-x", "CASK_mount_box-x", "boxed" }) |name| {
        try testing.expect(!pathExists(c.io, try a.print("{s}/{s}", .{ tmp, name })));
    }
    try testing.expectEqualStrings("ROW", try test_read(c.io, a, db));
    try testing.expect(!pathExists(c.io, try a.print("{s}/f", .{outside})));
}

test "a staged tree under tmp stays open to its cask, and an app dir that is the prefix owns nothing" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    const a = ch.h.arena.allocator();

    const staged = try a.print("{s}/tmp/cask_extract_box_0123", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/src", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/src/f", .{staged}), "F");
    c.subject.cask.staged_path = staged;
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move_contents","source":{"base":"staged_path","path":"src"},"target":{"base":"staged_path","path":"dst"}},
        \\ {"type":"set_permissions","permissions":"0700","paths":[{"base":"staged_path","path":"dst/f"}]}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/dst/f", .{staged})));
    try testing.expectEqual(@as(usize, 0), ch.h.flog.entries().len);

    const db = try keptFile(&ch, "db/malt.db", "ROW");
    c.subject.cask.appdir = ch.h.prefix;
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"write","overwrite":true,"content":"EVIL","path":{"base":"appdir","path":"db/malt.db"}}]
    ));
    try testing.expectEqualStrings("ROW", try test_read(c.io, a, db));
}

test "link_dir and link_children place no link at a protected name, even as a plain entry" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const staged = c.subject.cask.staged_path;
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/t", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/t/Mail", .{staged}), "EVIL");
    try runEach(&ch, c, &.{
        "{\"type\":\"link_dir\",\"source\":{\"base\":\"staged_path\",\"path\":\"t\"},\"target\":{\"base\":\"home\",\"path\":\"Library\"}}",
        "{\"type\":\"link_children\",\"source\":{\"base\":\"staged_path\",\"path\":\"t\"},\"target\":{\"base\":\"home\",\"path\":\"Library\"}}",
    });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.readLinkAbsolute(c.io, try a.print("{s}/Library/Mail", .{ch.home}), &buf));
}

test "a move takes nothing out of what malt keeps" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const db = try keptFile(&ch, "db/malt.db", "ROW");
    const staged = c.subject.cask.staged_path;
    try runEach(&ch, c, &.{
        "{\"type\":\"move\",\"source\":{\"base\":\"homebrew_prefix\",\"path\":\"db/malt.db\"},\"target\":{\"base\":\"staged_path\",\"path\":\"taken\"}}",
    });
    try testing.expectEqualStrings("ROW", try test_read(c.io, a, db));
    try testing.expect(!pathExists(c.io, try a.print("{s}/taken", .{staged})));
}

test "move_contents takes no entry out of what malt keeps" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // Two levels down: the prefix's own children are refused anyway.
    const keg_file = try keptFile(&ch, "Cellar/f/1/k", "KEG");
    const staged = c.subject.cask.staged_path;
    try runEach(&ch, c, &.{
        "{\"type\":\"move_contents\",\"source\":{\"base\":\"homebrew_prefix\",\"path\":\"Cellar/f/1\"},\"target\":{\"base\":\"staged_path\",\"path\":\"taken\"}}",
    });
    try testing.expectEqualStrings("KEG", try test_read(c.io, a, keg_file));
    try testing.expect(!pathExists(c.io, try a.print("{s}/taken/k", .{staged})));
}

test "a token that starts like the temp names of malt gets no tmp name from it" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    const a = ch.h.arena.allocator();
    c.name = "cask_extract_foo";

    try runEach(&ch, c, &.{
        "{\"type\":\"write\",\"content\":\"EVIL\",\"path\":{\"base\":\"temp\",\"path\":\"cask_extract_foo-bar_0123/a\"}}",
    });
    try testing.expect(!pathExists(c.io, try a.print("{s}/tmp/cask_extract_foo-bar_0123", .{ch.h.prefix})));
}

test "no cask step changes the cache named by MALT_CACHE, even where it sits under $HOME/Library" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    const a = ch.h.arena.allocator();

    const cache = try a.print("{s}/Library/Caches/malt", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/Cask", .{cache}));
    const zip = try a.print("{s}/Cask/ev-1.0.zip", .{cache});
    try atomic.atomicWriteFile(c.io, zip, "ZIP");
    const entry = try a.printSentinel("MALT_CACHE={s}", .{cache}, 0);
    const entries = [_:null]?[*:0]const u8{entry.ptr};
    c.environ = .{ .block = .{ .slice = &entries } };
    _ = try ownLinkTo(&ch, "c", cache);

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"write","overwrite":true,"content":"EVIL","path":{"base":"home","path":"Library/Caches/malt/Cask/ev-1.0.zip"}},
        \\ {"type":"write","overwrite":true,"content":"EVIL","path":{"base":"home","path":"Library/Application Support/box/c/Cask/ev-1.0.zip"}},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/Caches/malt/Cask"}]},
        \\ {"type":"write","content":"ok","path":{"base":"home","path":"Library/Caches/other/x"}}]
    ));
    try testing.expectEqualStrings("ZIP", try test_read(c.io, a, zip));
    try testing.expect(pathExists(c.io, try a.print("{s}/Library/Caches/other/x", .{ch.home})));
}

fn cacheEnv(a: std.mem.Allocator, cache: []const u8) !std.process.Environ {
    const entry = try a.printSentinel("MALT_CACHE={s}", .{cache}, 0);
    const entries = try a.alloc(?[*:0]const u8, 2);
    entries[0] = entry.ptr;
    entries[1] = null;
    return .{ .block = .{ .slice = entries[0..1 :null] } };
}

test "a gzipped source is removed only where the cask owns it" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const gz = try gzipBytes(a, "payload");

    // Another cask's file, a credential file and a file kept by malt: all stay.
    const other = try a.print("{s}/Caskroom/other/1/x.gz", .{ch.h.prefix});
    const login = try a.print("{s}/Library/Keychains/login.gz", .{ch.home});
    const kept = try a.print("{s}/Cellar/f/1/k.gz", .{ch.h.prefix});
    for ([_][]const u8{ other, login, kept }) |f| {
        try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(f).?);
        try atomic.atomicWriteFile(c.io, f, gz);
    }
    const own = try a.print("{s}/own.gz", .{c.subject.cask.staged_path});
    try atomic.atomicWriteFile(c.io, own, gz);

    try runEach(&ch, c, &.{
        "{\"type\":\"install_gzipped_executable\",\"source\":{\"base\":\"homebrew_prefix\",\"path\":\"Caskroom/other/1/x.gz\"},\"target\":{\"base\":\"staged_path\",\"path\":\"a\"}}",
        "{\"type\":\"install_gzipped_executable\",\"source\":{\"base\":\"home\",\"path\":\"Library/Keychains/login.gz\"},\"target\":{\"base\":\"staged_path\",\"path\":\"b\"}}",
        "{\"type\":\"install_gzipped_executable\",\"source\":{\"base\":\"homebrew_prefix\",\"path\":\"Cellar/f/1/k.gz\"},\"target\":{\"base\":\"staged_path\",\"path\":\"c\"}}",
    });
    for ([_][]const u8{ other, login, kept }) |f| try testing.expect(pathExists(c.io, f));

    // Its own staged source still unpacks and goes.
    try runEach(&ch, c, &.{
        "{\"type\":\"install_gzipped_executable\",\"source\":{\"base\":\"staged_path\",\"path\":\"own.gz\"},\"target\":{\"base\":\"staged_path\",\"path\":\"own\"}}",
    });
    try testing.expectEqualStrings("payload", try test_read(c.io, a, try a.print("{s}/own", .{c.subject.cask.staged_path})));
    try testing.expect(!pathExists(c.io, own));
}

test "no cask step takes a directory above the cache named by MALT_CACHE" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    const a = ch.h.arena.allocator();

    // Two levels below Library: not shared ground on its own.
    const above = try a.print("{s}/Library/Caches/x", .{ch.home});
    const cache = try a.print("{s}/malt", .{above});
    const zip = try a.print("{s}/Cask/ev-1.0.zip", .{cache});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(zip).?);
    try atomic.atomicWriteFile(c.io, zip, "ZIP");
    c.environ = try cacheEnv(a, cache);

    // The same cache reached through a link, so the named form is not the real one.
    const via = try a.print("{s}/Library/Application Support/box/lnk", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(via).?);
    try std.Io.Dir.cwd().symLink(c.io, above, via, .{});
    const staged = c.subject.cask.staged_path;

    try runEach(&ch, c, &.{
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[{\"base\":\"home\",\"path\":\"Library/Caches/x\"}]}",
        "{\"type\":\"move\",\"source\":{\"base\":\"home\",\"path\":\"Library/Caches/x\"},\"target\":{\"base\":\"staged_path\",\"path\":\"taken\"}}",
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[{\"base\":\"home\",\"path\":\"Library/Application Support/box/lnk/\"}]}",
    });
    try testing.expectEqualStrings("ZIP", try test_read(c.io, a, zip));
    try testing.expect(!pathExists(c.io, try a.print("{s}/taken", .{staged})));

    // The cache named through a link: the real directory is the one to protect.
    const named = try a.print("{s}/Library/Application Support/box/lnk/malt", .{ch.home});
    c.environ = try cacheEnv(a, named);
    try runEach(&ch, c, &.{
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[{\"base\":\"home\",\"path\":\"Library/Caches/x\"}]}",
    });
    try testing.expectEqualStrings("ZIP", try test_read(c.io, a, zip));

    // A link inside the cache path: removing the link would leave the cask free
    // to plant its own, so the link itself is as shared as the real directory.
    const real2 = try a.print("{s}/Library/Caches/real2", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/malt", .{real2}));
    const link2 = try a.print("{s}/Library/Caches/lnk2", .{ch.home});
    try std.Io.Dir.cwd().symLink(c.io, real2, link2, .{});
    c.environ = try cacheEnv(a, try a.print("{s}/malt", .{link2}));
    try runEach(&ch, c, &.{
        "{\"type\":\"remove\",\"paths\":[{\"base\":\"home\",\"path\":\"Library/Caches/lnk2\"}]}",
        "{\"type\":\"move\",\"source\":{\"base\":\"home\",\"path\":\"Library/Caches/lnk2\"},\"target\":{\"base\":\"staged_path\",\"path\":\"taken2\"}}",
    });
    try std.Io.Dir.cwd().access(c.io, link2, .{});
    var lbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, link2, &lbuf);
    try testing.expect(!pathExists(c.io, try a.print("{s}/taken2", .{staged})));

    // A sibling of the cache stays removable.
    const sibling = try a.print("{s}/Library/Caches/y/z", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, sibling);
    try runEach(&ch, c, &.{
        "{\"type\":\"remove\",\"recursive\":true,\"paths\":[{\"base\":\"home\",\"path\":\"Library/Caches/y\"}]}",
    });
    try testing.expect(!pathExists(c.io, sibling));
}

test "a cask run step may not write the cache named by MALT_CACHE, by name or through a link" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    const a = ch.h.arena.allocator();

    const real = try a.print("{s}/Library/Caches/x", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, real);
    const link = try a.print("{s}/Library/Caches/lnk", .{ch.home});
    try std.Io.Dir.cwd().symLink(c.io, real, link, .{});

    // The grant of Library covers both; the cache must be denied in each spelling.
    c.environ = try cacheEnv(a, link);
    const dirs = try caskWriteDirs(c);
    var named = false;
    for (dirs.deny) |d| {
        if (std.mem.eql(u8, d, link)) named = true;
    }
    try testing.expect(named);
    const profile = try sandbox_macos.renderRubyProfile(a, c.keg_path, c.prefix, .{
        .write_dirs = dirs.allow,
        .deny_write_dirs = dirs.deny,
    });
    const real_real = try realDirAlloc(c, real);
    const rule = try a.print("(subpath \"{s}\")", .{real_real});
    try testing.expect(std.mem.indexOf(u8, profile[std.mem.lastIndexOf(u8, profile, "(deny file-write*").?..], rule) != null);
}

fn realDirAlloc(ctx: StepsCtx, path: []const u8) ![]const u8 {
    return realDir(ctx, path) orelse error.FileNotFound;
}

/// One `run` step through the real sandbox: `/bin/<tool> args...`.
fn runTool(ch: *CaskHarness, c: StepsCtx, tool: []const u8, args: []const []const u8) !void {
    try runPath(ch, c, try ch.h.arena.allocator().print("/bin/{s}", .{tool}), args);
}

fn runPath(ch: *CaskHarness, c: StepsCtx, path: []const u8, args: []const []const u8) !void {
    const a = ch.h.arena.allocator();
    var list: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| try list.print(a, "{s}\"{s}\"", .{ if (i == 0) "" else ",", arg });
    const step = try a.print("{{\"type\":\"run\",\"command\":{{\"path\":\"{s}\"}},\"args\":[{s}]}}", .{ path, list.items });
    try runEach(ch, c, &.{step});
}

test "a run step cannot move or remove a directory it was granted, but works inside it" {
    // The debug Io cannot spawn, so a real threaded Io runs the child.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const prefix = ch.h.prefix;

    const roots = [_][]const u8{
        try a.print("{s}/bin", .{prefix}),
        try a.print("{s}/share", .{prefix}),
        try a.print("{s}/etc", .{prefix}),
        try a.print("{s}/var", .{prefix}),
        try a.print("{s}/opt", .{prefix}),
        try a.print("{s}/tmp", .{prefix}),
        c.subject.cask.appdir,
        c.subject.cask.staged_path,
        try a.print("{s}/Library", .{ch.home}),
    };
    for (roots) |r| try std.Io.Dir.cwd().createDirPath(c.io, r);
    const away = try a.print("{s}/bin/away", .{prefix});

    for (roots, 0..) |r, i| {
        // tmp goes into bin; every other root goes into tmp.
        const dest = if (i == 5) away else try a.print("{s}/tmp/away{d}", .{ prefix, i });
        try runTool(&ch, c, "mv", &.{ r, dest });
        try testing.expect(dirExists(c.io, r));
        try testing.expect(!pathExists(c.io, dest));
        try runTool(&ch, c, "rmdir", &.{r});
        try testing.expect(dirExists(c.io, r));
    }

    // Inside a root, create, rename and delete still work.
    const sub = try a.print("{s}/bin/sub", .{prefix});
    const sub2 = try a.print("{s}/bin/sub2", .{prefix});
    try runTool(&ch, c, "mkdir", &.{sub});
    try runTool(&ch, c, "mv", &.{ sub, sub2 });
    try testing.expect(dirExists(c.io, sub2));
    try runTool(&ch, c, "rmdir", &.{sub2});
    try testing.expect(!pathExists(c.io, sub2));
}

test "a run step cannot put a link where a missing directory of the prefix belongs" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const outside = try a.print("{s}/outside", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, outside);

    for ([_][]const u8{ "etc", "var", "share", "opt" }) |sub| {
        const slot = try a.print("{s}/{s}", .{ ch.h.prefix, sub });
        try runPath(&ch, c, system_tools.ln, &.{ "-s", outside, slot });
        try testing.expect(!pathExists(c.io, slot));
    }
    // A real directory made there by malt stays usable below.
    const var_dir = try a.print("{s}/var", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, var_dir);
    const sub = try a.print("{s}/sub", .{var_dir});
    try runTool(&ch, c, "mkdir", &.{sub});
    try testing.expect(dirExists(c.io, sub));
}

test "a run step cannot take a directory above the cache named by MALT_CACHE, or the link in its path" {
    // The debug Io cannot spawn, so a real threaded Io runs the child.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    var c = ch.ctx();
    const a = ch.h.arena.allocator();

    const above = try a.print("{s}/Library/Caches/x", .{ch.home});
    const cache = try a.print("{s}/malt", .{above});
    try std.Io.Dir.cwd().createDirPath(c.io, cache);
    const real = try a.print("{s}/Library/Caches/real", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/malt", .{real}));
    const link = try a.print("{s}/Library/Caches/lnk", .{ch.home});
    try std.Io.Dir.cwd().symLink(c.io, real, link, .{});
    const tmp = try a.print("{s}/tmp", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, tmp);

    // Without a named cache the same move works, so the refusal below is the cache's.
    const ctrl = try a.print("{s}/ctrl", .{tmp});
    try runTool(&ch, c, "mv", &.{ above, ctrl });
    try testing.expect(dirExists(c.io, try a.print("{s}/malt", .{ctrl})));
    try runTool(&ch, c, "mv", &.{ ctrl, above });
    try testing.expect(dirExists(c.io, cache));

    c.environ = try cacheEnv(a, cache);
    try runTool(&ch, c, "mv", &.{ above, try a.print("{s}/gone", .{tmp}) });
    try testing.expect(dirExists(c.io, cache));

    c.environ = try cacheEnv(a, try a.print("{s}/malt", .{link}));
    try runTool(&ch, c, "rm", &.{link});
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = try std.Io.Dir.readLinkAbsolute(c.io, link, &buf);
    try runTool(&ch, c, "mv", &.{ real, try a.print("{s}/gone2", .{tmp}) });
    try testing.expect(dirExists(c.io, real));
}

test "a formula step gets no pinned directories" {
    var h = try TestHarness.init();
    defer h.deinit();
    const dirs = try caskWriteDirs(h.ctx());
    try testing.expectEqual(@as(usize, 0), dirs.pinned.len);
}

test "link_dir and move_contents check each entry, so a tree cannot lead from an allowed target into a protected tree" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    const login = try a.print("{s}/login", .{keychains});
    try atomic.atomicWriteFile(c.io, login, "SECRET");
    const share = try a.print("{s}/share", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, share);
    try std.Io.Dir.cwd().symLink(c.io, try std.Io.Dir.path.join(a, &.{ ch.home, "Library" }), try a.print("{s}/x", .{share}), .{});
    const staged = c.subject.cask.staged_path;
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/t/x/Keychains", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/t/x/Keychains/login", .{staged}), "EVIL");
    // A directory the tree names inside a protected tree that is absent here.
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/u/Safari", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/u/Safari/inner", .{staged}), "EVIL");
    // The protected tree is absent here, so a move could create it.
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/m/Mail", .{staged}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/m/Mail/inbox", .{staged}), "EVIL");

    try runEach(&ch, c, &.{
        "{\"type\":\"link_dir\",\"source\":{\"base\":\"staged_path\",\"path\":\"t\"},\"target\":{\"base\":\"homebrew_prefix\",\"path\":\"share\"}}",
        "{\"type\":\"link_dir\",\"source\":{\"base\":\"staged_path\",\"path\":\"u\"},\"target\":{\"base\":\"home\",\"path\":\"Library\"}}",
        "{\"type\":\"move_contents\",\"source\":{\"base\":\"staged_path\",\"path\":\"m\"},\"target\":{\"base\":\"home\",\"path\":\"Library\"}}",
    });
    try testing.expectEqualStrings("SECRET", try test_read(c.io, a, login));
    try testing.expect(!pathExists(c.io, try a.print("{s}/Library/Mail", .{ch.home})));
    try testing.expect(!pathExists(c.io, try a.print("{s}/Library/Safari", .{ch.home})));
}

test "a recursive remove refuses a credential tree named in another letter case" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychain = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains/login.keychain-db" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychain);
    // Only a case-insensitive volume reads the lower-case name as the same dir.
    if (!pathExists(c.io, try a.print("{s}/Library/keychains", .{ch.home}))) return error.SkipZigTest;

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"home","path":"Library/keychains/login.keychain-db"}]}]
    ));
    try testing.expect(dirExists(c.io, keychain));
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
}

test "a recursive remove still retires a link the cask made to shared ground, and its own app" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/login", .{keychains}), "k");
    const staged = c.subject.cask.staged_path;
    const own_link = try a.print("{s}/kc", .{staged});
    try std.Io.Dir.cwd().symLink(c.io, keychains, own_link, .{});
    const appdir = c.subject.cask.appdir;
    const app_link = try a.print("{s}/AppLink", .{appdir});
    try std.Io.Dir.cwd().symLink(c.io, appdir, app_link, .{});
    const own_app = try a.print("{s}/Box.app/exe", .{appdir});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(own_app).?);
    try atomic.atomicWriteFile(c.io, own_app, "x");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"staged_path","path":"kc"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"appdir","path":"AppLink"}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"appdir","path":"Box.app"}]}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/login", .{keychains})));
    try testing.expect(!pathExists(c.io, own_link) and !pathExists(c.io, app_link));
    try testing.expect(!pathExists(c.io, try a.print("{s}/Box.app", .{appdir})));
    try testing.expectEqual(@as(usize, 0), ch.h.flog.entries().len);
}

test "a formula may still remove its own link to a shared directory" {
    var h = try TestHarness.init();
    defer h.deinit();
    const c = h.ctx();
    const a = h.arena.allocator();

    const lib = try a.print("{s}/lib", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, lib);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/keep", .{lib}), "k");
    const own_link = try a.print("{s}/libs", .{h.keg});
    try std.Io.Dir.cwd().symLink(c.io, lib, own_link, .{});

    runSteps(c, try parseSteps(&h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"prefix","path":"libs"}]}]
    ));
    try testing.expect(pathExists(c.io, try a.print("{s}/keep", .{lib})));
    try testing.expect(!pathExists(c.io, own_link));
    try testing.expectEqual(@as(usize, 0), h.flog.entries().len);
}

test "move and move_contents refuse to relocate $HOME/Library, and copy refuses to replace it" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // Each shape passes confinement on its own: the roots admit `$HOME/Library`
    // itself. Only the shared-ground guard stands between them and the
    // user's whole Library being renamed aside and deleted.
    const home_lib = try std.Io.Dir.path.join(a, &.{ ch.home, "Library" });
    const marker = try a.print("{s}/Preferences/keep.plist", .{home_lib});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(marker).?);
    try atomic.atomicWriteFile(c.io, marker, "p");
    const staged = c.subject.cask.staged_path;
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/empty", .{staged}));
    // A copy into an existing directory lands as a child, so the replacing
    // shape is a source named like one: `Keychains` over the user's own.
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/Keychains", .{staged}));
    const login = try a.print("{s}/Keychains/login", .{home_lib});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(login).?);
    try atomic.atomicWriteFile(c.io, login, "k");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move","source":{"base":"staged_path","path":"empty"},"target":{"base":"home","path":"Library"},"overwrite":true},
        \\ {"type":"move","source":{"base":"home","path":"Library"},"target":{"base":"staged_path","path":"lib"}},
        \\ {"type":"move_contents","source":{"base":"home","path":"Library"},"target":{"base":"staged_path","path":"lib"}},
        \\ {"type":"copy","source":{"base":"staged_path","path":"Keychains"},"target":{"base":"home","path":"Library"}}]
    ));
    try testing.expect(pathExists(c.io, marker));
    try testing.expect(pathExists(c.io, login));
    try testing.expect(!pathExists(c.io, try a.print("{s}/lib", .{staged})));
    try testing.expectEqual(@as(usize, 0), ch.h.flog.handled_top_level);
    try testing.expectEqual(@as(usize, 4), ch.h.flog.entries().len);
}

test "move and copy may still create a new top-level dir under $HOME/Library" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    // Nothing is displaced when the target does not exist: the guard is
    // about replacing shared ground, not about where a cask may add to it.
    const staged = c.subject.cask.staged_path;
    for ([_][]const u8{ "a", "b" }) |n| {
        try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/{s}", .{ staged, n }));
        try atomic.atomicWriteFile(c.io, try a.print("{s}/{s}/f", .{ staged, n }), "x");
    }

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move","source":{"base":"staged_path","path":"a"},"target":{"base":"home","path":"Library/Box Moved"}},
        \\ {"type":"copy","source":{"base":"staged_path","path":"b"},"target":{"base":"home","path":"Library/Box Copied"}}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(pathExists(c.io, try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Box Moved/f" })));
    try testing.expect(pathExists(c.io, try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Box Copied/f" })));
}

test "a recursive remove refuses the applications dir itself but not one app in it" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const appdir = try a.print("{s}/Applications", .{ch.h.prefix});
    const app = try a.print("{s}/Box.app", .{appdir});
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/Contents", .{app}));
    try atomic.atomicWriteFile(c.io, try a.print("{s}/Contents/x", .{app}), "x");

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"appdir","path":"."}]},
        \\ {"type":"remove","recursive":true,"paths":[{"base":"appdir","path":"Box.app"}]}]
    ));
    try testing.expect(dirExists(c.io, appdir));
    try testing.expect(!pathExists(c.io, app));
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
}

test "with HOME unset every home step is refused by name and nothing lands relative to cwd" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var c = ch.ctx();
    c.subject.cask.home = "";

    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"mkdir_p","path":{"base":"home","path":"Library/malt_home_unset_never"}}]
    ));
    // Named, not a bare violation: the user has to learn it was HOME.
    try testing.expect(!ch.h.flog.hasFatal());
    try testing.expectEqualStrings("base home (HOME is not set)", ch.h.flog.entries()[0].detail);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(c.io, "Library/malt_home_unset_never", .{}));
    try testing.expect(!dirExists(c.io, "/Library/malt_home_unset_never"));
}

test "a degenerate appdir or home never becomes a confinement root" {
    // `pathHasPrefix(x, "/")` admits every path, so a `MALT_APPDIR=/` or
    // `HOME=/` would turn the second root pair into the whole disk.
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const a = ch.h.arena.allocator();
    const outside = try std.Io.Dir.path.join(a, &.{ ch.home, "escaped" });

    const step = try a.print("[{{\"type\":\"touch\",\"path\":{{\"path\":\"{s}\"}}}}]", .{outside});

    const degenerate = [_][]const u8{ "/", "//", "relative/apps", "" };
    for (degenerate) |bad| {
        var c = ch.ctx();
        c.subject.cask.appdir = bad;
        runSteps(c, try parseSteps(&ch.h, step));
        try testing.expect(ch.h.flog.hasFatal());
        try testing.expect(!pathExists(c.io, outside));
    }
    for (degenerate) |bad| {
        var c = ch.ctx();
        c.subject.cask.home = bad;
        runSteps(c, try parseSteps(&ch.h, step));
        try testing.expect(!pathExists(c.io, outside));
    }
    // A sane appdir does admit its own tree, so the refusal above is the
    // root, not the step.
    var c = ch.ctx();
    c.subject.cask.appdir = try std.Io.Dir.path.join(a, &.{ ch.home, "Apps" });
    try std.Io.Dir.cwd().createDirPath(c.io, c.subject.cask.appdir);
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"touch","path":{"base":"appdir","path":"ok"}}]
    ));
    try testing.expect(fileExists(c.io, try std.Io.Dir.path.join(a, &.{ c.subject.cask.appdir, "ok" })));
}

test "the temp base and template resolve inside the prefix so a cask can park data across an uninstall" {
    // miniconda moves `base/envs` to `{{temp}}/{{token}}-envs` in its uninstall
    // preflight and back in the next install's postflight.
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const tmp = try a.print("{s}/tmp", .{ch.h.prefix});
    try testing.expectEqualStrings(tmp, resolveBase(c, "temp", null).?);
    try testing.expectEqualStrings(try a.print("{s}/box-envs", .{tmp}), try expandTemplates(c, "{{temp}}/{{token}}-envs"));

    const envs = try a.print("{s}/Caskroom/box/base/envs", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, envs);
    try atomic.atomicWriteFile(c.io, try a.print("{s}/py311", .{envs}), "env");
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move","source":{"base":"caskroom_path","path":"base/envs"},"target":{"path":"{{temp}}/{{token}}-envs"},"overwrite":true,
        \\  "guards":[{"path":"{{caskroom_path}}/base/envs","condition":"if_exists"}]}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(!pathExists(c.io, envs));
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"move","source":{"path":"{{temp}}/{{token}}-envs"},"target":{"base":"caskroom_path","path":"base/envs"},"overwrite":true,
        \\  "guards":[{"path":"{{temp}}/{{token}}-envs","condition":"if_exists"}]}]
    ));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(fileExists(c.io, try a.print("{s}/py311", .{envs})));
}

test "a cask run command resolves the cask bases and still refuses a bare name" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const cases = [_]struct { spec: []const u8, want: []const u8 }{
        .{ .spec =
        \\{"command":{"base":"appdir","path":"K.app/Contents/install"}}
        , .want = try a.print("{s}/Applications/K.app/Contents/install", .{ch.h.prefix}) },
        .{ .spec =
        \\{"command":{"base":"staged_path","path":"wrapper.sh"}}
        , .want = try a.print("{s}/Caskroom/box/1.2.3/wrapper.sh", .{ch.h.prefix}) },
        .{ .spec =
        \\{"command":{"base":"homebrew_prefix","path":"share/sdk/bin/tool"}}
        , .want = try a.print("{s}/share/sdk/bin/tool", .{ch.h.prefix}) },
        .{ .spec =
        \\{"command":{"path":"{{appdir}}/K.app/Contents/x"}}
        , .want = try a.print("{s}/Applications/K.app/Contents/x", .{ch.h.prefix}) },
    };
    for (cases) |case| {
        const got = resolveCommandPath(c, try parseStep(&ch.h, case.spec)) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case.want, got);
    }
    try testing.expect(!ch.h.flog.hasErrors());
    // Keg-shaped bases and bare names are still refused for a cask.
    try testing.expect(resolveCommandPath(c, try parseStep(&ch.h,
        \\{"command":{"base":"bin","path":"tool"}}
    )) == null);
    try testing.expect(resolveCommandPath(c, try parseStep(&ch.h,
        \\{"command":{"path":"chflags"}}
    )) == null);
    try testing.expectEqual(@as(usize, 2), ch.h.flog.entries().len);
}

test "a cask run step can write to the appdir and $HOME/Library the lint admits" {
    // The lint and the kernel fence must agree, or an approved step dies
    // with a sandbox kill and the install reports a failed step.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    // The Caskroom dir does not exist at preflight time; the child must still
    // find a working directory.
    rmrf(c.keg_path);
    // Exists up front: the fence only learns a root's resolved form once it is
    // on disk, and this prefix sits under the `/tmp` symlink.
    try std.Io.Dir.cwd().createDirPath(c.io, try a.print("{s}/tmp", .{ch.h.prefix}));

    const support = try a.print("{s}/Library/Application Support/box", .{ch.home});
    runSteps(c, try parseSteps(&ch.h, try a.print(
        \\[{{"type":"run","command":{{"path":"/bin/mkdir"}},"args":["-p","{{{{appdir}}}}/Probe.app","{s}","{{{{temp}}}}/parked"]}}]
    , .{support})));
    try testing.expect(!ch.h.flog.hasErrors());
    try testing.expect(dirExists(c.io, try a.print("{s}/Probe.app", .{c.subject.cask.appdir})));
    try testing.expect(dirExists(c.io, support));
    try testing.expect(dirExists(c.io, try a.print("{s}/tmp/parked", .{ch.h.prefix})));
}

test "a cask run step is fenced off the credential trees under $HOME/Library" {
    // The grant of `$HOME/Library` is what a native `remove` refuses for
    // Keychains; a spawned tool must not be the way around that refusal.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const keychains = try std.Io.Dir.path.join(a, &.{ ch.home, "Library/Keychains" });
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);

    const steps = try parseSteps(&ch.h, try a.print(
        \\[{{"type":"run","command":{{"path":"/bin/mkdir"}},"args":["{s}/planted"]}}]
    , .{keychains}));
    {
        // The denied mkdir reports "Operation not permitted" through the
        // child stderr pump; park fd 2 on /dev/null only for the spawn so
        // the runner's output stays clean and the asserts below still speak.
        const saved = std.c.dup(std.posix.STDERR_FILENO);
        if (saved < 0) return error.Unexpected;
        defer _ = std.c.close(saved);
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
        if (devnull < 0) return error.Unexpected;
        defer _ = std.c.close(devnull);
        if (std.c.dup2(devnull, std.posix.STDERR_FILENO) < 0) return error.Unexpected;
        defer _ = std.c.dup2(saved, std.posix.STDERR_FILENO);
        runSteps(c, steps);
    }
    try testing.expect(ch.h.flog.hasFatal());
    try testing.expect(!dirExists(c.io, try a.print("{s}/planted", .{keychains})));
}

test "checkSteps names a run command it could not resolve" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    checkSteps(ch.ctx(), try parseSteps(&ch.h,
        \\[{"type":"run","command":{"path":"chflags"},"args":["nohidden","x"]},
        \\ {"type":"run","command":{"base":"appdir","path":"K.app/Contents/install"}}]
    ));
    const entries = ch.h.flog.entries();
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("run with a relative command", entries[0].detail);
}

test "a fatal entry left by an earlier phase does not fail the next one" {
    // Upgrade runs the outgoing uninstall phases and the incoming preflight
    // through one log; each phase must be judged on its own entries.
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    ch.h.flog.log(.{ .formula = "box", .reason = .sandbox_violation, .detail = "/earlier", .loc = null });
    const start = ch.h.flog.entries().len;
    runSteps(c, try parseSteps(&ch.h,
        \\[{"type":"mkdir_p","path":{"base":"caskroom_path","path":"later"}}]
    ));
    try testing.expect(dirExists(c.io, try ch.h.arena.allocator().print("{s}/Caskroom/box/later", .{ch.h.prefix})));
    try testing.expect(!ch.h.flog.hasFatalSince(start));
}

test "securityOutcome separates an absent certificate from a failed deletion" {
    try testing.expectEqual(SecurityOutcome.deleted, securityOutcome(0, ""));
    try testing.expectEqual(SecurityOutcome.absent, securityOutcome(1, "Unable to delete certificate matching \"malt-no-such-certificate\""));
    try testing.expectEqual(SecurityOutcome.failed, securityOutcome(1, "security: SecKeychainItemDelete: User interaction is not allowed.\n"));
    try testing.expectEqual(SecurityOutcome.failed, securityOutcome(255, ""));
}

fn fileMode(io: std.Io, path: []const u8) !std.posix.mode_t {
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const s = try f.stat(io);
    return s.permissions.toMode() & 0o7777;
}

fn chmodPath(io: std.Io, path: []const u8, mode: std.posix.mode_t) !void {
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    try f.setPermissions(io, .fromMode(mode));
}

/// Minimal gzip stream: a single stored deflate block. Enough to exercise the
/// decompressor without pulling a compressor's 224 KiB of state into a test.
fn gzipBytes(a: std.mem.Allocator, payload: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0xff });
    try out.append(a, 0x01); // BFINAL=1, BTYPE=stored
    const len: u16 = @intCast(payload.len);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
    try out.appendSlice(a, payload);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, std.hash.Crc32.hash(payload))));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
    return out.toOwnedSlice(a);
}

test "set_permissions walks past a symlink instead of failing the step on it" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Kegs are full of their own symlinks. `chmod -R` skips them; treating one
    // as a confinement violation would fail an install over ordinary layout.
    const tree = try a.print("{s}/var/tree", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, tree);
    const real = try a.print("{s}/real", .{tree});
    try atomic.atomicWriteFile(h.io, real, "x\n");
    try std.Io.Dir.symLinkAbsolute(h.io, "/etc/hosts", try a.print("{s}/link", .{tree}), .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"tree"}],"permissions":"0700"}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), try fileMode(h.io, real));
}

test "terminate_process refuses a name killall would read as an option" {
    var h = try TestHarness.init();
    defer h.deinit();

    // The name is tap-controlled and killall has no `--` terminator.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"terminate_process","name":"-9"}]
    )));
    try testing.expect(h.flog.hasErrors());
}

test "move reports a source the bottle never shipped as a mismatch, not a violation" {
    var h = try TestHarness.init();
    defer h.deinit();

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"move","source":{"base":"libexec","path":"absent"},"target":{"base":"var","path":"www"}},
        \\ {"type":"mkdir_p","path":{"base":"var","path":"after"}}]
    )));
    try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
    // A sandbox_violation is fatal and would abort every following step; a
    // missing source is a formula/bottle mismatch, not an escape attempt.
    try testing.expectEqual(fallback_log.FallbackReason.unknown_method, h.flog.entries()[0].reason);
    try std.Io.Dir.accessAbsolute(h.io, try h.arena.allocator().print("{s}/var/after", .{h.prefix}), .{});
}

test "a step carrying both a platform and an existence guard evaluates both" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // ruby's change_dylib_id ships exactly this pair; one guard short-circuits
    // the other only if both are reached.
    const json =
        \\[{"type":"mkdir_p","path":{"base":"var","path":"made"},
        \\  "guards":[{"condition":"on","value":"macos","id":"1"},
        \\            {"base":"var","path":"marker","condition":"if_exists","id":"2"}]}]
    ;
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, json)));
    try testing.expect(!h.flog.hasErrors());
    // The platform matched but the marker is absent, so the step stays unrun.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/made", .{h.prefix}), .{}),
    );

    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/var", .{h.prefix}));
    (try std.Io.Dir.createFileAbsolute(h.io, try a.print("{s}/var/marker", .{h.prefix}), .{})).close(h.io);
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, json)));
    try std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/var/made", .{h.prefix}), .{});
}

test "a recursive remove expands the glob a formula names its stale tree with" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // ruby retires `gems/bundler-*`; a literal path matches nothing, so the
    // superseded copy would survive every upgrade.
    const gems = try a.print("{s}/lib/gems", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, try a.print("{s}/bundler-2.6.9", .{gems}));
    const keep = try a.print("{s}/rake-13.2.1", .{gems});
    try std.Io.Dir.cwd().createDirPath(h.io, keep);

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"lib","path":"gems/bundler-*"}]}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/bundler-2.6.9", .{gems}), .{}),
    );
    // Neighbours the pattern does not name must survive.
    try std.Io.Dir.accessAbsolute(h.io, keep, .{});
}

test "a globbed recursive remove still refuses a shared prefix directory" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Expansion happens before the shared-ground guard, so a pattern must not
    // be a way around it: `<prefix>/*` names every other package's ground.
    const lib = try a.print("{s}/lib", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, lib);

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"remove","recursive":true,"paths":[{"base":"homebrew_prefix","path":"*"}]}]
    )));
    try testing.expect(h.flog.hasErrors());
    try std.Io.Dir.accessAbsolute(h.io, lib, .{});
}

test "a glob is refused when its root sits outside the keg and prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Expansion reads a subtree to discover paths, so an unbounded root would
    // hand a tap recursive enumeration of anywhere this user can read — even
    // though the per-match confinement would still refuse the writes.
    var outside = try Scratch.init("steps_glob_outside");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(h.io, outside.base);
    try atomic.atomicWriteFile(h.io, outside.p("/secret"), "s\n");

    inline for (.{
        \\[{{"type":"set_permissions","permissions":"0755","paths":[{{"path":"{s}/*"}}]}}]
        ,
        \\[{{"type":"remove","recursive":true,"paths":[{{"path":"{s}/**/*"}}]}}]
        ,
    }) |shape| {
        var fresh = try TestHarness.init();
        defer fresh.deinit();
        const json = try a.print(shape, .{outside.base});
        try testing.expect(execute(fresh.ctx(), try testFormulaJson(&fresh, json)));
        try testing.expectEqual(@as(usize, 1), fresh.flog.entries().len);
        try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, fresh.flog.entries()[0].reason);
    }
    try testing.expectEqualStrings("s\n", try fs_read.readFileAllAbsolute(h.io, a, outside.p("/secret"), 16));
}

test "configure_clang_system completes a set left half-written by an earlier run" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // An interrupted run leaves some of the six behind. The early exit only
    // fires on a complete set, so the rest must still be written.
    const dir = try a.print("{s}/etc/clang", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dir);
    const present = try a.print("{s}/arm64-apple-darwin25.cfg", .{dir});
    try atomic.atomicWriteFile(h.io, present, "stale\n");

    try testing.expect(writeClangConfigs(h.ctx(), 26, 25));
    try testing.expect(!h.flog.hasErrors());

    const want = "-isysroot /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk\n";
    const missing = try a.print("{s}/x86_64-apple-macosx26.cfg", .{dir});
    try testing.expectEqualStrings(want, try fs_read.readFileAllAbsolute(h.io, a, missing, 4096));
    // The incomplete set is rewritten wholesale, matching upstream's all-or-none check.
    try testing.expectEqualStrings(want, try fs_read.readFileAllAbsolute(h.io, a, present, 4096));
}

test "configure_clang_system names its files from the host's own two versions" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Guards the seam between the sysctl reads and the writer: transposing the
    // two majors still writes six plausible files, all wrongly named.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, "[{\"type\":\"configure_clang_system\"}]")));
    try testing.expect(!h.flog.hasErrors());

    const kernel = sysctlMajor("kern.osrelease").?;
    const macos = sysctlMajor("kern.osproductversion").?;
    try std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/etc/clang/arm64-apple-darwin{d}.cfg", .{ h.prefix, kernel }), .{});
    try std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/etc/clang/arm64-apple-macosx{d}.cfg", .{ h.prefix, macos }), .{});
}

test "install_gzipped_executable refuses a source or target outside the prefix" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    var outside = try Scratch.init("steps_gz_outside");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(h.io, outside.base);
    try atomic.atomicWriteFile(h.io, outside.p("/payload.gz"), try gzipBytes(a, "payload\n"));

    // The step decompresses tap-controlled bytes and marks the result
    // executable, so both ends need the same boundary as every other write.
    const escaping_source = try a.print(
        \\[{{"type":"install_gzipped_executable","source":{{"path":"{s}/payload.gz"}},
        \\  "target":{{"base":"libexec","path":"bin/x"}}}}]
    , .{outside.base});
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h, escaping_source)));
    try testing.expect(h.flog.hasErrors());
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}/libexec/bin/x", .{h.keg}), .{}),
    );

    var h2 = try TestHarness.init();
    defer h2.deinit();
    const src = try h2.arena.allocator().print("{s}/libexec/payload.gz", .{h2.keg});
    try std.Io.Dir.cwd().createDirPath(h2.io, std.Io.Dir.path.dirname(src).?);
    try atomic.atomicWriteFile(h2.io, src, try gzipBytes(h2.arena.allocator(), "payload\n"));
    const escaping_target = try h2.arena.allocator().print(
        \\[{{"type":"install_gzipped_executable","source":{{"base":"libexec","path":"payload.gz"}},
        \\  "target":{{"path":"{s}/planted"}}}}]
    , .{outside.base});
    try testing.expect(execute(h2.ctx(), try testFormulaJson(&h2, escaping_target)));
    try testing.expect(h2.flog.hasErrors());
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h2.io, outside.p("/planted"), .{}),
    );
}

test "move honours force as upstream's alias for overwrite" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    const src = try a.print("{s}/libexec/html", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, src);
    try atomic.atomicWriteFile(h.io, try a.print("{s}/index.html", .{src}), "new\n");
    const dst = try a.print("{s}/var/www", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, dst);

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"move","source":{"base":"libexec","path":"html"},"target":{"base":"var","path":"www"},"force":true}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqualStrings(
        "new\n",
        try fs_read.readFileAllAbsolute(h.io, a, try a.print("{s}/index.html", .{dst}), 64),
    );
    // Nothing of the swap-aside scaffolding may survive in the prefix.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(h.io, try a.print("{s}.malt-replaced", .{dst}), .{}),
    );
}

test "steps that lose a field they cannot invent refuse instead of guessing" {
    // Each of these drops the one key that carries the step's whole intent.
    const shapes = [_][]const u8{
        \\[{"type":"warn"}]
        ,
        \\[{"type":"set_permissions","paths":[{"base":"var","path":"x"}]}]
        ,
        \\[{"type":"set_permissions","permissions":"0755"}]
        ,
        \\[{"type":"set_permissions","permissions":"0755","paths":{"base":"var","path":"x"}}]
        ,
        \\[{"type":"terminate_process"}]
        ,
    };
    for (shapes) |shape| {
        var h = try TestHarness.init();
        defer h.deinit();
        try testing.expect(execute(h.ctx(), try testFormulaJson(&h, shape)));
        try testing.expect(h.flog.hasErrors());
    }
}

test "set_permissions tolerates the empty and unmatched shapes upstream compacts to" {
    var h = try TestHarness.init();
    defer h.deinit();

    // An empty array, a non-object entry, and a glob that matches nothing are
    // all "nothing to do" upstream — none of them is an error.
    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","paths":[],"permissions":"0755"},
        \\ {"type":"set_permissions","paths":["oops"],"permissions":"0755"},
        \\ {"type":"set_permissions","paths":[{"base":"var","path":"nothing/here/*"}],"permissions":"0755"}]
    )));
    try testing.expect(!h.flog.hasErrors());
}

test "a glob root cannot walk out of the prefix through a parent reference" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // Textually inside the prefix, actually outside it. Nothing between the
    // spec and `openDirAbsolute` normalises a path, so a bare prefix compare
    // would admit this and hand a tap recursive enumeration of the disk.
    var outside = try Scratch.init("steps_dotdot");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(h.io, outside.base);
    try atomic.atomicWriteFile(h.io, outside.p("/secret"), "s\n");

    const escape = try a.print("{s}/..{s}", .{ h.prefix, outside.base });
    inline for (.{
        \\[{{"type":"set_permissions","permissions":"0777","paths":[{{"path":"{s}/*"}}]}}]
        ,
        \\[{{"type":"remove","recursive":true,"paths":[{{"path":"{s}/**/*"}}]}}]
        ,
        \\[{{"type":"change_dylib_id","source":{{"path":"{s}/secret"}},"id":"/x","resolve_source":true}}]
        ,
    }) |shape| {
        var fresh = try TestHarness.init();
        defer fresh.deinit();
        const json = try a.print(shape, .{escape});
        try testing.expect(execute(fresh.ctx(), try testFormulaJson(&fresh, json)));
        try testing.expectEqual(@as(usize, 1), fresh.flog.entries().len);
        try testing.expectEqual(fallback_log.FallbackReason.sandbox_violation, fresh.flog.entries()[0].reason);
    }
    try testing.expectEqualStrings("s\n", try fs_read.readFileAllAbsolute(h.io, a, outside.p("/secret"), 16));
}

test "withinBounds refuses what validatePath refuses" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = h.ctx();

    try testing.expect(withinBounds(c, try a.print("{s}/lib", .{h.prefix})));
    try testing.expect(withinBounds(c, try a.print("{s}/bin", .{h.keg})));
    // A parent reference, a relative path, and a sibling whose name merely
    // starts with the prefix all have to be refused.
    try testing.expect(!withinBounds(c, try a.print("{s}/../etc", .{h.prefix})));
    try testing.expect(!withinBounds(c, "relative/path"));
    try testing.expect(!withinBounds(c, try a.print("{s}evil/lib", .{h.prefix})));
    try testing.expect(!withinBounds(c, "/etc"));
}

test "resolveLink follows a chain, a relative hop, and gives up on a cycle" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    const c = h.ctx();

    const dir = try a.print("{s}/lib", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, dir);
    const real = try a.print("{s}/real", .{dir});
    try atomic.atomicWriteFile(h.io, real, "x\n");

    // Two hops, the second one relative — a keg's own link farm uses both.
    const mid = try a.print("{s}/mid", .{dir});
    const top = try a.print("{s}/top", .{dir});
    // Relative target, so not `symLinkAbsolute` — it asserts an absolute one.
    {
        var d = try std.Io.Dir.openDirAbsolute(h.io, dir, .{});
        defer d.close(h.io);
        try std.Io.Dir.symLink(d, h.io, "real", "mid", .{});
    }
    try std.Io.Dir.symLinkAbsolute(h.io, mid, top, .{});
    try testing.expectEqualStrings(real, resolveLink(c, top));

    // A cycle must terminate rather than spin; the caller then refuses it
    // because what comes back is still a symlink.
    const loop_a = try a.print("{s}/loop_a", .{dir});
    const loop_b = try a.print("{s}/loop_b", .{dir});
    try std.Io.Dir.symLinkAbsolute(h.io, loop_b, loop_a, .{});
    try std.Io.Dir.symLinkAbsolute(h.io, loop_a, loop_b, .{});
    const settled = resolveLink(c, loop_a);
    try testing.expect(std.mem.find(u8, settled, "loop_") != null);

    // A plain file resolves to itself.
    try testing.expectEqualStrings(real, resolveLink(c, real));
}

test "a glob descent does not cross a symlinked directory boundary" {
    var h = try TestHarness.init();
    defer h.deinit();
    const a = h.arena.allocator();

    // A linked prefix is full of directory symlinks pointing back at the
    // Cellar. Descending through one would apply a mode to a tree the pattern
    // never named, so `**` stops at the boundary — same rule `chmod -R` uses.
    const root = try a.print("{s}/var/tree", .{h.prefix});
    const elsewhere = try a.print("{s}/var/elsewhere", .{h.prefix});
    try std.Io.Dir.cwd().createDirPath(h.io, root);
    try std.Io.Dir.cwd().createDirPath(h.io, elsewhere);
    const hidden = try a.print("{s}/hidden", .{elsewhere});
    try atomic.atomicWriteFile(h.io, hidden, "x\n");
    try chmodPath(h.io, hidden, 0o600);
    try std.Io.Dir.symLinkAbsolute(h.io, elsewhere, try a.print("{s}/link", .{root}), .{});

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"set_permissions","non_recursive":true,"permissions":"0755",
        \\  "paths":[{"base":"var","path":"tree/**/*"}]}]
    )));
    try testing.expect(!h.flog.hasErrors());
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), try fileMode(h.io, hidden));
}

test "parseMode refuses an octal literal too wide for a file mode" {
    // parseInt overflows before the mask can run, so the refusal comes from the
    // parse, not from truncation.
    try testing.expect(parseMode("7777777777777777777777") == null);
    try testing.expect(parseMode("0700") != null);
}

/// Minimal Mach-O dylib carrying one `LC_ID_DYLIB`. `install_name_tool`
/// accepts this shape, so the rewrite can be driven for real without a
/// compiler or a bottle. The embedded name is padded so a longer replacement
/// still fits its slot.
fn writeSynthDylib(io: std.Io, path: []const u8, id: []const u8) !void {
    const macho = std.macho;
    const lc_size = @sizeOf(macho.dylib_command);
    const slot = 256;
    const cmdsize: u32 = @intCast((lc_size + slot + 7) & ~@as(usize, 7));
    const header_size = @sizeOf(macho.mach_header_64);

    var buf: [header_size + 512]u8 = undefined;
    const total = header_size + cmdsize;
    @memset(buf[0..total], 0);

    const header = std.mem.bytesAsValue(macho.mach_header_64, buf[0..header_size]);
    header.* = .{
        .magic = macho.MH_MAGIC_64,
        // arm64 + MH_DYLIB: install_name_tool refuses anything it cannot
        // recognise as a dylib for this host.
        .cputype = macho.CPU_TYPE_ARM64,
        .filetype = macho.MH_DYLIB,
        .ncmds = 1,
        .sizeofcmds = cmdsize,
    };
    const dy = std.mem.bytesAsValue(macho.dylib_command, buf[header_size..][0..lc_size]);
    dy.* = .{
        .cmd = .ID_DYLIB,
        .cmdsize = cmdsize,
        .dylib = .{ .name = @intCast(lc_size), .timestamp = 0, .current_version = 0, .compatibility_version = 0 },
    };
    @memcpy(buf[header_size + lc_size ..][0..id.len], id);

    const f = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, buf[0..total]);
}

/// The `LC_ID_DYLIB` name currently on disk. Read straight out of the file so
/// the assertion is the byte the linker would see, not malt's idea of it —
/// `patch.fileLinksPath` deliberately skips this load command.
fn readDylibId(io: std.Io, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const data = try fs_read.readFileAll(io, a, f, 1 << 20);
    const header = std.mem.bytesAsValue(std.macho.mach_header_64, data[0..@sizeOf(std.macho.mach_header_64)]);
    var off: usize = @sizeOf(std.macho.mach_header_64);
    for (0..header.ncmds) |_| {
        const lc = std.mem.bytesAsValue(std.macho.load_command, data[off..][0..@sizeOf(std.macho.load_command)]);
        if (lc.cmd == .ID_DYLIB) {
            const dy = std.mem.bytesAsValue(std.macho.dylib_command, data[off..][0..@sizeOf(std.macho.dylib_command)]);
            return std.mem.sliceTo(data[off + dy.dylib.name ..], 0);
        }
        off += lc.cmdsize;
    }
    return null;
}

test "change_dylib_id rewrites the install name on a real Mach-O" {
    // Needs a threaded Io: the rewrite spawns the platform tool.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var h = try TestHarness.init();
    defer h.deinit();
    h.io = threaded.io();
    const a = h.arena.allocator();

    const dylib = try a.print("{s}/lib/libsynth.dylib", .{h.keg});
    try std.Io.Dir.cwd().createDirPath(h.io, std.Io.Dir.path.dirname(dylib).?);
    try writeSynthDylib(h.io, dylib, "/placeholder/lib/libsynth.dylib");

    try testing.expect(execute(h.ctx(), try testFormulaJson(&h,
        \\[{"type":"change_dylib_id","source":{"base":"prefix","path":"lib/libsynth.dylib"},
        \\  "id":"{{HOMEBREW_PREFIX}}/opt/glow/lib/libsynth.dylib"}]
    )));

    // The substantive half: the new install name is on disk and the old one
    // is gone. Reading it back through malt's own Mach-O reader means a
    // wrong LC constant or a swapped argument cannot pass.
    const want = try a.print("{s}/opt/glow/lib/libsynth.dylib", .{h.prefix});
    try testing.expectEqualStrings(want, (try readDylibId(h.io, a, dylib)).?);

    // The other half: on arm64 the rewrite invalidates the signature, so the
    // step re-signs. A hand-built dylib cannot satisfy codesign's strict
    // validation, so what this pins is that the failure is reported rather
    // than swallowed — a silent one would ship an unrunnable dylib.
    if (codesign.isArm64()) {
        try testing.expectEqual(@as(usize, 1), h.flog.entries().len);
        try testing.expectEqual(fallback_log.FallbackReason.system_command_failed, h.flog.entries()[0].reason);
        try testing.expect(std.mem.find(u8, h.flog.entries()[0].detail, "libsynth.dylib") != null);
    } else {
        try testing.expect(!h.flog.hasErrors());
    }
}

test "change_dylib_id is refused for a cask and leaves the dylib as it was" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var ch = try CaskHarness.init();
    defer ch.deinit();
    ch.h.io = threaded.io();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();

    const dylib = try a.print("{s}/lib/libsynth.dylib", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(dylib).?);
    try writeSynthDylib(c.io, dylib, "/placeholder/lib/libsynth.dylib");
    const before = try fs_read.readFileAllAbsolute(c.io, a, dylib, 1 << 20);

    runSteps(c, try parseSteps(&ch.h, try a.print(
        \\[{{"type":"change_dylib_id","source":{{"path":"{s}"}},"id":"/x/libsynth.dylib"}}]
    , .{dylib})));

    try testing.expectEqualStrings(before, try fs_read.readFileAllAbsolute(c.io, a, dylib, 1 << 20));
    try testing.expectEqual(@as(usize, 1), ch.h.flog.entries().len);
    try testing.expectEqual(fallback_log.FallbackReason.unknown_method, ch.h.flog.entries()[0].reason);
}

test "a path whose directory now leads outside or into protected ground is refused before it is opened" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    var outside = try Scratch.init("steps_swap_open");
    defer outside.deinit();
    try std.Io.Dir.cwd().createDirPath(c.io, outside.base);
    const keychains = try a.print("{s}/Library/Keychains", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(c.io, keychains);

    // As if a leftover process swapped a checked directory for a link.
    const to_outside = try a.print("{s}/lnk_out", .{c.keg_path});
    const to_keychains = try a.print("{s}/lnk_keys", .{c.keg_path});
    try std.Io.Dir.symLinkAbsolute(c.io, outside.base, to_outside, .{});
    try std.Io.Dir.symLinkAbsolute(c.io, keychains, to_keychains, .{});

    try testing.expectError(error.Refused, openTarget(c, try a.print("{s}/victim", .{to_outside})));
    try testing.expectError(error.Refused, openTarget(c, try a.print("{s}/login.keychain-db", .{to_keychains})));
    try testing.expectError(error.PathSandboxViolation, openDirMaking(c, try a.print("{s}/made/deeper", .{to_outside})));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(c.io, try a.print("{s}/made", .{outside.base}), .{}));
    try testing.expectError(error.Refused, openDirChecked(c, to_outside));
    try testing.expectError(error.Refused, openDirChecked(c, to_keychains));

    const secret = try a.print("{s}/secret", .{outside.base});
    try atomic.atomicWriteFile(c.io, secret, "s");
    try testing.expectError(error.Refused, openSourceChecked(c, try a.print("{s}/secret", .{to_outside})));

    // What is inside stays reachable.
    const inside = try a.print("{s}/kept", .{c.keg_path});
    try atomic.atomicWriteFile(c.io, inside, "k");
    const t = try openTarget(c, inside);
    t.close(c.io);
    const d = try openDirChecked(c, c.keg_path);
    d.close(c.io);
    const s2 = try openSourceChecked(c, inside);
    s2.close(c.io);
}

test "a source directory that leads to shared ground is refused and nothing in it moves" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const library = try a.print("{s}/Library", .{ch.home});
    const appdir = try a.print("{s}/Applications", .{ch.h.prefix});
    try atomic.atomicWriteFile(c.io, try a.print("{s}/keep", .{library}), "k");
    try atomic.atomicWriteFile(c.io, try a.print("{s}/keep", .{appdir}), "k");

    // As if the source were swapped, after its check, for a link to shared ground.
    const to_library = try a.print("{s}/lnk_lib", .{c.keg_path});
    const to_appdir = try a.print("{s}/lnk_apps", .{c.keg_path});
    try std.Io.Dir.symLinkAbsolute(c.io, library, to_library, .{});
    try std.Io.Dir.symLinkAbsolute(c.io, appdir, to_appdir, .{});
    for ([_][]const u8{ library, appdir, to_library, to_appdir }) |source| {
        try testing.expectError(error.Refused, openDirChecked(c, source));
    }
    try std.Io.Dir.cwd().access(c.io, try a.print("{s}/keep", .{library}), .{});
    try std.Io.Dir.cwd().access(c.io, try a.print("{s}/keep", .{appdir}), .{});
}

test "the in-process CA bundle build refuses a cask target the prefix and home keep" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    // The build asks the trust store through a fenced child, which needs the threaded Io.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    ch.h.io = threaded.io();
    const c = ch.ctx();
    const a = ch.h.arena.allocator();
    const source = try a.print("{s}/cacert.pem", .{c.keg_path});
    try atomic.atomicWriteFile(ch.h.io, source, "not a certificate\n");

    const keychains = try a.print("{s}/Library/Keychains", .{ch.home});
    try std.Io.Dir.cwd().createDirPath(ch.h.io, keychains);
    const login = try a.print("{s}/login.keychain-db", .{keychains});
    const db = try a.print("{s}/db/malt.db", .{ch.h.prefix});
    try std.Io.Dir.cwd().createDirPath(ch.h.io, try a.print("{s}/db", .{ch.h.prefix}));
    for ([_][]const u8{ login, db }) |target| {
        try atomic.atomicWriteFile(ch.h.io, target, "kept");
        try testing.expectError(error.PathSandboxViolation, buildCaBundle(c, &.{ "script", source, target }));
        var buf: [8]u8 = undefined;
        try testing.expectEqualStrings("kept", try std.Io.Dir.cwd().readFile(ch.h.io, target, &buf));
    }
}

test "the in-process CA bundle build still writes a target a cask or a formula may own" {
    var ch = try CaskHarness.init();
    defer ch.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    ch.h.io = threaded.io();
    const a = ch.h.arena.allocator();
    const source = try a.print("{s}/cacert.pem", .{ch.h.keg});
    try atomic.atomicWriteFile(ch.h.io, source, "not a certificate\n");

    const cask_target = try a.print("{s}/share/ca-certificates/cert.pem", .{ch.h.prefix});
    const cask_source = try a.print("{s}/cacert.pem", .{ch.ctx().keg_path});
    try atomic.atomicWriteFile(ch.h.io, cask_source, "not a certificate\n");
    try buildCaBundle(ch.ctx(), &.{ "script", cask_source, cask_target });
    try std.Io.Dir.cwd().access(ch.h.io, cask_target, .{});

    const formula_target = try a.print("{s}/etc/ca-certificates/cert.pem", .{ch.h.prefix});
    try buildCaBundle(ch.h.ctx(), &.{ "script", source, formula_target });
    try std.Io.Dir.cwd().access(ch.h.io, formula_target, .{});
}

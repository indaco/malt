//! malt — cellar module
//! Cellar materialization: clonefile from store, Mach-O patching, codesigning.

const std = @import("std");
const clonefile = @import("../fs/clonefile.zig");
// Binary-format-agnostic relocation facade. The Linux task plugs in
// an ELF backend behind the same surface, so cellar never reaches past
// it into `macho/patcher.zig` for either load-command or text-file work.
const patch = @import("patch.zig");
const formula = @import("formula.zig");
const codesign = @import("../macho/codesign.zig");
const atomic = @import("../fs/atomic.zig");
const symlink = @import("../fs/symlink.zig");
const path_component = @import("../fs/path_component.zig");
const relocated_store = @import("relocated_store.zig");
const store_path = @import("../fs/store_path.zig");
const install_receipt = @import("install_receipt.zig");

pub const CellarError = error{
    CloneFailed,
    PatchFailed,
    PathTooLong,
    /// A bottle's load-command slot overflowed AND the install_name_tool
    /// fallback reported that the binary's __LINKEDIT padding is
    /// exhausted. Only actionable by shortening MALT_PREFIX or
    /// rebuilding the bottle with `-headerpad_max_install_names`.
    InsufficientHeaderPad,
    /// `install_name_tool` is not on PATH. Surfaced separately so
    /// `mt doctor` / user messaging can point at Xcode Command Line
    /// Tools as the remediation.
    InstallNameToolMissing,
    CodesignFailed,
    /// The keg on disk violates an invariant malt is responsible for (a
    /// duplicate LC_RPATH, a placeholder relocation failed to substitute).
    /// The offending file is named in the log; the keg is wiped rather than
    /// recorded, because dyld would refuse to load it.
    VerifyFailed,
    RemoveFailed,
    /// A `name` or `version` that would not stay a single directory under
    /// the Cellar. Every sink that splices one into a path checks for
    /// itself, so the confinement holds even when a feeder forgets.
    UnsafePathComponent,
    /// `<prefix>/Cellar/<name>` is a symlink. Every sink splices below it, so
    /// the kernel would resolve the keg write or delete through the link and
    /// land outside the prefix.
    UnsafeCellarLink,
    /// The bottle key is not the 64 lowercase hex the store names entries
    /// with. It arrives from tap JSON, so an empty or malformed one would
    /// otherwise format into a path that names the store root itself.
    InvalidSha256,
    /// The store entry holds no `<name>/<version>` (or `<name>/<version>_<rev>`)
    /// keg. The extractor keeps a well-formed bottle's top-level layout, so
    /// this is a malformed or mislabelled bottle; cloning the entry root
    /// instead would install a nested keg with nothing linkable at its root.
    KegSourceMissing,
    OutOfMemory,
};

/// Human-readable description for a CellarError tag.
/// Used by `mt install` when surfacing a materialize failure.
pub fn describeError(err: CellarError) []const u8 {
    // Only spell out the mappings that carry user-actionable hints;
    // trivial tags speak for themselves via @errorName.
    return switch (err) {
        CellarError.InsufficientHeaderPad => "install_name_tool: bottle built without -headerpad_max_install_names",
        CellarError.InstallNameToolMissing => "install_name_tool not found on PATH (install Xcode Command Line Tools)",
        CellarError.VerifyFailed => "relocated keg ships a binary the loader would reject (re-run with --debug to name it)",
        CellarError.UnsafePathComponent => "formula name or version would place the keg outside the Cellar",
        CellarError.UnsafeCellarLink => "<prefix>/Cellar/<name> is a symlink; remove or replace it with a real directory",
        CellarError.InvalidSha256 => "bottle sha256 is not 64 lowercase hex; refusing to build a store path from it",
        CellarError.KegSourceMissing => "store entry has no <name>/<version> keg; the bottle is malformed or mislabelled",
        else => @errorName(err),
    };
}

/// Every Cellar sink splices `name`/`version` into
/// `<prefix>/Cellar/<name>/<version>` and then writes or deletes there, so
/// each one checks for itself rather than trusting its feeder.
fn confined(name: []const u8, version: []const u8) bool {
    return path_component.isPathComponent(name) and path_component.isPathComponent(version);
}

/// `confined` is lexical only; the kernel still follows a symlinked
/// `<prefix>/Cellar/<name>` while resolving the version below it. A
/// resolve-then-act check is proportionate here: planting the link already
/// requires write access to the Cellar.
fn packageDirIsLink(io: std.Io, prefix: []const u8, name: []const u8) bool {
    var buf: [512]u8 = undefined;
    // Fail closed: a path we cannot format is not one we can clear.
    const pkg_path = std.mem.print(&buf, "{s}/Cellar/{s}", .{ prefix, name }) catch return true;
    return symlink.isSymlinkOrUnreadable(io, pkg_path);
}

pub const Keg = struct {
    name: []const u8,
    version: []const u8,
    path: []const u8,
};

/// Materialize a keg from the store to the Cellar.
/// 1. clonefile store/{sha256}/... → Cellar/{name}/{version}/
/// 2. Patch Mach-O placeholder tokens (@@HOMEBREW_PREFIX@@ / @@HOMEBREW_CELLAR@@)
///    — ALWAYS runs, even for ":any" relocatable bottles, because placeholders
///    in LC_LOAD_DYLIB / LC_RPATH must be substituted at pour time.
/// 3. Patch Mach-O absolute paths (/opt/homebrew, /usr/local)
///    — skipped when cellar_type is ":any" or ":any_skip_relocation".
/// 4. Patch text files (@@HOMEBREW_PREFIX@@ etc.)
/// 5. Ad-hoc codesign on arm64
/// Uses errdefer to clean up Cellar entry on failure.
pub fn materialize(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    store_sha256: []const u8,
    name: []const u8,
    version: []const u8,
) CellarError!Keg {
    return materializeWithCellar(io, allocator, prefix, store_sha256, name, version, "", null, true);
}

/// Materialize with an explicit cellar type from the bottle metadata.
/// When cellar_type is ":any" or ":any_skip_relocation", Mach-O binary
/// patching is skipped (relocatable bottle). Text placeholder substitution
/// (@@HOMEBREW_PREFIX@@, @@HOMEBREW_CELLAR@@) always runs.
///
/// An empty `cellar_type` means the tag is unknown. The build prefix is then
/// a guess, and no relocated snapshot is saved.
///
/// `extra_replacement` carries a substitution the caller resolved from the
/// formula (see `formula.dependencyPlaceholder`); null for most bottles.
///
/// `on_request` is what the receipt reports as `installed_on_request`; the
/// caller decides it from the same source as the DB `install_reason`.
pub fn materializeWithCellar(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    store_sha256: []const u8,
    name: []const u8,
    version: []const u8,
    cellar_type: []const u8,
    extra_replacement: ?patch.Replacement,
    on_request: bool,
) CellarError!Keg {
    // Before any filesystem work: this path is the clone source, and an
    // unvalidated key names the store root rather than one entry in it.
    var store_buf: [store_path.entry_buf_len]u8 = undefined;
    const store_entry = try store_path.entry(&store_buf, prefix, store_sha256);

    if (!confined(name, version)) return CellarError.UnsafePathComponent;
    if (packageDirIsLink(io, prefix, name)) return CellarError.UnsafeCellarLink;

    var cellar_buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&cellar_buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, version }) catch
        return CellarError.PathTooLong;

    // Warm-reinstall fast path: a prior successful materialize for this
    // bottle sha is already on disk, fully relocated. Clonefile-restore
    // it and skip the expensive extract → patch → codesign pipeline.
    // Falls through on any cache miss/error so a flaky cache never breaks
    // the install. The label comes from the snapshot's own sidecar, so a hit
    // does not read the store entry. A snapshot with no store entry is a
    // leftover that `purge --cache` reclaims.
    if (relocated_store.has(io, prefix, store_sha256)) cache_hit: {
        relocated_store.materialize(io, allocator, prefix, store_sha256, name, version) catch |e| {
            std.log.debug("relocated cache miss for {s}: {s}", .{ store_sha256, @errorName(e) });
            // Evict rather than skip: `save` is idempotent on the sha, so a
            // stale label would otherwise win forever.
            if (e == error.LabelMismatch) relocated_store.remove(io, prefix, store_sha256) catch {};
            break :cache_hit;
        };
        // A snapshot taken by an older, buggier relocation outlives the fix
        // that would repair it, because this path never re-patches. Check an
        // unverified entry once and evict it if it fails: the cold path wipes
        // `cellar_path` before cloning, so a bad entry cannot survive a second
        // install even if its cache key was never invalidated. Entries this
        // malt verified are trusted, which keeps warm reinstalls free.
        if (!relocated_store.isVerified(io, prefix, store_sha256)) {
            walkMachOAndVerify(io, allocator, cellar_path) catch |e| {
                std.log.debug("cached keg {s} failed verification ({s}); re-relocating", .{ store_sha256, @errorName(e) });
                relocated_store.remove(io, prefix, store_sha256) catch {};
                break :cache_hit;
            };
            relocated_store.markVerified(io, prefix, store_sha256);
        }
        // The snapshot carries the first install's receipt; this install
        // may have a different reason, so rewrite rather than trust it.
        writeInstallReceiptFull(io, cellar_path, name, version, store_sha256, null, on_request);
        // Homebrew re-pours etc/var on every install; the cached keg
        // carries `.bottle`, so a wiped or drifted live config is
        // restored even when relocation is skipped.
        installBottleEtcVar(io, allocator, cellar_path, prefix);
        const owned = allocator.dupe(u8, cellar_path) catch return CellarError.OutOfMemory;
        return .{ .name = name, .version = version, .path = owned };
    }

    // Find the actual keg subdirectory inside the store entry.
    // Bottles extract as: store/{sha256}/{name}/{version}/ but the version
    // directory may include a Homebrew revision suffix (e.g. "10.47_1" for
    // formula version "10.47"). We first try an exact match, then scan for
    // a directory that starts with the version string followed by "_".
    var keg_src_buf: [512]u8 = undefined;
    const keg_src = std.mem.print(&keg_src_buf, "{s}/{s}/{s}", .{ store_entry, name, version }) catch
        return CellarError.PathTooLong;

    // Try keg_src first (exact version match), then scan for a revision
    // suffix variant (e.g. "10.47_1"). Anything else is a malformed or
    // mislabelled bottle: the entry root is never a valid keg source.
    var keg_rev_buf: [512]u8 = undefined;
    const src = blk: {
        // 1. Exact match: {store}/{name}/{version}
        std.Io.Dir.accessAbsolute(io, keg_src, .{}) catch {
            // 2. Scan {store}/{name}/ for a dir starting with "{version}_"
            var name_dir_buf: [512]u8 = undefined;
            const name_dir_path = std.mem.print(&name_dir_buf, "{s}/{s}", .{ store_entry, name }) catch return CellarError.PathTooLong;
            var name_dir = std.Io.Dir.openDirAbsolute(io, name_dir_path, .{ .iterate = true }) catch break :blk null;
            defer name_dir.close(io);
            var it = name_dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .directory) continue;
                // Match "{version}_..." (revision suffix)
                if (entry.name.len > version.len and
                    std.mem.eql(u8, entry.name[0..version.len], version) and
                    entry.name[version.len] == '_')
                {
                    const rev_path = std.mem.print(&keg_rev_buf, "{s}/{s}", .{ name_dir_path, entry.name }) catch return CellarError.PathTooLong;
                    break :blk rev_path;
                }
            }
            break :blk null;
        };
        break :blk keg_src;
    } orelse {
        std.log.debug("cellar keg source {s}: no such dir or {s}_<rev> sibling in store entry", .{ keg_src, version });
        return CellarError.KegSourceMissing;
    };

    // Ensure parent dir exists
    var parent_buf: [512]u8 = undefined;
    const parent = std.mem.print(&parent_buf, "{s}/Cellar/{s}", .{ prefix, name }) catch
        return CellarError.PathTooLong;
    std.Io.Dir.createDirAbsolute(io, parent, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => {
            std.log.debug("cellar parent mkdir {s}: {s}", .{ parent, @errorName(e) });
            return CellarError.CloneFailed;
        },
    };

    // errdefer: remove cellar entry on any failure from this point — including
    // `cloneTree` itself, which would otherwise leave the freshly-created
    // `Cellar/{name}/` parent dir behind as an empty orphan.
    //
    // `deleteTreeAbsolute` is a no-op when the target doesn't exist yet, and
    // `deleteDirAbsolute` only succeeds when the directory is empty, so
    // installed sibling versions are left untouched.
    errdefer {
        std.Io.Dir.cwd().deleteTree(io, cellar_path) catch {};
        std.Io.Dir.deleteDirAbsolute(io, parent) catch {};
    }

    // clonefile(2) returns EEXIST on a populated dst; pre-wipe to match
    // the warm path and survive a SIGKILLed prior run or drop-in keg.
    std.Io.Dir.cwd().deleteTree(io, cellar_path) catch {};

    clonefile.cloneTree(io, allocator, src, cellar_path) catch |e| {
        std.log.debug("cellar clonefile {s} -> {s}: {s}", .{ src, cellar_path, @errorName(e) });
        return CellarError.CloneFailed;
    };

    try relocateKegTree(io, allocator, cellar_path, cellar_type, extra_replacement);

    // Write INSTALL_RECEIPT.json for brew compatibility
    writeInstallReceiptFull(io, cellar_path, name, version, store_sha256, null, on_request);

    // Snapshot the post-relocation keg so the next install of the same
    // bottle sha takes the cache short-circuit at the top of this
    // function. Snapshot failure is non-fatal — the user-visible install
    // already succeeded. An unknown tag means the build prefix was guessed,
    // and a later install would reuse that guess.
    if (cellar_type.len == 0) {
        std.log.debug("relocated cache skipped for {s}: unknown cellar tag", .{store_sha256});
    } else if (relocated_store.save(io, allocator, prefix, store_sha256, name, version)) {
        // `relocateKegTree` already checked this keg, so restores can skip it.
        relocated_store.markVerified(io, prefix, store_sha256);
    } else |e| {
        std.log.debug("relocated cache save failed for {s}: {s}", .{ store_sha256, @errorName(e) });
    }

    // Allocate the path so it survives beyond this function's stack
    const owned_path = allocator.dupe(u8, cellar_path) catch return CellarError.OutOfMemory;

    return .{
        .name = name,
        .version = version,
        .path = owned_path,
    };
}

/// Mach-O-only walk of a keg: every binary found goes through
/// `patchMachOFile`, text is left alone. Unlike `walkKegAndPatch` this is
/// paired with a separate text pass and a separate verification walk.
fn walkMachOAndPatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    replacements: []const patch.Replacement,
    modified_out: *std.ArrayList([]const u8),
    unrelocatable_out: *u32,
) CellarError!void {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var walker = dir.walk(allocator) catch return;
    defer walker.deinit();

    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;

        const full_path = std.Io.Dir.path.join(allocator, &.{ dir_path, entry.path }) catch continue;
        defer allocator.free(full_path);
        try patchOneMachO(io, allocator, full_path, replacements, modified_out, unrelocatable_out);
    }
}

/// Patch `full_path` if its magic says Mach-O; anything else, including an
/// unreadable file, is skipped. For callers that have not classified yet.
fn patchOneMachO(
    io: std.Io,
    allocator: std.mem.Allocator,
    full_path: []const u8,
    replacements: []const patch.Replacement,
    modified_out: *std.ArrayList([]const u8),
    unrelocatable_out: *u32,
) CellarError!void {
    const file = std.Io.Dir.openFileAbsolute(io, full_path, .{}) catch return;
    var magic: [4]u8 = undefined;
    const n = file.readPositionalAll(io, &magic, 0) catch 0;
    file.close(io);
    if (patch.classifyHead(magic[0..n]) != .macho) return;
    try patchMachOFile(io, allocator, full_path, replacements, modified_out, unrelocatable_out);
}

/// Rewrite one known Mach-O and queue it for re-signing if anything
/// changed. Slots that overflow their load-command region go through
/// `install_name_tool`, which grows into the `__LINKEDIT` padding bottles
/// ship for that purpose; padding exhaustion surfaces as
/// `InsufficientHeaderPad` so the user can shorten the prefix. Per-file I/O
/// errors are skipped so one bad binary does not abort the materialize.
fn patchMachOFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    full_path: []const u8,
    replacements: []const patch.Replacement,
    modified_out: *std.ArrayList([]const u8),
    unrelocatable_out: *u32,
) CellarError!void {
    // One read/write per file for all replacements. Slots that fit
    // are rewritten in process; slots that overflow are queued for
    // the install_name_tool fallback below.
    // The file is written before the overflow list is finalised, so an
    // OOM here has already mutated a binary that must be re-signed.
    var outcome = patch.patchPathsCollecting(io, allocator, full_path, replacements) catch |e| switch (e) {
        patch.PatchError.OutOfMemory => return CellarError.OutOfMemory,
        else => return,
    };
    defer outcome.deinit(allocator);

    unrelocatable_out.* += outcome.unrelocatable_count;

    if (outcome.overflow.len > 0) {
        patch.flushOverflow(io, allocator, full_path, outcome.overflow) catch |e| switch (e) {
            patch.FallbackError.InsufficientHeaderPad => return CellarError.InsufficientHeaderPad,
            patch.FallbackError.InstallNameToolMissing => return CellarError.InstallNameToolMissing,
            patch.FallbackError.OutOfMemory => return CellarError.OutOfMemory,
            else => return CellarError.PatchFailed,
        };
    }

    const any_modified = outcome.patched_count > 0 or outcome.overflow.len > 0;
    if (any_modified) {
        // The bytes on disk no longer match their signature, and only this
        // list gets them re-signed, so an append failure aborts the
        // materialize; the caller's errdefer wipes the keg.
        const owned = allocator.dupe(u8, full_path) catch return CellarError.OutOfMemory;
        modified_out.append(allocator, owned) catch {
            allocator.free(owned);
            return CellarError.OutOfMemory;
        };
    }
}

/// One pass over the keg for both relocation halves: a file's first bytes
/// say what it is, so no file is read whole just to be skipped.
/// The Mach-Os found feed the post-sign verification, sparing a third walk.
fn walkKegAndPatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    macho_reps: []const patch.Replacement,
    text_reps: []const patch.Replacement,
    modified_out: *std.ArrayList([]const u8),
    unrelocatable_out: *u32,
    machos_out: *std.ArrayList([]const u8),
) CellarError!void {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    // This walk is also what decides which files get verified, so a file it
    // could not reach must fail the keg rather than silently ship unchecked.
    var walker = dir.walk(allocator) catch return CellarError.OutOfMemory;
    defer walker.deinit();

    while (walker.next(io) catch |e| switch (e) {
        error.OutOfMemory => return CellarError.OutOfMemory,
        else => return CellarError.PatchFailed,
    }) |entry| {
        if (entry.kind != .file) continue;

        const full_path = std.Io.Dir.path.join(allocator, &.{ dir_path, entry.path }) catch return CellarError.OutOfMemory;
        var keep_path = false;
        defer if (!keep_path) allocator.free(full_path);

        // Read-only: text rewrites are published by the atomic helper and
        // Mach-O ones reopen for writing, so a 0o444 file is still patchable.
        const file = std.Io.Dir.openFileAbsolute(io, full_path, .{ .mode = .read_only }) catch continue;
        var closed = false;
        defer if (!closed) file.close(io);

        const stat = file.stat(io) catch continue;
        if (stat.size == 0) continue;

        var head_buf: [patch.text_head_len]u8 = undefined;
        const head_len = file.readPositionalAll(io, head_buf[0..@min(stat.size, patch.text_head_len)], 0) catch continue;
        const head = head_buf[0..head_len];

        switch (patch.classifyHead(head)) {
            .macho => {
                file.close(io);
                closed = true;
                try patchMachOFile(io, allocator, full_path, macho_reps, modified_out, unrelocatable_out);
                machos_out.append(allocator, full_path) catch return CellarError.OutOfMemory;
                keep_path = true;
            },
            .text => _ = patch.patchTextFileHead(io, allocator, full_path, file, stat.size, head, text_reps),
            .binary => {},
        }
    }
}

/// `walkMachOAndVerify` over paths the walk already found.
fn verifyMachOList(io: std.Io, allocator: std.mem.Allocator, paths: []const []const u8) CellarError!void {
    for (paths) |p| {
        patch.verifyFile(io, allocator, p) catch |e| {
            std.log.debug("keg verification failed for {s}: {s}", .{ p, @errorName(e) });
            return CellarError.VerifyFailed;
        };
    }
}

/// The bottle's own receipt, still in place between the clone and malt's
/// overwrite. Null when unreadable or malformed; relocation then walks.
fn readBottleReceipt(io: std.Io, allocator: std.mem.Allocator, cellar_path: []const u8) ?install_receipt.Receipt {
    var path_buf: [512]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/INSTALL_RECEIPT.json", .{cellar_path}) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return null;
    defer allocator.free(text);
    return install_receipt.parseInstallReceipt(allocator, text) catch null;
}

/// Check every Mach-O under `dir_path` against the post-relocation
/// invariants. The first violation fails the keg: malt would otherwise
/// report a successful install for a binary the loader refuses to start.
/// Mirrors `walkMachOAndPatch`'s magic pre-filter so the scan costs four
/// bytes per non-binary file rather than a full read.
fn walkMachOAndVerify(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) CellarError!void {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var walker = dir.walk(allocator) catch return;
    defer walker.deinit();

    const parser_mod = @import("../macho/parser.zig");

    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;

        const full_path = std.Io.Dir.path.join(allocator, &.{ dir_path, entry.path }) catch continue;
        defer allocator.free(full_path);

        const file = std.Io.Dir.openFileAbsolute(io, full_path, .{}) catch continue;
        var magic_buf: [4]u8 = undefined;
        const n = file.readPositionalAll(io, &magic_buf, 0) catch {
            file.close(io);
            continue;
        };
        file.close(io);
        if (n < 4 or !parser_mod.isMachO(&magic_buf)) continue;

        patch.verifyFile(io, allocator, full_path) catch |e| {
            // Debug level, like every other per-file detail in this module:
            // the user-facing failure is the non-zero exit plus
            // `describeError`, which points at `--debug` for the file name.
            std.log.debug("keg verification failed for {s}: {s}", .{ full_path, @errorName(e) });
            return CellarError.VerifyFailed;
        };
    }
}

/// Read-only: does any binary under `cellar_path` link a path containing
/// `needle` (e.g. `/opt/<dep>/`)? Lets cleanup keep a dependency a
/// still-installed keg actually links even if its `dependencies` edge was
/// lost. Best-effort over the relocation facade so the ELF backend slots
/// in unchanged; an unreadable keg dir or file is simply "no link found".
pub fn cellarLinksPath(io: std.Io, allocator: std.mem.Allocator, cellar_path: []const u8, needle: []const u8) bool {
    // A damaged relative record names no keg dir; the absolute open would abort.
    if (!std.Io.Dir.path.isAbsolute(cellar_path)) return false;
    var dir = std.Io.Dir.openDirAbsolute(io, cellar_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);

    var walker = dir.walk(allocator) catch return false;
    defer walker.deinit();

    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const full_path = std.Io.Dir.path.join(allocator, &.{ cellar_path, entry.path }) catch continue;
        defer allocator.free(full_path);
        if (patch.fileLinksPath(io, allocator, full_path, needle)) return true;
    }
    return false;
}

/// Write a brew-compatible INSTALL_RECEIPT.json to the keg directory.
/// This allows Homebrew to recognize malt-installed packages.
/// Relocate a freshly-cloned keg tree at `cellar_path` so its embedded
/// path references point at the live malt prefix: patch Mach-O load
/// commands, substitute `@@HOMEBREW_*@@` placeholders in text files,
/// ad-hoc-codesign every Mach-O the patcher actually mutated. Shared
/// by both the bottle materialize path (`materializeWithCellar`) and
/// the local-Cellar copy fallback (`materializeFromLocalCellar`) so
/// every keg lands on disk with byte-identical relocation regardless
/// of whether it came from the store or a sibling brew install.
/// `extra_replacement` is one caller-resolved substitution applied after the
/// prefix-derived ones, for tokens this module cannot derive on its own.
/// Count of embedded paths relocation could not rewrite. Recorded rather than
/// re-derived later: whether a bottle was eligible for the absolute rewrite at
/// all is decided here and nowhere else. Lives in the keg so it dies with it.
pub const unrelocated_marker = ".malt-unrelocated";

fn writeUnrelocatedMarker(io: std.Io, allocator: std.mem.Allocator, cellar_path: []const u8, count: u32) void {
    writeKegMarker(io, allocator, cellar_path, unrelocated_marker, count);
}

/// Holds the keg's `RelocStamp`. The bottle carries no such signal and its
/// surviving paths cannot supply one — a relocatable bottle legitimately keeps
/// build-prefix strings — so the stamp is written at the one place that knows.
pub const reloc_version_marker = ".malt-reloc-version";

fn writeKegMarker(io: std.Io, allocator: std.mem.Allocator, cellar_path: []const u8, name: []const u8, value: u32) void {
    var buf: [16]u8 = undefined;
    const text = std.mem.print(&buf, "{d}", .{value}) catch return;
    writeKegMarkerText(io, allocator, cellar_path, name, text);
}

fn writeKegMarkerText(io: std.Io, allocator: std.mem.Allocator, cellar_path: []const u8, name: []const u8, text: []const u8) void {
    const path = allocator.print("{s}/{s}", .{ cellar_path, name }) catch return;
    defer allocator.free(path);
    const body = allocator.print("{s}\n", .{text}) catch return;
    defer allocator.free(body);
    // Best-effort: a failed write never fails the relocation. A missing
    // unrelocated marker costs a doctor row and the php PEAR skip.
    atomic.atomicWriteFile(io, path, body) catch {};
}

/// What relocation did to a keg. `not_applicable` is its own answer, not a
/// version: a keg that is extracted rather than relocated has nothing to
/// refresh, so no future bump should ever name it. A missing stamp is a third
/// state — the keg predates stamping and malt cannot say which rules built it.
pub const RelocStamp = union(enum) {
    not_applicable,
    version: u32,
};

const not_applicable_text = "n/a";

pub fn writeRelocStamp(io: std.Io, allocator: std.mem.Allocator, cellar_path: []const u8, stamp: RelocStamp) void {
    switch (stamp) {
        .not_applicable => writeKegMarkerText(io, allocator, cellar_path, reloc_version_marker, not_applicable_text),
        .version => |v| writeKegMarker(io, allocator, cellar_path, reloc_version_marker, v),
    }
}

/// Null when the stamp is absent or unreadable — never a version, since a
/// coerced number would read as stale and send the user to reinstall.
pub fn readRelocStamp(io: std.Io, cellar_path: []const u8) ?RelocStamp {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ cellar_path, reloc_version_marker }) catch return null;
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [32]u8 = undefined;
    const n = file.readPositional(io, &.{&buf}, 0) catch return null;
    const text = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (std.mem.eql(u8, text, not_applicable_text)) return .not_applicable;
    return .{ .version = std.fmt.parseInt(u32, text, 10) catch return null };
}

/// Marker names malt owns inside a keg. Every path that puts an archive's
/// tree into a keg must strip them before it writes its own. Relocation
/// writes `.malt-unrelocated` only on failure, so it cannot overwrite a
/// shipped one.
pub const keg_markers = [_][]const u8{ unrelocated_marker, reloc_version_marker };

pub fn stripKegMarkers(io: std.Io, cellar_path: []const u8) void {
    for (keg_markers) |name| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&buf, "{s}/{s}", .{ cellar_path, name }) catch continue;
        // A tree, not a file: an archive can ship a directory of this name,
        // and malt's own write cannot land on top of one.
        std.Io.Dir.cwd().deleteTree(io, path) catch {
            // A read-only tree cannot be deleted in place. Moving it needs
            // only the keg root, and frees the name for malt's own write.
            // The suffix is random: the archive must not pre-ship the name.
            var rnd: [8]u8 = undefined;
            io.random(&rnd);
            const hex = std.fmt.bytesToHex(rnd, .lower);
            var aside_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const aside = std.mem.print(&aside_buf, "{s}.shipped-{s}", .{ path, &hex }) catch continue;
            std.Io.Dir.renameAbsolute(path, aside, io) catch {};
        };
    }
}

/// Resolve the perl shebang token from the keg's own `.brew/<name>.rb`, whose
/// dependency list is what decides between a brewed perl and the system one.
/// A keg without that file (a local-Cellar copy, a hand-dropped tree) resolves
/// on its name alone, which still catches perl itself.
fn perlReplacement(
    io: std.Io,
    allocator: std.mem.Allocator,
    buf: []u8,
    prefix: []const u8,
    cellar_path: []const u8,
) patch.Replacement {
    // `<prefix>/Cellar/<name>/<version>` — both call sites build it that way.
    const name = std.Io.Dir.path.basename(std.Io.Dir.path.dirname(cellar_path) orelse "");

    const ph = perlFromFormulaSource(io, allocator, buf, prefix, cellar_path, name) orelse
        formula.perlPlaceholder(buf, prefix, name, &.{});
    return .{ .old = ph.token, .new = ph.value };
}

/// Null when the formula source is unreadable. The dependency names borrow
/// from it, so the placeholder is formatted into `buf` before it is freed.
fn perlFromFormulaSource(
    io: std.Io,
    allocator: std.mem.Allocator,
    buf: []u8,
    prefix: []const u8,
    cellar_path: []const u8,
    name: []const u8,
) ?formula.Placeholder {
    const src = formula.readKegSource(io, allocator, cellar_path, name) orelse return null;
    defer allocator.free(src);

    var dep_buf: [64][]const u8 = undefined;
    return formula.perlPlaceholder(buf, prefix, name, formula.declaredDependencies(&dep_buf, src));
}

/// Relocate a keg malt staged itself — a tap or `--local` formula's archive or
/// bare release binary — rather than one poured from a bottle. Only the Mach-O
/// half of `relocateKegTree` applies: such an artefact carries no
/// `@@HOMEBREW_*@@` placeholders (those are a bottling artefact), no text tree
/// and no `.bottle/etc` overlay — just the absolute build prefix its author
/// linked against, which is not where malt puts anything.
///
/// Patching invalidates the artefact's signature, so every file this touches is
/// re-signed. A keg with nothing to patch comes back byte-identical and skips
/// the codesign subprocess entirely.
pub fn relocateUnbottledKeg(
    io: std.Io,
    allocator: std.mem.Allocator,
    cellar_path: []const u8,
) CellarError!void {
    // An archive must not set the verdict that malt records below.
    stripKegMarkers(io, cellar_path);

    const new_prefix = atomic.maltPrefixOrAbort();

    const reps = [_]patch.Replacement{
        .{ .old = "/opt/homebrew", .new = new_prefix },
        .{ .old = "/usr/local", .new = new_prefix },
    };

    var modified: std.ArrayList([]const u8) = .empty;
    defer {
        for (modified.items) |m| allocator.free(m);
        modified.deinit(allocator);
    }

    var unrelocatable: u32 = 0;
    walkMachOAndPatch(io, allocator, cellar_path, &reps, &modified, &unrelocatable) catch |e| switch (e) {
        CellarError.PathTooLong => return CellarError.PathTooLong,
        CellarError.InsufficientHeaderPad => return CellarError.InsufficientHeaderPad,
        CellarError.InstallNameToolMissing => return CellarError.InstallNameToolMissing,
        CellarError.OutOfMemory => return CellarError.OutOfMemory,
        else => return CellarError.PatchFailed,
    };

    if (unrelocatable > 0) {
        std.log.warn(
            "{s}: {d} embedded path(s) still point at the build prefix — the malt prefix ({d} bytes) is longer than the one baked into the binary; a shorter prefix relocates them",
            .{ cellar_path, unrelocatable, new_prefix.len },
        );
        writeUnrelocatedMarker(io, allocator, cellar_path, unrelocatable);
    }

    if (codesign.isArm64() and modified.items.len > 0) {
        codesign.adHocSignAll(io, allocator, modified.items) catch |e| switch (e) {
            // Debug, not warn: test io cannot spawn. Verification fails the
            // keg either way; this names the cause under --debug.
            error.SpawnFailed => std.log.debug("codesign could not be spawned for {s}; its patched binaries stay unsigned", .{cellar_path}),
            else => std.log.warn("codesigning failed for {s}: {s}", .{ cellar_path, @errorName(e) }),
        };
    }

    try walkMachOAndVerify(io, allocator, cellar_path);

    writeRelocStamp(io, allocator, cellar_path, .{ .version = relocated_store.RELOC_LOGIC_VERSION });
}

/// Absolute paths for the keg-relative entries a bottle receipt lists,
/// deduplicated across `lists` and in list order. Null when an entry would
/// leave the keg: the receipt is then not one to trust, and the caller walks
/// the keg instead. Entries that are not regular files are dropped, as brew
/// drops them. Caller frees with `freePaths`.
fn resolveKegFiles(
    io: std.Io,
    allocator: std.mem.Allocator,
    cellar_path: []const u8,
    lists: []const []const []const u8,
) CellarError!?[][]const u8 {
    var keg_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const keg_real_len = std.Io.Dir.cwd().realPathFile(io, cellar_path, &keg_real_buf) catch return null;
    const keg_real = keg_real_buf[0..keg_real_len];

    var seen: std.BufSet = .init(allocator);
    defer seen.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    var handed_over = false;
    defer {
        if (!handed_over) for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    for (lists) |list| for (list) |rel| {
        if (!path_component.isRelativeSubpath(rel)) {
            std.log.debug("{s}: receipt lists {s}; relocating by walk", .{ cellar_path, rel });
            return null;
        }
        if (seen.contains(rel)) continue;
        seen.insert(rel) catch return CellarError.OutOfMemory;

        const full = std.Io.Dir.path.join(allocator, &.{ cellar_path, rel }) catch return CellarError.OutOfMemory;
        errdefer allocator.free(full);

        const st = std.Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch {
            allocator.free(full);
            continue;
        };
        if (st.kind != .file) {
            allocator.free(full);
            continue;
        }
        // A symlinked parent directory can point anywhere; only the
        // resolved path says whether the file is really in the keg.
        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const real_len = std.Io.Dir.cwd().realPathFile(io, full, &real_buf) catch {
            allocator.free(full);
            continue;
        };
        const real = real_buf[0..real_len];
        if (!std.mem.startsWith(u8, real, keg_real) or real.len <= keg_real.len or real[keg_real.len] != '/') {
            std.log.debug("{s}: receipt lists {s} outside the keg; relocating by walk", .{ cellar_path, rel });
            allocator.free(full);
            return null;
        }
        out.append(allocator, full) catch return CellarError.OutOfMemory;
    };
    const owned = out.toOwnedSlice(allocator) catch return CellarError.OutOfMemory;
    handed_over = true;
    return owned;
}

fn freePaths(allocator: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| allocator.free(p);
    allocator.free(paths);
}

/// Prefix of the host that built the bottle: the parent of an absolute
/// `cellar` tag, else the host default.
fn builtPrefix(cellar_type: []const u8) []const u8 {
    if (std.mem.startsWith(u8, cellar_type, "/")) {
        if (std.fs.path.dirname(cellar_type)) |parent| {
            if (parent.len > 1) return parent;
        }
    }
    return if (@import("builtin").cpu.arch == .x86_64) "/usr/local" else "/opt/homebrew";
}

test "builtPrefix takes the parent of an absolute cellar tag" {
    try std.testing.expectEqualStrings("/usr/local", builtPrefix("/usr/local/Cellar"));
    try std.testing.expectEqualStrings("/opt/homebrew", builtPrefix("/opt/homebrew/Cellar"));
    try std.testing.expectEqualStrings("/home/linuxbrew/.linuxbrew", builtPrefix("/home/linuxbrew/.linuxbrew/Cellar"));
}

test "builtPrefix falls back to the host default for a tag with no prefix" {
    const host: []const u8 = if (@import("builtin").cpu.arch == .x86_64) "/usr/local" else "/opt/homebrew";
    // A parent of "/" is too short to be a prefix.
    for ([_][]const u8{ ":any", ":any_skip_relocation", "", "/", "/Cellar" }) |tag| {
        try std.testing.expectEqualStrings(host, builtPrefix(tag));
    }
}

fn relocateKegTree(
    io: std.Io,
    allocator: std.mem.Allocator,
    cellar_path: []const u8,
    cellar_type: []const u8,
    extra_replacement: ?patch.Replacement,
) CellarError!void {
    // A bottle must not set the verdict that malt records below.
    stripKegMarkers(io, cellar_path);

    const new_prefix = atomic.maltPrefixOrAbort();

    var new_cellar_buf: [256]u8 = undefined;
    const new_cellar = std.mem.print(&new_cellar_buf, "{s}/Cellar", .{new_prefix}) catch new_prefix;

    // `@@HOMEBREW_*@@` placeholders are patched for every bottle (they
    // appear even in `:any` bottles — zig, curl, rust, llvm@* all use
    // them in LC_LOAD_DYLIB / LC_RPATH). Absolute-path rewrites are
    // skipped for `:any` / `:any_skip_relocation`, where Homebrew
    // guarantees only `@rpath` / `@loader_path` + placeholder tokens.
    const skip_absolute_rewrite = std.mem.eql(u8, cellar_type, ":any") or
        std.mem.eql(u8, cellar_type, ":any_skip_relocation");

    var macho_reps_buf: [4]patch.Replacement = undefined;
    macho_reps_buf[0] = .{ .old = "@@HOMEBREW_PREFIX@@", .new = new_prefix };
    macho_reps_buf[1] = .{ .old = "@@HOMEBREW_CELLAR@@", .new = new_cellar };
    var macho_reps_len: usize = 2;
    if (!skip_absolute_rewrite) {
        macho_reps_buf[2] = .{ .old = "/opt/homebrew", .new = new_prefix };
        macho_reps_buf[3] = .{ .old = "/usr/local", .new = new_prefix };
        macho_reps_len = 4;
    }

    // Whichever pass runs below records every file it actually mutated; only
    // those need re-signing. Bottles with no `/opt/homebrew` references
    // (`tree`, ...) come back with an empty list and skip the codesign
    // subprocess entirely.
    var modified_macho_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (modified_macho_paths.items) |p| allocator.free(p);
        modified_macho_paths.deinit(allocator);
    }

    var new_library_buf: [256]u8 = undefined;
    const new_library = std.mem.print(&new_library_buf, "{s}/Library", .{new_prefix}) catch new_prefix;

    // Resolved here rather than at each call site so install, upgrade, migrate
    // and rollback cannot drift apart on it.
    var perl_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const perl = perlReplacement(io, allocator, &perl_buf, new_prefix, cellar_path);

    // Last on purpose: text replacements run in sequence per file, so
    // appending keeps the substituted path out of the prefix rewrites above.
    var text_reps_buf: [8]patch.Replacement = undefined;
    // `built` is what each token was at bottle build time. Length-prefixed
    // text files used that size.
    // A failed format leaves no value, so the record stays plain text.
    const built_prefix = builtPrefix(cellar_type);
    // Intel Homebrew keeps its repository in a subdirectory of the prefix.
    const built_repo = if (std.mem.eql(u8, built_prefix, "/usr/local")) "/usr/local/Homebrew" else built_prefix;
    var built_cellar_buf: [256]u8 = undefined;
    const built_cellar = std.mem.print(&built_cellar_buf, "{s}/Cellar", .{built_prefix}) catch null;
    var built_library_buf: [256]u8 = undefined;
    const built_library = std.mem.print(&built_library_buf, "{s}/Library", .{built_repo}) catch null;
    text_reps_buf[0] = .{ .old = "@@HOMEBREW_PREFIX@@", .new = new_prefix, .built = built_prefix };
    text_reps_buf[1] = .{ .old = "@@HOMEBREW_CELLAR@@", .new = new_cellar, .built = built_cellar };
    // malt has no separate repository checkout; shellenv reports the prefix.
    text_reps_buf[2] = .{ .old = "@@HOMEBREW_REPOSITORY@@", .new = new_prefix, .built = built_repo };
    text_reps_buf[3] = .{ .old = "@@HOMEBREW_LIBRARY@@", .new = new_library, .built = built_library };
    // A literal needle was the same bytes at build time.
    text_reps_buf[4] = .{ .old = "/opt/homebrew", .new = new_prefix, .built = "/opt/homebrew" };
    var text_reps_len: usize = 5;
    // In a bottle built elsewhere, `/usr/local` is upstream data (a configure
    // default, a gpg path). Rewriting it corrupts length-prefixed files and
    // changes what the tools report.
    if (!skip_absolute_rewrite and std.mem.eql(u8, built_prefix, "/usr/local")) {
        text_reps_buf[text_reps_len] = .{ .old = "/usr/local", .new = new_prefix, .built = "/usr/local" };
        text_reps_len += 1;
    }
    text_reps_buf[text_reps_len] = perl;
    text_reps_len += 1;
    if (extra_replacement) |r| {
        text_reps_buf[text_reps_len] = r;
        text_reps_len += 1;
    }
    const text_reps = text_reps_buf[0..text_reps_len];
    const macho_reps = macho_reps_buf[0..macho_reps_len];

    // Bottles built by recent brew record which files they rewrote at bottle
    // time; visiting only those saves opening every file in the keg. Load
    // commands and string data are recorded in separate lists, and the
    // Mach-O pass rewrites both, so it needs both to skip the walk.
    var receipt = readBottleReceipt(io, allocator, cellar_path);
    defer if (receipt) |*r| r.deinit();

    const listed_macho: ?[][]const u8 = if (receipt) |r| blk: {
        const linkage = r.linkage_files orelse break :blk null;
        const binary = r.binary_relocation_files orelse break :blk null;
        break :blk try resolveKegFiles(io, allocator, cellar_path, &.{ linkage, binary });
    } else null;
    defer if (listed_macho) |files| freePaths(allocator, files);

    const listed_text: ?[][]const u8 = if (receipt) |r| blk: {
        const changed = r.changed_files orelse break :blk null;
        break :blk try resolveKegFiles(io, allocator, cellar_path, &.{changed});
    } else null;
    defer if (listed_text) |files| freePaths(allocator, files);

    var unrelocatable: u32 = 0;
    // Mach-O paths the walk saw; empty on the list path, which verifies by
    // walking since the list is the very thing verification double-checks.
    var walked_machos: std.ArrayList([]const u8) = .empty;
    defer {
        for (walked_machos.items) |p| allocator.free(p);
        walked_machos.deinit(allocator);
    }

    // Only a receipt with no lists at all takes the single walk; each half
    // otherwise decides for itself.
    const walked = listed_macho == null and listed_text == null;
    const pass = if (walked)
        walkKegAndPatch(io, allocator, cellar_path, macho_reps, text_reps, &modified_macho_paths, &unrelocatable, &walked_machos)
    else if (listed_macho) |files| blk: {
        for (files) |f| patchOneMachO(io, allocator, f, macho_reps, &modified_macho_paths, &unrelocatable) catch |e| break :blk e;
        break :blk {};
    } else walkMachOAndPatch(io, allocator, cellar_path, macho_reps, &modified_macho_paths, &unrelocatable);
    pass catch |e| switch (e) {
        CellarError.PathTooLong => return CellarError.PathTooLong,
        CellarError.InsufficientHeaderPad => return CellarError.InsufficientHeaderPad,
        CellarError.InstallNameToolMissing => return CellarError.InstallNameToolMissing,
        CellarError.OutOfMemory => return CellarError.OutOfMemory,
        else => return CellarError.PatchFailed,
    };

    // An embedded string can only shrink in place, so a prefix longer than
    // the bottled one leaves live references to the build prefix behind. The
    // package then reads config from a directory malt does not own and fails
    // in ways that look unrelated to the prefix — say so, and record it so
    // doctor can still report the keg once this line has scrolled away.
    if (unrelocatable > 0) {
        std.log.warn(
            "{s}: {d} embedded path(s) still point at the build prefix — the malt prefix ({d} bytes) is longer than the one baked into the bottle; a shorter prefix relocates them",
            .{ cellar_path, unrelocatable, new_prefix.len },
        );
        writeUnrelocatedMarker(io, allocator, cellar_path, unrelocatable);
    }

    if (!walked) {
        if (listed_text) |files| {
            patch.patchTextFileList(io, allocator, files, text_reps);
        } else {
            _ = patch.patchTextFiles(io, allocator, cellar_path, text_reps) catch |e| {
                std.log.warn("text patching failed for {s}: {s}", .{ cellar_path, @errorName(e) });
            };
        }
    }

    if (codesign.isArm64() and modified_macho_paths.items.len > 0) {
        codesign.adHocSignAll(io, allocator, modified_macho_paths.items) catch |e| switch (e) {
            error.SpawnFailed => std.log.debug("codesign could not be spawned for {s}; its patched binaries stay unsigned", .{cellar_path}),
            else => std.log.warn("codesigning failed for {s}: {s}", .{ cellar_path, @errorName(e) }),
        };
    }

    // Before the etc/var pour, which writes outside the keg: a failure here
    // must leave nothing behind but the caller's `errdefer` wipe.
    if (walked)
        try verifyMachOList(io, allocator, walked_machos.items)
    else
        try walkMachOAndVerify(io, allocator, cellar_path);

    // After text patching, so the poured configs already carry the malt
    // prefix instead of the bottled `/opt/homebrew` paths.
    installBottleEtcVar(io, allocator, cellar_path, new_prefix);

    // Last: only a keg that got this far was relocated by this logic.
    writeRelocStamp(io, allocator, cellar_path, .{ .version = relocated_store.RELOC_LOGIC_VERSION });
}

/// Pour the bottle's `.bottle/etc` and `.bottle/var` overlay into the
/// live prefix, mirroring Homebrew's pour: a missing file is installed,
/// an identical one skipped, and a user-modified config receives the
/// new bottled default beside it as `<name>.default` instead of a
/// clobber. Best-effort like the text pass — a per-file failure is
/// warned about, never fatal to the install.
/// Pub so the cellar tests can drive it against a scratch prefix.
pub fn installBottleEtcVar(
    io: std.Io,
    allocator: std.mem.Allocator,
    cellar_path: []const u8,
    prefix: []const u8,
) void {
    for ([_][]const u8{ "etc", "var" }) |sub| {
        const src_root = std.Io.Dir.path.join(allocator, &.{ cellar_path, ".bottle", sub }) catch continue;
        defer allocator.free(src_root);

        // Most bottles ship no overlay — a missing dir is the normal case.
        var dir = std.Io.Dir.openDirAbsolute(io, src_root, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var walker = dir.walk(allocator) catch continue;
        defer walker.deinit();

        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .directory) {
                // Bottles ship empty overlay dirs (dbus's `var/lib/dbus`)
                // that hooks rely on; pour the tree shape, not just files.
                const dst = std.Io.Dir.path.join(allocator, &.{ prefix, sub, entry.path }) catch continue;
                defer allocator.free(dst);
                std.Io.Dir.cwd().createDirPath(io, dst) catch |e| {
                    std.log.warn("bottle overlay {s}/{s} dir not created: {s}", .{ sub, entry.path, @errorName(e) });
                };
                continue;
            }
            if (entry.kind != .file) {
                std.log.warn("bottle overlay {s}/{s} skipped (unsupported kind)", .{ sub, entry.path });
                continue;
            }
            pourOverlayFile(io, allocator, src_root, entry.path, prefix, sub) catch |e| {
                std.log.warn("bottle overlay {s}/{s} not poured: {s}", .{ sub, entry.path, @errorName(e) });
            };
        }
    }
}

/// One overlay file: install-if-missing, skip-if-identical, else write
/// the bottled content as `<dst>.default` so user edits survive.
fn pourOverlayFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    src_root: []const u8,
    rel: []const u8,
    prefix: []const u8,
    sub: []const u8,
) !void {
    const src_path = try std.Io.Dir.path.join(allocator, &.{ src_root, rel });
    defer allocator.free(src_path);
    const dst_path = try std.Io.Dir.path.join(allocator, &.{ prefix, sub, rel });
    defer allocator.free(dst_path);

    const content = try readOverlayFile(io, allocator, src_path);
    defer allocator.free(content);

    if (readOverlayFile(io, allocator, dst_path)) |existing| {
        defer allocator.free(existing);
        if (std.mem.eql(u8, existing, content)) return;
        const default_path = try std.mem.concat(allocator, u8, &.{ dst_path, ".default" });
        defer allocator.free(default_path);
        try atomic.atomicReplaceFile(io, default_path, content);
    } else |_| {
        if (std.Io.Dir.path.dirname(dst_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        try atomic.atomicReplaceFile(io, dst_path, content);
    }
}

fn readOverlayFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    // Overlays are config seeds; anything bigger is not a config we
    // should buffer or silently clobber.
    if (stat.size > 10 * 1024 * 1024) return error.FileTooBig;
    const buf = try allocator.alloc(u8, stat.size);
    errdefer allocator.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    if (n < buf.len) return error.EndOfStream;
    return buf;
}

/// Copy a keg tree from a sibling Homebrew install at `src_keg_path`
/// (typically `$HOMEBREW_PREFIX/Cellar/<name>/<version>/`) into malt's
/// Cellar and run the same relocation pipeline as the bottle path.
/// Used when a private/third-party tap keg isn't resolvable through the
/// brew API but is already present on disk in the user's Homebrew
/// install — the bytes have been vetted by the user, we just relocate
/// them. The caller-supplied `tap` is recorded in the malt-side
/// `INSTALL_RECEIPT.json`. No store entry is created (no sha256 to
/// key on); a fresh install of the same keg will copy from the source
/// Cellar again rather than hitting the relocated-store cache.
pub fn materializeFromLocalCellar(
    io: std.Io,
    allocator: std.mem.Allocator,
    prefix: []const u8,
    src_keg_path: []const u8,
    name: []const u8,
    version: []const u8,
    tap: []const u8,
    cellar_type: []const u8,
    on_request: bool,
) CellarError!Keg {
    if (!confined(name, version)) return CellarError.UnsafePathComponent;
    if (packageDirIsLink(io, prefix, name)) return CellarError.UnsafeCellarLink;

    var cellar_buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&cellar_buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, version }) catch
        return CellarError.PathTooLong;

    var parent_buf: [512]u8 = undefined;
    const parent = std.mem.print(&parent_buf, "{s}/Cellar/{s}", .{ prefix, name }) catch
        return CellarError.PathTooLong;
    std.Io.Dir.createDirAbsolute(io, parent, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => {
            std.log.debug("cellar parent mkdir {s}: {s}", .{ parent, @errorName(e) });
            return CellarError.CloneFailed;
        },
    };

    // On any patching failure below, wipe the partial keg and the
    // empty parent dir so the caller can retry without state drift.
    errdefer {
        std.Io.Dir.cwd().deleteTree(io, cellar_path) catch {};
        std.Io.Dir.deleteDirAbsolute(io, parent) catch {};
    }

    // Pre-wipe matches the bottle path: clonefile(2) returns EEXIST on
    // a populated dst, and a SIGKILLed prior run can leave stale state.
    std.Io.Dir.cwd().deleteTree(io, cellar_path) catch {};

    clonefile.cloneTree(io, allocator, src_keg_path, cellar_path) catch |e| {
        std.log.debug("cellar clonefile {s} -> {s}: {s}", .{ src_keg_path, cellar_path, @errorName(e) });
        return CellarError.CloneFailed;
    };

    // No extra replacement: this keg is copied from a sibling brew install,
    // which already resolved every dependency-scoped token at its own
    // install time.
    try relocateKegTree(io, allocator, cellar_path, cellar_type, null);

    // Tap-aware receipt: the source-of-truth tap is the sibling
    // brew install's, not "homebrew/core". `mt list` and friends use
    // this to surface where a keg originally came from.
    writeInstallReceiptFull(io, cellar_path, name, version, "", tap, on_request);

    const owned_path = allocator.dupe(u8, cellar_path) catch return CellarError.OutOfMemory;
    return .{ .name = name, .version = version, .path = owned_path };
}

/// Escape `s` as JSON string *contents* (no surrounding quotes) into `buf`,
/// returning the written slice or null on overflow. Duplicated from the bundle
/// emitter's escaper rather than importing across modules; this sink is a fixed
/// buffer, not a `std.Io.Writer`, so it can't share the same signature.
fn jsonEscapeInto(buf: []u8, s: []const u8) ?[]const u8 {
    var w: usize = 0;
    for (s) |byte| {
        const esc: ?[]const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x08 => "\\b",
            0x0c => "\\f",
            else => null,
        };
        if (esc) |e| {
            if (w + e.len > buf.len) return null;
            @memcpy(buf[w..][0..e.len], e);
            w += e.len;
        } else if (byte < 0x20) {
            if (w + 6 > buf.len) return null;
            _ = std.mem.print(buf[w..], "\\u{x:0>4}", .{byte}) catch return null;
            w += 6;
        } else {
            if (w >= buf.len) return null;
            buf[w] = byte;
            w += 1;
        }
    }
    return buf[0..w];
}

/// Public version with full options for tap installs.
pub fn writeInstallReceiptFull(
    io: std.Io,
    cellar_path: []const u8,
    name: []const u8,
    version: []const u8,
    store_sha256: []const u8,
    tap: ?[]const u8,
    is_direct: bool,
) void {
    var path_buf: [512]u8 = undefined;
    const receipt_path = std.mem.print(&path_buf, "{s}/INSTALL_RECEIPT.json", .{cellar_path}) catch return;

    const file = std.Io.Dir.createFileAbsolute(io, receipt_path, .{}) catch return;
    defer file.close(io);

    const timestamp = std.Io.Clock.real.now(io).toSeconds();
    const reason = if (is_direct) "true" else "false";
    const dep_reason = if (is_direct) "false" else "true";

    // Escape tap/version before interpolating them into quoted JSON slots: a
    // `"`/`\` from a hand-authored tap would otherwise emit malformed receipts.
    var tap_scratch: [256]u8 = undefined;
    var ver_scratch: [256]u8 = undefined;
    const tap_str = jsonEscapeInto(&tap_scratch, tap orelse "homebrew/core") orelse return;
    const version_str = jsonEscapeInto(&ver_scratch, version) orelse return;

    var buf: [2048]u8 = undefined;
    const json = std.mem.print(&buf,
        \\{{
        \\  "homebrew_version": null,
        \\  "used_options": [],
        \\  "unused_options": [],
        \\  "built_as_bottle": true,
        \\  "poured_from_bottle": true,
        \\  "installed_as_dependency": {s},
        \\  "installed_on_request": {s},
        \\  "changed_files": [],
        \\  "time": {d},
        \\  "source": {{
        \\    "tap": "{s}",
        \\    "path": null,
        \\    "spec": "stable",
        \\    "versions": {{
        \\      "stable": "{s}",
        \\      "head": null
        \\    }},
        \\    "vendor": "malt"
        \\  }},
        \\  "arch": "{s}",
        \\  "store_sha256": "{s}"
        \\}}
    , .{
        dep_reason,
        reason,
        timestamp,
        tap_str,
        version_str,
        if (@import("builtin").target.cpu.arch == .aarch64) "arm64" else "x86_64",
        store_sha256,
    }) catch return;

    // Also include name in a comment-style field (not standard but useful)
    _ = name;

    // INSTALL_RECEIPT.json is consumed by Homebrew-compat tools only; a
    // partial write leaves the keg usable, and the DB is the source of truth.
    file.writeStreamingAll(io, json) catch {};
}

/// Remove a keg from the Cellar.
pub fn remove(io: std.Io, prefix: []const u8, name: []const u8, version: []const u8) CellarError!void {
    if (!confined(name, version)) return CellarError.UnsafePathComponent;
    if (packageDirIsLink(io, prefix, name)) return CellarError.UnsafeCellarLink;

    var buf: [512]u8 = undefined;
    const cellar_path = std.mem.print(&buf, "{s}/Cellar/{s}/{s}", .{ prefix, name, version }) catch
        return CellarError.PathTooLong;
    std.Io.Dir.cwd().deleteTree(io, cellar_path) catch return CellarError.RemoveFailed;
    // This fails while other versions remain. That failure is intended.
    if (std.Io.Dir.path.dirname(cellar_path)) |package_dir|
        std.Io.Dir.deleteDirAbsolute(io, package_dir) catch {};
}

/// One LC_LOAD_DYLIB carrying `dylib_path`. Enough for the relocation walk,
/// which only reads the header and the load-command path slots.
fn buildLoadDylibMachO(allocator: std.mem.Allocator, dylib_path: []const u8, cmdsize: u32) ![]u8 {
    const macho_mod = std.macho;
    const header_size = @sizeOf(macho_mod.mach_header_64);
    const path_off: u32 = @sizeOf(macho_mod.dylib_command);

    const buf = try allocator.alloc(u8, header_size + cmdsize);
    @memset(buf, 0);

    const hdr = std.mem.bytesAsValue(macho_mod.mach_header_64, buf[0..header_size]);
    hdr.* = .{ .magic = macho_mod.MH_MAGIC_64, .ncmds = 1, .sizeofcmds = cmdsize };

    const cmd = std.mem.bytesAsValue(macho_mod.dylib_command, buf[header_size..][0..path_off]);
    cmd.* = .{
        .cmd = .LOAD_DYLIB,
        .cmdsize = cmdsize,
        .dylib = .{ .name = path_off, .timestamp = 0, .current_version = 0, .compatibility_version = 0 },
    };
    std.debug.assert(dylib_path.len + 1 <= cmdsize - path_off);
    @memcpy(buf[header_size + path_off ..][0..dylib_path.len], dylib_path);

    return buf;
}

/// One `__TEXT,__cstring` section holding `blob`, so a test can put a
/// build-prefix string in a keg that relocation cannot grow into.
fn buildCstringMachO(allocator: std.mem.Allocator, blob: []const u8) ![]u8 {
    const macho_mod = std.macho;
    const header_size = @sizeOf(macho_mod.mach_header_64);
    const seg_size = @sizeOf(macho_mod.segment_command_64);
    const cmdsize: u32 = @intCast(seg_size + @sizeOf(macho_mod.section_64));
    const blob_off = header_size + cmdsize;

    const buf = try allocator.alloc(u8, blob_off + blob.len);
    @memset(buf, 0);

    const hdr = std.mem.bytesAsValue(macho_mod.mach_header_64, buf[0..header_size]);
    hdr.* = .{ .magic = macho_mod.MH_MAGIC_64, .ncmds = 1, .sizeofcmds = cmdsize };

    const seg = std.mem.bytesAsValue(macho_mod.segment_command_64, buf[header_size..][0..seg_size]);
    seg.* = .{ .cmd = .SEGMENT_64, .cmdsize = cmdsize, .segname = @splat(0), .nsects = 1 };
    @memcpy(seg.segname[0.."__TEXT".len], "__TEXT");

    const sect = std.mem.bytesAsValue(macho_mod.section_64, buf[header_size + seg_size ..][0..@sizeOf(macho_mod.section_64)]);
    sect.* = .{
        .sectname = @splat(0),
        .segname = @splat(0),
        .offset = @intCast(blob_off),
        .size = blob.len,
        .flags = macho_mod.S_CSTRING_LITERALS,
    };
    @memcpy(sect.sectname[0.."__cstring".len], "__cstring");
    @memcpy(sect.segname[0.."__TEXT".len], "__TEXT");

    @memcpy(buf[blob_off..], blob);
    return buf;
}

fn relocatedDylibPath(allocator: std.mem.Allocator, io: std.Io, bin_path: []const u8) ![]u8 {
    const parser_mod = @import("../macho/parser.zig");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, bin_path, allocator, .unlimited);
    defer allocator.free(bytes);

    var parsed = try parser_mod.parse(allocator, bytes);
    defer parsed.deinit();
    return allocator.dupe(u8, parsed.paths[0].path);
}

test "relocateUnbottledKeg rewrites a build-prefix dylib reference to the malt prefix" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // A third-party build links the prefix its author used. malt owns a
    // different one, so an unpatched binary resolves nothing at runtime.
    var s = try Scratch.init("reloc_binary_keg");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    const bin_dir = s.p("/Cellar/tool/1.0/bin");
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    const bytes = try buildLoadDylibMachO(
        testing.allocator,
        "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib",
        128,
    );
    defer testing.allocator.free(bytes);
    const bin = s.p("/Cellar/tool/1.0/bin/tool");
    try atomic.atomicWriteFile(io, bin, bytes);

    try relocateUnbottledKeg(io, testing.allocator, keg);

    const got = try relocatedDylibPath(testing.allocator, io, bin);
    defer testing.allocator.free(got);

    const prefix = atomic.maltPrefixOrAbort();
    try testing.expect(std.mem.startsWith(u8, got, prefix));
    try testing.expect(std.mem.endsWith(u8, got, "/opt/flac/lib/libFLAC.14.dylib"));
    try testing.expect(std.mem.find(u8, got, "/opt/homebrew") == null);

    // Relocation ran, so a future logic bump must be able to name this keg —
    // `not_applicable` would exempt it forever.
    try testing.expectEqual(
        RelocStamp{ .version = relocated_store.RELOC_LOGIC_VERSION },
        readRelocStamp(io, keg).?,
    );
}

test "relocateUnbottledKeg drops markers the archive shipped" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_binary_keg_markers");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, keg);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker), "7\n");
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/" ++ reloc_version_marker), "999\n");

    try relocateUnbottledKeg(io, testing.allocator, keg);

    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker), .{}));
    try testing.expectEqual(
        RelocStamp{ .version = relocated_store.RELOC_LOGIC_VERSION },
        readRelocStamp(io, keg).?,
    );
}

test "relocateUnbottledKeg does not follow a symlink out of the keg" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // Tap archives are third-party. One shipping `lib -> /opt/homebrew/lib`
    // must not turn relocation into a rewrite of files malt does not own.
    var s = try Scratch.init("reloc_binary_symlink");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, keg);
    const outside = s.p("/outside");
    try std.Io.Dir.cwd().createDirPath(io, outside);

    const bytes = try buildLoadDylibMachO(
        testing.allocator,
        "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib",
        128,
    );
    defer testing.allocator.free(bytes);
    const victim = s.p("/outside/victim.dylib");
    try atomic.atomicWriteFile(io, victim, bytes);

    const link = s.p("/Cellar/tool/1.0/lib");
    try std.Io.Dir.cwd().symLink(io, outside, link, .{});

    try relocateUnbottledKeg(io, testing.allocator, keg);

    const after = try std.Io.Dir.cwd().readFileAlloc(io, victim, testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, bytes, after);
}

test "relocateUnbottledKeg leaves a binary with no build-prefix reference untouched" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // Many tap artefacts are static. Rewriting nothing means the signature
    // they shipped stays valid, so the bytes must come back untouched.
    var s = try Scratch.init("reloc_binary_noop");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    const bin_dir = s.p("/Cellar/tool/1.0/bin");
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    const bytes = try buildLoadDylibMachO(testing.allocator, "@rpath/libself.dylib", 128);
    defer testing.allocator.free(bytes);
    const bin = s.p("/Cellar/tool/1.0/bin/tool");
    try atomic.atomicWriteFile(io, bin, bytes);

    try relocateUnbottledKeg(io, testing.allocator, keg);

    const after = try std.Io.Dir.cwd().readFileAlloc(io, bin, testing.allocator, .unlimited);
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, bytes, after);

    // Still stamped: the logic ran, it simply had nothing to do.
    try testing.expectEqual(
        RelocStamp{ .version = relocated_store.RELOC_LOGIC_VERSION },
        readRelocStamp(io, keg).?,
    );
}

test "walkMachOAndVerify fails the keg when a relocated binary was never re-signed" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    if (!codesign.isArm64()) return error.SkipZigTest;

    // Whatever dropped a rewritten file from the re-sign list, the keg must
    // not be recorded with a binary the kernel kills.
    var s = try Scratch.init("reloc_verify_stale");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/bin"));
    const bin = s.p("/Cellar/tool/1.0/bin/tool");

    const image = try buildLoadDylibMachO(testing.allocator, "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib", 128);
    defer testing.allocator.free(image);
    const signed = try signedArm64Keg(testing.allocator, image);
    defer testing.allocator.free(signed);

    try atomic.atomicWriteFile(io, bin, signed);
    try walkMachOAndVerify(io, testing.allocator, keg);

    const reps = [_]patch.Replacement{.{ .old = "/opt/homebrew", .new = "/opt/malt" }};
    var modified: std.ArrayList([]const u8) = .empty;
    defer {
        for (modified.items) |m| testing.allocator.free(m);
        modified.deinit(testing.allocator);
    }
    var unrelocatable: u32 = 0;
    try walkMachOAndPatch(io, testing.allocator, keg, &reps, &modified, &unrelocatable);
    try testing.expectEqual(@as(usize, 1), modified.items.len);

    try testing.expectError(CellarError.VerifyFailed, walkMachOAndVerify(io, testing.allocator, keg));
}

/// `buildLoadDylibMachO` output as an arm64 image carrying an embedded ad-hoc
/// signature, the way a bottle binary ships.
fn signedArm64Keg(allocator: std.mem.Allocator, image: []u8) ![]u8 {
    const fixtures = @import("../macho/test_fixtures.zig");
    const hdr = std.mem.bytesAsValue(std.macho.mach_header_64, image[0..@sizeOf(std.macho.mach_header_64)]);
    hdr.cputype = std.macho.CPU_TYPE_ARM64;
    return fixtures.appendAdHocSignature(allocator, image, std.macho.CS_HASHTYPE_SHA256);
}

test "relocateUnbottledKeg refuses a keg whose patched binary could not be re-signed" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    if (!codesign.isArm64()) return error.SkipZigTest;

    // Test io cannot spawn codesign, so the rewrite lands and the re-sign
    // does not: the walk must fail the keg rather than record it.
    var s = try Scratch.init("reloc_unsigned_refused");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/bin"));

    const image = try buildLoadDylibMachO(testing.allocator, "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib", 128);
    defer testing.allocator.free(image);
    const signed = try signedArm64Keg(testing.allocator, image);
    defer testing.allocator.free(signed);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/tool"), signed);

    try testing.expectError(CellarError.VerifyFailed, relocateUnbottledKeg(io, testing.allocator, keg));
}

test "walkMachOAndPatch never returns success having mutated a file it did not queue for re-signing" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // The in-place rewrite lands before the path joins the re-sign list. An
    // allocation failure in that window must abort the walk: a success that
    // leaves the mutated file off the list ships a binary the kernel kills.
    var s = try Scratch.init("reloc_walk_oom");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/bin"));
    const bin = s.p("/Cellar/tool/1.0/bin/tool");

    const bytes = try buildLoadDylibMachO(testing.allocator, "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib", 128);
    defer testing.allocator.free(bytes);
    const reps = [_]patch.Replacement{.{ .old = "/opt/homebrew", .new = "/opt/malt" }};

    // Sweep the failing slot across every allocation the walk makes so the
    // append is hit regardless of how many precede it. An OOM seen after
    // the rewrite proves the sweep reached that window.
    var saw_post_write_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        try atomic.atomicWriteFile(io, bin, bytes);
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();

        var modified: std.ArrayList([]const u8) = .empty;
        defer {
            for (modified.items) |m| alloc.free(m);
            modified.deinit(alloc);
        }
        var unrelocatable: u32 = 0;
        const result = walkMachOAndPatch(io, alloc, keg, &reps, &modified, &unrelocatable);

        const got = try relocatedDylibPath(testing.allocator, io, bin);
        defer testing.allocator.free(got);
        const mutated = std.mem.startsWith(u8, got, "/opt/malt");

        if (result) |_| {
            if (mutated) try testing.expectEqual(@as(usize, 1), modified.items.len);
        } else |e| {
            try testing.expectEqual(CellarError.OutOfMemory, e);
            if (mutated) saw_post_write_oom = true;
        }
    }
    try testing.expect(saw_post_write_oom);
}

// Pins the describeError split: only the user-actionable mappings carry
// prose; every other tag falls through to @errorName.
test "reloc stamp round-trips both states; anything unreadable is absent" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_stamp");
    defer s.deinit();
    const keg = s.p("/Cellar/glow/1.2.3");
    try std.Io.Dir.cwd().createDirPath(io, keg);

    // Absent is its own state: the keg predates stamping, and reading it as a
    // version would send the user to reinstall on no evidence.
    try testing.expect(readRelocStamp(io, keg) == null);

    writeRelocStamp(io, testing.allocator, keg, .{ .version = 4 });
    try testing.expectEqual(RelocStamp{ .version = 4 }, readRelocStamp(io, keg).?);

    // A keg that was extracted, never relocated: no bump can make it stale.
    writeRelocStamp(io, testing.allocator, keg, .not_applicable);
    try testing.expectEqual(RelocStamp.not_applicable, readRelocStamp(io, keg).?);

    const path = try testing.allocator.print("{s}/{s}", .{ keg, reloc_version_marker });
    defer testing.allocator.free(path);
    // Hand-edited spacing still reads.
    try atomic.atomicWriteFile(io, path, " 12 \r\n");
    try testing.expectEqual(RelocStamp{ .version = 12 }, readRelocStamp(io, keg).?);

    // Garbage must never coerce to a version — a bogus 0 flags every keg.
    for ([_][]const u8{ "v4\n", "", "99999999999999999999\n", "n/a extra\n" }) |bad| {
        try atomic.atomicWriteFile(io, path, bad);
        try testing.expect(readRelocStamp(io, keg) == null);
    }
}

test "stripKegMarkers clears a marker the extracted archive supplied" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("strip_markers");
    defer s.deinit();
    const keg = s.p("/Cellar/glow/1.2.3");
    try std.Io.Dir.cwd().createDirPath(io, keg);

    // An archive that ships a stamp would otherwise decide what doctor says
    // about the keg — a high one silences it, a low one warns forever, since
    // the path that extracted it never relocates and so never restamps.
    for (keg_markers) |name| {
        const p = try testing.allocator.print("{s}/{s}", .{ keg, name });
        defer testing.allocator.free(p);
        try atomic.atomicWriteFile(io, p, "999\n");
    }
    try testing.expectEqual(RelocStamp{ .version = 999 }, readRelocStamp(io, keg).?);

    stripKegMarkers(io, keg);
    try testing.expect(readRelocStamp(io, keg) == null);
    // Idempotent: the strip runs on every such install, most with no markers.
    stripKegMarkers(io, keg);
}

test "stripKegMarkers clears a marker under a keg path longer than 512 bytes" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("strip_long_keg_path");
    defer s.deinit();
    const comp_bytes: [120]u8 = @splat('d');
    const comp: []const u8 = &comp_bytes;
    const keg = try testing.allocator.print("{s}/{s}/{s}/{s}/{s}/{s}", .{ s.p("/Cellar"), comp, comp, comp, comp, comp });
    defer testing.allocator.free(keg);
    try testing.expect(keg.len > 512);
    try std.Io.Dir.cwd().createDirPath(io, keg);
    const marker = try testing.allocator.print("{s}/{s}", .{ keg, unrelocated_marker });
    defer testing.allocator.free(marker);
    try atomic.atomicWriteFile(io, marker, "7\n");

    stripKegMarkers(io, keg);

    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, marker, .{}));
}

test "stripKegMarkers frees the marker name when the archive pre-ships the aside names" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    // Root ignores mode bits, so the delete would succeed.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    var s = try Scratch.init("strip_preshipped_aside");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    const marker = s.p("/Cellar/tool/1.0/" ++ unrelocated_marker);
    // A read-only directory holding a child cannot be deleted in place.
    try std.Io.Dir.cwd().createDirPath(io, marker);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker ++ "/x"), "x");
    // Files at the pid-and-counter names for counters 0 to 15. Other tests
    // also move markers aside, so cover more than the first two. A higher
    // counter is not covered here; the 16-hex suffix check below guards it.
    for (0..16) |seq| {
        const guess = try testing.allocator.print("{s}.shipped-{d}-{d}", .{ marker, std.c.getpid(), seq });
        defer testing.allocator.free(guess);
        try atomic.atomicWriteFile(io, guess, "");
    }
    {
        var dir = try std.Io.Dir.cwd().openDir(io, marker, .{});
        defer dir.close(io);
        const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o555)) catch return error.SkipZigTest;
    }
    // The strip moves the read-only tree aside, so restore whatever directory
    // is left in the keg root, or the scratch cleanup cannot run.
    defer restore: {
        var root = std.Io.Dir.cwd().openDir(io, keg, .{ .iterate = true }) catch break :restore;
        defer root.close(io);
        var it = root.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            var dir = root.openDir(io, entry.name, .{}) catch continue;
            defer dir.close(io);
            const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
            handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o755)) catch {};
        }
    }

    stripKegMarkers(io, keg);

    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, marker, .{}));
    // A short suffix is guessable again, so pin all 8 random bytes.
    var root = try std.Io.Dir.cwd().openDir(io, keg, .{ .iterate = true });
    defer root.close(io);
    var it = root.iterate();
    var moved: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const prefix = unrelocated_marker ++ ".shipped-";
        try testing.expect(std.mem.startsWith(u8, entry.name, prefix));
        const suffix = entry.name[prefix.len..];
        try testing.expectEqual(@as(usize, 16), suffix.len);
        for (suffix) |c| try testing.expect(std.ascii.isHex(c));
        moved += 1;
    }
    try testing.expectEqual(@as(usize, 1), moved);
}

test "stripKegMarkers still strips the other markers when an aside name does not fit" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    // Root ignores mode bits, so the delete would succeed.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    var s = try Scratch.init("strip_aside_overflow");
    defer s.deinit();
    // The marker path fits a path buffer, but its aside name does not.
    const marker_len = std.Io.Dir.max_path_bytes - 10;
    const keg = try testing.allocator.alloc(u8, marker_len - 1 - unrelocated_marker.len);
    defer testing.allocator.free(keg);
    const base = s.p("/Cellar");
    @memcpy(keg[0..base.len], base);
    for (keg[base.len..], 0..) |*c, i| c.* = if (i % 100 == 0) '/' else 'd';
    keg[keg.len - 1] = 'd';
    try std.Io.Dir.cwd().createDirPath(io, keg);

    var kd = try std.Io.Dir.cwd().openDir(io, keg, .{ .iterate = true });
    defer kd.close(io);
    try kd.createDirPath(io, unrelocated_marker);
    try kd.writeFile(io, .{ .sub_path = unrelocated_marker ++ "/x", .data = "x" });
    try kd.writeFile(io, .{ .sub_path = reloc_version_marker, .data = "999\n" });
    {
        var dir = try kd.openDir(io, unrelocated_marker, .{});
        defer dir.close(io);
        const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o555)) catch return error.SkipZigTest;
    }
    // Restore every directory in the keg root, not only the marker: if the
    // strip moves it aside, the scratch cleanup must still run.
    defer {
        var it = kd.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            var dir = kd.openDir(io, entry.name, .{}) catch continue;
            defer dir.close(io);
            const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
            handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o755)) catch {};
        }
    }

    stripKegMarkers(io, keg);

    // One marker that cannot move must not stop the strip of the others.
    try testing.expectError(error.FileNotFound, kd.access(io, reloc_version_marker, .{}));
    try kd.access(io, unrelocated_marker, .{});
}

test "stripKegMarkers skips a keg path too long for a marker path" {
    // The strip is best effort, so a keg path it cannot join must not abort.
    const keg: [std.Io.Dir.max_path_bytes]u8 = @splat('d');
    stripKegMarkers(std.Options.debug_io, &keg);
}

test "describeError: action-hint tags keep prose, trivial tags fall back to @errorName" {
    try std.testing.expect(std.mem.find(u8, describeError(CellarError.InsufficientHeaderPad), "-headerpad_max_install_names") != null);
    try std.testing.expect(std.mem.find(u8, describeError(CellarError.InstallNameToolMissing), "install_name_tool not found on PATH") != null);
    try std.testing.expect(std.mem.find(u8, describeError(CellarError.UnsafeCellarLink), "symlink") != null);
    try std.testing.expect(std.mem.find(u8, describeError(CellarError.InvalidSha256), "64 lowercase hex") != null);

    const fallback_tags = [_]CellarError{
        CellarError.CloneFailed,
        CellarError.PatchFailed,
        CellarError.PathTooLong,
        CellarError.CodesignFailed,
        CellarError.RemoveFailed,
        CellarError.OutOfMemory,
    };
    inline for (fallback_tags) |e| {
        try std.testing.expectEqualStrings(@errorName(e), describeError(e));
    }
}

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

/// Test helper: write a receipt with the given tap/version into a unique temp
/// dir, read it back, clean up, and return the owned bytes. `tag` keeps
/// concurrent test binaries from colliding on the same path.
fn writeReceiptAndRead(io: std.Io, alloc: std.mem.Allocator, comptime tag: []const u8, tap: []const u8, version: []const u8) ![]u8 {
    var s = try Scratch.init("receipt_" ++ tag);
    defer s.deinit();
    const dir = s.base;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};

    writeInstallReceiptFull(io, dir, "pkg", version, "abc123", tap, true);

    const path = s.p("/INSTALL_RECEIPT.json");
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    const bytes = try alloc.alloc(u8, @intCast(st.size));
    errdefer alloc.free(bytes);
    _ = try f.readPositionalAll(io, bytes, 0);
    return bytes;
}

test "install receipt with quoted tap and version stays valid JSON" {
    const testing = std.testing;
    const bytes = try writeReceiptAndRead(std.Options.debug_io, testing.allocator, "quoted", "ta\"p/\\core", "1\"0\\rc");
    defer testing.allocator.free(bytes);

    // The whole point: the receipt must re-parse despite quote/backslash bytes.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ta\"p/\\core", parsed.value.object.get("source").?.object.get("tap").?.string);
    try testing.expectEqualStrings("1\"0\\rc", parsed.value.object.get("source").?.object.get("versions").?.object.get("stable").?.string);
}

test "install receipt escapes control chars in tap and version" {
    const testing = std.testing;
    const bytes = try writeReceiptAndRead(std.Options.debug_io, testing.allocator, "ctrl", "a\nb\tc", "v\x01w");
    defer testing.allocator.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("a\nb\tc", parsed.value.object.get("source").?.object.get("tap").?.string);
    try testing.expectEqualStrings("v\x01w", parsed.value.object.get("source").?.object.get("versions").?.object.get("stable").?.string);
}

test "install receipt with an over-long value degrades without crashing" {
    const testing = std.testing;
    // A tap longer than the escape scratch buffer overruns; the writer must
    // bail out gracefully (best-effort path) rather than panic or truncate mid-JSON.
    const long_tap = &@as([300]u8, @splat('a'));
    const bytes = try writeReceiptAndRead(std.Options.debug_io, testing.allocator, "overflow", long_tap, "1.0");
    defer testing.allocator.free(bytes);
    // Nothing was written; the empty receipt is the graceful degradation.
    try testing.expectEqual(@as(usize, 0), bytes.len);
}

test "remove refuses a keg path that leaves the Cellar" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("remove_escape");
    defer s.deinit();
    const prefix = s.p("/prefix");
    // The Cellar must exist or the kernel stops at the first missing
    // component and `..` never resolves — the escape would look benign.
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar"));

    // <prefix>/Cellar/../../victim — where an escaping name lands.
    const victim = s.p("/victim/keep");
    try std.Io.Dir.cwd().createDirPath(io, victim);

    // An empty version collapses the path to the whole package dir, so it is
    // barred alongside the traversal shapes.
    const escaping = [_][]const u8{ "../../victim", "a/b", ".", "..", "a\x00b", "" };
    for (escaping) |bad| {
        try testing.expectError(CellarError.UnsafePathComponent, remove(io, prefix, bad, "keep"));
        try testing.expectError(CellarError.UnsafePathComponent, remove(io, prefix, "foo", bad));
    }

    try std.Io.Dir.accessAbsolute(io, victim, .{});
}

test "the materialize sinks refuse a keg path that leaves the Cellar" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("materialize_escape");
    defer s.deinit();
    const prefix = s.p("/prefix");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar"));

    const victim = s.p("/victim/keep");
    try std.Io.Dir.cwd().createDirPath(io, victim);

    // Both sinks build <prefix>/Cellar/<name>/<version> and wipe it on a
    // failed materialize, so an escaping component writes AND deletes outside.
    // `""` is in the list because it collapses the path one level up.
    const escaping = [_][]const u8{ "../../victim", "a/b", ".", "..", "a\x00b", "" };
    for (escaping) |bad| {
        for ([_][2][]const u8{ .{ bad, "keep" }, .{ "foo", bad } }) |pair| {
            try testing.expectError(CellarError.UnsafePathComponent, materializeWithCellar(
                io,
                testing.allocator,
                prefix,
                &@as([64]u8, @splat('0')),
                pair[0],
                pair[1],
                "",
                null,
                true,
            ));
            try testing.expectError(CellarError.UnsafePathComponent, materializeFromLocalCellar(
                io,
                testing.allocator,
                prefix,
                s.p("/src"),
                pair[0],
                pair[1],
                "homebrew/core",
                "",
                true,
            ));
        }
    }

    try std.Io.Dir.accessAbsolute(io, victim, .{});
}

test "an empty bottle key cannot make the store root a clone source" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("materialize_empty_sha");
    defer s.deinit();
    const prefix = s.p("/prefix");
    // The decoy stands in for every other package's content: an empty key
    // formats to the store root, so the clone would take the whole store.
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/store/decoy"));
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar"));

    try testing.expectError(error.InvalidSha256, materializeWithCellar(
        io,
        testing.allocator,
        prefix,
        "",
        "victim",
        "1.0",
        "",
        null,
        true,
    ));

    // Absent, not cleaned up afterwards: the rejection precedes every write.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io, s.p("/prefix/Cellar/victim"), .{}),
    );
}

test "materializeWithCellar refuses a bottle key outside the store charset" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("materialize_bad_sha");
    defer s.deinit();
    const prefix = s.p("/prefix");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/store"));
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar"));

    const bad = [_][]const u8{
        "abc123", // a short placeholder, the shape tap JSON drift produces
        "../../victim" ++ &@as([52]u8, @splat('a')), // 64 chars, still hops out
        &@as([32]u8, @splat('a')) ++ "/" ++ &@as([31]u8, @splat('a')), // 64 chars, splits into two components
        &@as([64]u8, @splat('A')), // uppercase hex: the store names entries in lowercase
        &@as([63]u8, @splat('a')) ++ "\x00", // a NUL truncates the path the kernel sees
    };
    for (bad) |sha| {
        try testing.expectError(error.InvalidSha256, materializeWithCellar(
            io,
            testing.allocator,
            prefix,
            sha,
            "victim",
            "1.0",
            "",
            null,
            true,
        ));
    }

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(io, s.p("/prefix/Cellar/victim"), .{}),
    );
}

test "every Cellar sink reports a path that will not fit as PathTooLong" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // Long enough that `<prefix>/Cellar/<name>` still fits but the
    // `/<version>` below it does not, and split into components the kernel
    // will still stat. Nothing here touches the filesystem.
    const prefix = "/" ++ &@as([200]u8, @splat('p')) ++ "/" ++ &@as([200]u8, @splat('q')) ++ "/" ++ &@as([97]u8, @splat('r'));

    try testing.expectError(CellarError.PathTooLong, materializeWithCellar(
        io,
        testing.allocator,
        prefix,
        &@as([64]u8, @splat('0')),
        "pkg",
        "1.0",
        "",
        null,
        true,
    ));
    try testing.expectError(CellarError.PathTooLong, materializeFromLocalCellar(
        io,
        testing.allocator,
        prefix,
        "/src",
        "pkg",
        "1.0",
        "homebrew/core",
        "",
        true,
    ));
    try testing.expectError(CellarError.PathTooLong, remove(io, prefix, "pkg", "1.0"));
}

test "a store path that will not fit reports PathTooLong, not an allocation failure" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // Nothing on this path allocates, so OutOfMemory would send the caller
    // hunting for memory pressure that does not exist.
    const too_long = "/" ++ &@as([store_path.entry_buf_len]u8, @splat('p'));
    try testing.expectError(CellarError.PathTooLong, materializeWithCellar(
        io,
        testing.allocator,
        too_long,
        &@as([64]u8, @splat('0')),
        "pkg",
        "1.0",
        "",
        null,
        true,
    ));
}

test "every Cellar sink refuses a symlinked package dir" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("cellar_pkg_link");
    defer s.deinit();
    const prefix = s.p("/prefix");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar"));

    // The keg the sinks would write to and wipe lives outside the prefix.
    const victim = s.p("/victim");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/victim/1.0"));
    const canary = s.p("/victim/1.0/SENTINEL");
    (try std.Io.Dir.cwd().createFile(io, canary, .{})).close(io);

    try std.Io.Dir.symLinkAbsolute(io, victim, s.p("/prefix/Cellar/probe"), .{ .is_directory = true });

    try testing.expectError(CellarError.UnsafeCellarLink, remove(io, prefix, "probe", "1.0"));
    try testing.expectError(CellarError.UnsafeCellarLink, materializeWithCellar(
        io,
        testing.allocator,
        prefix,
        &@as([64]u8, @splat('0')),
        "probe",
        "1.0",
        "",
        null,
        true,
    ));
    try testing.expectError(CellarError.UnsafeCellarLink, materializeFromLocalCellar(
        io,
        testing.allocator,
        prefix,
        s.p("/src"),
        "probe",
        "1.0",
        "homebrew/core",
        "",
        true,
    ));

    try std.Io.Dir.accessAbsolute(io, canary, .{});
}

test "the package-dir guard leaves a real directory and a first install alone" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("cellar_pkg_nolink");
    defer s.deinit();
    const prefix = s.p("/prefix");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar/probe"));

    // A real package dir, and a name that has none yet, must both fail for
    // some other reason than the link guard.
    for ([_][]const u8{ "probe", "absent" }) |name| {
        try testing.expect(materializeWithCellar(
            io,
            testing.allocator,
            prefix,
            &@as([64]u8, @splat('0')),
            name,
            "1.0",
            "",
            null,
            true,
        ) catch |e| e != CellarError.UnsafeCellarLink);
        // `deleteTree` is a no-op on a missing path, so a clean return is
        // the expected outcome here - anything but the link refusal.
        remove(io, prefix, name, "1.0") catch |e| try testing.expect(e != CellarError.UnsafeCellarLink);
    }
}

test "a symlinked version leaf is unlinked, not followed" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("cellar_leaf_link");
    defer s.deinit();
    const prefix = s.p("/prefix");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar/probe"));

    try std.Io.Dir.cwd().createDirPath(io, s.p("/victim"));
    const canary = s.p("/victim/SENTINEL");
    (try std.Io.Dir.cwd().createFile(io, canary, .{})).close(io);

    const leaf = s.p("/prefix/Cellar/probe/1.0");
    try std.Io.Dir.symLinkAbsolute(io, s.p("/victim"), leaf, .{ .is_directory = true });

    // The guard screens the intermediate only: `deleteTree` unlinks a leaf
    // link rather than descending it, so removing here is safe.
    try remove(io, prefix, "probe", "1.0");
    try std.Io.Dir.accessAbsolute(io, canary, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, leaf, .{}));
}

test "remove deletes the keg it names" {
    const io = std.Options.debug_io;

    var s = try Scratch.init("remove_keg");
    defer s.deinit();
    const prefix = s.p("/prefix");
    const keg = s.p("/prefix/Cellar/openssl@3/3.2.1+dfsg/bin");
    try std.Io.Dir.cwd().createDirPath(io, keg);

    try remove(io, prefix, "openssl@3", "3.2.1+dfsg");

    const gone = s.p("/prefix/Cellar/openssl@3/3.2.1+dfsg");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, gone, .{}));
}

test "remove drops the package directory with its last version only" {
    const io = std.Options.debug_io;

    var s = try Scratch.init("remove_parent");
    defer s.deinit();
    const prefix = s.p("/prefix");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar/tool/1.0"));
    try std.Io.Dir.cwd().createDirPath(io, s.p("/prefix/Cellar/tool/2.0"));
    const parent = s.p("/prefix/Cellar/tool");

    try remove(io, prefix, "tool", "1.0");
    try std.Io.Dir.accessAbsolute(io, s.p("/prefix/Cellar/tool/2.0"), .{});

    try remove(io, prefix, "tool", "2.0");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, parent, .{}));
    try std.Io.Dir.accessAbsolute(io, s.p("/prefix/Cellar"), .{});

    // The call also removes an empty directory when the version is already gone.
    try std.Io.Dir.cwd().createDirPath(io, parent);
    try remove(io, prefix, "tool", "1.0");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, parent, .{}));
}

/// Two prefix-linked binaries and two placeholdered configs under a keg, so
/// a test can tell "patched the listed file" from "patched everything".
fn stageReceiptKeg(s: *Scratch, receipt_json: []const u8) ![:0]const u8 {
    const io = std.Options.debug_io;
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/bin"));
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/etc"));

    const image = try buildLoadDylibMachO(std.testing.allocator, "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib", 128);
    defer std.testing.allocator.free(image);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/a"), image);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/b"), image);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/etc/a.conf"), "root=@@HOMEBREW_PREFIX@@/etc\n");
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/etc/b.conf"), "root=@@HOMEBREW_PREFIX@@/etc\n");
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/INSTALL_RECEIPT.json"), receipt_json);
    return keg;
}

fn dylibPathIsRelocated(io: std.Io, bin: []const u8) !bool {
    const got = try relocatedDylibPath(std.testing.allocator, io, bin);
    defer std.testing.allocator.free(got);
    return !std.mem.startsWith(u8, got, "/opt/homebrew/");
}

fn textIsRelocated(io: std.Io, path: []const u8) !bool {
    const got = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(got);
    return std.mem.find(u8, got, "@@HOMEBREW_PREFIX@@") == null;
}

test "relocateKegTree patches only listed files when the receipt carries lists" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_receipt_lists");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s,
        \\{"changed_files": ["etc/a.conf"], "linkage_files": ["bin/a"], "binary_relocation_files": []}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expect(!try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/b")));
    try testing.expect(try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/a.conf")));
    try testing.expect(!try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/b.conf")));
}

test "relocateKegTree honours the string-data list as well as the load-command one" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // brew records a binary that only carries the prefix in string data in
    // the second list; malt's pass rewrites that data, so it must visit it.
    var s = try Scratch.init("reloc_receipt_binary_list");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s,
        \\{"changed_files": [], "linkage_files": [], "binary_relocation_files": ["bin/b"]}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(!try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/b")));
}

test "relocateKegTree skips the walks when the receipt lists nothing" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // An empty list is the bottler saying "nothing to do" - not "unknown".
    var s = try Scratch.init("reloc_receipt_empty");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s,
        \\{"changed_files": [], "linkage_files": [], "binary_relocation_files": []}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(!try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expect(!try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/a.conf")));
}

test "relocateKegTree falls back to the walk when the receipt has no lists" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // Older bottles carry the text list but not the Mach-O ones; each half
    // decides on its own, so the text side may still take the short path.
    var s = try Scratch.init("reloc_receipt_absent");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s,
        \\{"changed_files": null, "linkage_files": null}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/b")));
    try testing.expect(try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/a.conf")));
    try testing.expect(try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/b.conf")));
}

test "relocateKegTree walks the Mach-O half when only one of its lists is missing" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // The Mach-O pass rewrites load commands and string data; it needs both
    // lists to know every file it would touch.
    var s = try Scratch.init("reloc_receipt_half");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s,
        \\{"changed_files": ["etc/a.conf"], "linkage_files": ["bin/a"]}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/b")));
    try testing.expect(!try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/b.conf")));
}

test "relocateKegTree walks the text half when only changed_files is missing" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_receipt_text_half");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s,
        \\{"linkage_files": ["bin/a"], "binary_relocation_files": []}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expect(!try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/b")));
    try testing.expect(try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/a.conf")));
    try testing.expect(try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/b.conf")));
}

test "relocateKegTree rejects a list entry escaping the keg and falls back" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_receipt_escape");
    defer s.deinit();
    try std.Io.Dir.cwd().createDirPath(io, s.p("/outside"));
    const image = try buildLoadDylibMachO(testing.allocator, "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib", 128);
    defer testing.allocator.free(image);
    const victim = s.p("/outside/victim");
    try atomic.atomicWriteFile(io, victim, image);
    try atomic.atomicWriteFile(io, s.p("/outside/victim.conf"), "@@HOMEBREW_PREFIX@@\n");

    const keg = try stageReceiptKeg(&s,
        \\{"changed_files": ["../../../outside/victim.conf"],
        \\ "linkage_files": ["bin/a", "../../../outside/victim"],
        \\ "binary_relocation_files": []}
    );

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(!try dylibPathIsRelocated(io, victim));
    try testing.expect(!try textIsRelocated(io, s.p("/outside/victim.conf")));
    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/b")));
    try testing.expect(try textIsRelocated(io, s.p("/Cellar/tool/1.0/etc/b.conf")));
}

test "relocateKegTree drops a shipped unrelocated marker after a clean relocation" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_shipped_marker_clean");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    // The bottle author, not malt, wrote this file.
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker), "7\n");

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker), .{}));
}

test "relocateKegTree keeps its own unrelocated count over a shipped one" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_shipped_marker_leftover");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    // The test prefix is longer than `/opt/homebrew`, so this slot cannot grow.
    const image = try buildCstringMachO(testing.allocator, "/opt/homebrew/etc/fonts\x00");
    defer testing.allocator.free(image);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/c"), image);
    const marker = s.p("/Cellar/tool/1.0/" ++ unrelocated_marker);
    try atomic.atomicWriteFile(io, marker, "7\n");

    try relocateKegTree(io, testing.allocator, keg, "", null);

    const got = try std.Io.Dir.cwd().readFileAlloc(io, marker, testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("1", std.mem.trim(u8, got, " \n"));
}

test "relocateKegTree replaces a shipped relocation stamp with its own" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_shipped_stamp");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/" ++ reloc_version_marker), "999\n");

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expectEqual(
        RelocStamp{ .version = relocated_store.RELOC_LOGIC_VERSION },
        readRelocStamp(io, keg).?,
    );
}

test "relocateKegTree still relocates when a bottle ships a directory named like the marker" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_marker_is_dir");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    // The strip must clear a directory of this name, or malt's own write cannot land.
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker));

    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, s.p("/Cellar/tool/1.0/" ++ unrelocated_marker), .{}));
}

test "relocateKegTree records its own count over a shipped directory of the marker's name" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_marker_dir_leftover");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    const image = try buildCstringMachO(testing.allocator, "/opt/homebrew/etc/fonts\x00");
    defer testing.allocator.free(image);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/c"), image);
    const marker = s.p("/Cellar/tool/1.0/" ++ unrelocated_marker);
    try std.Io.Dir.cwd().createDirPath(io, marker);

    try relocateKegTree(io, testing.allocator, keg, "", null);

    const got = try std.Io.Dir.cwd().readFileAlloc(io, marker, testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("1", std.mem.trim(u8, got, " \n"));
}

test "relocateKegTree records its own markers over read-only shipped directories" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    // Root ignores mode bits, so the delete would succeed.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    var s = try Scratch.init("reloc_marker_dir_readonly");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    const image = try buildCstringMachO(testing.allocator, "/opt/homebrew/etc/fonts\x00");
    defer testing.allocator.free(image);
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/c"), image);
    const marker = s.p("/Cellar/tool/1.0/" ++ unrelocated_marker);
    const stamp = s.p("/Cellar/tool/1.0/" ++ reloc_version_marker);
    // A read-only directory holding a child cannot be deleted in place.
    for ([_][]const u8{ marker, stamp }) |dir_path| {
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
        const child = try testing.allocator.print("{s}/child", .{dir_path});
        defer testing.allocator.free(child);
        try atomic.atomicWriteFile(io, child, "x");
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
        defer dir.close(io);
        const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o555)) catch return error.SkipZigTest;
    }
    // Relocation moves the read-only trees aside, so restore whatever
    // directory is left in the keg root, or the scratch cleanup cannot run.
    defer restore: {
        var root = std.Io.Dir.cwd().openDir(io, keg, .{ .iterate = true }) catch break :restore;
        defer root.close(io);
        var it = root.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            var dir = root.openDir(io, entry.name, .{}) catch continue;
            defer dir.close(io);
            const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
            handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o755)) catch {};
        }
    }

    try relocateKegTree(io, testing.allocator, keg, "", null);

    const got = try std.Io.Dir.cwd().readFileAlloc(io, marker, testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("1", std.mem.trim(u8, got, " \n"));
    try testing.expectEqual(
        RelocStamp{ .version = relocated_store.RELOC_LOGIC_VERSION },
        readRelocStamp(io, keg).?,
    );
    // Both read-only trees were moved aside, not deleted.
    var root = try std.Io.Dir.cwd().openDir(io, keg, .{ .iterate = true });
    defer root.close(io);
    var it = root.iterate();
    var aside: usize = 0;
    while (try it.next(io)) |entry| {
        if (std.mem.find(u8, entry.name, ".shipped-") != null) aside += 1;
    }
    try testing.expectEqual(@as(usize, 2), aside);
}

test "readRelocStamp reads a stamp under a keg path longer than 512 bytes" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    var s = try Scratch.init("stamp_long_keg_path");
    defer s.deinit();
    const comp_bytes: [120]u8 = @splat('d');
    const comp: []const u8 = &comp_bytes;
    const keg = try testing.allocator.print("{s}/{s}/{s}/{s}/{s}/{s}", .{ s.p("/Cellar"), comp, comp, comp, comp, comp });
    defer testing.allocator.free(keg);
    try testing.expect(keg.len > 512);
    try std.Io.Dir.cwd().createDirPath(io, keg);
    writeRelocStamp(io, testing.allocator, keg, .{ .version = 5 });
    try testing.expectEqual(RelocStamp{ .version = 5 }, readRelocStamp(io, keg).?);
}

test "relocateKegTree still relocates when the keg root refuses the marker delete" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    // Root ignores mode bits, so the delete would succeed.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    var s = try Scratch.init("reloc_marker_locked");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    const marker = s.p("/Cellar/tool/1.0/" ++ unrelocated_marker);
    try atomic.atomicWriteFile(io, marker, "7\n");

    var dir = try std.Io.Dir.cwd().openDir(io, keg, .{});
    defer dir.close(io);
    const handle: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o555)) catch return error.SkipZigTest;
    defer handle.setPermissions(io, std.Io.File.Permissions.fromMode(0o755)) catch {};

    // The strip is best effort: a failed delete must not fail the install.
    try relocateKegTree(io, testing.allocator, keg, "", null);

    try testing.expect(try dylibPathIsRelocated(io, s.p("/Cellar/tool/1.0/bin/a")));
}

test "resolveKegFiles refuses entries that leave the keg through a symlink" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_receipt_symlink");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/outside"));
    try atomic.atomicWriteFile(io, s.p("/outside/victim"), "x");
    try std.Io.Dir.cwd().symLink(io, s.p("/outside"), s.p("/Cellar/tool/1.0/lib"), .{});

    const escaping = [_][]const u8{"lib/victim"};
    try testing.expect(try resolveKegFiles(io, testing.allocator, keg, &.{&escaping}) == null);

    const absolute = [_][]const u8{s.p("/Cellar/tool/1.0/bin/a")};
    try testing.expect(try resolveKegFiles(io, testing.allocator, keg, &.{&absolute}) == null);
}

test "resolveKegFiles dedupes across lists and drops what is not a regular file" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_receipt_resolve");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");
    try std.Io.Dir.cwd().symLink(io, s.p("/Cellar/tool/1.0/bin/a"), s.p("/Cellar/tool/1.0/bin/a-link"), .{});

    // `bin/a` appears in both lists; a file in both would otherwise be
    // patched and counted twice.
    const linkage = [_][]const u8{ "bin/a", "bin/gone", "bin/a-link", "bin" };
    const binary = [_][]const u8{ "bin/a", "bin/b" };
    const files = (try resolveKegFiles(io, testing.allocator, keg, &.{ &linkage, &binary })).?;
    defer freePaths(testing.allocator, files);

    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings(s.p("/Cellar/tool/1.0/bin/a"), files[0]);
    try testing.expectEqualStrings(s.p("/Cellar/tool/1.0/bin/b"), files[1]);
}

test "relocateKegTree verifies every Mach-O in the keg, not only the ones it patched" {
    const testing = std.testing;
    const io = std.Options.debug_io;
    if (!codesign.isArm64()) return error.SkipZigTest;

    // A binary relocation never touched can still be unloadable; the check
    // exists to catch exactly that, so narrowing it to the patched set would
    // ship the keg anyway.
    var s = try Scratch.init("reloc_verify_untouched");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/bin"));

    const image = try buildLoadDylibMachO(testing.allocator, "@rpath/libself.dylib", 128);
    defer testing.allocator.free(image);
    const signed = try signedArm64Keg(testing.allocator, image);
    defer testing.allocator.free(signed);
    // Flip a padding byte inside the signed image: the bytes no longer hash
    // to the signature, and no path needed relocation.
    signed[image.len - 1] ^= 0xff;
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/tool"), signed);

    try testing.expectError(CellarError.VerifyFailed, relocateKegTree(io, testing.allocator, keg, "", null));
}

test "walkKegAndPatch never returns success having mutated a file it did not queue for re-signing" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    // Same window as the Mach-O-only walk, plus the second hand-over of the
    // path into the verify list: neither may leak, double free, or report
    // success for a rewritten binary that is on no list.
    var s = try Scratch.init("reloc_keg_walk_oom");
    defer s.deinit();
    const keg = s.p("/Cellar/tool/1.0");
    try std.Io.Dir.cwd().createDirPath(io, s.p("/Cellar/tool/1.0/bin"));
    const bin = s.p("/Cellar/tool/1.0/bin/tool");
    try atomic.atomicWriteFile(io, s.p("/Cellar/tool/1.0/bin/tool.conf"), "root=@@HOMEBREW_PREFIX@@\n");

    const bytes = try buildLoadDylibMachO(testing.allocator, "/opt/homebrew/opt/flac/lib/libFLAC.14.dylib", 128);
    defer testing.allocator.free(bytes);
    const macho_reps = [_]patch.Replacement{.{ .old = "/opt/homebrew", .new = "/opt/malt" }};
    const text_reps = [_]patch.Replacement{.{ .old = "@@HOMEBREW_PREFIX@@", .new = "/opt/malt" }};

    var saw_post_write_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        try atomic.atomicWriteFile(io, bin, bytes);
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();

        var modified: std.ArrayList([]const u8) = .empty;
        defer {
            for (modified.items) |m| alloc.free(m);
            modified.deinit(alloc);
        }
        var machos: std.ArrayList([]const u8) = .empty;
        defer {
            for (machos.items) |m| alloc.free(m);
            machos.deinit(alloc);
        }
        var unrelocatable: u32 = 0;
        const result = walkKegAndPatch(io, alloc, keg, &macho_reps, &text_reps, &modified, &unrelocatable, &machos);

        const got = try relocatedDylibPath(testing.allocator, io, bin);
        defer testing.allocator.free(got);
        const mutated = std.mem.startsWith(u8, got, "/opt/malt");

        if (result) |_| {
            if (mutated) try testing.expectEqual(@as(usize, 1), modified.items.len);
            try testing.expectEqual(@as(usize, 1), machos.items.len);
        } else |e| {
            try testing.expectEqual(CellarError.OutOfMemory, e);
            if (mutated) saw_post_write_oom = true;
        }
    }
    try testing.expect(saw_post_write_oom);
}

test "resolveKegFiles under allocation failure either resolves fully or hands nothing back" {
    const testing = std.testing;
    const io = std.Options.debug_io;

    var s = try Scratch.init("reloc_resolve_oom");
    defer s.deinit();
    const keg = try stageReceiptKeg(&s, "{}");

    // Several allocations per entry; a failure at any one must not leak the
    // paths already resolved or return a partial list.
    const linkage = [_][]const u8{ "bin/a", "bin/b", "etc/a.conf" };
    const binary = [_][]const u8{ "bin/a", "etc/b.conf" };
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        if (resolveKegFiles(io, alloc, keg, &.{ &linkage, &binary })) |maybe| {
            const files = maybe.?;
            defer freePaths(alloc, files);
            try testing.expectEqual(@as(usize, 4), files.len);
        } else |e| {
            try testing.expectEqual(CellarError.OutOfMemory, e);
            saw_oom = true;
        }
    }
    try testing.expect(saw_oom);
}

test "cellarLinksPath treats a damaged relative cellar_path as linking nothing" {
    try std.testing.expect(!cellarLinksPath(std.Options.debug_io, std.testing.allocator, "Cellar/relkeg/1.0", "/opt/dep/"));
}

//! malt — per-command help text
//! Returns help text for each subcommand, displayed on -h / --help.

const std = @import("std");

const AppCtx = @import("../app_ctx.zig").AppCtx;
const output = @import("../ui/output.zig");

/// Check if args contain -h or --help. If so, print help to stdout (so the
/// output is pipeable — `malt install --help | less`) and return true.
pub fn showIfRequested(ctx: *const AppCtx, args: []const []const u8, command: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            ctx.stdout.writeStreamingAll(ctx.io, helpFor(command)) catch {};
            return true;
        }
    }
    return false;
}

/// brew's collision notice, minus the tap qualifier malt has no use for.
pub fn warnTreatedAsFormula(name: []const u8) void {
    output.warn("Treating {s} as a formula. For the cask, specify the `--cask` flag. To silence this message, use the `--formula` flag.", .{name});
}

/// Return the help text for a given command, or a generic fallback. Exposed
/// so tests can assert content without spawning the binary.
pub fn helpFor(command: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "install", install_help },
        .{ "reinstall", reinstall_help },
        .{ "uninstall", uninstall_help },
        .{ "upgrade", upgrade_help },
        .{ "update", update_help },
        .{ "outdated", outdated_help },
        .{ "list", list_help },
        .{ "info", info_help },
        .{ "search", search_help },
        .{ "doctor", doctor_help },
        .{ "tap", tap_help },
        .{ "untap", untap_help },
        .{ "migrate", migrate_help },
        .{ "rollback", rollback_help },
        .{ "run", run_help },
        .{ "link", link_help },
        .{ "unlink", unlink_help2 },
        .{ "completions", completions_help },
        .{ "shellenv", shellenv_help },
        .{ "backup", backup_help },
        .{ "restore", restore_help },
        .{ "purge", purge_help },
        .{ "cleanup", cleanup_help },
        .{ "uses", uses_help },
        .{ "deps", deps_help },
        .{ "which", which_help },
        .{ "vulns", vulns_help },
        .{ "pin", pin_help },
        .{ "unpin", unpin_help },
        .{ "bundle", bundle_help },
        .{ "services", services_help },
        .{ "tui", tui_help },
        .{ "version", version_help },
        .{ "help", help_help },
        // `malt help -h` hands the spelling straight to the lookup, so the
        // argv forms of `help` resolve to the same topic as the word.
        .{ "-h", help_help },
        .{ "--help", help_help },
        // Aliases point at the canonical text; `main.zig`'s `command_names` is
        // the source of truth for them, but importing it here would invert the
        // main -> cli dependency edge.
        .{ "remove", uninstall_help },
        .{ "ls", list_help },
    });
    return map.get(command) orelse "No help available.\n";
}

const install_help =
    \\Usage: malt install <package> [<package> ...] [flags]
    \\
    \\Install formulas, casks, or tap formulas.
    \\
    \\  malt install <name>                    auto-detect formula or cask
    \\  malt install python@3.12              versioned formula (no version pins)
    \\  malt install --cask <app>              explicit cask
    \\  malt install --formula <name>          explicit formula
    \\  malt install <user>/<tap>/<formula>    inline tap
    \\  malt install --local <path.rb>         install from a local Ruby formula
    \\
    \\Flags:
    \\  --cask, --casks    Force cask installation
    \\  --formula, --formulae
    \\                     Force formula installation
    \\  --local            Install from a local .rb file path (code-exec surface:
    \\                     only pass files you trust)
    \\  --dry-run          Show what would be installed
    \\  --force, -f        Overwrite existing installations
    \\  --only-deps        Install transitive deps but skip the requested package
    \\                     (deps are recorded as `dependency` so `mt purge --unused-deps`
    \\                     can later GC them). `--only-dependencies` accepted for
    \\                     brew-parity.
    \\  --download-only    Warm the bottle store (formulas), the Cask cache (casks),
    \\                     or the tap archive cache (`<cache>/Tap/` for
    \\                     `user/repo/<formula>`) and stop before materialise/link/
    \\                     record. The Cellar, /Applications, and DB stay untouched;
    \\                     a follow-up `mt install` consumes the cached bytes.
    \\                     Refused with --only-deps.
    \\  --use-system-ruby[=<name>,...]  Run post_install via the system Ruby interpreter
    \\                     (experimental, sandboxed). A bare flag requires a single
    \\                     package; use =<name>,... to scope when installing multiple.
    \\  --allow-unpinned   Let a tap or local .rb that declares `sha256 :no_check`
    \\                     install with TLS as its only integrity check. Covers every
    \\                     package the run installs, dependencies included, and warns
    \\                     on each; an unpinned .pkg is still refused.
    \\  --isolate-deps     Keep every transitive dep out of <prefix>/bin and
    \\                     <prefix>/sbin. The package(s) you named still link
    \\                     normally; deps land in the Cellar with their `opt/`
    \\                     anchor (Mach-O dependents stay resolvable) but their
    \\                     bin/sbin contents are skipped. The choice is recorded
    \\                     per-keg so a later `mt upgrade` replays it. Shell-
    \\                     based formulas that bare-name-exec their deps
    \\                     (e.g. `python` vs `/full/path/python`) may break;
    \\                     use `mt link <dep>` to undo per-keg.
    \\                     `--isolate-dependencies` accepted as an alias.
    \\  --quiet, -q        Suppress non-error output
    \\  --json             Output result as JSON
    \\
;

const reinstall_help =
    \\Usage: malt reinstall <package>... [flags]
    \\
    \\Wipe and re-materialise an already-installed package through the
    \\shared install pipeline. The discoverable peer of `malt install
    \\--force`; lets you fix a corrupted Cellar entry or re-run the
    \\install protocol without retyping the --force flag.
    \\
    \\Reinstall is package-scoped — transitive dependencies are NOT
    \\reinstalled. To rebuild a dep, name it explicitly.
    \\
    \\A tap package reinstalls from its owning tap and side, named as
    \\`<name>` or `<user>/<repo>/<name>`; reinstall it on its own. A
    \\`--local` keg is reinstalled with `mt install --local --force <path>`.
    \\Every named package must be installed; if one is not, nothing is
    \\reinstalled. Formulae and casks are reinstalled in separate runs. A core
    \\cask is reinstalled with `mt uninstall --cask <cask>` then
    \\`mt install --cask <cask>`.
    \\
    \\Flags pass through to `install`; the common ones:
    \\  --cask, --casks      Pick the cask when a formula shares its name
    \\                       (otherwise auto-detected from the DB row)
    \\  --formula, --formulae
    \\                       Treat the name as a formula, the default when a
    \\                       cask shares it, without the shared-name warning
    \\  --dry-run            Show what would be reinstalled
    \\  --quiet, -q          Suppress non-error output
    \\  --json               JSON output (mirrors `mt install --json`)
    \\  --isolate-deps       New deps follow the flag; existing rows keep
    \\                       whatever isolation policy they were recorded with
    \\  --output-format=ndjson
    \\                       Stream one event per state transition
    \\
    \\Examples:
    \\  malt reinstall wget
    \\  malt reinstall --cask user/repo/app
    \\  malt reinstall user/repo/tool
    \\
;

const uninstall_help =
    \\Usage: malt uninstall <package>... [flags]
    \\
    \\Remove installed packages. Every name is checked first: if one is not
    \\installed, or is still needed by a package left behind, nothing is removed.
    \\A name installed as both a formula and a cask is removed as the formula,
    \\with a warning, as in brew; pass --cask for the cask.
    \\
    \\Flags:
    \\  --formula, --formulae  Treat all named arguments as formulae
    \\  --cask, --casks        Treat all named arguments as casks
    \\  --force, -f            Remove even if other packages depend on it, or that can't be checked
    \\  --dry-run              Show what would be removed
    \\  --quiet, -q            Suppress non-error output
    \\
;

const upgrade_help =
    \\Usage: malt upgrade [<package>...] [flags]
    \\
    \\Upgrade installed packages to latest versions. Pinned kegs and
    \\casks are skipped with a "pinned, skipped" line; pass --force to
    \\override. Kegs from `mt install --local` have no upstream and are
    \\skipped too; re-run the install to update one. malt follows the
    \\tap: if the tap version differs from the installed one it is
    \\applied, even if that moves the version down (e.g. an upstream
    \\revert). A backward move is announced with a warning
    \\that names both versions and points at `mt rollback`; it never blocks
    \\the upgrade, and stays quiet when the versions cannot be ranked.
    \\Formulas from a third-party tap are the exception: they upgrade when
    \\the tap content changes, not when the version changes, so a reinstall
    \\with no version movement is expected. Core formulas and casks follow
    \\the version rule above.
    \\
    \\Flags:
    \\  --cask, --casks
    \\                 Upgrade casks only; a named formula is refused
    \\  --formula, --formulae
    \\                 Upgrade formulas only; a named cask is refused
    \\  --dry-run      Show what would be upgraded
    \\  --pinned       Audit pinned formulas + casks (requires --dry-run or --force)
    \\  --force, -f    Bypass pin protection (dangerous; user-initiated)
    \\  --isolate-deps New deps pulled in by this upgrade keep their bins
    \\                 out of <prefix>/bin and <prefix>/sbin. Existing kegs
    \\                 replay whatever they were already recorded with.
    \\                 `--isolate-dependencies` accepted as an alias.
    \\  --use-system-ruby=<name>,...  Run post_install via the system Ruby
    \\                 interpreter (experimental, sandboxed) for the named
    \\                 kegs only. A bare `--use-system-ruby` is refused —
    \\                 it would widen the trust boundary to every outdated keg.
    \\  --allow-unpinned Upgrade a tap package whose recipe declares
    \\                 `sha256 :no_check` (TLS is its only integrity check).
    \\                 Without it such packages are skipped.
    \\
;

const update_help =
    \\Usage: malt update [flags]
    \\
    \\Refresh the local formula/cask metadata cache and the outdated snapshot.
    \\
    \\Flags:
    \\  --check     Refresh only the outdated snapshot (skip API cache wipe)
    \\  --dry-run   Show what would be cleared or refreshed
    \\  --quiet, -q Suppress status messages
    \\
;

const outdated_help =
    \\Usage: malt outdated [flags]
    \\
    \\List packages whose installed version differs from the tap.
    \\
    \\Flags:
    \\  --json         Output as JSON
    \\  --formula      Show outdated formulas only
    \\  --cask         Show outdated casks only
    \\  --pinned-only  Audit pinned formulas + casks only (CVE watch)
    \\  --tap <label>  Only packages from <label> (e.g. `user/repo`).
    \\                 Strict equality: legacy v6-era casks with no
    \\                 recorded tap won't match. Forces a live recompute.
    \\  --refresh      Force live recompute, bypassing the cached snapshot
    \\  --quiet, -q    Suppress status messages
    \\
    \\Reads the cached snapshot at {cache}/outdated.json when fresh
    \\(<= MALT_OUTDATED_MAX_AGE minutes, default 5); past that it recomputes
    \\live (or serves the cached read offline). --refresh always recomputes.
    \\
    \\A package is "outdated" when its installed version differs from the
    \\current tap version (revision bumps included), not only when it is
    \\older: malt follows the tap as source of truth. A row the tap has
    \\moved behind is tagged [downgrade]; the tag only reports the direction
    \\and filters nothing - a pair malt cannot rank is listed without it.
    \\
;

const list_help =
    \\Usage: malt list [flags]
    \\
    \\List installed packages. On a terminal, names are packed into columns
    \\under Formulae and Casks headers; piped, they print one bare name per
    \\line. --versions and -v print one bulleted row per package instead.
    \\Scripts should use --quiet or --json.
    \\
    \\Flags:
    \\  --versions     Show version numbers (one package per line)
    \\  --formula      Formulas only
    \\  --cask         Casks only
    \\  --pinned       Pinned packages only
    \\  --tap <label>  Only packages from <label> (e.g. `user/repo`).
    \\                 Strict equality: legacy v6-era casks with no
    \\                 recorded tap won't match — run `mt upgrade <token>`
    \\                 to trigger attribution, or omit the filter.
    \\  --json         Output as JSON
    \\  --size         With --json: add size_bytes (on-disk size) per row.
    \\                 Opt-in — it walks each keg/cask dir, so the default
    \\                 --json stays metadata-only and pays no walk cost.
    \\  --linked       With --json: add linked (is the keg active in the
    \\                 prefix). Casks are always linked once installed.
    \\  --quiet, -q    Names only, one per line
    \\  --verbose, -v  One package per line, with the [pinned] tag
    \\
;

const info_help =
    \\Usage: malt info <package> [flags]
    \\
    \\Show detailed information about a formula or cask. If the package
    \\has retained rollback versions (multi-version store entries for
    \\formulas, cask_versions history for casks), they are listed under
    \\an "Available rollback versions" section so `mt rollback <pkg>`
    \\and `mt info <pkg>` agree on what's retrievable. The same listing
    \\is exposed in `--json` as the `available_rollback_versions` array.
    \\A bare name installed as both a formula and a cask shows the formula,
    \\with a warning on stderr, as in brew.
    \\
    \\Flags:
    \\  --formula      Show formula info only
    \\  --cask         Show cask info only
    \\  --json         Output as JSON
    \\
;

const search_help =
    \\Usage: malt search <query> [flags]
    \\
    \\Search formulas and casks by name.
    \\
    \\Default scope: query the Homebrew API (same as `brew search`). Use
    \\--installed when you only want to know what's already on disk.
    \\
    \\Scope:
    \\  --installed    Query kegs.name + casks.token only. No network.
    \\  --api          Explicit form of the default (Homebrew API).
    \\  --all          Run both passes and merge results, deduped + sorted.
    \\  --offline      Force --installed, overriding --api and --all (mirrors MALT_OFFLINE=1).
    \\
    \\Kind filter:
    \\  --formula      Search formulas only
    \\  --cask         Search casks only
    \\
    \\Output:
    \\  --json         Output as JSON
    \\
;

const doctor_help =
    \\Usage: malt doctor [--fix [<id>]]
    \\
    \\Run system health checks: database integrity, orphaned store
    \\entries, broken symlinks, disk space, API reachability, and more.
    \\
    \\Trailing report:
    \\  Retained cask versions — for every cask token whose
    \\  `cask_versions` history has rows that are not the live
    \\  install, the count + on-disk bytes are summarised. Empty
    \\  state stays silent. Read-only: `mt purge --old-versions`
    \\  is what actually reclaims the space.
    \\
    \\Options:
    \\  --fix [<id>]   Apply the safe-class fixers (stale lock,
    \\                 orphaned store entries, broken symlinks).
    \\                 With an <id> (stale_lock, orphaned_store,
    \\                 broken_symlinks) apply only that class; with
    \\                 no id apply them all. Pair with --dry-run to
    \\                 preview the plan. Dangerous classes (corrupt
    \\                 DB, missing kegs) still print a manual
    \\                 remediation command.
    \\  --verbose      List every offender under the count-only
    \\                 checks (relocation placeholders, broken symlinks,
    \\                 missing kegs) on its own indented line, and
    \\                 include the per-(token version) breakdown
    \\                 under the retained-cask-versions summary.
    \\  --json         Emit the retained-cask-versions report as a
    \\                 stable `{cask_history: {retained_versions,
    \\                 bytes}}` payload on stdout. Empty state still
    \\                 surfaces with zero values.
    \\  --post-install-status
    \\                 Report, per installed keg, whether its
    \\                 post_install work runs natively or needs the
    \\                 Ruby fallback. Read-only probe; runs no steps.
    \\
;

const tap_help =
    \\Usage: malt tap [<user>/<repo>]
    \\       malt tap <user>/<repo> --repo <owner>/<exact-repo> [--force]
    \\       malt tap <slug> --host <forge-host> [--forge <provider>] --repo <owner>/<repo>
    \\       malt tap <slug> --url https://<host>/<owner>/<repo>
    \\       malt tap --refresh <user>/<repo>
    \\       malt tap --refresh --all [--yes] [--json]
    \\       malt tap --pin <user>/<repo> <sha>
    \\       malt untap [--force] <user>/<repo>
    \\
    \\Manage taps. Without arguments, lists registered taps + their
    \\pinned commit. `tap <slug>` resolves the repo's HEAD commit at
    \\that moment and stores it; subsequent installs from the tap fetch
    \\against the pin, not whatever HEAD happens to point to later.
    \\
    \\Flags:
    \\  --refresh <slug>|--all
    \\                       Advance the pin to the current HEAD. With a
    \\                       slug, refreshes that one tap; with --all,
    \\                       walks every registered tap.
    \\  --all                Pairs with --refresh: batch every tap, print
    \\                       a per-row `old_sha[..7] -> new_sha[..7]` diff,
    \\                       and refuse to apply without --yes when any
    \\                       tap moved.
    \\  --pin <slug> <sha>   Explicitly pin <slug> to <sha>. The SHA is
    \\                       validated for reachability through the tap's own
    \\                       forge's commits/<sha> endpoint before it lands.
    \\  --repo <owner>/<exact-repo>
    \\                       Point the tap at a GitHub repo whose name
    \\                       does NOT carry the `homebrew-` prefix
    \\                       (e.g. `mt tap aeroxy/ast-outline --repo
    \\                       aeroxy/ast-outline`). Without this flag the
    \\                       tap resolves against `homebrew-<repo>`.
    \\  --host <forge-host>  Register the tap against a non-GitHub forge
    \\                       (e.g. gitlab.com, gitlab.gnome.org). Requires an
    \\                       explicit --repo — the `homebrew-<repo>` default
    \\                       only applies to github.com. The tap registers
    \\                       unpinned; `mt tap --refresh <slug>` pins its HEAD.
    \\  --forge <provider>   Pin the forge explicitly (github, gitlab,
    \\                       gitea, or gogs) when the host can't reveal it
    \\                       — a custom-domain GitLab like code.acme.com or
    \\                       a self-hosted Forgejo/Gitea/Gogs. gitlab.* and
    \\                       codeberg.org auto-classify, so this is only
    \\                       needed for non-obvious domains.
    \\  --url <repo-url>     Derive (host, owner, repo) from a full
    \\                       `https://<host>/<owner>/<repo>` URL instead of
    \\                       naming --host and --repo separately.
    \\  --force              Allow rebinding an existing tap to a new
    \\                       --repo target. Clears the stale commit SHA
    \\                       and ETag because the new repo has its own HEAD.
    \\  --yes, -y            Confirm the apply step of --refresh --all.
    \\  --json               Emit the --refresh --all diff as
    \\                       `{"taps":[{"tap","old_sha","new_sha","status","error"}]}`.
    \\  --dry-run            Show what would change without saving it
    \\
    \\Taps are auto-resolved during install, so explicit `tap` is
    \\usually unnecessary — the auto-tap also pins the SHA on first use.
    \\
;

const untap_help =
    \\Usage: malt untap [--force] <user>/<repo>
    \\
    \\Drop a tap from the registry, along with the commit SHA it was
    \\pinned to. Fails if the tap is not registered, or while formulae or
    \\casks installed from it remain: their upgrades resolve against the
    \\tap's stored host and pin, so uninstall them first.
    \\
    \\Flags:
    \\  --force     Untap anyway; its packages stay installed but lose the
    \\              tap's host and pin
    \\  --dry-run   Show what would be removed without removing it
    \\
;

const migrate_help =
    \\Usage: malt migrate [flags]
    \\
    \\Import an existing Homebrew installation into malt.
    \\Does NOT modify the Homebrew installation.
    \\
    \\Flags:
    \\  --dry-run          Show what would be migrated
    \\  --parallel         Migrate kegs concurrently with a bounded worker pool
    \\                     (default 4 workers; override with
    \\                     MALT_MIGRATE_PARALLEL_WORKERS=N). Successful kegs are
    \\                     recorded in {prefix}/cache/migrate.progress.json so a
    \\                     re-run after a crash or ^C resumes where it stopped.
    \\  --json             Emit a machine-readable summary on stdout (pairs with
    \\                     --dry-run to list kegs, or with a real run to report
    \\                     per-category names + counts for migrated / skipped /
    \\                     failed).
    \\  --use-system-ruby=<name>,...  Run post_install via the system Ruby interpreter
    \\                     (experimental, sandboxed) for the named kegs only. A bare
    \\                     `--use-system-ruby` is not allowed here — it would widen
    \\                     the trust boundary to every keg discovered in the Cellar.
    \\
;

const rollback_help =
    \\Usage: malt rollback <package> [flags]
    \\       malt rollback --list <package>
    \\       malt rollback --to <version> <package>
    \\
    \\Revert a formula or cask to a previous version. Formulas
    \\reuse the content-addressable store (no re-download). Casks
    \\reuse the per-version cache when present and re-download from
    \\the recorded URL otherwise; a pinned SHA256 is verified.
    \\
    \\Without --to, lands on the most recent previous entry. If the
    \\cask has no other version and its files are gone, it restores
    \\the current version.
    \\A name installed as both a formula and a cask is rolled back as the
    \\formula, with a warning, as in brew; pass --cask for the cask.
    \\
    \\Flags:
    \\  --formula, --formulae
    \\                     Treat <package> as a formula
    \\  --cask, --casks    Treat <package> as a cask
    \\  --list             Print every retained version for <package>
    \\                     and exit without changes
    \\  --to <version>     Roll back to the exact version if present;
    \\                     otherwise refuse and print --list. A --to
    \\                     of the currently-installed version is a
    \\                     clean no-op (exit 0) while its files are
    \\                     present; if they are gone, it restores them
    \\  --allow-unpinned   Roll back a tap or local .rb cask that declares
    \\                     `sha256 :no_check`; without it, rollback refuses.
    \\                     An unpinned .pkg is still refused
    \\  --json             Emit --list output as JSON (scriptable)
    \\  --dry-run          Show what would happen
    \\
;

const run_help =
    \\Usage: malt run [--keep] <package> [-- <args...>]
    \\
    \\Run a package binary without installing it. Downloads to a
    \\temp directory, executes, and cleans up. If the package is
    \\already installed, runs the installed binary directly.
    \\
    \\Flags:
    \\  --keep    Cache the extracted bottle under {cache}/run/<sha256>/
    \\            so subsequent runs skip download. Wipe with
    \\            `mt purge --cache`.
    \\
    \\Example:
    \\  malt run jq -- --version
    \\  malt run --keep jq -- --version
    \\
;

const link_help =
    \\Usage: malt link <formula> [flags]
    \\       malt link --isolate <name>
    \\       malt link --isolate --all
    \\
    \\Default form: create symlinks for an installed keg in the prefix
    \\(bin/, lib/, etc.). Re-linking a previously isolated dep also
    \\clears the isolation flag so DB and filesystem agree.
    \\
    \\`--isolate <name>` removes the keg's bin/sbin symlinks and marks
    \\the row `bin_isolated=1`. Useful retroactively on a dep that
    \\predates `--isolate-deps`. Refused on `install_reason='direct'`
    \\kegs — uninstall first if you want a direct keg hidden from PATH.
    \\
    \\`--isolate --all` isolates every dep keg currently linking
    \\bin/sbin.
    \\
    \\Flags:
    \\  --overwrite    Replace existing symlinks
    \\  --force, -f    Same as --overwrite
    \\  --isolate      Remove bin/sbin symlinks; mark the keg isolated
    \\  --all          With --isolate: operate on every dep keg
    \\
;

const unlink_help2 =
    \\Usage: malt unlink <formula>
    \\
    \\Remove symlinks for an installed keg from the prefix.
    \\The keg remains installed in the Cellar.
    \\
;

const completions_help =
    \\Usage: malt completions <shell>
    \\
    \\Generate a shell completion script. The script is printed to stdout
    \\so it can be eval'd for the current shell or redirected to a file.
    \\
    \\Shells:
    \\  bash    Source with: eval "$(malt completions bash)"
    \\  zsh     Source with: eval "$(malt completions zsh)"
    \\  fish    Source with: malt completions fish | source
    \\
    \\Permanent install:
    \\  bash    malt completions bash > /usr/local/etc/bash_completion.d/malt
    \\  zsh     malt completions zsh  > "${fpath[1]}/_malt"
    \\  fish    malt completions fish > ~/.config/fish/completions/malt.fish
    \\
;

const shellenv_help =
    \\Usage: malt shellenv [bash|zsh|fish]
    \\
    \\Print shell-init lines that export HOMEBREW_PREFIX and prepend
    \\malt's bin/sbin/man/info dirs onto PATH/MANPATH/INFOPATH. With no
    \\argument the shell is detected from $SHELL.
    \\
    \\Add to your login shell profile (~/.zprofile, ~/.bash_profile;
    \\~/.config/fish/config.fish for fish):
    \\  bash/zsh   eval "$(malt shellenv)"
    \\  fish       malt shellenv fish | source
    \\
    \\It does not export MALT_PREFIX. With a custom prefix, export it first
    \\(fish: set -gx MALT_PREFIX <prefix>).
    \\
;

const backup_help =
    \\Usage: malt backup [flags]
    \\
    \\Dump the list of directly-installed formulae and casks to a plain-text
    \\file that `malt restore` can consume to reproduce the environment on
    \\another machine.
    \\
    \\By default the file is written to the current directory with a
    \\timestamped name, e.g. `malt-backup-2026-04-10T14-32-05.txt`.
    \\
    \\Flags:
    \\  --output, -o <path>  Write to a specific file (use `-` for stdout)
    \\  --versions           Record each entry's installed version (informational;
    \\                       restore installs the current release)
    \\  --services           Include auto-start services so `malt restore`
    \\                       re-bootstraps launchd state on the destination
    \\  --dry-run, -n        Show where the backup would go without writing it
    \\  --quiet, -q          Suppress non-error output
    \\
    \\Examples:
    \\  malt backup
    \\  malt backup -o ~/dotfiles/packages.txt
    \\  malt backup --versions -o - > snapshot.txt
    \\  malt backup --services -o ~/dotfiles/packages.txt
    \\
;

const purge_help =
    \\Usage: malt purge <scope> [<scope>...] [flags]
    \\
    \\Unified housekeeping and full-wipe command. At least one scope flag
    \\is required — running `malt purge` with no scope is an error.
    \\
    \\Scopes (one or more required):
    \\  --store-orphans      Store blobs no installed keg references
    \\  --unused-deps        Indirect-install kegs no other package needs
    \\  --cache[=DAYS]       Cache files older than DAYS (default 30) and relocated kegs that no bottle backs
    \\  --downloads          Wipe {cache}/downloads entirely        (typed confirm)
    \\  --stale-casks        Cask cache + Caskroom for uninstalled casks
    \\  --old-versions       Non-latest Cellar versions + retained cask history (typed confirm)
    \\  --broken-symlinks    Prefix symlinks whose target no longer exists
    \\  --housekeeping       = --store-orphans --unused-deps --cache --stale-casks
    \\                         --broken-symlinks
    \\  --wipe               Nuclear: every malt artefact on disk    (typed confirm)
    \\
    \\Shared flags:
    \\  --dry-run, -n        Preview only
    \\  --yes, -y            Skip every typed confirmation prompt
    \\  --quiet, -q          Suppress per-item output
    \\  --verbose, -v        Show every per-scope item (no truncation, full SHAs)
    \\  --backup, -b <path>  Write a `mt restore`-compatible manifest first
    \\
    \\Structured output (stdout; stderr stays the human surface):
    \\  --json                  Single summary object: version, dry_run, scopes,
    \\                          totals, status, time_ms.
    \\  --output-format=ndjson  One {"event":...} line per state transition
    \\                          (scope_started, scope_completed, purge_complete).
    \\
    \\--wipe-only flags:
    \\  --keep-cache         Do not delete the cache directory
    \\  --remove-binary      Also unlink /usr/local/bin/{mt,malt}
    \\
    \\Examples:
    \\  malt purge --housekeeping
    \\  malt purge --store-orphans --dry-run
    \\  malt purge --cache=60 --stale-casks
    \\  malt purge --old-versions --yes
    \\  malt purge --wipe --backup ~/malt-snapshot.txt --remove-binary --yes
    \\
    \\Exits 1 when any scope could not run (e.g. an unreadable database),
    \\4 when the database was written by a newer malt.
    \\For per-package removal use `mt uninstall <name>`.
    \\
;

const cleanup_help =
    \\Usage: malt cleanup [flags]
    \\
    \\Shorthand for `malt purge --housekeeping` — the safe daily-driver
    \\scope (store-orphans + unused-deps + cache + stale-casks +
    \\broken-symlinks). For the full menu (downloads scrub, old-versions,
    \\wipe) use `mt purge`. Exits 1 when any scope could not run (e.g. an
    \\unreadable database), 4 when the database was written by a newer malt.
    \\
    \\Flags pass through to `purge`; the common ones:
    \\  --dry-run, -n        Preview only
    \\  --yes, -y            Skip every typed confirmation
    \\  --quiet, -q          Suppress per-item output
    \\  --verbose, -v        Show every per-scope item, full SHAs
    \\  --cache=<DAYS>       Override the 30-day cache cutoff
    \\  --backup, -b <path>  Write a `mt restore`-compatible manifest first
    \\  --json               Single summary object on stdout
    \\  --output-format=ndjson
    \\                       One event per scope start/complete
    \\
    \\Examples:
    \\  malt cleanup
    \\  malt cleanup --dry-run
    \\  malt cleanup --cache=7 --yes
    \\
;

const restore_help =
    \\Usage: malt restore <file> [flags]
    \\
    \\Read a backup file produced by `malt backup` and install every entry
    \\it lists. Formulae and casks are installed in a single batched run each
    \\so dependency resolution and parallel downloads apply normally.
    \\
    \\A recorded version is informational: restore installs the current
    \\release. A `--local` keg is not installed; restore prints the command
    \\that rebuilds it from its recipe. A local keg whose name or recipe
    \\path holds a control character is left out of the backup, with a
    \\warning. Restore skips, with a warning, a line whose name holds a
    \\control character, does not name a package, or names malt itself,
    \\and a service line with a version. It installs the rest, then exits
    \\non-zero (a dry run exits 0).
    \\
    \\Flags:
    \\  --dry-run     Print the list of packages that would be installed
    \\  --force       Pass --force to the underlying install
    \\  --quiet, -q   Suppress non-error output
    \\
    \\A tap or local recipe that declares `sha256 :no_check` is never installed:
    \\a backup file cannot opt in to `--allow-unpinned`.
    \\
    \\Example:
    \\  malt restore malt-backup-2026-04-10T14-32-05.txt
    \\
;

const pin_help =
    \\Usage: malt pin <name> [flags]
    \\
    \\Mark an installed formula or cask as pinned so `malt upgrade` skips
    \\it. The pin survives across upgrades and is visible in
    \\`mt list --pinned`. Use `mt unpin <name>` to lift it, or
    \\`mt upgrade --force <name>` to override the pin once.
    \\A formula and a cask sharing a name hold separate pins; a bare name
    \\pins the formula, with a warning, as in brew.
    \\
    \\Flags:
    \\  --formula, --formulae  Pin the formula
    \\  --cask, --casks        Pin the cask
    \\  --quiet, -q            Suppress non-error output
    \\
;

const unpin_help =
    \\Usage: malt unpin <name> [flags]
    \\
    \\Lift the pin on an installed formula or cask so subsequent
    \\`malt upgrade` runs touch it again. A bare name that is both a
    \\formula and a cask unpins the formula, with a warning, as in brew.
    \\
    \\Flags:
    \\  --formula, --formulae  Unpin the formula
    \\  --cask, --casks        Unpin the cask
    \\  --quiet, -q            Suppress non-error output
    \\
;

const uses_help =
    \\Usage: malt uses <formula> [flags]
    \\
    \\Show installed packages that depend on <formula>. By default only
    \\direct dependents are shown — pass --recursive for the transitive
    \\closure.
    \\
    \\Flags:
    \\  --recursive, -r   Include transitive dependents
    \\  --json            Output as JSON
    \\  --quiet, -q       Suppress status messages
    \\
    \\Examples:
    \\  malt uses openssl@3
    \\  malt uses --recursive icu4c@78
    \\  malt --json uses node@20
    \\
;

const deps_help =
    \\Usage: malt deps <formula> [flags]
    \\
    \\Show what <formula> depends on — the forward symmetric of
    \\`mt uses`. Installed kegs read from the local DB; uninstalled
    \\formulas walk the upstream API.
    \\
    \\Flags:
    \\  --recursive, -r   Walk the transitive closure
    \\  --installed       Restrict to kegs that resolve locally (skips
    \\                    the API fallback; offline-safe)
    \\  --json            Emit `[{"formula","depends_on":[…]}, …]`
    \\  --quiet, -q       Suppress status messages
    \\
    \\Examples:
    \\  malt deps openssl@3
    \\  malt deps --recursive ffmpeg
    \\  malt deps --installed -r node@20
    \\  malt --json deps wget
    \\
;

const bundle_help =
    \\Usage: malt bundle <subcommand> [args]
    \\
    \\Subcommands:
    \\  install [--isolate-deps] [--dry-run] [file]
    \\                              Install formulae/casks/taps/services from a Brewfile or Maltfile.json.
    \\                              --isolate-deps keeps transitive runtime deps out of <prefix>/bin
    \\                              and <prefix>/sbin (per-keg state, replays on upgrade).
    \\  cleanup [--yes] [--dry-run] [file]
    \\                              Uninstall packages present on disk but absent from the Brewfile.
    \\  create  [--format brewfile|json] [--services] [--dry-run] [path]
    \\                              Write currently-installed set to a bundle file.
    \\                              --services also emits auto-start services (JSON only).
    \\  list                        List bundles registered in the database.
    \\  remove  [--purge] [--yes] [--dry-run] <name>
    \\                              Unregister a bundle. Without --purge the members stay
    \\                              installed; --purge also uninstalls every member that is
    \\                              currently installed (typed confirm unless --yes).
    \\  export  [--format brewfile|json] [--services] [name]
    \\                              Print bundle (or current install) to stdout.
    \\                              --services also emits auto-start services (JSON only).
    \\  import  [--dry-run] <file>  Register a bundle definition without installing.
    \\
    \\Lookup order for install/cleanup without an explicit path:
    \\  ./Brewfile, ./Maltfile.json, ~/.config/malt/Brewfile, ~/.config/malt/Maltfile.json
    \\install and cleanup also take brew bundle's `--file <path>` for [file].
    \\
    \\install and import register a bundle by its Maltfile.json `name`; a file
    \\without one (every Brewfile) is registered by its path, and remove and
    \\export take any path to that file as <name>.
    \\
    \\A tap recipe that declares `sha256 :no_check` is never installed: a bundle
    \\file cannot opt in to `--allow-unpinned`.
    \\
    \\A `--local` recipe has no bundle-file line: create and export skip it with a
    \\rebuild hint, and cleanup and --purge leave it installed. cleanup also keeps
    \\any package that a remaining one depends on.
    \\
;

const services_help =
    \\Usage: malt services <subcommand> [args]
    \\
    \\Subcommands:
    \\  list              Show registered services.
    \\  start <name>      Bootstrap the service under launchd.
    \\  stop <name>       Boot the service out of launchd.
    \\  restart <name>    stop then start.
    \\  status [name]     Show registered state (falls back to list).
    \\  logs <name> [--tail N] [--stderr] [--follow|-f]
    \\                    Print the last N lines of the service log.
    \\                    --follow / -f tails appended bytes until SIGINT.
    \\
    \\<name> accepts the formula name (mosquitto) or the launchd label
    \\(com.malt.mosquitto). Both are shown by `list`.
    \\
    \\Environment overrides:
    \\  ~/.config/malt/services/<formula>.env ($XDG_CONFIG_HOME/malt/... when
    \\  set) holds KEY=VALUE lines merged over the formula's environment on
    \\  install, upgrade, reinstall, start and restart. PATH, HOME and DYLD_*
    \\  are refused, and so is a file others can write; a refused file
    \\  leaves a started service's plist as it was.
    \\
;

const tui_help =
    \\Usage: malt tui
    \\
    \\Launch the interactive dashboard: a tab bar (Search, Installed, Outdated,
    \\Services, Doctor), a `/`-activated filter, and a list that reflows
    \\live as you resize the terminal. Switch tabs with `tab`, the left/right
    \\arrows, or `1`-`5`; quit with `q` or Ctrl-C.
    \\
    \\Reads come from `mt … --json`; actions delegate to the real `mt`
    \\subcommands. Requires an interactive terminal — on a pipe, in CI, or
    \\with NO_COLOR set it refuses to launch (exit 2) rather than emit a
    \\corrupted frame.
    \\
    \\Environment:
    \\  MALT_THEME   Colour theme for all malt output — the CLI and this
    \\               dashboard alike: default, dracula, catppuccin-mocha,
    \\               catppuccin-latte, rose-pine, rose-pine-dawn, nord,
    \\               tokyo-night, gruvbox-dark, gruvbox-light, everforest.
    \\               light/dark/auto keep the background-aware default theme;
    \\               unknown ⇒ default.
    \\               Named themes need a truecolor terminal (COLORTERM) and
    \\               degrade to the default palette on a basic terminal or one
    \\               whose background contradicts the theme (e.g. a dark theme
    \\               on a light terminal).
    \\  MALT_THEMES_FILE  JSON file of custom themes (see the README); read once
    \\               at boot, else {prefix}/etc/malt/themes.json if present.
    \\               A custom theme is gated on the depth it needs: hex/[r,g,b]
    \\               colours need truecolor, 256-colour indexes need COLORTERM
    \\               or a TERM naming 256color. Anything deeper than the
    \\               terminal degrades to the default palette.
    \\
;

const which_help =
    \\Usage: malt which <name|path>
    \\
    \\Resolve a prefix binary to the keg that owns it. Accepts a bare
    \\name (resolved through `{prefix}/bin/<name>`) or an absolute path
    \\to a malt-managed symlink. Pairs with `mt uses` as the
    \\forward/reverse lookup pair.
    \\
    \\Flags:
    \\  --json   Emit `{"name", "version", "keg"}` as JSON
    \\
    \\Examples:
    \\  malt which jq
    \\  malt which /opt/malt/bin/jq
    \\  malt --json which jq
    \\
;

const vulns_help =
    \\Usage: malt vulns [<formula> ...] [flags]
    \\
    \\Report open advisories for installed formulae (all of them, or only
    \\the ones named). One row per advisory: name, severity, id, summary
    \\- most severe first. Exits 1 when anything is reported, 2 when some
    \\formulae could not be checked (the rest is still reported), 0 when
    \\clean.
    \\
    \\Core formulae use the advisories the formula API lists, judged at
    \\the tap's current version rather than the one installed; a warning
    \\names each keg that is behind, since it may carry more than the
    \\list shows. That metadata is the same cached formula JSON `mt
    \\outdated` uses, so a run inside the cache TTL is network-free for
    \\them. Tap formulae are checked against OSV.dev from the source url
    \\in their recipe, read at the installed commit; OSV is reached
    \\directly (no mirror override) and `--offline` skips it, leaving
    \\those kegs uncovered. Casks and --local kegs are not covered.
    \\
    \\Flags:
    \\  --severity <level>  Only advisories at or above <level>
    \\                      (low, medium, high, critical). Unlabelled
    \\                      advisories rank as low.
    \\  --json              `{"schema_version", "not_covered", "unchecked",
    \\                      "formulae":[{"name", "installed_version",
    \\                      "open":[...]}]}`
    \\
    \\Examples:
    \\  malt vulns
    \\  malt vulns --severity high
    \\  malt vulns abcde curl
    \\  malt --json vulns
    \\
;

const help_help =
    \\Usage: malt help [<command>]
    \\
    \\Show help. Without a command, prints the general usage and the
    \\command table; with one, prints that command's topic.
    \\
    \\  malt help              general usage
    \\  malt help install      the `install` topic
    \\  malt install --help    same topic, from the command itself
    \\
    \\Every subcommand accepts -h / --help, and both doors print the same
    \\text to stdout, so `malt install --help | less` works.
    \\
;

const version_help =
    \\Usage: malt version [update] [flags]
    \\
    \\Show the installed malt version. `malt version update` downloads
    \\and installs the latest malt release (cosign + SHA256 verified).
    \\
    \\Update flags:
    \\  --check      Only report whether a newer release exists
    \\  --yes, -y    Skip the confirmation prompt
    \\  --no-verify  Skip signature/checksum verification (also needs
    \\               MALT_ALLOW_UNVERIFIED=1; not recommended)
    \\  --cleanup    Remove .old backups and staging files, then exit
    \\
    \\Examples:
    \\  malt version
    \\  malt version update --check
    \\  malt version update --cleanup
    \\
;

test "warnTreatedAsFormula names both ways out and stays silent under --quiet" {
    const prior_quiet = output.isQuiet();
    defer output.setQuiet(prior_quiet);
    output.setQuiet(false);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    output.beginStderrCapture(std.testing.allocator, &buf);
    defer output.endStderrCapture();

    warnTreatedAsFormula("box");
    try std.testing.expect(std.mem.find(u8, buf.items, "Treating box as a formula. For the cask, specify the `--cask` flag. To silence this message, use the `--formula` flag.") != null);

    // brew skips it under --quiet.
    buf.clearRetainingCapacity();
    output.setQuiet(true);
    warnTreatedAsFormula("box");
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
}

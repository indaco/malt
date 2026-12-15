#!/usr/bin/env bash
# scripts/smokes/local-smoke-install.sh — heavy install regression guard
#
# Runs real installs against an isolated MALT_PREFIX/MALT_CACHE to catch
# regressions in the bottle download → SHA verify → extract pipeline that
# CI's smoke_test.sh skips for time and bandwidth reasons. Designed for
# pre-push gating (path-aware, in justfile) and pre-release validation.
#
# Cases (each from a fresh sandbox state, so failures isolate cleanly):
#   • mt install node           — large dependency graph (24 packages),
#                                 exercises parallel download + post_install.
#   • mt install zig            — formula bottle path with intra-bundle
#                                 relative symlinks (.xctoolchain layout).
#   • mt install rust           — sibling-formula symlinks (rust -> llvm)
#                                 plus ca-certificates as a dep — pins the
#                                 dispatcher post_install path end-to-end.
#   • mt install go             — classic large-bottle formula, no post_install.
#   • mt install --cask raycast — cask DMG path + /Applications artifact.
#                                 Exercises headResolved redirect-follow
#                                 + DMG mount/install.
#   • mt install --cask copilot-cli — cask `binary` artifact (symlinks a CLI
#                                 into $PREFIX/bin). Exercises the
#                                 non-/Applications cask codepath. The
#                                 same cask also drives the cask-side
#                                 pin/unpin round-trip (mt pin / unpin /
#                                 list --pinned / upgrade --pinned --dry-run /
#                                 upgrade <pinned-cask> no-op).
#   • mt install python@3.14 (long prefix) — install_name_tool overflow
#                                 fallback. python@3.14 has the tightest
#                                 @@HOMEBREW_CELLAR@@ slots in homebrew/core;
#                                 under any prefix > 12 bytes the in-place
#                                 patcher overflows by one byte and the
#                                 fallback grows the slot via subprocess.
#                                 The case verifies otool sees the long
#                                 path AND python3.14 actually loads at
#                                 runtime under the long prefix.
#   • mt install --only-dependencies wget — brew-parity flag. Asserts the
#                                 top-level is skipped, deps land marked
#                                 `dependency`, and `mt purge --unused-deps`
#                                 reclaims them with no direct retention.
#   • third-party tap formulas    — see TAP_FORMULAS below. Every case
#                                 above arrives as a core bottle; these
#                                 pin the tap artifact path, where the
#                                 archive is whatever upstream published
#                                 and the prefix is rewritten after the
#                                 fact.
#
# Time/bandwidth: ~30-40 min, ~4 GB downloaded fresh.
#
# Cleanup: every cask installed by this run is `mt uninstall`-ed on both
# exit paths — casks are the only state that escapes MALT_PREFIX, and a
# leftover /Applications app would make every later run SKIP that case.
# On success (FAIL=0) formulas are uninstalled too and the EXIT trap wipes
# the temp PREFIX/CACHE/LOGDIR. On failure, formulas and the prefix/cache/
# logdir stay around for triage (matches scripts/local-bench.sh behavior).
#
# App casks are SKIPPED when the target /Applications/<App>.app
# already exists — we never trample the user's pre-existing apps.
# Binary casks land under $MALT_PREFIX/bin so they never need that guard.
#
# Usage:
#   ./scripts/smokes/local-smoke-install.sh
#   MT_BIN=./zig-out/bin/mt ./scripts/smokes/local-smoke-install.sh

set -uo pipefail

MT_BIN="${MT_BIN:-./zig-out/bin/malt}"

if [[ ! -x "$MT_BIN" ]]; then
  echo "smoke-install: $MT_BIN not found or not executable" >&2
  echo "smoke-install: run 'zig build' first (or set MT_BIN)" >&2
  exit 2
fi
MT_BIN="$(cd "$(dirname "$MT_BIN")" && pwd)/$(basename "$MT_BIN")"

# Short prefix for the main loop. Most bottles' load-command slots fit
# any reasonable prefix in-place; using 11 bytes keeps the fast path
# in scope for the bulk of the run. The python@3.14 case below uses
# its own 13-byte prefix to actively exercise the install_name_tool
# overflow fallback.
PREFIX=$(mktemp -d /tmp/mt.XXX)
CACHE=$(mktemp -d /tmp/mc.XXX)
LOGDIR=$(mktemp -d /tmp/ml.XXX)
# /tmp/mt_tahoe + /tmp/mc_tahoe are the python overflow-fallback case's
# fixed sandbox paths; sweep them too so an early abort never strands
# them on disk.
trap 'rm -rf "$PREFIX" "$CACHE" "$LOGDIR" /tmp/mt_tahoe /tmp/mc_tahoe' EXIT

export MALT_PREFIX="$PREFIX"
export MALT_CACHE="$CACHE"
# Deterministic, machine-parseable output.
export NO_COLOR=1
export MALT_NO_EMOJI=1

# Upstream failures only; no `Failed to install` (that also wraps malt's
# extract/relocate/dep errors, which this smoke exists to catch).
TRANSIENT_RE='rate limit|Network failure|Cannot fetch tap from GitHub|Tap formula/cask not found|Could not resolve|Failed to download|Download failed with status|SHA256 mismatch'

PASS=0
FAIL=0
SKIP=0
FAILURES=()
SKIPS=()
INSTALLED_FORMULAS=()
INSTALLED_CASKS=()

# Run a command; log to LOGDIR; print PASS/FAIL; return its exit status
# so callers can branch on success (e.g. to track what was installed).
run() {
  local tag="$1"
  shift
  local log
  log="$LOGDIR/$(printf '%s' "$tag" | tr -c 'A-Za-z0-9' _).log"
  printf '  RUN   [%s] %s\n' "$tag" "$*"
  if "$@" >"$log" 2>&1; then
    printf '  PASS  [%s]\n' "$tag"
    PASS=$((PASS + 1))
    return 0
  fi
  local rc=$?
  printf '  FAIL  [%s] rc=%s log=%s\n' "$tag" "$rc" "$log"
  sed -n '1,30p' "$log" | sed 's/^/        | /'
  printf '        --- tail ---\n'
  tail -30 "$log" | sed 's/^/        | /'
  FAIL=$((FAIL + 1))
  FAILURES+=("$tag")
  return "$rc"
}

# Install a formula and remember it for success-time cleanup.
install_formula() {
  local tag="$1" name="$2"
  if run "$tag" "$MT_BIN" install "$name"; then
    INSTALLED_FORMULAS+=("$name")
  fi
}

# Install a cask, but only if its /Applications/<App>.app slot is empty.
# Refusing to overwrite a pre-existing user install means uninstall on
# success can never remove something the user wants to keep.
install_cask() {
  local tag="$1" cask="$2" app_name="$3"
  local app_path="/Applications/$app_name"
  if [ -e "$app_path" ]; then
    printf '  SKIP  [%s] %s pre-exists; cask install would overwrite a user app\n' "$tag" "$app_path"
    SKIP=$((SKIP + 1))
    SKIPS+=("$tag")
    return
  fi
  if run "$tag" "$MT_BIN" install --cask "$cask"; then
    INSTALLED_CASKS+=("$cask")
  fi
}

# Install a cask whose only artifact is a `binary` (CLI tool) — no
# /Applications slot, so the app-pre-exists guard does not apply. The
# binary symlink lands under $MALT_PREFIX/bin, so it cannot collide
# with anything outside the sandbox.
install_binary_cask() {
  local tag="$1" cask="$2"
  if run "$tag" "$MT_BIN" install --cask "$cask"; then
    INSTALLED_CASKS+=("$cask")
  fi
}

# python@3.14 + a >12-byte MALT_PREFIX is the canonical install_name_tool
# overflow case: tight @@HOMEBREW_CELLAR@@ slots overflow by one byte
# and the in-place patcher hands them to install_name_tool. We pin both
# the patched-binary shape (otool sees the long path) and the runtime
# (python3.14 imports ssl, proving the rewritten LC_LOAD_DYLIBs resolve
# under dyld). Self-contained: own prefix/cache, own cleanup.
# Cask pin/unpin round-trip end-to-end against an installed cask. Pins
# the cask, asserts `mt list --pinned` surfaces it, asserts a follow-up
# `mt upgrade <token>` is a quiet no-op (pinned skip), exercises the
# audit flag pair, then unpins so the cleanup pass can uninstall cleanly.
pin_cask_round_trip() {
  local tag="smoke.install.cask.pin"
  local cask="$1"

  if ! { got=$("$MT_BIN" list --cask -q 2>/dev/null) && grep -qx "$cask" <<<"$got"; }; then
    printf '  SKIP  [%s] %s not installed; pin round-trip needs a live cask\n' "$tag" "$cask"
    SKIP=$((SKIP + 1))
    SKIPS+=("$tag")
    return
  fi

  if ! run "$tag.pin" "$MT_BIN" pin "$cask"; then return; fi

  if { got=$("$MT_BIN" list --pinned -q 2>/dev/null) && grep -qx "$cask" <<<"$got"; }; then
    printf '  PASS  [%s.list] %s visible in mt list --pinned\n' "$tag" "$cask"
    PASS=$((PASS + 1))
  else
    printf '  FAIL  [%s.list] %s missing from mt list --pinned\n' "$tag" "$cask"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.list")
  fi

  # `mt upgrade <pinned-cask>` must short-circuit before fetchCask — exit 0,
  # no error. The dim "pinned, skipped" line lives on stderr/stdout; we only
  # assert the exit code here so terminal styling never flakes the test.
  run "$tag.upgrade.skipped" "$MT_BIN" upgrade "$cask"

  # The audit flag pair must reach the cask path now (T-062a). Both run
  # against the live API; a network blip is tolerated as long as the
  # binary itself doesn't crash.
  run "$tag.outdated.pinned-only" "$MT_BIN" outdated --pinned-only
  run "$tag.upgrade.pinned-dry" "$MT_BIN" upgrade --pinned --dry-run

  run "$tag.unpin" "$MT_BIN" unpin "$cask"
}

install_python_overflow_fallback() {
  local tag="smoke.install.python_overflow_fallback"
  # Fixed paths so the global EXIT trap below can reach them by literal
  # name without inheriting the function's locals (which are unset
  # under `set -u` once the function returns).
  local long_prefix=/tmp/mt_tahoe # 13 bytes — just over the placeholder
  local long_cache=/tmp/mc_tahoe
  rm -rf "$long_prefix" "$long_cache"

  if MALT_PREFIX="$long_prefix" MALT_CACHE="$long_cache" \
    run "$tag" "$MT_BIN" install python@3.14; then
    local libpath
    libpath=$(find "$long_prefix/Cellar/python@3.14" -name 'libpython3.14.dylib' 2>/dev/null | head -1)
    if [[ -n "$libpath" ]] && grep -q "$long_prefix" < <(otool -L "$libpath" 2>/dev/null); then
      printf '  PASS  [%s.otool] long prefix in LC_LOAD_DYLIB\n' "$tag"
      PASS=$((PASS + 1))
    else
      printf '  FAIL  [%s.otool] %s missing from LC_LOAD_DYLIB\n' "$tag" "$long_prefix"
      FAIL=$((FAIL + 1))
      FAILURES+=("$tag.otool")
    fi
    if MALT_PREFIX="$long_prefix" "$long_prefix/bin/python3.14" \
      -c 'import ssl' >/dev/null 2>&1; then
      printf '  PASS  [%s.runtime] python3.14 imports ssl under long prefix\n' "$tag"
      PASS=$((PASS + 1))
    else
      printf '  FAIL  [%s.runtime] python3.14 dyld broken under long prefix\n' "$tag"
      FAIL=$((FAIL + 1))
      FAILURES+=("$tag.runtime")
    fi
    MALT_PREFIX="$long_prefix" "$MT_BIN" uninstall python@3.14 >/dev/null 2>&1 || true
  fi
  rm -rf "$long_prefix" "$long_cache"
}

# Pin the --only-dependencies contract end-to-end against a live formula.
# wget is the canonical "warm the store before building from source" target:
# half a dozen recognizable deps (libidn2, openssl@3, ...) and no
# post_install drama. The same case also exercises `mt purge --unused-deps`
# from both sides:
#
#   * libidn2 is wget-exclusive in this sandbox (no direct keg pulls it
#     in), so it MUST purge.
#   * ca-certificates sits two levels deep from `node` (node → openssl@3 →
#     ca-certificates) — the recursive orphan walk must classify it as
#     retained, so it MUST survive. A flat one-level walk would mis-purge
#     it; this assertion is the early signal if that regression returns.
install_only_deps_wget() {
  local tag="smoke.install.only_deps.wget"
  local target="wget"
  # libidn2 is wget's most stable transitive dep across recent bottles;
  # if homebrew/core ever drops it the assertion below is the early signal.
  local sentinel_dep="libidn2"
  # ca-certificates is the canonical transitive-retention witness: every
  # bottled SSL stack pulls it in, so it lives under node/rust/go too.
  local retained_dep="ca-certificates"

  if ! run "$tag" "$MT_BIN" install --only-dependencies "$target"; then
    return
  fi

  if grep -qx "$target" < <("$MT_BIN" list -q 2>/dev/null); then
    printf '  FAIL  [%s.absent] %s leaked into mt list\n' "$tag" "$target"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.absent")
  else
    printf '  PASS  [%s.absent] top-level %s correctly skipped\n' "$tag" "$target"
    PASS=$((PASS + 1))
  fi

  if { got=$("$MT_BIN" list -q 2>/dev/null) && grep -qx "$sentinel_dep" <<<"$got"; }; then
    printf '  PASS  [%s.dep] %s installed as indirect dep\n' "$tag" "$sentinel_dep"
    PASS=$((PASS + 1))
  else
    printf '  FAIL  [%s.dep] expected dep %s not installed\n' "$tag" "$sentinel_dep"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.dep")
  fi

  # Two-sided purge contract:
  #   - reclaim items with no direct retainer (libidn2)
  #   - retain items reachable through any direct keg's transitive graph
  #     (ca-certificates, retained via node → openssl@3)
  if run "$tag.purge" "$MT_BIN" purge --unused-deps --yes; then
    if grep -qx "$sentinel_dep" < <("$MT_BIN" list -q 2>/dev/null); then
      printf '  FAIL  [%s.purge] %s survived purge --unused-deps\n' "$tag" "$sentinel_dep"
      FAIL=$((FAIL + 1))
      FAILURES+=("$tag.purge")
    else
      printf '  PASS  [%s.purge] purge --unused-deps reclaimed %s\n' "$tag" "$sentinel_dep"
      PASS=$((PASS + 1))
    fi

    if { got=$("$MT_BIN" list -q 2>/dev/null) && grep -qx "$retained_dep" <<<"$got"; }; then
      printf '  PASS  [%s.purge.retained] %s retained via transitive closure\n' "$tag" "$retained_dep"
      PASS=$((PASS + 1))
    else
      printf '  FAIL  [%s.purge.retained] %s wrongly purged — orphan walk regressed?\n' "$tag" "$retained_dep"
      FAIL=$((FAIL + 1))
      FAILURES+=("$tag.purge.retained")
    fi
  fi
}

# Warm-cache reuse for the tap-archive cache: `--download-only` populates
# `$MALT_CACHE/Tap/<sha>.<ext>` and leaves Cellar+kegs untouched; a
# follow-up `mt install` consumes the warmed bytes without growing the
# cache. The single new install-surface contract from T-048 — the
# bottle/cask warm-reuse paths are pinned by
# `scripts/regressions/install_download_only.sh`.
#
# Transient tap-resolution failures (rate limit, DNS blip) shape-match
# the existing `install_tap_tmp_cleanup` regression handling: SKIP, not
# FAIL, so the smoke stays honest about what's verifiable today.
install_download_only_tap_reuse() {
  local tag="smoke.install.download_only.tap"
  local slug="indaco/tap/sley"
  local name="sley"
  local cache_dir="$CACHE/Tap"

  local dl_log
  dl_log="$LOGDIR/$(printf '%s' "$tag.dl" | tr -c 'A-Za-z0-9' _).log"
  printf '  RUN   [%s.dl] %s install --download-only %s\n' "$tag" "$MT_BIN" "$slug"
  if ! "$MT_BIN" install --download-only "$slug" >"$dl_log" 2>&1; then
    if grep -qE "$TRANSIENT_RE" "$dl_log"; then
      printf '  SKIP  [%s] %s: transient classified failure\n' "$tag" "$slug"
      grep -m1 -E "$TRANSIENT_RE" "$dl_log" | sed 's/^/        | /'
      SKIP=$((SKIP + 1))
      SKIPS+=("$tag")
      return
    fi
    printf '  FAIL  [%s.dl] %s --download-only failed\n' "$tag" "$slug"
    tail -30 "$dl_log" | sed 's/^/        | /'
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.dl")
    return
  fi
  printf '  PASS  [%s.dl] %s --download-only completed\n' "$tag" "$slug"
  PASS=$((PASS + 1))

  if [[ -d "$PREFIX/Cellar/$name" ]]; then
    printf '  FAIL  [%s.dl.cellar] Cellar/%s populated by --download-only\n' "$tag" "$name"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.dl.cellar")
    return
  fi
  printf '  PASS  [%s.dl.cellar] Cellar/%s absent after --download-only\n' "$tag" "$name"
  PASS=$((PASS + 1))

  local cache_before
  cache_before=$(find "$cache_dir" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$cache_before" -lt 1 ]]; then
    printf '  FAIL  [%s.dl.cache] cache/Tap empty after --download-only\n' "$tag"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.dl.cache")
    return
  fi
  printf '  PASS  [%s.dl.cache] cache/Tap holds %s archive(s)\n' "$tag" "$cache_before"
  PASS=$((PASS + 1))

  if ! run "$tag.reuse" "$MT_BIN" install "$slug"; then
    return
  fi
  INSTALLED_FORMULAS+=("$name")

  if [[ ! -d "$PREFIX/Cellar/$name" ]]; then
    printf '  FAIL  [%s.reuse.cellar] Cellar/%s missing after follow-up install\n' "$tag" "$name"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.reuse.cellar")
    return
  fi
  printf '  PASS  [%s.reuse.cellar] Cellar/%s populated by follow-up install\n' "$tag" "$name"
  PASS=$((PASS + 1))

  local cache_after
  cache_after=$(find "$cache_dir" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$cache_after" != "$cache_before" ]]; then
    printf '  FAIL  [%s.reuse.cache] cache/Tap grew on follow-up (before=%s after=%s)\n' "$tag" "$cache_before" "$cache_after"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.reuse.cache")
    return
  fi
  printf '  PASS  [%s.reuse.cache] cache/Tap stable across reuse (count=%s)\n' "$tag" "$cache_after"
  PASS=$((PASS + 1))
}

# Third-party tap formulas, each pinning a shape a core bottle never
# produces:
#
#   cliamp   — a raw uncompressed binary, no archive at all, plus declared
#              runtime deps: the artifact must be relocated and the tap
#              formula's dep closure resolved.
#   myx      — a tap slug that already carries `homebrew-`, which has to
#              canonicalise to the same tap as the bare spelling. The
#              matching regression only proves it resolves; this proves it
#              installs. tar.gz artifact, formula defines its own methods.
#   heroku   — tar.xz unpacked through a `Dir[]` glob and an `inreplace`,
#              landing in libexec with completions, so relocation has to
#              reach past bin/.
#   bun      — a zip artifact, the one container format the other cases
#              never exercise.
#   pulumi   — a tar.gz carrying a whole directory of binaries rather than
#              one, so relocation is proven across a multi-artifact payload.
#
# A tap that upstream retagged, took down, or rate-limited SKIPs — that is
# state we do not control. Every other failure is ours. Same classification
# as install_download_only_tap_reuse above.
#
# Fields: tag | slug | keg name | binary expected under $MALT_PREFIX/bin
TAP_FORMULAS=(
  "smoke.install.tap.cliamp|bjarneo/cliamp/cliamp|cliamp|cliamp"
  "smoke.install.tap.myx|HaseebKhalid1507/homebrew-tap/myx|myx|myx"
  "smoke.install.tap.heroku|heroku/brew/heroku|heroku|heroku"
  "smoke.install.tap.bun|oven-sh/bun/bun|bun|bun"
  "smoke.install.tap.pulumi|pulumi/tap/pulumi|pulumi|pulumi"
  # Payload nested in one wrapper dir, plus a sibling dep from the same tap
  # that the formula names unqualified - neither shape any other case covers.
  "smoke.install.tap.mongodb|mongodb/brew/mongodb-community|mongodb-community|mongod"
)

# Install one tap formula. A clean exit is only half the contract: the
# artifact also has to be reachable under the sandbox prefix, which is
# what a botched relocation breaks while still exiting 0.
install_tap_formula() {
  local tag="$1" slug="$2" name="$3" bin_name="$4"
  local log rc=0
  log="$LOGDIR/$(printf '%s' "$tag" | tr -c 'A-Za-z0-9' _).log"
  printf '  RUN   [%s] %s install %s\n' "$tag" "$MT_BIN" "$slug"
  "$MT_BIN" install "$slug" >"$log" 2>&1 || rc=$?

  if [[ "$rc" -ne 0 ]]; then
    if grep -qE "$TRANSIENT_RE" "$log"; then
      printf '  SKIP  [%s] %s: transient classified failure\n' "$tag" "$slug"
      grep -m1 -E "$TRANSIENT_RE" "$log" | sed 's/^/        | /'
      SKIP=$((SKIP + 1))
      SKIPS+=("$tag")
      return
    fi
    printf '  FAIL  [%s] rc=%s log=%s\n' "$tag" "$rc" "$log"
    sed -n '1,30p' "$log" | sed 's/^/        | /'
    printf '        --- tail ---\n'
    tail -30 "$log" | sed 's/^/        | /'
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag")
    return
  fi

  printf '  PASS  [%s]\n' "$tag"
  PASS=$((PASS + 1))
  INSTALLED_FORMULAS+=("$name")

  if [[ -x "$PREFIX/bin/$bin_name" ]]; then
    printf '  PASS  [%s.bin] %s relocated under the sandbox prefix\n' "$tag" "$bin_name"
    PASS=$((PASS + 1))
  else
    printf '  FAIL  [%s.bin] %s missing from %s/bin\n' "$tag" "$bin_name" "$PREFIX"
    FAIL=$((FAIL + 1))
    FAILURES+=("$tag.bin")
  fi
}

install_tap_formulas() {
  local entry tag slug name bin_name
  for entry in "${TAP_FORMULAS[@]}"; do
    IFS='|' read -r tag slug name bin_name <<<"$entry"
    install_tap_formula "$tag" "$slug" "$name" "$bin_name"
  done
}

# Reverse what we installed. Best-effort: a stuck uninstall must not block
# the script from completing.
#
# Casks run on both exit paths because they touch /Applications; formulas
# live entirely under MALT_PREFIX and are torn down on success only, so a
# red run keeps the prefix intact for triage.
cleanup_casks() {
  printf '\n── Cleanup ───────────────────────────────────────\n'
  local item out
  for item in "${INSTALLED_CASKS[@]}"; do
    printf '  uninstall cask %s\n' "$item"
    out=$("$MT_BIN" uninstall --cask "$item" 2>&1) ||
      printf '  WARN: uninstall --cask %s exited non-zero (continuing): %s\n' "$item" "$out"
  done
}

cleanup_formulas() {
  local item out
  # Forced because only top-level installs are tracked: a dependency the
  # script never named still holds a reference and would refuse an otherwise
  # correct teardown (mongosh, pulled in by mongodb-community, pins node).
  for item in "${INSTALLED_FORMULAS[@]}"; do
    printf '  uninstall formula %s\n' "$item"
    out=$("$MT_BIN" uninstall --force "$item" 2>&1) ||
      printf '  WARN: uninstall %s exited non-zero (continuing): %s\n' "$item" "$out"
  done
}

printf '── Local install smoke ───────────────────────────\n'
printf '  PREFIX=%s (%d bytes)\n' "$PREFIX" "${#PREFIX}"
printf '  CACHE=%s\n' "$CACHE"
printf '  MT_BIN=%s\n\n' "$MT_BIN"

run smoke.update "$MT_BIN" update
install_download_only_tap_reuse
install_tap_formulas
install_formula smoke.install.node node
install_formula smoke.install.zig zig
install_formula smoke.install.rust rust
install_formula smoke.install.go go
install_cask smoke.install.cask.raycast raycast Raycast.app
install_binary_cask smoke.install.cask.copilot-cli copilot-cli
pin_cask_round_trip copilot-cli
install_python_overflow_fallback
install_only_deps_wget

printf '\n── Summary ───────────────────────────────────────\n'
printf '  passed: %d\n' "$PASS"
printf '  failed: %d\n' "$FAIL"
printf '  skipped: %d\n' "$SKIP"
if ((SKIP > 0)); then
  printf '  skips: %s\n' "${SKIPS[*]}"
fi
if ((FAIL > 0)); then
  printf '  failures: %s\n' "${FAILURES[*]}"
  cleanup_casks
  printf '\n  triage state preserved in:\n'
  printf '    PREFIX=%s\n' "$PREFIX"
  printf '    CACHE=%s\n' "$CACHE"
  printf '    LOGDIR=%s\n' "$LOGDIR"
  # Drop the EXIT trap so artifacts survive for triage.
  trap - EXIT
  exit 1
fi

cleanup_casks
cleanup_formulas
exit 0

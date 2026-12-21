#!/usr/bin/env bash
# A local tap with one DMG cask, so no other owner can remove what the
# tap-cask regressions install. The tap is served on loopback, and resolve,
# parse and DMG install run as they do for a third-party tap.
#
# Tap artifact URLs must be https, so the DMG is not served: it is put in the
# cache, where its pinned digest makes malt use it without a download.
#
# Source after PREFIX, BIN and MALT_PREFIX are set. Replaces the EXIT trap.

export HOME="$PREFIX/home" MALT_CACHE="$PREFIX/cache" MALT_APPDIR="$PREFIX/Applications"
unset MALT_OFFLINE MALT_OUTDATED_MAX_AGE CI http_proxy HTTP_PROXY all_proxy ALL_PROXY

FIXTURE_TAP="malt/fixture"
FIXTURE_TOKEN="maltfixtureapp"
# shellcheck disable=SC2034 # read by the sourcing scripts
FIXTURE_SLUG="$FIXTURE_TAP/$FIXTURE_TOKEN"
FIXTURE_BUNDLE="MaltFixture.app"
FIXTURE_DMG="$PREFIX/fixture/app.dmg"
FIXTURE_PID=""

trap '[[ -z "$FIXTURE_PID" ]] || { kill "$FIXTURE_PID" && wait "$FIXTURE_PID"; } 2>/dev/null || true; rm -rf "$PREFIX"' EXIT

# Uninstall removes the cached DMG, so call this again before a reinstall.
fixture_seed_cache() {
  mkdir -p "$MALT_CACHE/Cask"
  cp "$FIXTURE_DMG" "$MALT_CACHE/Cask/$FIXTURE_TOKEN-1.0.dmg"
}

fixture_up() {
  local serve="$PREFIX/fixture/serve" sha commit port=""
  local repo="malt/homebrew-fixture"
  commit=$(printf '%040d' 1)
  mkdir -p "$HOME" "$PREFIX/fixture/src/$FIXTURE_BUNDLE/Contents" \
    "$serve/$repo/raw/$commit/Casks" "$serve/api/v1/repos/$repo"
  echo payload >"$PREFIX/fixture/src/$FIXTURE_BUNDLE/Contents/marker"
  hdiutil create -quiet -fs HFS+ -srcfolder "$PREFIX/fixture/src" "$FIXTURE_DMG"
  sha=$(shasum -a 256 "$FIXTURE_DMG" | cut -d' ' -f1)

  cat >"$serve/$repo/raw/$commit/Casks/$FIXTURE_TOKEN.rb" <<RB
cask "$FIXTURE_TOKEN" do
  version "1.0"
  sha256 "$sha"
  url "https://example.invalid/$FIXTURE_TOKEN-#{version}.dmg"
  name "MaltFixture"
  app "$FIXTURE_BUNDLE"
end
RB
  printf '[{"sha":"%s"}]\n' "$commit" >"$serve/api/v1/repos/$repo/commits"

  python3 -I -u -m http.server --bind 127.0.0.1 --directory "$serve" 0 \
    >"$PREFIX/fixture/server.log" 2>&1 &
  FIXTURE_PID=$!
  for _ in $(seq 1 300); do
    port=$(sed -n 's/.* port \([0-9]*\) .*/\1/p' "$PREFIX/fixture/server.log")
    [[ -z "$port" ]] || break
    sleep 0.1
  done
  [[ -n "$port" ]] || {
    echo "fixture tap server did not start" >&2
    return 1
  }

  # `mt tap` refuses http, so write the row. `list` creates the schema.
  mkdir -p "$PREFIX/db"
  "$BIN" list >/dev/null 2>&1 || true
  sqlite3 "$PREFIX/db/malt.db" "INSERT INTO taps (name, url, commit_sha, github_owner, github_repo, host, forge)
    VALUES ('$FIXTURE_TAP', 'http://127.0.0.1:$port/$repo', '$commit', 'malt', 'homebrew-fixture', 'http://127.0.0.1:$port', 'gitea');"

  fixture_seed_cache
}

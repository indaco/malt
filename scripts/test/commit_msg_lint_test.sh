#!/usr/bin/env bash
# scripts/test/commit_msg_lint_test.sh - unit tests for scripts/lint-commit-msg.sh.
#
# The local commit-msg hook and the PR check in CI share that script, so a
# rule that drifts here drifts in both places. Each case pins why it matters:
#   - em dashes, attribution lines and tracker IDs must not reach main;
#   - real past leaks (BUG-019, T-048) must be caught, not only the R-NNN shape;
#   - technical names that look like IDs (SHA-256, UTF-8, RFC-9110) and the
#     (#N) suffix that GitHub adds to squash titles must still pass.
#
# Usage:
#   ./scripts/test/commit_msg_lint_test.sh

set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
LINT="$ROOT/scripts/lint-commit-msg.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail=0
n=0
expect() {
  # expect <pass|reject> <description> <message>
  n=$((n + 1))
  local f="$tmp/msg$n"
  printf '%s\n' "$3" >"$f"
  local got=pass
  "$LINT" "$f" >/dev/null 2>&1 || got=reject
  if [ "$got" = "$1" ]; then
    printf '  ok   %s\n' "$2"
  else
    printf '  FAIL %s: expected %s, got %s\n' "$2" "$1" "$got" >&2
    fail=1
  fi
}

expect pass "plain conventional subject" "fix(cellar): keep keg markers"
expect pass "SHA-256 is a hash name, not an ID" "fix(store): verify the SHA-256 of each bottle"
expect pass "UTF-8 is an encoding, not an ID" "fix(ui): reject ill-formed UTF-8"
expect pass "RFC-9110 is a spec, not an ID" "fix(net): follow RFC-9110 redirects"
expect pass "squash suffix added by GitHub" "fix(cellar): keep keg markers (#1294)"
expect pass "hyphen in prose" "chore: one - two"

expect reject "em dash" "fix: one — two"
expect reject "Co-Authored-By trailer" "$(printf 'fix: x\n\nCo-Authored-By: Someone <a@b.c>')"
expect reject "lowercase co-authored-by trailer" "$(printf 'fix: x\n\nco-authored-by: Someone <a@b.c>')"
expect reject "Generated with line" "$(printf 'fix: x\n\nGenerated with a tool')"
expect reject "review ID R-124" "fix: close R-124"
expect reject "task ID T-048 (past leak)" "fix: done T-048"
expect reject "bug ID BUG-019 (past leak)" "fix: BUG-019 retry"
expect reject "four-digit task ID T-0001" "fix: T-0001"

# Several files: one bad message must fail the whole run, so CI cannot pass a
# PR whose last commit is clean but an earlier one is not.
printf 'fix: ok\n' >"$tmp/good"
printf 'fix: one — two\n' >"$tmp/bad"
if "$LINT" "$tmp/good" "$tmp/bad" >/dev/null 2>&1; then
  printf '  FAIL one bad file among several must fail the run\n' >&2
  fail=1
else
  printf '  ok   one bad file among several fails the run\n'
fi

# No file is a usage error, not a silent pass.
if "$LINT" >/dev/null 2>&1; then
  printf '  FAIL no arguments must fail\n' >&2
  fail=1
else
  printf '  ok   no arguments fails\n'
fi

[ "$fail" -eq 0 ] && echo "commit-msg lint tests passed"
exit "$fail"

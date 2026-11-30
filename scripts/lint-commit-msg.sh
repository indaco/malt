#!/usr/bin/env bash
# Refuse commit-message text that must not reach main. The commit-msg hook
# runs it on each local commit; CI runs it on the PR title and every PR
# commit, because a squash merge writes main's commit from that text.
#
# Usage:
#   ./scripts/lint-commit-msg.sh FILE...

set -euo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: $0 FILE..." >&2
  exit 2
fi

# Tracker IDs such as R-124, T-0001 or BUG-019. Hash, encoding and spec
# names have the same shape, so they are allowed by prefix.
id_re='\b[A-Z]{1,4}-[0-9]{2,5}\b'
id_allow='^(SHA|UTF|ISO|RFC)-'

rc=0
for f in "$@"; do
  fail() {
    echo "commit-msg: $f: $1" >&2
    rc=1
  }
  if grep -q '—' "$f"; then fail "use '-', not an em dash"; fi
  if grep -qiE '^Co-Authored-By:|Generated with' "$f"; then fail "no attribution lines"; fi
  if id=$(grep -oE "$id_re" "$f" | grep -vE "$id_allow" | head -1) && [ -n "$id" ]; then
    fail "no bug or document numbers ($id)"
  fi
done
exit "$rc"

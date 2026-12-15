#!/usr/bin/env bash
# ORB-PLC: a REPLACE-WITH- placeholder must never reach master.
#
# This exists because a branch of mine needed one. A CNPG destinationPath cannot
# be templated from a secret, so moving nova's backups to B2 needs the bucket
# name inline - and that name is SOPS-encrypted today, which makes inlining it a
# decision rather than an edit. The branch therefore carries a placeholder and
# this refuses to let it merge unnoticed.
#
# The shape is the point: an unfinished manifest in a GitOps repo does not sit
# there looking unfinished. Flux applies it, and a destinationPath of
# s3://REPLACE-WITH-.../ fails at backup time - hours later, in a component
# nobody is watching, as a backup that silently stops happening. A branch that
# cannot merge is loud now instead of quiet later.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
cd "$ROOT"

# Scanned via git ls-files so the corpus is the tracked tree rather than a glob
# that can quietly match nothing - and the count is asserted below for the same
# reason.
mapfile -d '' -t files < <(git ls-files -z -- '*.yaml' '*.yml' '*.sh' '*.py' 2>/dev/null)
scanned=${#files[@]}
if [ "$scanned" -eq 0 ]; then
  echo "  FAIL - ORB-PLC-00 scanned 0 tracked files; the reader is broken, not the tree"
  echo "ORB-PLC: 1 problem"
  exit 1
fi

hits=0
for f in "${files[@]}"; do
  [ -f "$f" ] || continue
  # This file necessarily contains the marker it looks for, so it is the one
  # exclusion - named explicitly rather than pattern-matched away.
  case "$f" in tests/security/no-placeholders/run.sh) continue ;; esac
  if grep -n "REPLACE-WITH-" "$f" >/dev/null 2>&1; then
    grep -n "REPLACE-WITH-" "$f" | sed "s|^|  FAIL - ORB-PLC-01 $f:|"
    hits=$((hits+1))
  fi
done

echo "  ok   - ORB-PLC-00 scanned $scanned tracked files"
if [ "$hits" -ne 0 ]; then
  echo "  note - a placeholder means the change is not finished; fill it in or drop the branch"
  echo "ORB-PLC: $hits problem(s)"
  exit 1
fi
echo "  ok   - ORB-PLC-01 no REPLACE-WITH- placeholders in tracked files"
echo "ORB-PLC: 0 problems"

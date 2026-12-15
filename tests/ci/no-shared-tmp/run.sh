#!/usr/bin/env bash
# Control for check.py: a guard that has never been seen to fire is exactly the
# class it exists to remove. Each case points the check at an ISOLATED fixture
# dir (check.py takes a root argument), so the control never scans the repo or
# its own source - which would otherwise flag these very fixture strings.
#
# Proves the check FAILS on a shared-/tmp write, PASSES on the mktemp form,
# PASSES on an extracted container path inside a heredoc, and PASSES on a /tmp
# in a comment - then runs the real scan against the repo's tests/ tree.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/check.py"
TMP=/tmp   # built via a var so this script's own source carries no literal write
FAILS=0; RAN=0; EXPECTED=6

run_case() { # run_case <name> <pass|fail> <needle-if-fail>
  local name="$1" want="$2" needle="${3:-}"
  RAN=$((RAN+1))
  local out rc
  out="$(python3 "$CHECK" "$FX" 2>&1)"; rc=$?
  if [ "$want" = fail ] && [ "$rc" -ne 0 ] && grep -q "$needle" <<<"$out"; then
    echo "  ok   $name"
  elif [ "$want" = pass ] && [ "$rc" -eq 0 ]; then
    echo "  ok   $name"
  else
    echo "  FAIL $name (wanted $want, rc=$rc)"; printf '%s\n' "$out" | sed 's/^/      /'; FAILS=$((FAILS+1))
  fi
}

FX="$(mktemp -d)"; printf '#!/bin/sh\necho x > %s/shared\n' "$TMP" > "$FX/bad.sh"
run_case "a shared /tmp write is caught" fail "shared"; rm -rf "$FX"

FX="$(mktemp -d)"; printf '#!/bin/sh\ncat > "%s/rules.yaml" <<Y\nk: v\nY\n' "$TMP" > "$FX/quoted.sh"
run_case "a QUOTED shared /tmp write is caught (the vmalert-isolation:112 blind spot)" fail "rules.yaml"; rm -rf "$FX"

FX="$(mktemp -d)"; printf '#!/bin/sh\nW=$(mktemp -d)\necho x > "$W/thing"\n' > "$FX/good.sh"
run_case "the mktemp form is not caught" pass; rm -rf "$FX"

FX="$(mktemp -d)"; printf "#!/bin/sh\ncat > \"\$W/m\" <<'MUT'\n  curl -o %s/targets.json url\nMUT\n" "$TMP" > "$FX/heredoc.sh"
run_case "an extracted container path in a heredoc is not caught" pass; rm -rf "$FX"

FX="$(mktemp -d)"; printf '#!/bin/sh\n# echo x > %s/example\ntrue\n' "$TMP" > "$FX/comment.sh"
run_case "a /tmp write in a comment is not caught" pass; rm -rf "$FX"

FX="$(mktemp -d)"; printf '%s\n' '#!/bin/sh' "grep -q 'date +%s > $TMP/last-success' manifest" > "$FX/grep-pattern.sh"
run_case "a redirect inside a quoted grep pattern is not caught" pass; rm -rf "$FX"

echo
if [ "$RAN" -ne "$EXPECTED" ]; then echo "== INCOMPLETE: $RAN of $EXPECTED control cases ran"; exit 1; fi
if [ "$FAILS" -ne 0 ]; then echo "== $FAILS of $EXPECTED control case(s) FAILED"; exit 1; fi
echo "== COMPLETE: all $EXPECTED control cases behaved as aimed"
echo
echo "== now the real scan of the repo's tests/ tree =="
python3 "$CHECK"

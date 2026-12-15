#!/usr/bin/env bash
# Control for check.py: a guard that has never been seen to fire is exactly the
# class it exists to remove. Each case points the check at an ISOLATED fixture
# dir (check.py takes root arguments), so the control never scans the repo.
#
# Proves the check FAILS on a CronJob with no TTL, FAILS on a TTL below
# JobFailed's window, FAILS on a non-integer TTL, FAILS on an empty subject set,
# PASSES at exactly the floor, PASSES above it, and IGNORES non-CronJob kinds -
# then runs the real scan against the two trees Flux actually applies.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
CHECK="$HERE/check.py"
FAILS=0; RAN=0; EXPECTED=7

python3 -c 'import yaml' 2>/dev/null || {
  # shellcheck source=tests/lib/not-runnable.sh
  . "$ROOT/tests/lib/not-runnable.sh"
  not_runnable "cronjob-ttl" "PyYAML is not installed for this python3"
}

cronjob() { # cronjob <name> <ttl-line>
  printf 'apiVersion: batch/v1\nkind: CronJob\nmetadata:\n  name: %s\nspec:\n  schedule: "* * * * *"\n  jobTemplate:\n    spec:\n%s      template:\n        spec:\n          containers:\n            - name: c\n              image: busybox\n' "$1" "$2"
}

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

FX="$(mktemp -d)"; cronjob no-ttl "" > "$FX/a.yaml"
run_case "a CronJob with NO ttlSecondsAfterFinished is caught" fail "no ttlSecondsAfterFinished"; rm -rf "$FX"

FX="$(mktemp -d)"; cronjob short-ttl "      ttlSecondsAfterFinished: 600
" > "$FX/a.yaml"
run_case "a TTL BELOW JobFailed's 21600s window is caught" fail "below the 21600 floor"; rm -rf "$FX"

FX="$(mktemp -d)"; cronjob string-ttl "      ttlSecondsAfterFinished: \"21600\"
" > "$FX/a.yaml"
run_case "a quoted (string) TTL is caught, not silently compared" fail "not an integer"; rm -rf "$FX"

FX="$(mktemp -d)"; cronjob at-floor "      ttlSecondsAfterFinished: 21600
" > "$FX/a.yaml"
run_case "exactly the floor passes" pass; rm -rf "$FX"

FX="$(mktemp -d)"; cronjob above-floor "      ttlSecondsAfterFinished: 86400
" > "$FX/a.yaml"
run_case "above the floor passes - the floor is one-sided by design" pass; rm -rf "$FX"

FX="$(mktemp -d)"
printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: d\nspec: {}\n' > "$FX/d.yaml"
cronjob with-ttl "      ttlSecondsAfterFinished: 21600
" > "$FX/c.yaml"
run_case "a non-CronJob kind alongside a good CronJob is ignored" pass; rm -rf "$FX"

# The vacuous case: a tree with no CronJob at all must FAIL, not pass. Without
# this the guard would go green the day someone points it at the wrong path.
FX="$(mktemp -d)"
printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: d\nspec: {}\n' > "$FX/d.yaml"
run_case "a tree with NO CronJob fails rather than passing vacuously" fail "found NO CronJob"; rm -rf "$FX"

echo
if [ "$RAN" -ne "$EXPECTED" ]; then
  echo "FAIL: ran $RAN control cases, expected $EXPECTED"; FAILS=$((FAILS+1))
fi

# The real scan. Named as the two trees Flux applies rather than "the repo minus
# an exclusion list": an exclusion that quietly grows can eat the subject set,
# and this way the subject set is stated positively and cannot drift.
echo "== real scan: apps/ and infrastructure/"
python3 "$CHECK" "$ROOT/apps" "$ROOT/infrastructure" || FAILS=$((FAILS+1))

echo
if [ "$FAILS" -ne 0 ]; then
  echo "cronjob-ttl: FAIL ($FAILS)"; exit 1
fi
echo "cronjob-ttl: PASS"

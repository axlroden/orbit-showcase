#!/usr/bin/env bash
# Report-ALL suite runner. Runs every suite it is handed, to COMPLETION, and
# reports each one - instead of aborting at the first red the way a plain `make`
# recipe does.
#
# WHY THIS EXISTS. `make test` and `make test-mutation` were lists of recipe
# lines, so make stopped at the first non-zero and the suites after it never
# ran. One red suite HID the twenty-plus behind it. Worse for this repo: a
# collision-class flake - one suite going red because a concurrent run on the
# same host touched a shared path - looked like a mystery abort instead of the
# tell-tale shape "one red, the rest green". Running them all makes that shape
# visible, which is half the reason Pam asked for this.
#
# It exits non-zero if ANY suite failed, AND if it was handed no suites at all:
# a runner that can pass by running nothing is the vacuous gate this repo keeps
# refusing (see append_only --selftest, the vmalert self-check). "Ran nothing" is a failure here, not a quiet success.
#
# THREE VERDICTS, NOT TWO. A suite that cannot run on this machine - no docker,
# no vmalert-tool - exits 77 (see tests/lib/not-runnable.sh) and is reported as
# NOT RUN: counted separately from passed, and NOT counted as a failure. Both
# halves of that matter. Counting it as a pass is how "24 passed" quietly means
# "21 passed, 3 not run", which is the defect this exists to remove. Counting it
# as a failure would make a laptop without docker fail a gate about the tree,
# which gets the honesty ripped back out by the first person it blocks. So the
# EXIT STATUS IS DRIVEN BY FAILURES ONLY and the third number is carried in the
# text, where a human reading a green can see what that green did not cover.
#
# Usage: run-suites.sh <label> <cmd> [<cmd> ...]
#   label  names the run in the summary (e.g. "test", "test-mutation").
#   cmd    a full shell command string, run with `eval`. The list is our own,
#          straight from the Makefile, so it is trusted input; eval is what lets
#          a suite carry an argument (a pinned ref, a flag) as one list entry.
#
# Each suite's own stdout/stderr is STREAMED live under a header, so a failing
# suite is exactly as debuggable as it was under make - you see its output as it
# happens, and an early failure shows up the moment it happens even though the
# run continues. The end-of-run SUMMARY re-lists every suite's verdict so nobody
# has to scroll a fourteen-minute log to find the red one.
set -uo pipefail   # deliberately NOT -e: a failing suite must not abort the runner

label="${1:-}"
if [ "$#" -lt 1 ]; then
  echo "run-suites: FAIL - called with no label, cannot report a run" >&2
  exit 2
fi
shift

# SELECTION (CI legs, see the unpublished ci-leg.sh). Applied before the empty-list
# guard below, so a selection that keeps nothing fails exactly like a run of
# nothing. Each knob changes WHICH suites run; every kept suite still runs to
# completion and is reported.
#   RUN_SUITES_ONLY=<ERE>  keep only the suites whose command matches
#   RUN_SUITES_SKIP=<ERE>  drop the suites whose command matches
#   RUN_SUITES_SHARD=K/N   of what is left, keep every Nth starting at the Kth,
#                          so N legs with N checkouts split one list between them
only="${RUN_SUITES_ONLY:-}"; skip="${RUN_SUITES_SKIP:-}"; shard="${RUN_SUITES_SHARD:-1/1}"
k="${shard%%/*}"; n="${shard#*/}"
case "$k/$n" in
  */*/*|/*|*/|*[!0-9/]*)
    echo "run-suites [$label]: FAIL - RUN_SUITES_SHARD must be K/N, got '$shard'" >&2; exit 2 ;;
esac
if [ "$n" -lt 1 ] || [ "$k" -lt 1 ] || [ "$k" -gt "$n" ]; then
  echo "run-suites [$label]: FAIL - RUN_SUITES_SHARD must be K/N with 1 <= K <= N, got '$shard'" >&2; exit 2
fi
if [ -n "$only$skip" ] || [ "$n" -gt 1 ]; then
  [ "$n" -gt 1 ] && label="$label $k/$n"
  kept=(); i=0
  for cmd in "$@"; do
    if [ -n "$only" ] && ! grep -qE -- "$only" <<<"$cmd"; then continue; fi
    if [ -n "$skip" ] && grep -qE -- "$skip" <<<"$cmd"; then continue; fi
    [ $((i % n + 1)) -eq "$k" ] && kept+=("$cmd")
    i=$((i + 1))
  done
  set --
  [ "${#kept[@]}" -gt 0 ] && set -- "${kept[@]}"
fi

if [ "$#" -eq 0 ]; then
  echo "run-suites [$label]: FAIL - no suites given; a run of nothing cannot pass" >&2
  exit 1
fi

# Reserved by tests/lib/not-runnable.sh. Kept in sync there, and nothing else in
# this repo returns 77, so the code is unambiguous rather than merely unlikely.
NOT_RUN_RC=77

# PARALLELISM. RUN_SUITES_JOBS=N runs up to N suites at once. It
# changes WHEN suites run, not WHICH: every suite still runs to completion,
# every verdict is still reported, and a run of nothing still fails. Each
# suite's output is buffered and printed as one block when it finishes, so a
# failing suite's output is never interleaved with another's; the SUMMARY
# below is in list order either way. Default 1 is the original serial,
# live-streaming behaviour (a laptop, `make test`).
jobs="${RUN_SUITES_JOBS:-1}"
case "$jobs" in ''|*[!0-9]*|0) echo "run-suites [$label]: FAIL - RUN_SUITES_JOBS must be a positive integer, got '$jobs'" >&2; exit 2 ;; esac

# The knobs are THIS run's, not its suites'. A suite that drives this runner
# itself must not inherit a CI leg's selection.
unset RUN_SUITES_ONLY RUN_SUITES_SKIP RUN_SUITES_SHARD RUN_SUITES_JOBS

names=(); rcs=()
ran=0
# Each verdict carries the suite's wall time, so a slow suite - or a CI leg
# whose shards are badly balanced - is named by the log rather than guessed at.
report_one() { # report_one <cmd> <rc> <seconds>
  if [ "$2" -eq 0 ]; then
    echo "-------- [$label] PASS ($3s): $1"
  elif [ "$2" -eq "$NOT_RUN_RC" ]; then
    echo "-------- [$label] NOT RUN ($3s): $1"
  else
    echo "-------- [$label] FAIL (rc=$2, $3s): $1"
  fi
}

if [ "$jobs" -le 1 ]; then
  for cmd in "$@"; do
    echo
    echo "======== [$label] RUN: $cmd"
    t0=$SECONDS
    eval "$cmd"
    rc=$?
    ran=$((ran + 1))
    names+=("$cmd"); rcs+=("$rc")
    report_one "$cmd" "$rc" $((SECONDS - t0))
  done
else
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  i=0
  for cmd in "$@"; do
    # Hold at N in flight. `wait -n` returns when any child finishes; a suite's
    # own status is read from its rc file, never from wait's.
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do wait -n 2>/dev/null || true; done
    i=$((i + 1))
    (
      # bash 5.3 runs a background job's commands with Ctrl-C ignored (5.1 and
      # 5.2 do not), and a shell started that way cannot trap it: a suite that
      # restores files on Ctrl-C would carry on editing them instead.
      trap - INT QUIT
      t0=$SECONDS
      eval "$cmd" >"$work/$i.log" 2>&1
      echo $? >"$work/$i.rc"
      echo $((SECONDS - t0)) >"$work/$i.secs"
    ) &
  done
  wait
  i=0
  for cmd in "$@"; do
    i=$((i + 1))
    echo
    echo "======== [$label] RUN: $cmd"
    cat "$work/$i.log"
    # A missing rc file means the subshell died before recording one: that is
    # a failure of the suite, not an absence to skip.
    rc=$(cat "$work/$i.rc" 2>/dev/null || echo 99)
    ran=$((ran + 1))
    names+=("$cmd"); rcs+=("$rc")
    report_one "$cmd" "$rc" "$(cat "$work/$i.secs" 2>/dev/null || echo '?')"
  done
fi

echo
# "attempted", not "ran": with a third verdict in play some of these did not
# run at all, and a header saying they did would be the same disagreement this
# change exists to remove, one line above the number that corrects it.
echo "======== [$label] SUMMARY ($ran suite(s) attempted)"
passed=0; failed=0; notrun=0
for i in "${!names[@]}"; do
  if [ "${rcs[$i]}" -eq 0 ]; then
    printf '  PASS     %s\n' "${names[$i]}"
    passed=$((passed + 1))
  elif [ "${rcs[$i]}" -eq "$NOT_RUN_RC" ]; then
    printf '  NOT RUN  %s\n' "${names[$i]}"
    notrun=$((notrun + 1))
  else
    printf '  FAIL (rc=%s)  %s\n' "${rcs[$i]}" "${names[$i]}"
    failed=$((failed + 1))
  fi
done
# The third number is printed even when it is zero. A reader who has only ever
# seen "N passed, M failed" has no way to learn that a third outcome exists, and
# a count you only see when it is non-zero is one you do not think to look for.
echo "======== [$label] $passed passed, $failed failed, $notrun not run"
# A NON-ZERO FAILED COUNT MUST BE UNSCANNABLE-PAST, not merely present. On
# 2026-08-25 orbit master had been red for hours behind an accurate line reading
# "33 passed, 1 failed": the summary never lied, it was simply not READ, because
# a small number after a big one reads as success to a human scanning for
# trouble. The exit code is what anything automated must act on and that is
# unchanged below - this block exists because the same run is also read by a
# person, and leaving the quiet outcome loud (NOT RUN, above) while the actually
# red one stayed a clause in a sentence would have the emphasis exactly backwards.
if [ "$failed" -ne 0 ]; then
  echo "======== [$label] RED: $failed of $((passed + failed + notrun)) suite(s) FAILED" >&2
  for i in "${!names[@]}"; do
    case "${rcs[$i]}" in
      0|"$NOT_RUN_RC") ;;
      *) printf '         FAILED (rc=%s)  %s\n' "${rcs[$i]}" "${names[$i]}" >&2 ;;
    esac
  done
  echo "         A run with a red suite in it is not a pass with a footnote." >&2
fi
if [ "$notrun" -ne 0 ]; then
  echo "======== [$label] $notrun suite(s) COULD NOT RUN here - listed above as NOT RUN." >&2
  echo "         They are not failures and not passes: this run says nothing about" >&2
  echo "         what they check. Run them where their prerequisites exist." >&2
fi

# The count is load-bearing, not decoration: it is how a truncated run (the
# shell killed mid-loop) is told from a clean one. If it disagrees with the
# number of suites handed in, say so and fail rather than trust the tally.
if [ "$ran" -ne "$#" ]; then
  echo "======== [$label] INCOMPLETE: ran $ran of $# suites - the run was cut short" >&2
  exit 1
fi
[ "$failed" -eq 0 ]

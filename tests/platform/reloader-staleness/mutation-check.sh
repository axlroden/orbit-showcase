#!/usr/bin/env bash
# Mutation check for reloader-staleness.
#
# The suite extracts BOTH scripts (check.sh, classify.jq) from the shipping
# manifest at run time, stubs kubectl with fixtures, and drives the extracted
# scripts through eight cases. It passes whenever the scripts in the manifest
# behave - whatever they are written to do. So the mutants live in the
# manifest: each row disables one detection path of the shipped check, runs
# the real suite, and requires the named case to be the one that goes red.
#
# The manifest is mutated in place and restored by digest after every row;
# the suite re-extracts on every run, so the mutated scripts are what actually
# executes. Flux reads git, not this worktree.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
cd "$ROOT"

MANIFEST="$ROOT/infrastructure/configs/checks/reloader-staleness.yaml"
MANIFEST_REL="infrastructure/configs/checks/reloader-staleness.yaml"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fails=0
cp "$MANIFEST" "$WORK/orig"
digest() { shasum -a 256 "$1" | awk '{print $1}'; }
MANIFEST_SHA="$(digest "$MANIFEST")"
restore() { cp "$WORK/orig" "$MANIFEST"; }

replace_once() {   # replace_once <file> <old-file> <new-file>
  python3 - "$1" "$2" "$3" <<'PY'
import os, sys, tempfile
target, oldfile, newfile = sys.argv[1:4]
text = open(target, encoding="utf-8").read()
old = open(oldfile, encoding="utf-8").read().rstrip("\n")
new = open(newfile, encoding="utf-8").read().rstrip("\n")
n = text.count(old)
if n != 1:
    sys.exit("anchor matched %d times (need exactly 1) - the row would mutate "
             "the wrong copy or nothing at all. Anchor:\n%s" % (n, old))
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(os.path.abspath(target)))
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    fh.write(text.replace(old, new, 1))
os.chmod(tmp, os.stat(target).st_mode & 0o7777)
os.replace(tmp, target)
PY
}

row() {   # row <kind> <name> <needle> <rc>
  local kind="$1" name="$2" needle="$3" rc="$4"
  if [ "$rc" -eq 0 ]; then
    printf '  MISS - %-6s %-26s the suite stayed GREEN - the mutant SURVIVED\n' "$kind" "$name"
    fails=$((fails+1))
  elif grep -q -- "$needle" "$WORK/out"; then
    printf '  ok   - %-6s %-26s the aimed case catches it, as it must\n' "$kind" "$name"
  else
    printf '  MISS - %-6s %-26s went red WITHOUT the aimed arm (wanted: %s)\n' "$kind" "$name" "$needle"
    fails=$((fails+1))
  fi
}

green() {   # green <name> <rc>
  if [ "$2" -eq 0 ]; then
    printf '  ok   - CTRL  %-32s stays green on a harmless edit\n' "$1"
  else
    printf '  MISS - CTRL  %-32s went RED on a comment - the cases pin bytes, not behaviour\n' "$1"
    fails=$((fails+1))
  fi
}

echo "reloader-staleness: mutation coverage"

# --- baseline, a hard precondition ------------------------------------------
bash "$HERE/run.sh" > "$WORK/baseline.out" 2>&1
if [ "$?" -ne 0 ]; then
  echo "FATAL: the suite does not pass on the unmutated manifest - every row below"
  echo "would be meaningless, so none was run. Output:"
  sed 's/^/    /' "$WORK/baseline.out"
  exit 2
fi
echo "  baseline: PASS"

# --- M1: the STALE comparison goes dead. The whole point of the check: a    ---
# --- ConfigMap written AFTER the pod started means the pod is running       ---
# --- config it never read. With the STALE arm unreachable, no run can ever  ---
# --- report staleness - and the check's own CALIBRATION refuses to certify  ---
# --- a zero it cannot produce, so every case that runs the script fails.    ---
# --- ORB-RLS-01's workload-naming assertion is the aimed one: the fixture   ---
# --- has exactly one stale workload, and the run no longer names it.        ---
restore
cat > "$WORK/old" <<'OLD'
elif $cfg != null and ($cfg | fromdateiso8601) > $ps and ($calib == "1" or ($proven | not)) then "STALE"
OLD
cat > "$WORK/new" <<'NEW'
elif false then "STALE"  # mutation: staleness never detected
NEW
if ! replace_once "$MANIFEST" "$WORK/old" "$WORK/new"; then
  echo "  MISS - M1 stale-comparison-dead: anchor drifted, row proves nothing"
  fails=$((fails+1))
else
  bash "$HERE/run.sh" > "$WORK/out" 2>&1
  row M1 stale-comparison-dead "it did not name demo/app" "$?"
fi

# --- M2: reloader's marker stops being recognised. PROVEN is the only      ---
# --- state that says reloader demonstrably acted on a reference; with the  ---
# --- marker arm gone, every marked reference reads UNSEEN and the PROVEN   ---
# --- verdict becomes unreachable. ORB-RLS-03's marked fixture must be the  ---
# --- case that catches it. The calibration survives this one: STALE is     ---
# --- still reachable, so the mutant changes the verdict, not the run.      ---
restore
cat > "$WORK/old" <<'OLD'
elif $proven then "PROVEN"
OLD
cat > "$WORK/new" <<'NEW'
elif false then "PROVEN"  # mutation: the marker is never recognised
NEW
if ! replace_once "$MANIFEST" "$WORK/old" "$WORK/new"; then
  echo "  MISS - M2 marker-never-recognised: anchor drifted, row proves nothing"
  fails=$((fails+1))
else
  bash "$HERE/run.sh" > "$WORK/out" 2>&1
  row M2 marker-never-recognised "the marker was not recognised" "$?"
fi

# --- M9: the marker gate removed - time alone convicts again, so a label- ---
# --- only write turns a reference Reloader is acting on STALE. ORB-RLS-09. ---
restore
cat > "$WORK/old" <<'OLD'
elif $cfg != null and ($cfg | fromdateiso8601) > $ps and ($calib == "1" or ($proven | not)) then "STALE"
OLD
cat > "$WORK/new" <<'NEW'
elif $cfg != null and ($cfg | fromdateiso8601) > $ps then "STALE"  # mutation: no marker gate
NEW
if ! replace_once "$MANIFEST" "$WORK/old" "$WORK/new"; then
  echo "  MISS - M9 marker-gate-removed: anchor drifted, row proves nothing"
  fails=$((fails+1))
else
  bash "$HERE/run.sh" > "$WORK/out" 2>&1
  row M9 marker-gate-removed "a marked reference was convicted on time alone" "$?"
fi

# --- M3: a short read stops being fatal. The check's first defence: an     ---
# --- estate that read as ONE workload is a broken read, and 'no stale      ---
# --- workloads' from it means nothing. With the floor gone, the one-       ---
# --- workload fixture sails through and ORB-RLS-04 must be the case that   ---
# --- catches it.                                                           ---
restore
cat > "$WORK/old" <<'OLD'
if [ "$total" -lt "${MIN_WORKLOADS:-20}" ]; then
OLD
cat > "$WORK/new" <<'NEW'
if false; then  # mutation: a short read is accepted
NEW
if ! replace_once "$MANIFEST" "$WORK/old" "$WORK/new"; then
  echo "  MISS - M3 short-read-accepted: anchor drifted, row proves nothing"
  fails=$((fails+1))
else
  bash "$HERE/run.sh" > "$WORK/out" 2>&1
  row M3 short-read-accepted "a short read passed" "$?"
fi

# --- C: a comment is not a behaviour change. The suite must be satisfied   ---
# --- by scripts that still work, not by the absence of any edit.           ---
restore
cat > "$WORK/old" <<'OLD'
set -eu
OLD
cat > "$WORK/new" <<'NEW'
set -eu

    # mutation-check control: comment only
NEW
if ! replace_once "$MANIFEST" "$WORK/old" "$WORK/new"; then
  echo "  MISS - CTRL comment-only: anchor drifted, row proves nothing"
  fails=$((fails+1))
else
  bash "$HERE/run.sh" > "$WORK/out" 2>&1
  green comment-only "$?"
fi

# --- verify restore ---------------------------------------------------------
restore
if [ "$(digest "$MANIFEST")" != "$MANIFEST_SHA" ]; then
  echo "FATAL: $MANIFEST_REL was not restored to its original content."
  fails=$((fails+1))
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "MUTATION CHECK FAILED: $fails row(s) did not behave as recorded."
  exit 1
fi
echo "mutation check OK: all three dead paths break the case aimed at them, and"
echo "a comment breaks nothing."

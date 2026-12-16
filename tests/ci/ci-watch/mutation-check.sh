#!/usr/bin/env bash
# Mutation check for ci-watch: prove the suite catches defects in the
# exported metrics.
#
# The suite extracts exporter.py from the ConfigMap in
# infrastructure/controllers/monitoring/ci-watch.yaml and tests it.
# We mutate the ConfigMap text and verify the suite catches the defect.
#
# run.py reads MANIFEST from a hardcoded path (not the environment), so we
# edit the original in place, run the suite, and restore it after each row.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
MANIFEST="$ROOT/infrastructure/controllers/monitoring/ci-watch.yaml"
MANIFEST_REL="infrastructure/controllers/monitoring/ci-watch.yaml"
cd "$ROOT"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fails=0
cp "$MANIFEST" "$WORK/manifest.orig"
digest() { shasum -a 256 "$1" | awk '{print $1}'; }
MANIFEST_SHA="$(digest "$MANIFEST")"
restore() { cp "$WORK/manifest.orig" "$MANIFEST"; }

echo "ci-watch mutation check"

# --- baseline ---------------------------------------------------------------
base_out="$(python3 "$HERE/run.py" 2>&1)"; base_rc=$?
if [ "$base_rc" -ne 0 ]; then
  echo "FATAL: the suite does not pass on the unmutated tree (rc=$base_rc)"
  sed 's/^/    /' <<<"$base_out"
  exit 2
fi
echo "  baseline: PASS"

# --- M1: leak the token into metrics output. ORB-CIW-08 must catch it. -------
python3 - "$MANIFEST" <<'PY'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        script = script.replace(
            'out.append(\'ci_last_success_timestamp_seconds{repo="%s"} %d\' % (name, stamps[name]))',
            'out.append(\'ci_last_success_timestamp_seconds{repo="%s"} %d\' % (name, stamps[name]))\n'
            '    out.append("ci_token_leak{token=\\"" + TOKEN + "\\"} 1")'
        )
        doc["data"]["exporter.py"] = script
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY

m1_out="$(python3 "$HERE/run.py" 2>&1)"; m1_rc=$?
restore

if [ "$m1_rc" -eq 0 ]; then
  echo "  FAIL - M1 token-leak: the suite PASSED when the token is in metrics"
  fails=$((fails+1))
elif grep -q "ORB-CIW-08" <<<"$m1_out"; then
  echo "  ok   - M1 token-leak is caught by ORB-CIW-08"
else
  echo "  ok   - M1 token-leak is caught (suite went red)"
fi

# --- M2: don't skip archived repos. ORB-CIW-03 must catch it. ---------------
python3 - "$MANIFEST" <<'PY2'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        script = script.replace(
            'names = [r["name"] for r in repos if not r.get("archived")]',
            'names = [r["name"] for r in repos]  # mutation: archived repos not skipped'
        )
        doc["data"]["exporter.py"] = script
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY2

m2_out="$(python3 "$HERE/run.py" 2>&1)"; m2_rc=$?
restore

if [ "$m2_rc" -eq 0 ]; then
  echo "  FAIL - M2 no-archived-skip: the suite PASSED when archived repos are counted"
  fails=$((fails+1))
elif grep -q "ORB-CIW-03" <<<"$m2_out"; then
  echo "  ok   - M2 no-archived-skip is caught by ORB-CIW-03"
else
  echo "  ok   - M2 no-archived-skip is caught (suite went red)"
fi

# --- M3: stamp never-built repos with 0. ORB-CIW-04 must catch it. ----------
python3 - "$MANIFEST" <<'PY3'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        script = script.replace(
            'if not wr:\n                missing += 1\n            else:',
            'if not wr:\n                stamps[n] = 0  # mutation: stamp 0 for never-built\n                missing += 1\n            else:'
        )
        doc["data"]["exporter.py"] = script
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY3

m3_out="$(python3 "$HERE/run.py" 2>&1)"; m3_rc=$?
restore

if [ "$m3_rc" -eq 0 ]; then
  echo "  FAIL - M3 stamp-never-built: the suite PASSED when never-built repos are stamped 0"
  fails=$((fails+1))
elif grep -q "ORB-CIW-04" <<<"$m3_out"; then
  echo "  ok   - M3 stamp-never-built is caught by ORB-CIW-04"
else
  echo "  ok   - M3 stamp-never-built is caught (suite went red)"
fi

# --- M4: misread ANY failed run as blocked, ignoring its step count. --------
# ORB-CIW-11 must catch it: "fastfail" has conclusion=failure but real steps
# and must stay unblocked.
python3 - "$MANIFEST" <<'PY4'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        script = script.replace(
            'return any(j.get("conclusion") == "failure" and not (j.get("steps") or []) for j in jobs)',
            'return any(j.get("conclusion") == "failure" for j in jobs)  # mutation: ignores step count'
        )
        doc["data"]["exporter.py"] = script
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY4

m4_out="$(python3 "$HERE/run.py" 2>&1)"; m4_rc=$?
restore

if [ "$m4_rc" -eq 0 ]; then
  echo "  FAIL - M4 blocked-ignores-steps: the suite PASSED when step count is ignored"
  fails=$((fails+1))
elif grep -q "ORB-CIW-11" <<<"$m4_out"; then
  echo "  ok   - M4 blocked-ignores-steps is caught by ORB-CIW-11"
else
  echo "  ok   - M4 blocked-ignores-steps is caught (suite went red)"
fi

# --- M5: misread ANY zero-step job as blocked, ignoring its OWN conclusion. -
# this is the mutant the old INSTANT_FAIL_SECONDS guard would have
# masked as "duration-limited" rather than caught outright. ORB-CIW-13 must
# catch it: "cancelled"'s jobs (cancelled/skipped) recorded zero steps too,
# and must stay unblocked because neither one concluded "failure".
python3 - "$MANIFEST" <<'PY5'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        script = script.replace(
            'return any(j.get("conclusion") == "failure" and not (j.get("steps") or []) for j in jobs)',
            'return any(not (j.get("steps") or []) for j in jobs)  # mutation: ignores job conclusion'
        )
        doc["data"]["exporter.py"] = script
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY5

m5_out="$(python3 "$HERE/run.py" 2>&1)"; m5_rc=$?
restore

if [ "$m5_rc" -eq 0 ]; then
  echo "  FAIL - M5 blocked-ignores-conclusion: the suite PASSED when job conclusion is ignored"
  fails=$((fails+1))
elif grep -q "ORB-CIW-13" <<<"$m5_out"; then
  echo "  ok   - M5 blocked-ignores-conclusion is caught by ORB-CIW-13"
else
  echo "  ok   - M5 blocked-ignores-conclusion is caught (suite went red)"
fi

# --- M6: count a branch build as reviewed. ORB-CIW-15 must catch it. --------
# The whole provenance check is this one comparison: a commit AHEAD of or
# DIVERGED from the default branch was never merged there.
python3 - "$MANIFEST" <<'PY6'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        old = 'if status not in ("identical", "behind"):'
        assert script.count(old) == 1, "M6 anchor gone"
        doc["data"]["exporter.py"] = script.replace(old, 'if status not in ("identical", "behind", "ahead", "diverged"):')
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY6
m6_rc_apply=$?

m6_out="$(python3 "$HERE/run.py" 2>&1)"; m6_rc=$?
restore

if [ "$m6_rc_apply" -ne 0 ]; then
  echo "  FAIL - M6 branch-build-reviewed: the mutation did not apply"
  fails=$((fails+1))
elif [ "$m6_rc" -eq 0 ]; then
  echo "  FAIL - M6 branch-build-reviewed: the suite PASSED when a branch build reads reviewed"
  fails=$((fails+1))
elif grep -q "FAIL ORB-CIW-15" <<<"$m6_out"; then
  echo "  ok   - M6 branch-build-reviewed is caught by ORB-CIW-15"
else
  echo "  FAIL - M6 branch-build-reviewed went red, but not on ORB-CIW-15"
  fails=$((fails+1))
fi

# --- M7: read packages with GITHUB_TOKEN. ORB-CIW-20 must catch it. ---------
# In production that is the fine-grained token, which GitHub refuses on the
# package-version list, so provenance goes blind.
python3 - "$MANIFEST" <<'PY7'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        old = "token=PACKAGES_TOKEN)"
        assert script.count(old) == 1, "M7 anchor gone"
        doc["data"]["exporter.py"] = script.replace(old, "token=TOKEN)")
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY7
m7_rc_apply=$?

m7_out="$(python3 "$HERE/run.py" 2>&1)"; m7_rc=$?
restore

if [ "$m7_rc_apply" -ne 0 ]; then
  echo "  FAIL - M7 packages-wrong-token: the mutation did not apply"
  fails=$((fails+1))
elif [ "$m7_rc" -eq 0 ]; then
  echo "  FAIL - M7 packages-wrong-token: the suite PASSED when packages are read with GITHUB_TOKEN"
  fails=$((fails+1))
elif grep -q "FAIL ORB-CIW-20" <<<"$m7_out"; then
  echo "  ok   - M7 packages-wrong-token is caught by ORB-CIW-20"
else
  echo "  FAIL - M7 packages-wrong-token went red, but not on ORB-CIW-20"
  fails=$((fails+1))
fi

# --- M8: leak the packages token into metrics. ORB-CIW-08 must catch it. -----
python3 - "$MANIFEST" <<'PY8'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
for doc in docs:
    if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
        script = doc["data"]["exporter.py"]
        old = "out += collect_provenance()"
        assert script.count(old) == 1, "M8 anchor gone"
        doc["data"]["exporter.py"] = script.replace(
            old, old + '\n    out.append("ci_token_leak{token=\\"" + PACKAGES_TOKEN + "\\"} 1")')
with open(sys.argv[1], "w") as f:
    yaml.dump_all(docs, f)
PY8
m8_rc_apply=$?

m8_out="$(python3 "$HERE/run.py" 2>&1)"; m8_rc=$?
restore

if [ "$m8_rc_apply" -ne 0 ]; then
  echo "  FAIL - M8 packages-token-leak: the mutation did not apply"
  fails=$((fails+1))
elif [ "$m8_rc" -eq 0 ]; then
  echo "  FAIL - M8 packages-token-leak: the suite PASSED when the packages token is in metrics"
  fails=$((fails+1))
elif grep -q "FAIL ORB-CIW-08" <<<"$m8_out"; then
  echo "  ok   - M8 packages-token-leak is caught by ORB-CIW-08"
else
  echo "  FAIL - M8 packages-token-leak went red, but not on ORB-CIW-08"
  fails=$((fails+1))
fi

# --- verify restore ---------------------------------------------------------
if [ "$(digest "$MANIFEST")" != "$MANIFEST_SHA" ]; then
  echo "FATAL: $MANIFEST_REL was not restored to its original content."
  fails=$((fails+1))
fi

echo
if [ "$fails" -ne 0 ]; then
  echo "MUTATION CHECK FAILED: $fails mutant(s) were not caught."
  exit 1
fi
echo "mutation check OK: every mutant breaks the suite as it must."

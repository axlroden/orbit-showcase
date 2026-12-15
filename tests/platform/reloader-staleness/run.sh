#!/usr/bin/env bash
# The reloader-staleness check, exercised against fixtures rather than a cluster.
#
# It extracts BOTH scripts from the shipping manifest, so a change to the
# manifest that breaks the check is caught here rather than at 07:07 in
# production. kubectl is stubbed: the check's three reads are the only thing it
# does to the outside world, so replacing them with files is the whole isolation
# needed - no cluster, no network, no credentials.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
MANIFEST="$ROOT/infrastructure/configs/checks/reloader-staleness.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILED=0

echo "reloader-staleness tests"

python3 - "$MANIFEST" "$WORK" <<'PY'
import sys, yaml
docs = list(yaml.safe_load_all(open(sys.argv[1])))
cm = [d for d in docs if d and d.get("kind") == "ConfigMap"][0]
for k, v in cm["data"].items():
    open(sys.argv[2] + "/" + k, "w").write(v)
PY
if [ ! -s "$WORK/check.sh" ] || [ ! -s "$WORK/classify.jq" ]; then
  echo "FAIL: could not extract both scripts from $MANIFEST - nothing was tested" >&2
  exit 1
fi

# The stub. `kubectl get <what> ... -o json` prints the fixture for <what>.
mkdir -p "$WORK/bin" "$WORK/scripts" "$WORK/fx"
cp "$WORK/classify.jq" "$WORK/scripts/classify.jq"
cp "$WORK/check.sh"    "$WORK/scripts/check.sh"
cat > "$WORK/bin/kubectl" <<'STUB'
#!/bin/sh
case "$*" in
  *deployments*) cat "$FX/wl.json" ;;
  *configmaps*)  cat "$FX/cm.json" ;;
  *pods*)        cat "$FX/po.json" ;;
  *) echo "stub kubectl: unexpected args: $*" >&2; exit 64 ;;
esac
STUB
chmod +x "$WORK/bin/kubectl"

ok()   { echo "  ok   - $1"; }
bad()  { echo "  FAIL - $1" >&2; FAILED=1; }

run() { # run -> stdout+stderr in $OUT, rc in $RC
  OUT="$(cd "$WORK" && PATH="$WORK/bin:$PATH" FX="$WORK/fx" SCRIPTS_DIR="$WORK/scripts" \
        HOME="$WORK" sh "$WORK/scripts/check.sh" 2>&1)"
  RC=$?
}

# --- fixture builders --------------------------------------------------------
# A deployment with one ConfigMap volume, optionally carrying reloader's marker.
wl() { # wl <ns> <name> <cm> <marker:yes|no> <annotated:yes|no>
  local marker='[]'
  [ "$4" = yes ] && marker='[{"name":"STAKATER_'"$(echo "$3" | tr 'a-z-' 'A-Z_')"'_CONFIGMAP","value":"h"}]'
  local ann='{}'
  [ "$5" = yes ] && ann='{"reloader.stakater.com/auto":"true"}'
  cat <<EOF
{"kind":"Deployment","metadata":{"namespace":"$1","name":"$2","annotations":$ann},
 "spec":{"selector":{"matchLabels":{"app":"$2"}},
  "template":{"spec":{"volumes":[{"name":"c","configMap":{"name":"$3"}}],
   "containers":[{"name":"c","env":$marker}]}}}}
EOF
}
pad() { # pad <n> - filler workloads so MIN_WORKLOADS is met
  local i=0
  while [ "$i" -lt "$1" ]; do wl pad "pad$i" padcm no no; i=$((i + 1)); done
}
build() { # build <cm-time> <pod-start> <marker> [extra-jq-for-wl]
  { wl demo app appcfg "$3" yes; pad 25; } | jq -s '{items: .}' > "$WORK/fx/wl.json"
  jq -n --arg t "$1" '{items:[{metadata:{namespace:"demo",name:"appcfg",
      managedFields:[{time:$t}],creationTimestamp:$t}}]}' > "$WORK/fx/cm.json"
  jq -n --arg s "$2" '{items:[{metadata:{namespace:"demo",labels:{app:"app"}},
      status:{phase:"Running",startTime:$s}}]}' > "$WORK/fx/po.json"
}

# --- ORB-RLS-01 --------------------------------------------------------------
echo "[ORB-RLS-01] a ConfigMap written AFTER the pod started fails the run and names it"
build 2026-08-20T12:00:00Z 2026-08-19T12:00:00Z no
run
[ "$RC" -ne 0 ] && ok "the run fails" || bad "a stale workload did not fail the run"
case "$OUT" in *"demo/app"*) ok "and names the workload" ;; *) bad "it did not name demo/app" ;; esac
case "$OUT" in *"2026-08-20T12:00:00Z"*) ok "and reports both sides, not just that something is wrong" ;;
               *) bad "the config write time is missing from the diagnostic" ;; esac

# --- ORB-RLS-02 --------------------------------------------------------------
echo "[ORB-RLS-02] a pod started after its config passes, and the clean verdict is reachable"
build 2026-08-19T12:00:00Z 2026-08-20T12:00:00Z no
run
[ "$RC" -eq 0 ] && ok "the run passes" || bad "a converged estate did not pass: $OUT"

# --- ORB-RLS-03 --------------------------------------------------------------
echo "[ORB-RLS-03] reloader's own marker is reported as PROVEN, its absence as UNSEEN"
build 2026-08-19T12:00:00Z 2026-08-20T12:00:00Z yes
run
case "$OUT" in *"PROVEN 1"*) ok "a marked reference reads PROVEN" ;; *) bad "the marker was not recognised" ;; esac
build 2026-08-19T12:00:00Z 2026-08-20T12:00:00Z no
run
case "$OUT" in *"UNSEEN 1"*) ok "an unmarked reference reads UNSEEN" ;; *) bad "an unmarked reference was not UNSEEN" ;; esac
[ "$RC" -eq 0 ] && ok "and UNSEEN does NOT fail the run - absence of a marker is not proof of staleness" \
                || bad "UNSEEN failed the run, which would page on every unchanged config"

# --- ORB-RLS-04 --------------------------------------------------------------
echo "[ORB-RLS-04] a short read is FATAL, never a clean estate"
build 2026-08-19T12:00:00Z 2026-08-20T12:00:00Z no
wl demo app appcfg no yes | jq -s '{items: .}' > "$WORK/fx/wl.json"
run
[ "$RC" -ne 0 ] && ok "one workload where twenty are expected stops the run" || bad "a short read passed"
case "$OUT" in *"not the estate it should be"*) ok "and says the read is the problem, not the estate" ;;
               *) bad "it did not name the short read" ;; esac

# --- ORB-RLS-05 --------------------------------------------------------------
echo "[ORB-RLS-05] zero ANNOTATED workloads is FATAL - a moved annotation is worse than a stale pod"
{ wl demo app appcfg no no; pad 25; } | jq -s '{items: .}' > "$WORK/fx/wl.json"
run
[ "$RC" -ne 0 ] && ok "an estate with nothing annotated stops the run" || bad "zero annotated workloads passed"
case "$OUT" in *"annotation moved"*) ok "and offers the reading that matters - the annotation, not the estate" ;;
               *) bad "the diagnostic does not consider a moved annotation" ;; esac

# --- ORB-RLS-06 --------------------------------------------------------------
echo "[ORB-RLS-06] a calibration that cannot produce STALE is FATAL - the check refuses to report a zero it cannot back"
build 2026-08-19T12:00:00Z 2026-08-20T12:00:00Z no
OUT="$(cd "$WORK" && PATH="$WORK/bin:$PATH" FX="$WORK/fx" SCRIPTS_DIR="$WORK/scripts" CALIBRATION_SHIFT_HOURS=0 \
      sh "$WORK/scripts/check.sh" 2>&1)"; RC=$?
[ "$RC" -ne 0 ] && ok "a shift that proves nothing stops the run" || bad "the check reported a zero it could not calibrate"
case "$OUT" in *"cannot tell a clean"*) ok "and says why the zero is worthless, rather than just failing" ;;
               *) bad "the diagnostic does not explain what an uncalibrated zero means" ;; esac

# --- ORB-RLS-07 --------------------------------------------------------------
echo "[ORB-RLS-07] the run states its own blind spot every time, so nobody has to infer it"
build 2026-08-19T12:00:00Z 2026-08-20T12:00:00Z no
run
case "$OUT" in *"not granted read on Secrets"*|*"deliberately not"*) ok "it says Secrets are out of scope, in its own output" ;;
               *) bad "the Secret blind spot is not stated in the run" ;; esac
case "$OUT" in *"FLOOR"*) ok "and what the mtime comparison cannot see" ;;
               *) bad "the mtime caveat is missing" ;; esac

# --- ORB-RLS-08 --------------------------------------------------------------
# Every read this check makes lands in /tmp, and readOnlyRootFilesystem means
# /tmp is NOT writable unless something is mounted there. Without the emptyDir
# no run can ever succeed, and the failure would look like a cluster problem.
echo "[ORB-RLS-08] the container has a writable /tmp despite readOnlyRootFilesystem"
python3 - "$MANIFEST" <<'PY2'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cj = [d for d in docs if d["kind"] == "CronJob"][0]
spec = cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]
c = spec["containers"][0]
ro = c["securityContext"].get("readOnlyRootFilesystem")
mounted = [m["name"] for m in c.get("volumeMounts", []) if m["mountPath"] == "/tmp"]
vols = {v["name"]: v for v in spec.get("volumes", [])}
if not ro:
    print("  ok   - root filesystem is writable, so /tmp needs nothing")
    sys.exit(0)
if not mounted:
    print("  FAIL - readOnlyRootFilesystem with nothing mounted at /tmp: no run can ever write its reads", file=sys.stderr)
    sys.exit(1)
if "emptyDir" not in vols.get(mounted[0], {}):
    print("  FAIL - /tmp is mounted from %s, which is not an emptyDir" % mounted[0], file=sys.stderr)
    sys.exit(1)
print("  ok   - an emptyDir is mounted at /tmp, so the three reads have somewhere to land")
PY2
[ $? -eq 0 ] || FAILED=1

# --- ORB-RLS-09 --------------------------------------------------------------
echo "[ORB-RLS-09] a MARKED reference whose ConfigMap moved after the pod started is not STALE"
# The mtime also moves on a label-only write (Flux re-labels on an ownership
# move), which Reloader rightly ignores - so this went red and stayed red until
# someone restarted every such pod by hand. The marker proves Reloader acts on it.
build 2026-08-20T12:00:00Z 2026-08-19T12:00:00Z yes
run
[ "$RC" -eq 0 ] && ok "the run passes" || bad "a marked reference was convicted on time alone: $OUT"
case "$OUT" in *"PROVEN 1"*) ok "and reads PROVEN" ;; *) bad "the marked reference did not read PROVEN" ;; esac

# --- ORB-RLS-10 --------------------------------------------------------------
echo "[ORB-RLS-10] workloads are picked by the reload-coverage trigger rule, not a key prefix"
annotate() { # annotate <annotations-json>: the stale fixture, under different annotations
  build 2026-08-20T12:00:00Z 2026-08-19T12:00:00Z no
  jq --argjson a "$1" '.items[0].metadata.annotations = $a' "$WORK/fx/wl.json" > "$WORK/fx/wl2.json"
  mv "$WORK/fx/wl2.json" "$WORK/fx/wl.json"
}
annotate '{"configmap.reloader.stakater.com/reload":"appcfg"}'
run
[ "$RC" -ne 0 ] && ok "a scoped configmap.reloader.stakater.com/reload workload is checked" \
                || bad "a scoped reload annotation was skipped, so its stale config went unseen"
annotate '{"reloader.stakater.com/auto":"false","pad.reloader.stakater.com/reload":""}'
{ jq '.items[]' "$WORK/fx/wl.json"; wl other other othercfg no yes; } | jq -s '{items: .}' > "$WORK/fx/wl2.json"
mv "$WORK/fx/wl2.json" "$WORK/fx/wl.json"
run
case "$OUT" in *"demo/app"*) bad "auto: \"false\" (an opt-out) was checked anyway" ;;
               *) ok "an explicit auto: \"false\" opt-out is not checked" ;; esac

[ "$FAILED" -eq 0 ] && echo "== reloader-staleness: all cases passed" || echo "== reloader-staleness FAILED" >&2
exit "$FAILED"

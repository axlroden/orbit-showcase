#!/usr/bin/env bash
# Drives the SHIPPED zitadel wait-for-setup init container (extracted from
# apps/zitadel/deployment.yaml) against a fake kubectl over fixture objects
# (ORB-ZGT). The gate must hold a new version until its setup Job succeeded, and
# must let through the replacement for an evicted pod of the older, still
# serving ReplicaSet - which after a failed upgrade it used to hold forever.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0; notrun=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
skip() { printf '  NOT RUN %s\n' "$1"; notrun=$((notrun+1)); }

# manifest_case <id> <ok text>: runs the Python on stdin against $REPO. It prints
# what is wrong on stdout and nothing on a clean tree, so its exit status must be
# read as well: a crash prints only to stderr, and judging stdout alone passed a
# check that never read the manifests (a missing file, a failed render) as clean.
manifest_case() {
  local out rc
  out="$(python3 - "$REPO" 2>"$WORK/case.err")"; rc=$?
  if [ $rc -ne 0 ]; then
    bad "[$1] the check did not finish (rc=$rc), so it judged nothing" "$(grep . "$WORK/case.err" | tail -n 1)"
  elif [ -n "$out" ]; then
    bad "[$1] $out"
  else
    ok "[$1] $2"
  fi
}

python3 - "$REPO/apps/zitadel/deployment.yaml" "$WORK/gate.sh" <<'PY' || exit 1
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "Deployment" and d["metadata"]["name"] == "zitadel":
        c = next(c for c in d["spec"]["template"]["spec"]["initContainers"] if c["name"] == "wait-for-setup")
        assert c["command"] == ["/bin/sh", "-eu", "-c"], c["command"]
        open(sys.argv[2], "w").write(c["args"][0]); break
else:
    sys.exit("no zitadel Deployment")
PY

mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexec python3 %s "$@"\n' "$HERE/fake-kubectl.py" > "$WORK/bin/kubectl"
printf '#!/bin/sh\nexit 42\n' > "$WORK/bin/sleep"   # one wait round, then stop with a recognisable code
chmod +x "$WORK/bin/kubectl" "$WORK/bin/sleep"

# world <name> <pod rs> <pod image> <rs revision> <rs available> <deploy revision> <job image> <job succeeded>
world() {
  local d="$WORK/$1"; mkdir -p "$d"
  python3 - "$d" "${@:2}" <<'PY'
import json, sys
d, rs, image, rs_rev, avail, dep_rev, job_image, ok = sys.argv[1:]
cm = "zitadel-env-abc"
def put(n, o): json.dump(o, open("%s/%s.json" % (d, n), "w"))
put("pod-zitadel-x", {"metadata": {"ownerReferences": [{"kind": "ReplicaSet", "name": rs}]},
    "spec": {"containers": [{"name": "zitadel", "image": image, "envFrom": [{"configMapRef": {"name": cm}}, {"secretRef": {"name": "zitadel-app"}}]}]}})
if rs_rev != "-":
    st = {"availableReplicas": int(avail)} if avail != "0" else {}
    put("replicaset-" + rs, {"metadata": {"annotations": {"deployment.kubernetes.io/revision": rs_rev}}, "status": st})
put("deployment-zitadel", {"metadata": {"annotations": {"deployment.kubernetes.io/revision": dep_rev}}})
put("job-zitadel-setup", {"spec": {"template": {"spec": {"containers": [{"name": "setup", "image": job_image, "envFrom": [{"configMapRef": {"name": cm}}, {"secretRef": {"name": "zitadel-app"}}]}]}}},
    "status": {"succeeded": 1} if ok == "1" else {"failed": 1}})
PY
  OUT="$(FIXTURES="$d" POD_NAME=zitadel-x PATH="$WORK/bin:$PATH" sh -eu -c "$(cat "$WORK/gate.sh")" 2>&1)"; RC=$?
}

echo "zitadel wait-for-setup gate"
V1=ghcr.io/zitadel/zitadel:v4.16.0; V2=ghcr.io/zitadel/zitadel:v4.17.0

world new-waits zitadel-new "$V2" 14 0 14 "$V2" 0
[ $RC -eq 42 ] && grep -q "waiting for job/zitadel-setup" <<<"$OUT" \
  && ok "[ORB-ZGT-01] a new-version pod waits while its setup Job has not succeeded" || bad "[ORB-ZGT-01] new pod did not wait (rc=$RC)" "$OUT"

world new-passes zitadel-new "$V2" 14 0 14 "$V2" 1
[ $RC -eq 0 ] && ok "[ORB-ZGT-02] it passes once setup succeeded for its image and env ConfigMap" || bad "[ORB-ZGT-02] new pod held after setup (rc=$RC)" "$OUT"

world old-passes zitadel-old "$V1" 13 1 14 "$V2" 0
[ $RC -eq 0 ] && grep -q "older, serving version" <<<"$OUT" \
  && ok "[ORB-ZGT-03] after a failed upgrade, an old-ReplicaSet pod's replacement passes" || bad "[ORB-ZGT-03] old-RS pod held (rc=$RC)" "$OUT"

world mismatch zitadel-new "$V1" 14 0 14 "$V2" 1
[ $RC -eq 42 ] && ok "[ORB-ZGT-04] a newest-ReplicaSet pod whose image the Job did not set up waits" || bad "[ORB-ZGT-04] mismatched image passed (rc=$RC)" "$OUT"

world skipped zitadel-v2 "$V2" 14 0 15 "$V2" 0
[ $RC -eq 42 ] && ok "[ORB-ZGT-05] a superseded ReplicaSet that never served (failed v2 overtaken by v3) still waits" || bad "[ORB-ZGT-05] never-serving old RS passed (rc=$RC)" "$OUT"

world blind zitadel-gone "$V1" - 0 14 "$V2" 0
[ $RC -eq 42 ] && ok "[ORB-ZGT-06] an unreadable ReplicaSet falls through to waiting, not passing" || bad "[ORB-ZGT-06] unreadable RS passed (rc=$RC)" "$OUT"

# The env ConfigMap an old pod names must outlive the upgrade, and the spread must count one ReplicaSet.
# Without kustomize nothing can be rendered, so the case did not run (ADR 0010); it is not a pass.
if ! command -v kustomize >/dev/null; then
  skip "[ORB-ZGT-07] kustomize is not on PATH, so apps/zitadel cannot be rendered"
else
  manifest_case ORB-ZGT-07 "zitadel-env is never pruned; zitadel and zitadel-login spread per ReplicaSet" <<'PY'
import subprocess, sys, yaml
repo = sys.argv[1]
bad = []
r = subprocess.run(["kustomize", "build", repo + "/apps/zitadel"], capture_output=True, text=True)
if r.returncode:
    sys.exit("kustomize build apps/zitadel failed: %s" % (r.stderr.strip().splitlines() or ["no output"])[-1])
docs = list(yaml.safe_load_all(r.stdout))
env = [d for d in docs if d and d["kind"] == "ConfigMap" and d["metadata"]["name"].startswith("zitadel-env-")]
if not env or (env[0]["metadata"].get("annotations") or {}).get("kustomize.toolkit.fluxcd.io/prune") != "disabled":
    bad.append("rendered zitadel-env is not prune-disabled")
want = ("zitadel", "zitadel-login")
seen = set()
for d in docs:
    if d and d["kind"] == "Deployment" and d["metadata"]["name"] in want:
        seen.add(d["metadata"]["name"])
        spread = d["spec"]["template"]["spec"].get("topologySpreadConstraints")
        if not spread:
            bad.append("%s has no topologySpreadConstraints" % d["metadata"]["name"])
        for c in spread or []:
            if "pod-template-hash" not in c.get("matchLabelKeys", []):
                bad.append("%s spread lacks matchLabelKeys: [pod-template-hash]" % d["metadata"]["name"])
missing = [n for n in want if n not in seen]
if missing:
    bad.append("blind: no Deployment %s in the apps/zitadel render" % ", ".join(missing))
print("; ".join(bad))
PY
fi

# A setup Job left on an older tag than the Deployment makes the wait-for-setup gate hold the new pods in Init
# for good (#541 bumped only the Deployment; the rollout stalled ~50 min, ticket). Compare the shipped tags.
manifest_case ORB-ZGT-08 "the zitadel Deployment and its setup Job (init + setup) carry one image tag" <<'PY'
import yaml
repo = __import__("sys").argv[1]
def images(path, kind, name):
    for d in yaml.safe_load_all(open(repo + "/apps/zitadel/" + path)):
        if d and d.get("kind") == kind and d["metadata"]["name"] == name:
            spec = d["spec"]["template"]["spec"]
            return [c["image"] for c in spec.get("initContainers", []) + spec["containers"]]
    return []
dep = images("deployment.yaml", "Deployment", "zitadel")
job = images("setup-job.yaml", "Job", "zitadel-setup")
core = [i for i in dep if i.startswith("ghcr.io/zitadel/zitadel:")]
tags = {i.rsplit(":", 1)[1] for i in core + job}
foreign = [i for i in job if not i.startswith("ghcr.io/zitadel/zitadel:")]
if foreign:
    print("setup Job image(s) outside ghcr.io/zitadel/zitadel: %s" % foreign)
elif not core or len(job) != 2:
    print("blind: found %d Deployment zitadel image(s), %d setup Job image(s)" % (len(core), len(job)))
elif len(tags) != 1:
    print("zitadel tags differ between deployment.yaml and setup-job.yaml: %s" % sorted(tags))
PY

echo "zitadel-setup-gate: $pass passed, $fail failed, $notrun not run"
[ $fail -eq 0 ] || exit 1
if [ $notrun -gt 0 ]; then
  # shellcheck source=tests/lib/not-runnable.sh
  . "$REPO/tests/lib/not-runnable.sh"
  no_verdict "zitadel-setup-gate" "$notrun of 8 cases could not run here"
fi
[ $pass -eq 8 ]

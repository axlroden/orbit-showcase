#!/usr/bin/env bash
# Wait until every Flux Kustomization the demo defines exists and is Ready.
# Existing is half of it: children are created by their parents, so `kubectl
# wait --all` run too early would see only the root and pass.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DEMO_ROOT"
need kubectl jq
guard_local

# Expected = the root Kustomization plus every Kustomization the entrypoint renders.
expected="$( { echo flux-system; kubectl kustomize clusters/local | awk '
  /^kind: Kustomization$/ {k=1} /^  name: / && k {print $2; k=0}'; } | sort -u)"
count="$(echo "$expected" | wc -l)"

say "waiting for $count Flux Kustomizations (up to ${DEMO_TIMEOUT}s)"
deadline=$(( $(date +%s) + DEMO_TIMEOUT ))
while :; do
  ready="$(K -n flux-system get kustomizations.kustomize.toolkit.fluxcd.io -o json 2>/dev/null \
    | jq -r '.items[] | select(any(.status.conditions[]?; .type=="Ready" and .status=="True")) | .metadata.name' | sort -u)"
  missing="$(comm -23 <(echo "$expected") <(echo "$ready") | tr '\n' ' ')"
  [ -z "${missing// }" ] && { say "all $count Kustomizations are Ready"; exit 0; }
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "demo: timed out; not Ready: $missing" >&2
    bash "$(dirname "${BASH_SOURCE[0]}")/diagnose.sh" >&2 || true
    exit 1
  fi
  echo "  not Ready yet: $missing"
  sleep 15
done

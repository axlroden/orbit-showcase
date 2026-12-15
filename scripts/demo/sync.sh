#!/usr/bin/env bash
# make demo-sync: push the working tree (uncommitted edits included) to the
# demo registry; Flux picks it up within its 1m interval, or at once here.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DEMO_ROOT"
need flux git

rev="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)$(git diff --quiet 2>/dev/null || echo '+dirty')"
# Only what Flux renders is needed; .git and the bulk that no Flux
# Kustomization reads would just make the artifact slower to push.
flux push artifact "oci://localhost:${DEMO_REGISTRY_PORT}/orbit:demo" \
  --insecure-registry \
  --path=. \
  --source="local-working-tree" \
  --revision="demo@${rev}" \
  --ignore-paths=".git/,.worktrees/,terraform/,qa/,test/,docs/,cloudflare/,talos/,**/__pycache__/" >/dev/null
if [ -s "$KUBECONFIG" ] && K -n flux-system get ocirepository orbit-demo >/dev/null 2>&1; then
  guard_local
  F reconcile source oci orbit-demo -n flux-system >/dev/null
fi
echo "pushed demo@${rev}"

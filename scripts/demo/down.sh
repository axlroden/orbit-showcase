#!/usr/bin/env bash
# make demo-down: remove the cluster, the registry container and the state.
# Idempotent: running it twice, or with nothing running, is fine.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

registry="$DEMO_NAME-registry"
case "$DEMO_PROVIDER" in
  kind)  command -v kind >/dev/null 2>&1 && kind delete cluster --name "$DEMO_NAME" ;;
  talos) command -v talosctl >/dev/null 2>&1 && talosctl cluster destroy --name "$DEMO_NAME" --talosconfig "$TALOSCONFIG" ;;
  *)     die "DEMO_PROVIDER must be kind or talos" ;;
esac
$DOCKER rm -f "$registry" >/dev/null 2>&1 || true
rm -rf "$DEMO_STATE"
echo "demo removed"

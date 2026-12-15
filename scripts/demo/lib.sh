#!/usr/bin/env bash
# Shared by the demo scripts. Sourced, never run.
#
# Isolation is the point of this file. The demo must never touch the
# production cluster, and the usual way that happens is a kubectl that falls
# back to whatever context the operator last used. So:
#   * every kubectl/flux call goes through K/F below, which pass an explicit
#     --kubeconfig pointing at a file the demo created;
#   * KUBECONFIG is overwritten, never extended, so the operator's own
#     ~/.kube/config is not even read;
#   * guard_local refuses to run unless that file's server is loopback or a
#     private container-network address, and the context carries the demo name.

# shellcheck disable=SC2034  # variables below are read by the scripts that source this file
DEMO_NAME="${DEMO_NAME:-orbit-demo}"
DEMO_PROVIDER="${DEMO_PROVIDER:-kind}"
DEMO_STATE="${DEMO_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/orbit-demo}"
DEMO_REGISTRY_PORT="${DEMO_REGISTRY_PORT:-5001}"
DEMO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEMO_TIMEOUT="${DEMO_TIMEOUT:-1500}"
# `docker` or `podman`: kind and the registry container use the same CLI.
DOCKER="${DOCKER:-docker}"

mkdir -p "$DEMO_STATE"
export KUBECONFIG="$DEMO_STATE/kubeconfig"
export TALOSCONFIG="$DEMO_STATE/talosconfig"
if [ "$DOCKER" = podman ]; then export KIND_EXPERIMENTAL_PROVIDER=podman; fi

say() { printf '\n== %s\n' "$*"; }
die() { printf 'demo: %s\n' "$*" >&2; exit 1; }
need() { for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t (see clusters/local/README.md)"; done; }

K() { kubectl --kubeconfig "$KUBECONFIG" "$@"; }
F() { flux --kubeconfig "$KUBECONFIG" "$@"; }

# Reads the kubeconfig as text rather than through kubectl, so the guard runs
# before any tool does and can be tested without a cluster.
guard_local() {
  [ -s "$KUBECONFIG" ] || die "no demo cluster: $KUBECONFIG does not exist (run make demo)"
  local server ctx host
  server="$(awk '$1 == "server:" {print $2; exit}' "$KUBECONFIG")"
  ctx="$(awk '$1 == "current-context:" {print $2; exit}' "$KUBECONFIG")"
  host="${server#*://}"; host="${host%%:*}"
  case "$ctx" in *"$DEMO_NAME"*) ;; *) die "refusing: context '$ctx' is not the demo cluster '$DEMO_NAME'" ;; esac
  case "$host" in
    127.*|localhost|10.*|192.168.*|172.1[6-9].*|172.2?.*|172.3[01].*) ;;
    *) die "refusing: API server '$server' is not local" ;;
  esac
}

# The Docker network the cluster nodes sit on, which is where the registry
# must be reachable from: kind uses "kind", Talos names it after the cluster.
cluster_network() {
  case "$DEMO_PROVIDER" in
    kind) echo kind ;;
    talos) echo "$DEMO_NAME" ;;
    *) die "DEMO_PROVIDER must be kind or talos, got '$DEMO_PROVIDER'" ;;
  esac
}

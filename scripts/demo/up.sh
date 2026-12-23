#!/usr/bin/env bash
# make demo: boot a throwaway cluster, bootstrap Flux from clusters/local and
# wait until every Flux Kustomization is Ready. Needs no secret and no account;
# see lib.sh for how it is kept away from any other cluster.
#
#   DEMO_PROVIDER=kind   (default) kind in Docker
#   DEMO_PROVIDER=talos  talosctl cluster create docker, the same OS as production
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DEMO_ROOT"

need "$DOCKER" kubectl flux
case "$DEMO_PROVIDER" in kind) need kind ;; talos) need talosctl ;; *) cluster_network >/dev/null ;; esac

registry="$DEMO_NAME-registry"

create_cluster() {
  case "$DEMO_PROVIDER" in
    kind)
      existing="$(kind get clusters 2>/dev/null || true)"
      if grep -qx "$DEMO_NAME" <<<"$existing"; then
        say "kind cluster $DEMO_NAME already exists"
      else
        say "creating kind cluster $DEMO_NAME"
        kind create cluster --name "$DEMO_NAME" --config scripts/demo/kind-config.yaml --wait 180s \
          --kubeconfig "$KUBECONFIG"
        guard_local
        # kind ships its own local-path provisioner; Flux installs the one
        # production uses (clusters/local/storage), and two provisioners for one
        # StorageClass provisioner name would race for every claim. Only on a new
        # cluster: later this namespace holds the one Flux installed.
        K delete namespace local-path-storage --ignore-not-found --wait=false
        K delete storageclass standard --ignore-not-found
      fi
      kind export kubeconfig --name "$DEMO_NAME" --kubeconfig "$KUBECONFIG" >/dev/null
      guard_local
      ;;
    talos)
      contexts="$(talosctl --talosconfig "$TALOSCONFIG" config contexts 2>/dev/null || true)"
      if [ -s "$TALOSCONFIG" ] && grep -q "$DEMO_NAME" <<<"$contexts"; then
        say "talos cluster $DEMO_NAME already exists"
      else
        say "creating Talos-in-Docker cluster $DEMO_NAME"
        talosctl cluster create docker --name "$DEMO_NAME" --workers 0 \
          --host-ip 127.0.0.1 --exposed-ports 8080:30080/tcp,8443:30443/tcp \
          --config-patch @scripts/demo/talos-patch.yaml \
          --talosconfig-destination "$TALOSCONFIG"
      fi
      local node
      node="$($DOCKER inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DEMO_NAME-controlplane-1")"
      talosctl --talosconfig "$TALOSCONFIG" kubeconfig "$KUBECONFIG" --force --merge=false \
        --nodes "$node" --endpoints "$node"
      guard_local
      ;;
  esac
}

start_registry() {
  say "starting the artifact registry"
  if ! $DOCKER inspect "$registry" >/dev/null 2>&1; then
    # Started on the cluster's network rather than connected afterwards:
    # rootless podman cannot attach a published-port container to a second one.
    $DOCKER run -d --name "$registry" --restart unless-stopped \
      --network "$(cluster_network)" \
      -p "127.0.0.1:${DEMO_REGISTRY_PORT}:5000" \
      docker.io/library/registry:2 >/dev/null
  fi
  REGISTRY_IP="$($DOCKER inspect -f "{{(index .NetworkSettings.Networks \"$(cluster_network)\").IPAddress}}" "$registry")"
  [ -n "$REGISTRY_IP" ] || die "the registry container has no address on network $(cluster_network)"
}

install_flux() {
  say "installing Flux"
  F install >/dev/null
  K -n flux-system create secret generic sops-age \
    --from-file=age.agekey=clusters/local/demo-age-key.txt \
    --dry-run=client -o yaml | K apply -f - >/dev/null
  K -n flux-system rollout status deploy --timeout=180s >/dev/null
}

bootstrap() {
  say "publishing the working tree and starting the sync"
  bash scripts/demo/sync.sh
  kubectl kustomize clusters/local/flux-system \
    | sed "s#registry.demo.invalid:5000#${REGISTRY_IP}:5000#" \
    | K apply -f - >/dev/null
}

guard_pre() {
  # Applies before the kubeconfig exists are impossible, so this only has to
  # catch a stale file pointing somewhere else.
  [ ! -s "$KUBECONFIG" ] || guard_local
}

guard_pre
create_cluster
start_registry
install_flux
bootstrap
bash scripts/demo/wait.sh
bash scripts/demo/status.sh

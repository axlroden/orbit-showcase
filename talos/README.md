# talos

Three virtual servers running Talos Linux, all control plane and all
schedulable. The hosting provider has no provisioning API, so a node is created
in its web panel and Talos is installed from a custom Image Factory ISO. No
Packer, no cloud Terraform provider.

The cluster's machine configuration lives here as data, rendered and applied by
[topf](https://github.com/postfinance/topf)
([ADR 0001](../docs/adr/0001-talos-with-topf.md)):

| File | What it is |
|---|---|
| `topf.yaml` | the cluster: versions, endpoint, schematic, the three nodes, values the patches read |
| `schematic.yaml` | Image Factory schematic (system extensions); topf computes its id locally |
| `patches/` | the machine config, as strategic-merge patches: `all/`, `control-plane/`, `node/<host>/` ([patches/README.md](patches/README.md)) |
| `patches/all/10-ingress-firewall.yaml` | the host ingress firewall, the same on every node; `patches/node/<host>/` adds ports only one node serves; read its header first |

topf renders each node's config from these files plus a secrets bundle: the CA
keys, bootstrap token and cluster id and secret. The platform keeps its bundle
SOPS-encrypted next to `topf.yaml`; it is not part of this export. Without a
bundle, every topf command generates a fresh one, and a fresh bundle is a new
cluster.

Why topf: talhelper, the tool most Talos GitOps repositories used, was archived
on 2026-08-26 and its maintainer points at topf. The Terraform talos provider
would own nothing here but the machine configs, while putting every cluster
secret into the Terraform state.

## Day to day

Needs `topf` (release binary, `TOPF_*` env for flags), `talosctl`, `sops`, the
secrets bundle and the age key that opens it. Run from this directory, or
`TOPFCONFIG=talos/topf.yaml` from the root.

```sh
topf apply --dry-run          # diff every node's live config against the render
topf apply                    # apply (asks per node); --mode try for firewall work
topf nodes                    # every node, its Talos version and stage
topf --confirm=false render --output rendered   # render every node, no node contact
talosctl validate --config rendered/<node>.yaml --mode metal --strict
```

`talosconfig` is derived from the secrets bundle (`topf talosconfig`) and
`kubeconfig` from the cluster (`topf kubeconfig`); keep both out of git. The
rendered configs embed the secrets: delete them when done.

The cluster was configured by hand before this directory existed, and
`topf apply --dry-run` was the reconciliation. Every field the live config
carried that `patches/` did not became either a patch here or drift dropped on
purpose, decided per field from that diff, and the secrets bundle was extracted
from the live cluster rather than generated fresh.

## Upgrading Talos

1. Bump `talosVersion` in `topf.yaml` (Renovate opens that pull request). This
   changes the installer image topf injects; nothing moves until step 3.
2. Render and validate, then `topf apply --dry-run`. On a minor bump the diff is
   not only the installer image: 1.14 added documents and defaults (see the
   rewrite note below), and a node still on the old version refuses new
   document kinds, so upgrade the image first (`topf upgrade`), then dry-run
   and apply the config.
3. Pre-flight: the nodes that do not host the WireGuard hub first, the hub node
   last, and a `cnpg` switchover for multi-instance database clusters whose
   primary is on the node.
4. `topf upgrade --nodes-filter '^<host>$'`, one node at a time. topf drains,
   upgrades, reboots and waits for the node to stabilise. Use `--drain=false`
   plus a hand `kubectl drain` when the PodDisruptionBudgets of single-instance
   databases block the drain.

**Talos 1.14 is a config rewrite, not a bump.** 1.14 moves `machine.install`,
`machine.kubelet`, `machine.sysctls` and all of `cluster.*` to multi-document
form (`UnattendedInstallConfig`, `KubeletConfig`, `SysctlConfig`,
`KubeClusterConfig`...), refuses a config that carries both forms, has no
multi-doc equivalent for `kubelet.extraMounts` (the local-path mount becomes a
`UserVolumeConfig`), and defaults new configs to `workloadIsolation`, which
breaks hostPID and host-mount workloads. `patches/all/00-machine.yaml.tpl` is
rewritten in the same change as that version bump, and the change gets a dry
run per node before anything reboots.

## Upgrading Kubernetes

CoreDNS is Flux-owned (`infrastructure/controllers/coredns`, with the
`actions-runner` toleration and a hostname spread) and Talos's copy is off
(`cluster.coreDNS.disabled`). Its objects carry
`kustomize.toolkit.fluxcd.io/prune: disabled`. Flux reaches GitHub through
cluster DNS, so a broken CoreDNS manifest cannot be fixed by a Flux revert:
apply from a known-good ref or `kubectl -n kube-system rollout undo
deploy/coredns`.

1. `talosctl upgrade-k8s --to <ver> --dry-run` against one control-plane
   node. **Stop if CoreDNS appears as `Pruned`**: Talos prunes by the keys in
   the `kube-system/talos-bootstrap-manifests-inventory` ConfigMap, not by
   the owning-inventory annotation; the six CoreDNS keys were removed from it
   by hand.
2. `talosctl upgrade-k8s --to <ver>`.
3. Set `kubernetesVersion` in `topf.yaml` to the same value and merge, so the
   next `topf apply` does not revert it.

## Host ingress firewall drill

Every node runs the firewall from `patches/all/10-ingress-firewall.yaml`; ports
that only one node serves are in `patches/node/<host>/10-ingress-firewall.yaml`.
`topf` renders everything under `patches/`, so a merged change changes no node
until `topf apply`, and the next routine `topf apply` applies it without
`--mode try`. So apply a rule change by hand, one node at a time, the hub node
last:

1. Check the rules against `kubectl get pods,svc -A -o wide` (hostPorts,
   externalIPs and NodePorts are filtered too).
2. Dry run: `topf apply --dry-run --nodes-filter '^<host>$'`. Without `topf`:
   `talosctl -n <ip> patch mc --mode try --dry-run --patch
   @patches/all/10-ingress-firewall.yaml` (keeps the secrets on the node; a
   rule's port and source lists are replaced, not appended to). The only diff is
   the firewall documents. `patch mc` does not remove a rule that the file no longer
   has; `topf apply` does.
3. Apply in try mode: `topf apply --nodes-filter '^<host>$' --mode try`, or
   `talosctl patch mc --mode try --timeout 10m --patch @<file>`. The node should
   revert on its own when the timeout runs out; verify ingress, the Talos API
   (:50000), etcd and KubeSpan inside that window. The revert has not been
   observed for `patch mc`: on one node a confirming `patch mc --mode no-reboot` ran
   INSIDE the window and said "no changes detected", and the firewall was there
   after the timeout, which is what a confirm gives. So have the provider's console
   ready.
4. Only after that passes, and BEFORE the try timeout runs out (else the node
   reverts first and needs a second apply), confirm with `--mode no-reboot`. Then
   the next node.

A new node gets the shared rules with its first `topf apply`. Before that, add
its address to the node source lists in the shared file and apply them to the
nodes that are already running, or they drop its etcd, kubelet and API traffic.

## Bring-up of a new node (custom ISO)

1. `topf schematic-ids` prints the schematic id; the ISO is
   `https://factory.talos.dev/image/<id>/<talosVersion>/metal-amd64.iso`.
2. In the provider's panel, upload the ISO, attach it to the server's DVD
   drive, boot from DVD and reset. Talos boots in maintenance mode.
3. Add the node to `topf.yaml`, then `topf apply --nodes-filter '^<host>$'`
   (topf applies `--insecure` to a maintenance node). For a brand new cluster,
   `topf apply --auto-bootstrap` bootstraps etcd on the first control-plane
   node.
4. Detach the ISO and set the boot order back to disk.

## Gotchas

- **`talosctl pcap --bpf-filter` returns zero packets** on this build (even
  accept-all), so a filtered capture that shows nothing proves nothing. Capture
  unfiltered and filter client-side; on a busy node the client drops packets
  (inbound/outbound asymmetry is loss, not traffic), so only positive findings
  count. BPF compiled on macOS is rejected by the Linux kernel.
- **`talosctl dmesg` timestamps are ~55s earlier than `talosctl logs machined`**
  for the same event (fixed per-boot offset). To correlate with off-node events
  use `logs machined` only.
- `talosctl`'s default context may be another cluster. Point `TALOSCONFIG` at
  this cluster's `talosconfig` explicitly.

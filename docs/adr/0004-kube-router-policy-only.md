# 0004. kube-router for NetworkPolicy enforcement only

Status: Accepted

## Context

The cluster's CNI is flannel, which routes pod traffic but does not enforce
NetworkPolicy. For a long time the repository carried NetworkPolicy manifests
that nothing enforced: they validated, reviewed well and did nothing.

Replacing the CNI to get enforcement is the largest, riskiest change available
on a cluster whose only access path to its nodes is the network the CNI
provides. The nodes run nftables kube-proxy on a Talos kernel with no legacy
iptables tables, which rules out several enforcers outright.

## Decision

Run kube-router as a DaemonSet with only its firewall function on:
`--run-firewall=true --run-router=false --run-service-proxy=false`. Flannel
keeps the data plane and kube-proxy keeps Services; kube-router programs
NetworkPolicy and nothing else, through `iptables-nft`.

Rules that follow from how it behaves, each learned from measurement:

- There is no per-namespace switch. Enforcement is on for the whole cluster,
  so the staging lever is the policies themselves. A namespace with no policy
  is unrestricted.
- Policies match after DNAT, so rules name pod ports, not Service ports.
- Traefik runs on the host network (see
  [0005](0005-hostnetwork-traefik-no-load-balancer.md)), so its traffic arrives
  from node addresses, not from a `traefik` pod. A `namespaceSelector` on it
  silently matches nothing. Policies that admit ingress name both the nodes'
  public addresses and their pod-network addresses.
- Host-network pods are never governed by NetworkPolicy.
- A new policy is validated with a throwaway pair of pods: prove the allow
  first, then the deny. A probe that has never been seen to succeed proves
  nothing when it fails.

## Consequences

- Rollback is deleting the DaemonSet, which removes enforcement without
  partitioning the cluster. Rolling back one policy is reverting that object.
- Going from no policy to default-deny in a namespace is a behaviour change and
  needs the allow-list re-derived from live traffic, not from an old file.
- Coverage is not complete: namespaces without a policy remain open, and most
  policies are ingress-only. Default-deny everywhere is the open follow-up.
- A second moving part (kube-router) sits in the network path, though only for
  policy; its failure mode is open, not closed.

## Enforced by

- `infrastructure/controllers/networking/`

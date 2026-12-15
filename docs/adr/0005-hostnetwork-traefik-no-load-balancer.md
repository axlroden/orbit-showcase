# 0005. hostNetwork Traefik, no cloud load balancer

Status: Accepted

## Context

The hosting provider offers no Kubernetes `LoadBalancer` integration, no BGP and
no floating IP. A Service of type `LoadBalancer` would stay pending forever, and
running MetalLB or a similar speaker on a provider that cannot move an address
between machines adds a component without adding a capability.

The platform still needs ports 80 and 443 on a public address, with TLS for many
hostnames, and DNS that survives the loss of one node.

## Decision

- Run Traefik as a DaemonSet on the host network, so 80 and 443 answer on every
  node's own public address. There are no `LoadBalancer` Services.
- Put Cloudflare in front of DNS only: one record per node for each app
  hostname, health-checked, managed by Terraform
  ([0009](0009-terraform-plan-gate.md)). A dead node drops out of DNS rather than
  being masked by a virtual address.
- Issue certificates with cert-manager using DNS-01, so issuance does not depend
  on which node answers a challenge.
- Set `dnsPolicy: ClusterFirstWithHostNet`. A host-network pod with the plain
  `ClusterFirst` policy silently gets the node's resolver, so a backend addressed
  by a cluster-internal name looks down while the cause is a DNS policy.

## Consequences

- No extra hop and no extra component between a client and Traefik.
- Anything else a host-network pod opens (metrics, health ports) is also bound on
  the public address. Those ports are closed at the host firewall, not assumed
  closed because nothing advertises them.
- Failover is bounded by DNS TTL, not instant.
- Policies cannot select Traefik by namespace (see
  [0004](0004-kube-router-policy-only.md)).

## Enforced by

- `infrastructure/controllers/traefik/release.yaml`

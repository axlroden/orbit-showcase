# 0001. Talos Linux, with machine config managed by topf

Status: Accepted

## Context

The cluster runs on three small virtual servers at a hosting provider that has
no provisioning API, no managed Kubernetes and no load balancer. Whatever runs
on them has to be reproducible from the repository, because the servers
themselves can only be created by hand in a web panel.

A general-purpose Linux distribution would add a host OS to patch, a package
manager to drift and an SSH surface to defend. Mostly-immutable distributions
that bundle a Kubernetes distribution (k3s and similar) fold Traefik, a storage
provisioner and a service load balancer into the node image, which this
platform wants to own through GitOps instead.

Talos machine configuration is plain data, but something has to render it per
node, merge patches and keep the cluster secrets bundle out of plain text. The
tool most Talos GitOps repositories used for that was archived, and its
maintainer points at topf. The Terraform Talos provider would own nothing here
except the machine configs, while putting every cluster secret into the
Terraform state.

## Decision

- Run Talos Linux on all nodes. All three are control plane and schedulable:
  with three small nodes, dedicated control-plane nodes would waste a third of
  the capacity.
- Manage the machine configuration with topf: one `topf.yaml` naming the
  versions, endpoint and nodes, strategic-merge patches layered as
  `all/`, `control-plane/` and `node/<host>/`, and a SOPS-encrypted secrets
  bundle (see [0003](0003-sops-with-recovery-recipient.md)).
- Install from an Image Factory ISO whose schematic is committed, so the set of
  system extensions is reviewable.
- Never edit a node by hand. `topf apply --dry-run` must show an empty diff
  against the live nodes before any change merges that touches `talos/`.
- Kubernetes upgrades are an explicit, separate step (`talosctl upgrade-k8s`)
  recorded back into `topf.yaml`, never a side effect of a config change.

## Consequences

- There is no SSH and no package manager. Debugging is `talosctl` and
  ephemeral debug pods, which is slower for people used to a shell and is the
  point.
- The machine config is reviewed like any other change, and a node can be
  rebuilt from the ISO plus the repository.
- topf is a younger project than the tool it replaces. If it stalls, the
  patches are plain Talos strategic merges and port to another renderer.
- A major Talos release can rewrite whole config sections (the 1.14 move to
  multi-document configs is the known one), so upgrades are gated on a clean
  dry-run diff first.

## Enforced by

- `talos/topf.yaml`, `talos/schematic.yaml`, `talos/patches/`

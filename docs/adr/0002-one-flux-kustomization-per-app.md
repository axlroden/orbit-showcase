# 0002. One Flux Kustomization per app, parents that render only `ks.yaml`

Status: Accepted; the `ks.yaml` fields and the chain depth are amended by [0011](0011-per-app-reconciler-accounts.md), and the chart sources wave is removed by [0013](0013-per-namespace-helm-identities.md)

## Context

Flux reconciles a Kustomization as one unit: if any object in it fails to
render or apply, the whole unit is marked not ready and everything that depends
on it waits. With one large `apps` Kustomization, a typo in one application's
manifest stalls every application. Sixty-plus applications and controllers
share this cluster, so that blast radius is not acceptable.

The opposite extreme, a hand-written Flux Kustomization per directory, repeats
the same source reference, interval, timeout, prune and decryption settings
sixty times and invites drift between them.

Flux does not run templates or generators, so shared defaults have to come from
something `kustomize build` can also render on a laptop. Otherwise what CI
validates differs from what Flux applies.

## Decision

- Every app, controller and configuration group is its own Flux Kustomization,
  declared by a `ks.yaml` next to its manifests.
- The directories Flux is pointed at (`clusters/prod/`, `infrastructure/*`,
  `apps/`) are parents that list only those `ks.yaml` files. A parent renders
  Kustomization objects and nothing else; each child renders its own directory.
- A `ks.yaml` states only what differs: path, `dependsOn`, `wait`,
  `healthChecks`. Source, interval, retry, timeout, prune and decryption come
  from a kustomize Component (`components/flux-defaults`) that the parent
  includes. Defaults for every HelmRelease come from
  `components/helmrelease-defaults`, so `kustomize build` on one directory
  shows the release exactly as Flux applies it.
- Ordering is a short chain of waves: chart sources, then controllers, then
  controller-dependent configuration, then apps.

## Consequences

- A render error in one app fails that app's Kustomization only.
- Adding an app is one directory and one line in the parent list.
- The dependency chain is five levels deep, so a merge takes up to roughly a
  minute and a half to reach the last child. A snapshot taken inside that window
  looks like a stall; only duration tells the two apart.
- Because `dependsOn` is explicit, a child that needs another's CRDs or
  namespace must say so, and a missing edge shows up as a failure on a fresh
  cluster rather than on the long-lived one.

## Enforced by

- `components/flux-defaults/`, `components/helmrelease-defaults/`
- `validate` in the Makefile schema-validates each rendered entrypoint

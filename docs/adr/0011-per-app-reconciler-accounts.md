# 0011. Per-app Flux reconciler accounts

Status: Accepted. Amends [0002](0002-one-flux-kustomization-per-app.md): a `ks.yaml` also names its `serviceAccountName`, and the chain is six levels deep. Amended by [0013](0013-per-namespace-helm-identities.md): helm-controller is impersonated per namespace, and the chain is five levels deep.

## Context

kustomize-controller applies manifests as itself, and its ClusterRole is
`cluster-admin`. With no `spec.serviceAccountName`, a mistake or a malicious
commit in one app's directory (a ClusterRoleBinding, a Namespace, a CRD) is
applied with full cluster authority. Decision 0002 already gives every app its
own Kustomization, which is the unit Flux can impersonate an account for.

Two constraints shape the design. Flux impersonates a ServiceAccount in the
Kustomization's own namespace, so all accounts live in `flux-system`. And
Kubernetes refuses to create a Role or RoleBinding that grants more than its
creator holds, so an app's account must itself hold whatever its own Roles grant.

## Decision

- Each app and runner pool reconciles as `reconciler-<name>`, bound by a
  RoleBinding per namespace to one shared namespaced role
  (`flux-tenant-reconciler`) that lists exactly the kinds the app trees render.
  Infrastructure Kustomizations keep `cluster-reconciler`, because they install
  CRDs, ClusterRoles and Namespaces.
- The accounts, bindings and the namespaces apps create live in `apps/tenancy/`
  (Kustomization `apps-tenancy`, which every app depends on), so they exist before
  an app applies.
- Default ServiceAccounts mount no API token; a pod that calls the API opts in.
- The cluster-wide checks (secret-pairing, backup-coverage, node-ips-drift) run in
  a restricted `platform-checks` namespace, and secret-pairing reads Secrets
  through per-namespace bindings, not a cluster-wide grant.
- kustomize-controller's `--no-cross-namespace-refs` and
  `--default-service-account` are set in a second change, after every
  Kustomization is Ready under its own account, so that no child runs as the
  unprivileged default while its parent is still applying.

## Consequences

A new app needs its account and bindings. Applied by its own account, an
app commit can no longer touch another namespace or any cluster-scoped kind, with
two exceptions. Where Pod Security does not enforce `restricted` it can still run a
privileged pod, until admission policies land. And helm-controller is not yet
impersonated, so a HelmRelease added or changed under `apps/` can install
cluster-scoped objects through its chart: treat it as a cluster-level change. Revisit when HelmReleases take their
charts from their own namespace.

## Enforced by

- `apps/tenancy/`, `clusters/prod/flux-system/rbac.yaml`.

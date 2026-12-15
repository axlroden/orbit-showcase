# 0013. Per-namespace Helm identities and chart sources

Status: Accepted. Amends [0011](0011-per-app-reconciler-accounts.md): helm-controller is impersonated too, and with the chart sources layer gone the chain is five levels deep.

## Context

After 0011, kustomize-controller applies each app as its own account, but
helm-controller still installs every chart as itself, with `cluster-admin`, from
sources in `flux-system`. An app account may create a HelmRelease, so a chart in
an app directory could install a ClusterRoleBinding or a CRD: 0011 left every
HelmRelease under `apps/` as a cluster-level change. There are 35 HelmReleases in
30 namespaces: platform controllers (one namespace each, six releases in
`monitoring`), seventeen runner pools, and three apps.

helm-controller impersonates `system:serviceaccount:<release namespace>:<spec.serviceAccountName>`.
Its `--no-cross-namespace-refs` flag rejects a chart source in another namespace,
and `--default-service-account` gives a release that names no account a fallback.
Four facts about helm-controller v1.7.2 and Kubernetes shaped the design:

- Deleting a HelmRelease uninstalls the release only after helm-controller has
  read the ServiceAccount object it impersonates. When the object is missing it
  removes the HelmRelease and leaves everything the chart installed running.
  Impersonation alone does not need the object; uninstalling does.
- Any ServiceAccount object can be run by a Pod or issued a token. One bound to
  `cluster-admin` in `kube-system` would turn "may start a Pod there" into
  "is cluster-admin".
- A release is upgraded when its chart, values or post-renderers change, not when
  its account or its source's namespace does. A source copied to another
  namespace resolves to the same chart version and digest, so the move installs
  nothing.
- Kubernetes refuses to create a Role that grants more than its creator holds.
  The runner scale set chart ships Roles with `pods/exec`, Secrets, Roles and
  RoleBindings, so whatever installs it must hold all of those.

## Decision

- Every HelmRelease sets `serviceAccountName: helm-reconciler`, and each
  namespace with a release has a ServiceAccount of that name, declared beside the
  release by a platform Kustomization (one that applies as `cluster-reconciler`),
  with `automountServiceAccountToken: false`.
- Each namespace's account is bound to what its charts render:
  - `cluster-admin`, through one ClusterRoleBinding, for the controller
    namespaces (their charts install CRDs, ClusterRoles, webhooks, an APIService
    and a StorageClass) and for `diode`, whose chart ships a CRD and a ClusterRole.
  - `flux-tenant-reconciler`, by a RoleBinding in the namespace, for the apps
    whose charts are namespaced only (`keep`, `unifi-os`): a chart there can do
    no more than its app.
  - `flux-runner-set-reconciler`, by a RoleBinding per pool, for the runner pools:
    what the scale set chart renders and grants, in that pool's namespace only.
- A ValidatingAdmissionPolicy, fail-closed and bound in every namespace, refuses
  a Pod that runs as `helm-reconciler`, a token request for it, and a token
  Secret for it. The account exists for helm-controller and nothing else.
- That policy is the built-in kind, not a Kyverno policy
  ([0012](0012-kyverno-for-admission-policy.md)). Kyverno's webhook never sees
  `kube-system`, `kyverno` or `flux-system`, and the first two hold a
  cluster-admin `helm-reconciler`. Kyverno also fails open, and this rule guards
  a cluster-admin credential. The built-in policy is evaluated inside the API
  server, so failing closed puts no controller in front of every Pod creation,
  and its expressions read only optional fields, so a well-formed request cannot
  make them fail.
- Each chart source moves into its release's namespace: beside each controller's
  release, in the runner base for the pools, and in the platform's tenancy tree
  for the apps, so an app commit cannot change the repository its chart comes
  from. The separate sources Kustomization is removed.
- helm-controller's `--no-cross-namespace-refs=true` and
  `--default-service-account` (an account bound to nothing) ship in a separate
  change, once every HelmRelease is Ready under its account, as 0011 did for
  kustomize-controller. The sources Kustomization's account is deleted in that
  change too: removing the Kustomization prunes the old sources as that account,
  and kustomize-controller skips the prune, leaving them behind, if it is gone.

## Consequences

A chart under `apps/` now runs with its namespace's account: in an app namespace
a chart that asks for a ClusterRole fails `forbidden`, and a runner pool's chart
cannot reach another pool. The exception is `diode`. Its app account may write
HelmReleases there, so it is `cluster-admin` by proxy, as every app was before
this record; that app can already read every Secret in the cluster through the
chart's own account. It is listed as the only exception, and the check fails
once the listing is no longer needed. Revisit it by moving `diode` under the
platform.

Seventeen runner pools carry seventeen copies of one chart source. They pin one
version, are bumped together, and a check fails if they split. A new
HelmRelease needs a source, an account and a binding in its own namespace, and
the check names whichever is missing.

Retiring the last release in a namespace takes two changes. Removed together
with its release, the account can be pruned before helm-controller reads it,
and the chart is left running. So the release goes first, with its namespace
listed as retiring, and the account, binding and source follow once Helm shows
it uninstalled. The check accepts an idle account only while its namespace is
listed, and fails the listing once it is stale. One of several releases in a
namespace goes in one change and leaves the account to the others.

Revisit if helm-controller stops requiring the ServiceAccount object to
uninstall, or if the runner chart's Roles shrink enough for the tenant role.

## Enforced by

- `clusters/prod/flux-system/helm-reconcilers.yaml`,
  `apps/tenancy/helm-reconcilers.yaml` and
  `apps/actions-runners/base/helm-reconciler.yaml`.

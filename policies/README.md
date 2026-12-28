# policies

Admission policies for the cluster, enforced by [Kyverno](../infrastructure/controllers/kyverno)
and applied by the `policies` Flux Kustomization ([`clusters/prod/policies.yaml`](../clusters/prod/policies.yaml)).
Why Kyverno and not the built-in engine: [ADR 0012](../docs/adr/0012-kyverno-for-admission-policy.md).

Every policy is in **Audit**. Nothing here can reject a pod yet; each violation
shows up in a policy report instead. Flipping a policy to Enforce is a one-line
change per policy, taken only when its report has been empty for a day
([Moving a policy to Enforce](#moving-a-policy-to-enforce)).

## What is checked

| Policy | Checks | Violations on the rendered estate |
|---|---|---|
| `pod-security/require-non-root.yaml` | `runAsNonRoot: true` on every container (or the pod) | 24 |
| `pod-security/drop-all-capabilities.yaml` | `capabilities.drop: [ALL]` | 24 |
| `pod-security/disallow-privilege-escalation.yaml` | `allowPrivilegeEscalation: false` | 25 |
| `pod-security/require-seccomp-runtime-default.yaml` | seccomp `RuntimeDefault` (or `Localhost`) | 23 |
| `pod-security/require-readonly-root-filesystem.yaml` | `readOnlyRootFilesystem: true` | 52 |
| `workload-hygiene/require-resources.yaml` | CPU and memory requests, memory limit | 19 |
| `workload-hygiene/require-readiness-probe.yaml` | a `readinessProbe` on every container of a Deployment, StatefulSet or DaemonSet | 36 |
| `supply-chain/require-image-digest.yaml` | image is `name@sha256:...` | 89 |
| `supply-chain/disallow-latest-tag.yaml` | no `:latest`, no untagged image | 8 |
| `supply-chain/verify-orbit-image-signatures.yaml` | this repository's images carry a cosign signature from the repository's signing workflow on master | not measurable offline |
| `host-access/restrict-host-network.yaml` | no `hostNetwork` outside the allowlist | 0 (waived: 4 namespaces) |
| `host-access/restrict-host-path.yaml` | no `hostPath` volume outside the allowlist | 0 (waived: 5 namespaces) |
| `host-access/restrict-privileged.yaml` | no `privileged` container outside the allowlist | 0 (waived: 4 namespaces) |
| `host-access/restrict-net-admin.yaml` | no `NET_ADMIN` outside the allowlist | 0 (waived: 3 namespaces) |
| `namespaces/require-pod-security-labels.yaml` | `pod-security.kubernetes.io/enforce` on every namespace | 0 |

The pod policies match `Pod` and are auto-generated for Deployment, StatefulSet,
DaemonSet, Job and CronJob, so a violation is reported on the controller you
edit and not only on the pods it creates. The numbers are the live baseline in
[`baseline.json`](baseline.json): workloads (not containers) in the output of
every Flux entrypoint plus every HelmRelease rendered with `helm template`.

## The host-access allowlist

[`exceptions/`](exceptions) holds one `PolicyException` per namespace. Each one
names the policies it waives and carries its reason in the `orbit.io/reason`
annotation: kube-router (CNI) in `kube-system`, node-exporter and Fluent Bit in
`monitoring`, the ingress DaemonSet in `traefik`, the WireGuard hub in
`wg-portal`, UniFi OS in `unifi-os`, the privileged docker-in-docker sidecar of the
two `actions-runners-*-docker` pools, and the hostPath helper pods the local-path
provisioner creates in `local-path-storage`. Pods that operators create at run
time (those last two) never appear in the rendered manifests, so this list
cannot be derived from the scan alone; check a new operator against it. They are honoured only from the `kyverno`
namespace. To add one, add a file, list it in `kustomization.yaml`, and say why.

## Tests

```
kyverno test policies/tests --require-tests      # one directory per policy
```


`tests/<policy>/` holds `resources.yaml` (good and bad objects) and
`kyverno-test.yaml` (what each must do). The host-access tests also prove the
allowlist: a violating pod in a waived namespace is skipped, the same pod
elsewhere fails. `verify-orbit-image-signatures` is the one policy without an
offline test: it needs a registry and the Rekor log.


## Watching Audit

```
kubectl get policyreport -A                      # pass / fail counts per namespace
kubectl get policyreport -A -o json \
  | jq -r '.items[].results[]? | select(.result=="fail") | "\(.policy)\t\(.resources[0].namespace)/\(.resources[0].name)"' \
  | sort | uniq -c | sort -rn
kubectl -n kyverno logs deploy/kyverno-admission-controller --tail=50
```

Failures from `verify-orbit-image-signatures` are expected until the images are
rebuilt by the signing workflow and their digests bumped (see
[Signature verification credential](#signature-verification-credential)).

## Moving a policy to Enforce

A policy is ready when its report has had no failure for a full day, including
the background scan of what already runs. Then, one policy per pull request:

1. `validationActions: [Audit]` becomes `[Deny]` in the policy file.
2. Delete its entry from `baseline.json`.
3. Merge, watch `flux get kustomization policies` and the admission controller log.

Order, least to most likely to bite: `require-pod-security-labels`,
`disallow-latest-tag`, `drop-all-capabilities`, `disallow-privilege-escalation`,
`require-seccomp-runtime-default`, `require-non-root`, `require-resources`,
`require-readonly-root-filesystem`, `require-readiness-probe`,
`require-image-digest`, the four `restrict-*` policies, then
`verify-orbit-image-signatures`. The `restrict-*` policies come late on purpose:
they act on pods that operators create at run time (docker CI runner pods, the
local-path helper pods), which a day of reports may not have seen. Flip them
only after a docker CI job and a volume create or delete have both run against
the reports without a failure.

## Rollback

All policies are one Flux Kustomization, so one command stands them down:

```
flux suspend kustomization policies           # stop Flux re-applying them
kubectl delete validatingpolicies,imagevalidatingpolicies --all
```

The second command is what removes them from the webhook; suspending alone
only stops reconciliation. Resume with `flux resume kustomization policies`
once the cause is fixed on a branch. A Kyverno outage needs no rollback: every
webhook fails open. If the controller itself must go,
`flux suspend kustomization infra-kyverno` and delete its HelmRelease; the
chart's pre-delete job removes its webhook configurations.

## Signature verification credential

`verify-orbit-image-signatures` reads signatures from `ghcr.io`, which is
private, so Kyverno needs a pull credential in its own namespace. The policy
names a Secret `ghcr-pull` in `kyverno` (`spec.credentials.secrets`). It is
`infrastructure/controllers/kyverno/ghcr-pull.sops.yaml`, a SOPS-encrypted copy
of the same `kubernetes.io/dockerconfigjson` credential every other namespace
carries (there is no secret replicator here), declared as a copy in its
`secret.example.com/shared` annotation. When that credential is rotated this
copy moves with the others.

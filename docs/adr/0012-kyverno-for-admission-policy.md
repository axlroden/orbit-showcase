# 0012. Kyverno, with CEL policies, for admission control

Status: Accepted

Applies to the single `prod` cluster of three Talos nodes.

## Context

The hardening this repository describes (non-root, no capabilities, read-only
root filesystem, digest-pinned images, readiness probes) was applied by hand,
manifest by manifest. Measured on the rendered manifests it holds for most
workloads and not all: 52 workloads still write to their root filesystem, 92 workloads run an image not
pinned by digest and 37 long-running workloads have no
readiness probe (`policies/baseline.json`). Nothing stops the next manifest from
regressing, and nothing checks that the images this repository builds are the
ones that run.

Admission control closes that: the API server asks a policy engine before it
stores an object. Two engines fit a three-node cluster.

## Decision

Install **Kyverno** (chart 3.10.0, Kyverno 1.20) through Flux and write the
policies as **`ValidatingPolicy` and `ImageValidatingPolicy`** objects
(`policies.kyverno.io/v1`, CEL expressions). Policies are a separate Flux
Kustomization (`policies`) from the controller (`infra-kyverno`), so they can
be suspended on their own.

Every webhook fails open (`features.forceFailurePolicyIgnore`) and the webhook
never sees `kube-system`, `kyverno` or `flux-system`. Every policy starts with
`validationActions: [Audit]`.

## Alternatives considered

**Kubernetes `ValidatingAdmissionPolicy` (built in, no controller).** It would
cost nothing to run and it uses the same CEL. It cannot do what the supply-chain
half of this work needs: there is no signature verification (a CEL expression in
the API server cannot reach a registry or the Rekor log), no policy report to
watch while a policy is in Audit, no way to waive a namespace with a recorded
reason beyond editing the policy, and no offline test runner for CI. Kyverno 1.20
can generate `ValidatingAdmissionPolicy` objects from `ValidatingPolicy`
(`generateValidatingAdmissionPolicy`, on by default in the chart), so the
policies written here keep a path to the built-in engine if the controller is
ever dropped.

**Kyverno legacy `ClusterPolicy`.** The first draft used it, the familiar
pattern-matching YAML. Kyverno 1.20 no longer executes `kyverno.io` policies:
the chart refuses to install over them unless told they are not enforced. A
policy set written in them would have rendered and never run. The CEL types are
the supported ones.

**OPA Gatekeeper.** A second language (Rego) and constraint templates for what
CEL already expresses, with no image verification of its own.

## Consequences

- Cost on the three nodes: two admission pods (100m CPU and 192Mi requested
  each) and one reports controller (50m, 128Mi). The background and cleanup
  controllers are off; no policy needs them.
- Fail-open is a trade. A Kyverno outage admits everything for its duration, and
  Enforce only ever stops what the engine could evaluate. The alternative,
  fail-closed, makes the admission controller a dependency of every pod
  creation, including the pods that would restart it. With three nodes and a
  GitOps repository that is the master branch, the second is the larger risk.
  Revisit if the cluster grows a second tenant.
- Waivers are `PolicyException` objects in the `kyverno` namespace, one per
  namespace with an `orbit.io/reason` annotation, accepted from that namespace
  only.
- Policies are tested offline with `kyverno test` (a passing and a failing
  resource per policy). The image-signature policy needs a registry and
  cannot run offline; an API server accepted its schema, but nothing has yet
  verified a real signature with it, which waits for the first signed build.
- The Kyverno chart version is pinned and moves by Renovate, labelled
  `renovate:hard`.

## Enforced by

- `infrastructure/controllers/kyverno/` installs the controller; `policies/` and
  `clusters/prod/policies.yaml` hold the policies and their separate Flux Kustomization

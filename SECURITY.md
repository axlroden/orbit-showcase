# Security policy

## Reporting a vulnerability

Please report suspected vulnerabilities privately, using GitHub's
[private vulnerability reporting](../../security/advisories/new) on this
repository. Do not open a public issue for something exploitable.

Include what you found, where (file and line, or manifest and field), and what an
attacker gains. I will acknowledge a report within a week, tell you whether I
accept it, and credit you in the fix if you want that.

This repository is a reference configuration, not a supported product. There is no
bug bounty, and the live platform it was taken from is out of scope for testing.
Do not scan or attack any host you believe to be run from this configuration.

## What is and is not in this repository

- Every Secret here holds throwaway values, SOPS-encrypted to one of two demo keys
  whose private halves are published on purpose: the laptop demo cluster's own
  under `clusters/local`, and the placeholders' everywhere else
  ([demo/README.md](demo/README.md)).
  The keys that encrypt the platform's real Secrets are not published, and the
  repository's history was started fresh so earlier states are not present.
- Hostnames, addresses and organisation names have been replaced with documentation
  values. If you find a real credential, token or private address, that is a
  report-worthy bug.
- [`.gitleaks.toml`](.gitleaks.toml) and the pre-commit configuration scan every
  change for secrets. Known false positives (key names that look like secrets) are
  allow-listed by path and rule, not by value.

## Security design

The decisions that matter most are written down in [docs/adr](docs/adr/README.md):

| Concern | Control | Record |
|---|---|---|
| Secrets in Git | SOPS + age, two recipients, either decrypts | [0003](docs/adr/0003-sops-with-recovery-recipient.md) |
| Pod network | NetworkPolicy enforced by kube-router | [0004](docs/adr/0004-kube-router-policy-only.md) |
| Host exposure | Host firewall plus a guard on every `hostPort` | [0005](docs/adr/0005-hostnetwork-traefik-no-load-balancer.md) |
| Backups | Client-side encrypted off-site dumps beside PITR archives | [0006](docs/adr/0006-cloudnativepg-barman-and-offsite-dumps.md) |
| Flux authority | Each app Kustomization applies as its own namespaced account, not cluster-admin | [0011](docs/adr/0011-per-app-reconciler-accounts.md) |
| Helm authority | Each HelmRelease installs as its namespace's account, from a chart source in that namespace; no Pod or token can use that account | [0013](docs/adr/0013-per-namespace-helm-identities.md) |
| CI runners | Ephemeral, per-repo, no service-account token, egress limited | [0008](docs/adr/0008-arc-runner-pools.md) |
| Admission | Kyverno CEL policies (non-root, capabilities, read-only filesystem, digests, host access), in Audit while violations are fixed | [0012](docs/adr/0012-kyverno-for-admission-policy.md) |
| Supply chain | Images this repository builds are signed with cosign (keyless) with an SBOM and provenance; Actions are pinned to commit SHAs | [signature policy](policies/supply-chain/verify-orbit-image-signatures.yaml) |
| DNS and edge | Plan gate; destroys, replaces and load-balancer changes need approval | [0009](docs/adr/0009-terraform-plan-gate.md) |

Pod-level baseline: resource limits, seccomp `RuntimeDefault`, all capabilities
dropped, non-root and read-only root filesystems wherever the workload allows it,
and Pod Security Admission `restricted` on a majority of namespaces.

## Known gaps

Listed so you do not have to find them:

- **Default-deny NetworkPolicy is not universal.** Default-deny ingress covers all but
  a few namespaces; default-deny egress covers fewer. A namespace with no policy in a
  direction is unrestricted in that direction.
- **Flux controllers hold cluster-admin.** App Kustomizations apply as a per-app
  account confined to its own namespaces, and HelmReleases install as an account of
  their own namespace, but the infrastructure Kustomizations and the controllers'
  Helm accounts are still cluster-admin, and a Kustomization or HelmRelease that names
  no account is not yet forced to an unprivileged default
  ([ADR 0011](docs/adr/0011-per-app-reconciler-accounts.md),
  [ADR 0013](docs/adr/0013-per-namespace-helm-identities.md)).
- **Secret-pairing reads Secrets across namespaces** by design of the check, through
  per-namespace read bindings from the restricted `platform-checks` namespace rather
  than a cluster-wide grant.
- **Admission policies report but do not reject yet.** Kyverno runs fifteen policies
  in Audit; they are switched to Enforce one at a time as the violations they report
  are fixed (`policies/baseline.json` counts what is left), and the webhooks fail open.
- **Not every image is pinned by digest or signed.** Only the images this repository
  builds are signed; images from other projects are pinned by digest where the chart
  allows it, and the rest are counted in the baseline.
- **The `kubectl` operator role is as powerful as platform-admin.** Cluster sign-in
  goes through OIDC, each identity-provider role mapped to a Kubernetes group, with
  client certificates kept for break-glass. The operator role stays this powerful while
  infrastructure Kustomizations still apply as cluster-admin.
- **Self-hosted runners execute pull-request workflows.** Acceptable only because the
  contributors are trusted ([ADR 0008](docs/adr/0008-arc-runner-pools.md)).

Each is a candidate for a pull request; see [CONTRIBUTING.md](CONTRIBUTING.md).

# Architecture decision records

Each record states one decision the platform depends on: the problem, what was
chosen, what it cost and what would make us revisit it. They are short on
purpose; the manifests and the test suites hold the detail, and each record
links to the files that enforce its decision.

| # | Decision | Status |
|---|---|---|
| [0001](0001-talos-with-topf.md) | Talos Linux, with machine config managed by topf | Accepted |
| [0002](0002-one-flux-kustomization-per-app.md) | One Flux Kustomization per app, parents that render only `ks.yaml` | Accepted |
| [0003](0003-sops-with-recovery-recipient.md) | SOPS with age, plus an offline recovery recipient | Accepted |
| [0004](0004-kube-router-policy-only.md) | kube-router for NetworkPolicy enforcement only | Accepted |
| [0005](0005-hostnetwork-traefik-no-load-balancer.md) | hostNetwork Traefik, no cloud load balancer | Accepted |
| [0006](0006-cloudnativepg-barman-and-offsite-dumps.md) | CloudNativePG with barman archives and independent off-site dumps | Accepted |
| [0007](0007-victoriametrics-and-vmalert-unit-tests.md) | VictoriaMetrics, with every alert rule unit-tested by vmalert | Accepted |
| [0008](0008-arc-runner-pools.md) | One ephemeral ARC runner pool per repository and job class | Accepted |
| [0009](0009-terraform-plan-gate.md) | Terraform applies from CI behind a plan gate | Accepted |
| [0010](0010-guards-must-be-able-to-fail.md) | Repository guards must be able to fail | Accepted |
| [0011](0011-per-app-reconciler-accounts.md) | Per-app Flux reconciler accounts, least-privilege by default | Accepted |
| [0012](0012-kyverno-for-admission-policy.md) | Kyverno, with CEL policies, for admission control | Accepted |
| [0013](0013-per-namespace-helm-identities.md) | Per-namespace Helm identities and chart sources | Accepted |

New records copy [template.md](template.md) and take the next number. A record
is never rewritten once accepted: a later record supersedes it and says so.

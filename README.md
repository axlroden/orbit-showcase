# orbit

[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)
![Talos](https://img.shields.io/badge/Talos-1.13-orange)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.36-326ce5)
![Flux](https://img.shields.io/badge/Flux-2.10-5468ff)
![Traefik](https://img.shields.io/badge/Traefik-hostNetwork-24a1c1)
![CloudNativePG](https://img.shields.io/badge/CloudNativePG-barman%20%2B%20PITR-336791)
![VictoriaMetrics](https://img.shields.io/badge/VictoriaMetrics-vmalert%20tested-621773)
![SOPS](https://img.shields.io/badge/secrets-SOPS%20%2B%20age-green)
![Terraform](https://img.shields.io/badge/Terraform-plan%20gate-7b42bc)

The GitOps repository of a production guest-WiFi platform: a three-node
virtual-server Kubernetes cluster on Talos Linux, reconciled by Flux, where a
merge to the default branch is a deploy.

It is published as a worked example of running a real platform with small
infrastructure and strict habits. This tree is a cleaned selection of that
repository: the cluster, its infrastructure, two applications (Zitadel and
Renovate), one CI runner pool, the test suites that cover them, and a demo
cluster that runs the platform's layers on a laptop. The product applications
are left out. Hostnames, addresses and company details are replaced, and every
Secret holds throwaway values encrypted to a published demo key
([demo/README.md](demo/README.md)); the rest is the working configuration.

## What it runs and what it demonstrates

| Area | What is here | Why it is interesting |
|---|---|---|
| **Cluster OS** | Talos Linux on three nodes, machine config rendered by [topf](https://github.com/postfinance/topf) from patches ([ADR 0001](docs/adr/0001-talos-with-topf.md)) | No SSH, no host OS to patch, config reviewed like code |
| **GitOps** | One Flux Kustomization per app, behind four dependency waves ([ADR 0002](docs/adr/0002-one-flux-kustomization-per-app.md)) | A broken app cannot stall the others |
| **Secrets** | SOPS + age; the platform adds an offline recovery recipient ([ADR 0003](docs/adr/0003-sops-with-recovery-recipient.md)). Here every Secret is a placeholder encrypted to a [published demo key](demo/README.md) | Secrets live in Git, reviewable, recoverable; these ones you can decrypt |
| **Network** | kube-router enforcing NetworkPolicy beside flannel ([ADR 0004](docs/adr/0004-kube-router-policy-only.md)) | Real enforcement without swapping the CNI |
| **Ingress** | hostNetwork Traefik, DNS-only Cloudflare, cert-manager DNS-01 ([ADR 0005](docs/adr/0005-hostnetwork-traefik-no-load-balancer.md)) | HTTPS on a provider with no load balancer |
| **Data** | CloudNativePG clusters, barman PITR, encrypted off-site dumps ([ADR 0006](docs/adr/0006-cloudnativepg-barman-and-offsite-dumps.md)) | Two recovery paths with different failure domains |
| **Observability** | VictoriaMetrics, vmalert, Alertmanager, Grafana, Loki ([ADR 0007](docs/adr/0007-victoriametrics-and-vmalert-unit-tests.md)) | Alert rules that are unit-tested, not just parsed (those suites are not in this tree) |
| **CI runners** | Ephemeral Actions Runner Controller pools, one per repo and job class; this tree has the shared base and one pool ([ADR 0008](docs/adr/0008-arc-runner-pools.md)) | Untrusted code isolated from production |
| **DNS and edge** | Terraform for Cloudflare, applied from CI behind a plan gate ([ADR 0009](docs/adr/0009-terraform-plan-gate.md)) | Routine changes unattended, risky ones held |
| **Testing** | 16 suites under `tests/`, the ones whose targets ship here; three carry a `mutation-check.sh` that must turn its suite red ([ADR 0010](docs/adr/0010-guards-must-be-able-to-fail.md)) | Guards that can fail, run on a laptop with no cluster |
| **Run it yourself** | `make demo` boots the same Flux layout and chart versions on kind, with stand-ins for the parts that need a real secret, a real domain or a second machine ([clusters/local](clusters/local/README.md)) | The platform, not a diagram of it, in about ten minutes; CI boots it on every relevant pull request |

Pod hardening is the baseline throughout: nearly every container sets resource
limits, a seccomp profile, dropped capabilities and a non-root user, and most run
a read-only root filesystem. Known gaps are listed honestly in
[SECURITY.md](SECURITY.md#known-gaps).

## Architecture

```mermaid
flowchart TB
  user(["Clients and gateways"])
  cf["Cloudflare DNS (Terraform)<br/>one record per node, health-checked"]
  user --> cf

  subgraph cluster["Talos cluster: 3 control-plane nodes, all schedulable"]
    direction TB
    subgraph edge["Ingress (hostNetwork on every node)"]
      traefik["Traefik :80/:443"]
      certs["cert-manager<br/>DNS-01"]
    end
    subgraph apps["Applications (one Flux Kustomization each)"]
      web["web apps and APIs"]
      radius["RADIUS and WireGuard hub"]
      tools["internal tools, SSO"]
    end
    subgraph data["Data"]
      pg[("CloudNativePG<br/>Postgres clusters")]
      s3[("Garage S3")]
    end
    subgraph obs["Observability"]
      vm["VictoriaMetrics + vmalert"]
      loki["Loki"]
      graf["Grafana"]
    end
    subgraph ci["CI"]
      arc["ARC runner pools<br/>ephemeral"]
    end
    netpol["kube-router<br/>NetworkPolicy enforcement"]
    flux["Flux controllers"]
    traefik --> web
    traefik --> tools
    web --> pg
    radius --> pg
    tools --> pg
    web --> s3
    vm --> graf
    loki --> graf
  end

  cf --> traefik
  git[("Git: this repository")] -->|"pull and reconcile"| flux
  flux -.->|"applies"| cluster
  sops["SOPS + age<br/>two recipients"] -.-> flux

  subgraph backup["Off-site (separate failure domain)"]
    barman[("Barman base + WAL<br/>30-day PITR")]
    dumps[("Encrypted pg_dump<br/>client-side crypt")]
  end
  pg --> barman
  pg --> dumps
  ghactions["GitHub Actions"] --> arc
  arc -->|"validate and test"| git
```

### How a change reaches the cluster

```mermaid
flowchart LR
  pr["Pull request"] --> checks["CI: render, schema-validate,<br/>make test, plan gates"]
  checks --> merge["Merge to default branch"]
  merge --> w1["Wave 1<br/>infra-sources"]
  w1 --> w2["Wave 2<br/>infra-controllers"]
  w2 --> w3["Wave 3<br/>infra-configs"]
  w3 --> w4["Wave 4<br/>apps (each its own Kustomization)"]
  w4 --> live["Live cluster"]
```

Each wave is a parent Kustomization that renders only its children's `ks.yaml`
files and is Ready when every child is. A merge reaches the last child in roughly
a minute and a half.

## Repository layout

```
clusters/prod/       Flux entrypoint: bootstrap, the waves, image automation, alerts
clusters/local/      the same platform on a laptop, reconciled by Flux from your working tree
infrastructure/
  sources/           every chart source (OCI and Helm repositories)
  controllers/       Traefik, cert-manager, CNPG, monitoring, runners controller, ...
  configs/           cluster config that needs those CRDs: issuers, databases, backups, checks
apps/                zitadel, renovate and actions-runners (shared base, one pool),
                     each with a ks.yaml
  tenancy/           their reconciler accounts, RoleBindings and namespaces
components/          kustomize Components: flux-defaults, helmrelease-defaults, flux-cluster-reconciler
talos/               topf.yaml, schematic and patches
terraform/           Cloudflare DNS and load balancers
demo/                the published demo age key that opens the placeholder Secrets
scripts/demo/        make demo and its siblings: boot, sync, wait, verify, tear down
tests/<domain>/      16 suites in apps, ci, data, dns, network, platform and
                     security; shared helpers in tests/lib
hack/ci/             the suite runner behind make test
docs/adr/            decision records
```

## Ten-minute tour

1. **The picture (1 min).** Read the diagrams above, then the
   [decision record index](docs/adr/README.md): one line per choice the platform
   depends on.
2. **The entrypoint (2 min).** Open
   [`clusters/prod/infrastructure.yaml`](clusters/prod/infrastructure.yaml): three
   parent Kustomizations chained by `dependsOn`, each `wait: true`. Then
   [`clusters/prod/apps.yaml`](clusters/prod/apps.yaml).
3. **One app (2 min).** Open `apps/zitadel/ks.yaml`: a dozen lines, because source,
   interval, retries, prune and decryption come from
   [`components/flux-defaults`](components/flux-defaults/kustomization.yaml).
   Read [ADR 0002](docs/adr/0002-one-flux-kustomization-per-app.md) for why.
4. **Defaults on every release (1 min).**
   [`components/helmrelease-defaults`](components/helmrelease-defaults/helmrelease-defaults.yaml)
   patches every HelmRelease with CRD upgrade, remediation and drift policy, with
   the reasoning inline.
5. **Secrets (1 min).** [ADR 0003](docs/adr/0003-sops-with-recovery-recipient.md)
   describes the platform's two recipients, whose private halves are nowhere near
   the repository. The Secrets in this tree are placeholders instead:
   [`demo/README.md`](demo/README.md) shows how to open one with the published
   demo key.
6. **Network safety (1 min).** [ADR 0004](docs/adr/0004-kube-router-policy-only.md)
   lists what was learned about enforcing policy next to a host-network ingress.
7. **Tests (2 min).** Run `make test`, then read
   [ADR 0010](docs/adr/0010-guards-must-be-able-to-fail.md). Open
   [`tests/platform/reloader-staleness/`](tests/platform/reloader-staleness/) and
   its `mutation-check.sh`: each row disables one detection path of the shipped
   check and requires the named case to go red.

## Working with it

Everything below runs on a laptop with no credentials, and the checks need no
cluster.

```sh
pre-commit run -a   # yamllint, gitleaks, schema validation, encrypted Secrets
make test           # the 16 suites under tests/<domain>/<suite>/
make validate       # schema-validate the Flux entrypoints
```

`make test` needs bash, git, GNU make, Python 3 with PyYAML, `jq` and
`kustomize`; `make validate` needs `flux` with the schema plugin.
`pre-commit run -a` needs `pre-commit` on top, since its hooks run `make validate`
and a Python check.
[CONTRIBUTING.md](CONTRIBUTING.md) covers proposing a change.

To run the platform itself, on kind in Docker or Podman:

```sh
make demo           # create the cluster, bootstrap Flux, wait until every Kustomization is Ready
make demo-verify    # prove the apps, certificate, backup, metrics and admission policies work
make demo-down      # delete the cluster and everything it created
```

It needs kind, `kubectl`, the Flux CLI, `jq`, `curl`, and about 4 CPUs and 6 GiB
of memory; no account and no secret.
[clusters/local/README.md](clusters/local/README.md) has the details and how it
maps to production.

Every `*.sops.yaml` outside `clusters/local` is a placeholder: the Secret names
and keys the platform uses, with throwaway values, encrypted with SOPS to the age
key in [`demo/`](demo/README.md). Its private half is published on purpose, so
`SOPS_AGE_KEY_FILE=demo/age.agekey sops --decrypt <file>` opens any of them. The
demo cluster's own Secrets, under `clusters/local`, open with its published key,
`clusters/local/demo-age-key.txt`. The platform's real Secrets are encrypted to
other keys, which are never committed.

## Documentation

- [Decision records](docs/adr/README.md) - why it is built this way
- [Demo cluster](clusters/local/README.md) - the platform on a laptop, and how it
  maps to production
- [Demo secrets](demo/README.md) - the placeholder Secrets and the published keys
  that open them
- [CONTRIBUTING.md](CONTRIBUTING.md) - proposing a change
- [SECURITY.md](SECURITY.md) - reporting a vulnerability and known gaps

## License

Apache License 2.0. See [LICENSE](LICENSE).

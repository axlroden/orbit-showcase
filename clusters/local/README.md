# clusters/local: the platform on a laptop

Run the platform's layers on your own machine with one command. Flux
reconciles this directory onto a throwaway cluster, with a stand-in wherever
production needs a real secret, a real domain or a second machine.

```sh
make demo          # create the cluster, bootstrap Flux, wait until every Kustomization is Ready
make demo-verify   # prove the apps, certificate, backup, metrics and admission policies work
make demo-down     # delete the cluster, the registry and the state
```

Needs Docker (or Podman), [kind](https://kind.sigs.k8s.io), `kubectl`, the
[Flux CLI](https://fluxcd.io/flux/installation/) (2.10), `jq` and `curl`.
About 4 CPUs and 6 GiB of memory free; first boot is 5 to 10 minutes, mostly
pulling charts and images. No account, no token, no secret.

To run on the operating system production uses, Talos Linux in Docker:

```sh
DEMO_PROVIDER=talos make demo      # also needs talosctl
DEMO_PROVIDER=talos make demo-down
```

Talos's default CNI does not enforce NetworkPolicy, so the policies are
applied there but only enforced on kind.

## What you get

| URL | What it is |
|---|---|
| https://web.demo.localhost:8443 | Reference app 1: stateless nginx behind Traefik |
| https://notes.demo.localhost:8443/notes | Reference app 2: PostgREST over a CloudNativePG database |
| https://grafana.demo.localhost:8443 | Grafana on VictoriaMetrics (`admin` / `demo-admin-password`) |

Reference app 3 is a CronJob (`demo-link-check`) that probes the web app every
two minutes. The certificate warning is expected: the issuer is self-signed.
`make demo-status` prints this list for the running cluster.

## How it maps to production

The demo reuses production's shape (a chain of Flux Kustomizations with
`dependsOn` and `wait`, HelmReleases from OCI chart sources, SOPS for secrets),
and the same chart versions. Only the parts that cannot run on a laptop differ.

| Concern | Production (`clusters/prod`) | Demo (`clusters/local`) |
|---|---|---|
| Flux source | `GitRepository` over SSH | `OCIRepository` fed from your working tree (`make demo-sync`) |
| Certificates | Let's Encrypt, DNS01 through Cloudflare | `ClusterIssuer demo-selfsigned` |
| Ingress | Traefik DaemonSet, hostNetwork, behind a load balancer | Traefik Deployment on NodePorts 30080/30443, published on `127.0.0.1:8080/8443` |
| PostgreSQL | CloudNativePG, 2-3 instances, backups to B2 (Barman Cloud plugin) | CloudNativePG, 1 instance, backups to in-cluster S3 (same plugin) |
| Object storage | Garage, Backblaze B2 | [versitygw](https://github.com/versity/versitygw) on a volume |
| Monitoring | VictoriaMetrics, vmalert, Alertmanager, Grafana, Loki, exporters | VictoriaMetrics, kube-state-metrics, Grafana |
| Secrets | SOPS, age keys held by the operator | SOPS, a published demo age key |
| Admission | Pod Security labels per namespace | Pod Security labels plus native `ValidatingAdmissionPolicy` on the reference namespaces |

```mermaid
flowchart LR
  W[working tree] -- "flux push artifact" --> R[(registry container)]
  R -- OCIRepository orbit-demo --> F[Flux]
  F --> S[local-sources] --> ST[local-storage] --> C[local-controllers<br/>cert-manager, CNPG, Traefik]
  C --> CF[local-configs<br/>self-signed issuer]
  ST --> S3[local-s3]
  CF --> M[local-monitoring]
  CF --> A1[demo-web]
  CF --> A2[demo-notes]
  S3 --> A2
  A1 --> A3[demo-link-check]
  P[local-policies] --> A1 & A2 & A3
```

## Layout

```
clusters/local/
  kustomization.yaml     entrypoint the root Kustomization reconciles
  infrastructure.yaml    the platform chain (sources, storage, controllers, configs, s3, policies, monitoring)
  apps.yaml              the three reference apps
  flux-system/           bootstrap objects, applied once by scripts/demo/up.sh
  components/            defaults every Kustomization here inherits
  sources/ storage/ controllers/ configs/ s3/ policies/ monitoring/
  apps/web/ apps/notes/ apps/link-check/
  demo-age-key.txt       the published demo age key
scripts/demo/            up, down, sync, wait, verify, status, diagnose, pr-diff
```

## The reference apps meet the same bar

Each one runs non-root with a read-only root filesystem, all capabilities
dropped, a `RuntimeDefault` seccomp profile, no service account token, memory
limits, probes and a digest-pinned image, in a namespace enforcing the
`restricted` Pod Security Standard and a default-deny NetworkPolicy. The
`local-policies` Kustomization turns the part that Pod Security does not cover
into admission policies: a memory limit on every container, no mutable image
tag, a read-only root filesystem. `make demo-verify` checks that a pod
breaking them is refused.

## Safe by construction

* **No real secret.** The Secrets here are encrypted with a demo age key that
  is committed on purpose (`demo-age-key.txt`). It protects throwaway
  passwords for a cluster that exists on your machine; never encrypt anything
  real to it.
* **Never production.** Production Flux reads `./clusters/prod`, and nothing
  there names this directory. The scripts only ever use a kubeconfig they
  created themselves and refuse to run unless its API server is local and its
  context is the demo's (`scripts/demo/lib.sh`). `tests/platform/demo-cluster` pins all
  of this.
* **Same charts as production.** `tests/platform/demo-cluster` fails if a chart source
  here drifts from production's, beside each release under `infrastructure/controllers/`.

## Iterating

`make demo-sync` pushes your working tree, uncommitted edits included, and
Flux applies it within seconds. `export KUBECONFIG=...` as printed by
`make demo-status` to point `kubectl` and `flux` at the demo only. If boot
stalls, `scripts/demo/diagnose.sh` prints what to read.

## CI

`.github/workflows/demo.yml` runs on GitHub-hosted runners and needs no
secret. It boots this cluster with the same `make demo`, waits for every
Kustomization to be Ready, runs `make demo-verify` and tears it down. On pull
requests a second job comments the rendered-manifest diff, produced offline by
[flate](https://github.com/home-operations/flate): Kustomizations and
HelmReleases rendered at the base and at the head, so a chart bump shows the
Deployment fields it changes. The same diff is available locally:

```sh
flate diff --base origin/master --path clusters/local/flux-system --source-root flux-system/orbit-demo=.
```

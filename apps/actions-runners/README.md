# ARC GitHub App custody contract

Each scale set is its own Flux Kustomization (`apps/actions-runners/<pool>/ks.yaml`)
and its own namespace `actions-runners-<pool>`: `base/` (all namespaces, each
pool's chart source and the `helm-reconciler` account its release installs as,
the cross-repo monitoring CronJobs) plus one directory per pool
(HelmRelease, quota, LimitRange, NetworkPolicy, GitHub App secret). They are
isolated on purpose so a broken file in one cannot take down another.

## Pool shapes

- Plain pools (`nova`, `orbit`, `meridian`, `comet`, `beacon`, `almanac`,
  `liftoff`, `nova-gate`): `restricted`, no daemon, no build.
- `*-image` pools: Kaniko build-and-push, `baseline`. Drop `ALL`, add back
  CHOWN/FOWNER/DAC_OVERRIDE, enough to unpack a base image. A plain pool cannot
  run an image build: it reds on a missing `/var/run/docker.sock`.
- `*-docker` pools (`orbit-docker`, `meridian-docker`): dind, `privileged`
  (the daemon sidecar is hardcoded `privileged: true` in the chart). Only for
  jobs that need a daemon to `docker run` what they built. Kept as separate
  namespaces so the privileged label is not applied to a repo's ordinary CI.
- Tiers per namespace are in `base/namespace.yaml`; sizing rationale sits next
  to the values in each `*-release.yaml`.
- A Debian or Ubuntu base needs SETUID and SETGID too (APT drops to `_apt`;
  without them it dies with `setgroups (1: Operation not permitted)`). Only
  `orbit-image/` carries them. Add the pair to another Kaniko pool when its
  build needs it. Both are in the default capability set, so `baseline` holds.
- `almanac` splits on event, not workflow: its `runs-on` is
  `${{ github.event_name == 'pull_request' && 'almanac-repo-runners' || 'ubuntu-latest' }}`.

## Sizing a pool from metrics: four traps

Each produces a plausible number rather than an error.

1. **Ephemeral image pools have no cpu `rate()`.** cadvisor scrapes every 30s
   and the pods die inside two scrapes, so `rate()` returns nothing, which looks
   like an idle pool. Use gauges (`container_memory_working_set_bytes`) or
   `last_over_time` of the counter.
2. **`rate()` can exceed the cgroup cap** (2.6 cpu on a 2-cpu cap) through
   scrape-timestamp drift. Use the throttle ratio, which divides two counters
   over one window so the drift cancels:
   `rate(container_cpu_cfs_throttled_periods_total{...}[5m]) / rate(container_cpu_cfs_periods_total{...}[5m])`.
3. **A 0.99 peak from `max(max_over_time(...))` does not mean pinned.** It is a
   one-sample statistic. Quote the distribution as well:
   `count_over_time((max(<ratio>) > 0.90)[7d:5m])` and
   `quantile_over_time(0.5, (max(<ratio>))[7d:5m])`. Check the bucket count
   first; ephemeral pods give very few.
4. **A quiet after-window certifies a change that was never exercised.** To show
   a raised limit worked, count delivered cpu above the OLD cap over adjacent
   buckets, joined to the quota in force for each sample:
   `<ratio> and on(namespace,pod,container) (container_spec_cpu_quota{...} / container_spec_cpu_period{...} == 3)`.
   Zero such buckets means inconclusive however good the ratio looks. Schedule
   the re-measure on the pool having run something heavy, not on a day passing.

Further edges:

- `container_cpu_usage_seconds_total` has a `cpu="total"` label the cfs
  counters lack, so a bare `/` returns an EMPTY result. Aggregate both sides
  first: `sum by (namespace,pod,container) (rate(container_cpu_usage_seconds_total{...}[5m])) / (sum by (namespace,pod,container) (rate(container_cpu_cfs_periods_total{...}[5m])) * 0.1)`
  (delivered cpu per cfs period).
- `currentRunners: 0` on a `minRunners: 0` pool is idle, not dead. Check the
  listener pod and the repo's run history on GitHub.
- CI wall-clock is immune to the sampling traps. Split by runner pod generation
  (`runner_name` in `gh api /repos/O/R/actions/runs/{id}/jobs`), since each
  generation carries one ceiling.
- A CFS limit reserves nothing; the scheduler admits on requests. Raising
  `limits.cpu` costs no node capacity, but is headroom, not evidence of demand.

## Credentials

Each scale set's GitHub App Secret lives in that scale set's OWN namespace.
gha-runner-scale-set's auto-provisioned Role grants `secrets`
get/list/create/delete with no `resourceNames` filter, so a shared namespace
would let one repo's runner pods read another's key.

Secret path is `<pool>/<pool>-actions-runner-github-app.sops.yaml`, secret name
`<pool>-actions-runner-github-app`, in `actions-runners-<pool>`, with encrypted
keys `github_app_id`, `github_app_installation_id`, `github_app_private_key`.
Each directory's `*-github-app-secret-contract.yaml` carries the in-cluster
metadata contract.

Two App credentials are in use:

- nova's own, copied into `nova-image/` and `nova-gate/`.
- orbit's (`acme-orbit-actions`, installation `157582837`), copied into
  every other pool, including those serving `beacon`, `meridian`, `comet`,
  `almanac` and `liftoff`. Check which repos it covers with
  `gh api /user/installations/157582837/repositories --jq '.repositories[].name'`.

Rules:

- Never add plaintext values, placeholders or private keys to a manifest.
- Rotate every copy of a key in the same change. A stale duplicate silently
  breaks one scale set's registration while the others work, and the symptom (a
  job queued forever on a label that exists) does not look like a credential
  problem.
- The duplication is declared to the nightly secret-pairing check by one
  whole-secret `secret.example.com/shared` annotation on
  `orbit/orbit-actions-runner-github-app.sops.yaml` naming the other copies.
  A new pool reusing the key means editing that annotation, and the value is
  inside a SOPS file whose MAC covers it, so use
  `sops set <file> '["metadata"]["annotations"]["secret.example.com/shared"]' '"<new>"'`.
  A plain text edit leaves a file that no longer decrypts.

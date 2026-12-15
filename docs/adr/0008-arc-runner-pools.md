# 0008. One ephemeral ARC runner pool per repository and job class

Status: Accepted

## Context

Continuous integration for the platform's repositories runs on the same cluster
as production, because self-hosted runners avoid a hosted-minutes bill and give
access to hardware the jobs need. That makes the runners the least trusted
workload in the cluster: they execute code from pull requests.

A single shared runner pool means any job can reach any job's credentials, quota
and node. A pool large enough for the worst case starves production when idle,
and one with no quota can take a node down.

## Decision

- Use actions-runner-controller scale sets: one namespace and one Flux
  Kustomization per pool, one pool per repository and job class. Runners are
  ephemeral (`minRunners: 0`), so no job inherits a previous job's state.
- Authenticate each pool with a GitHub App installed per repository with only
  the permissions ARC needs. No personal access tokens, no organisation-wide
  administration; installations are independently revocable.
- Runner pods get no service-account token, host namespace, host path, volume,
  privileged mode, added capability or inbound connectivity. Egress is limited to
  cluster DNS and TCP 443.
- Anything that needs privilege (Docker-in-Docker, image builds) lives in its own
  pool and namespace, separate from the default pools.
- Runners run at a low priority class so production pods preempt them. Placement
  is an explicit hostname allow-list, not a label selector, so a label that
  later lands on another node does not silently widen where runners can run.
- Each namespace quota is sized above its own pool's worst case. A quota that
  binds before `maxRunners` does not queue jobs; it fails them mid-initialisation.

## Consequences

- A compromised job is contained to one namespace and one repository's App.
- There are many pools, and each costs a directory. Shared defaults come from the
  same Components as every other app ([0002](0002-one-flux-kustomization-per-app.md)).
- Some pools may overflow onto the control-plane node at a lower priority. That
  risk (a kernel out-of-memory event under a burst) is accepted and recorded.
- Self-hosted runners on pull requests from forks are not safe without further
  controls; the pools are for repositories whose contributors are trusted.

## Enforced by

- `apps/actions-runners/`

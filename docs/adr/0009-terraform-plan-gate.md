# 0009. Terraform applies from CI behind a plan gate

Status: Accepted

## Context

DNS and load balancing sit outside Kubernetes, so Flux does not own them.
Terraform manages them. A bad apply here is the worst kind: a destroyed record or
pool takes the platform off the internet and cannot be reverted with a Git
revert, because the resource has to be recreated and then propagate.

Running Terraform from a laptop makes state locking and credentials a personal
matter. Applying everything unattended from CI makes one bad merge an outage.

One failure is subtle enough to need its own rule. Terraform does not order a
replace's destroy against another resource's create. If a plan destroys a DNS
record in the same apply that creates the load balancer it points at, and the
creation fails halfway, the record is already gone.

## Decision

- A pull request that touches `terraform/` runs a plan and posts it as a comment.
  It never applies.
- On merge, a plan made only of creates and in-place updates applies unattended.
  A plan that contains a destroy, a replace or any load balancer change is held:
  the run fails with the plan's digest, and a human approves that exact digest
  by dispatching the workflow with it. If anything changes between plan and
  approval, the digest differs and the apply refuses.
- An ordering guard inspects every plan in every event and cannot be approved
  past. It refuses a plan that destroys a DNS record while creating or replacing
  a load balancer or pool. The fix is procedural: apply the load balancer first,
  then the records, as two changes.
- CI gets only the four credentials a plan needs, as repository secrets, never
  the secrets-encryption key.
- Automation agents never dispatch an approval, because on this repository they
  share an identity with the human. The gate is a rule, not a permission.

## Consequences

- Routine DNS changes apply without anyone present; risky ones wait for a person.
- The gate is deliberately blunt. It can hold a harmless plan and require two
  pull requests where one would have been fine.
- The state backend is lockfile-based object storage, so a laptop apply is still
  possible as a break-glass path and still serialises against CI.

## Enforced by

- `tests/ci/tf-plan-gate/` classifies plans into apply, hold and refuse
- `tests/ci/tf-lb-record-ordering-guard/` is the ordering guard
- `terraform/README.md`

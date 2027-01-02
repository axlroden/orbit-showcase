# terraform

The Cloudflare side of example.com: the DNS zone (`dns.tf`) and the Load
Balancers in front of the app hostnames and the Kubernetes API (`lb.tf`). State is in Cloudflare R2 with
lockfile locking (`backend.tf`).

## Applying from CI (the normal path)

Routine changes apply from CI, not a laptop:

- **Pull request** touching `terraform/`: plans, runs the ordering guard below,
  and posts one sticky comment with the plan, the guard result and what will
  happen on merge. It never applies.
- **Merge to master**: plans again and runs the guard. A plan of creates and
  in-place updates applies unattended. A plan with a destroy, a replace or any
  load balancer change is held: the run goes red with the plan's digest and the
  exact command that approves it.
- **Approval** (the maintainer only): `gh workflow run terraform.yml -R example-org/orbit
  --ref master -f approve=<digest>`. The run re-plans and applies only if the new
  plan has exactly that digest; if anything moved in between (another merge,
  drift) it refuses and prints the new digest to review. Without `approve` a
  dispatch is a dry run that prints the digest. **Agents never dispatch with
  `approve`**: on this GitHub plan agents and the maintainer are the same GitHub identity
  (`the maintainer`), so this gate is a rule, not a permission.

What is held for approval (`tests/ci/tf-plan-gate/check.py`, cases `ORB-TFG-*`):

| Plan contains | CI does |
|---|---|
| nothing but no-ops / data reads | nothing |
| creates, in-place updates, `import` / `moved` | applies on merge |
| any replace or destroy | waits for approval |
| any change to a load balancer, pool or monitor (`lb.tf`), even a create | waits for approval |

**The ordering guard runs on every plan in every event and an approval does not
override it.** A `REFUSED` fails the run before anything is applied - on the pull
request too, so the split is visible before merge.

### Two-phase applies in CI

If the ordering guard refuses a plan, split it (procedure below). In CI:

1. **Two pull requests** (preferred): the first changes only the LB/pool; once
   it has been approved, applied and verified healthy, the second carries the
   record change and its plan passes the guard.
2. **Targeted dispatch** when both halves are already on master: `gh workflow
   run terraform.yml -R example-org/orbit --ref master -f
   targets='cloudflare_load_balancer.http_app'` prints the digest of the
   targeted plan; approve it with the same `targets` plus `-f approve=<digest>`.
   Then the untargeted master plan (re-run the red push run, or dispatch
   without targets) passes the guard for the record half.

### Credentials

CI reads four repository secrets: `TF_R2_ACCESS_KEY_ID`,
`TF_R2_SECRET_ACCESS_KEY`, `TF_CLOUDFLARE_API_TOKEN`, `TF_VULTR_API_KEY`.

CI does **not** get the orbit age key. GitHub Free has no environments for a
private repository, so a repository secret is readable by any workflow on any
branch; the age key there would expose every secret in this repo, these four
expose only what the plan needs. Never source them from a Example vault.

### No plan on `bug-agent/` branches

A pull request whose branch name starts with `bug-agent/` gets no plan: the
plan runs the pull request's own code with the four keys above, so the job is
skipped and the run says so. To get a plan, a person moves the change to a
branch of their own and opens the pull request from there. The rule holds
because the identity bug-agent pushes with cannot change workflow files.
`demo.yml`'s pull request comment job, the only other job that gives a pull
request's code a write permission, skips the same branches.

### Running it by hand (break-glass)

Still possible and still locked against CI (`use_lockfile`; CI waits up to ten
minutes for the lock). Same rules: plan to a file, run the guard, apply the
saved plan. Export the credentials as in `backend.tf` / `providers.tf`.

A run killed mid-plan or mid-apply leaves the lock behind, and it does not
expire: every later run fails after ten minutes with `Error acquiring the state
lock` and the lock's ID. Check that no terraform run is still going, then
`terraform force-unlock <ID>`. Pull request plans take no lock.

## Applying a change that touches `lb.tf` or `dns.tf` (the ordering guard)

`terraform validate` is not evidence this is safe: it checks syntax and types,
never apply-time destroy/create ordering. Run the guard against the real plan:

```
terraform plan -out=tfplan
terraform show -json tfplan | python3 ../tests/ci/tf-lb-record-ordering-guard/check.py
```

On `REFUSED`, do not apply: the plan destroys a `cloudflare_dns_record` in the same
apply that creates or replaces the Load Balancer or pool it points at. Terraform
does not order a REPLACE's DESTROY against another resource's CREATE, so if the
LB/pool create fails partway (origin limit, rejected `ttl`), the records are
already gone. `depends_on` and `create_before_destroy` do not help (the old and
new record cannot coexist on one Cloudflare name).

**The fix is procedural: split the plan in two.**

1. Apply the LB/pool alone first: `terraform apply
   -target=cloudflare_load_balancer.http_app
   -target=cloudflare_load_balancer_pool.controlplane` (name the resources your
   change touches). Confirm it is healthy.
2. Re-run plan / `show -json` / the guard. It now passes.
3. Apply the record change alone. Each record replace still goes
   destroy-then-create (that per-record window is accepted). For a type change
   across many records (A -> CNAME or back), canary one low-traffic record first
   and confirm it resolves.

If a Cloudflare Load Balancing subscription lapse tears
down the pool or load balancers and recovery means an `apply` against
`lb.tf`/`dns.tf`, use the same two-phase procedure and guard.

`tests/ci/tf-lb-record-ordering-guard/check.py` is deliberately blunt (any record
destroy plus any LB/pool create refuses the plan).

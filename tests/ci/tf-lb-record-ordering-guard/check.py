#!/usr/bin/env python3
"""ORB-LBORD: refuse a terraform plan that destroys a cloudflare_dns_record in the
same apply that (re)creates the Cloudflare Load Balancer or pool it points at.

THE OUTAGE THIS EXISTS FOR (ticket, split from ticket). The 2026-09-05
03:39Z apply destroyed all 24 cloudflare_record.app entries, then failed
creating cloudflare_load_balancer_pool.controlplane's extra origins (Cloudflare
origin limit) - leaving the zone with NO app records until orbit#146 restored
the prior config.

THE DIAGNOSIS ON ticket WAS WRONG, AND THIS GUARD IS BUILT AROUND WHY. It
named a missing `depends_on` as the fix. An implicit dependency already
existed (dns.tf: `content = cloudflare_load_balancer.http_app.name`), and it
did nothing, because the danger was never a missing edge to the LB's CREATE.
It is that a REPLACE's DESTROY half is not ordered against ANY other
resource's create: terraform destroys the old record (which referenced
nothing about the new LB) as soon as it can, and only the record's own CREATE
waits on the LB. When the LB create then fails, every replaced record is
already gone and none of the creates ever ran. No `depends_on` or
`create_before_destroy` on the record closes that gap - the record's old and
new values cannot coexist on one Cloudflare name, so create-before-destroy has
nothing to schedule before.

WHAT THIS GUARD ACTUALLY DOES: reads `terraform show -json <planfile>` (NOT
`terraform validate`, which passed on the exact plan that caused the outage -
validate only checks HCL syntax and types, never the apply-time action graph)
and fails closed if the plan both (a) destroys at least one cloudflare_record
- `actions` containing "delete", which covers a plain destroy and a
delete-then-create replace alike - and (b) creates at least one
cloudflare_load_balancer or cloudflare_load_balancer_pool - `actions`
containing "create", which covers a fresh resource and a replace alike.

WHY "ANY RECORD x ANY LB/POOL" AND NOT "the record whose content resolves to
THIS lb": because that resolution is not reliably available here. When the LB
is being created rather than merely updated, the record's `content` plan value
is itself an unresolved reference at plan time (JSON plan output does not
carry the HCL expression graph, only before/after values), so accurately
answering "does this specific record point at that specific LB" would mean
re-parsing the .tf source anyway - and getting that resolution wrong in the
unsafe direction is exactly the class of bug this guard exists to not have.
The over-approximation is deliberate: this repo's Cloudflare terraform has
exactly two load balancers and two dozen records between them, a false
positive costs running `terraform apply -target=...` twice instead of once,
and a false negative costs a DNS outage across every app hostname. Fail loud
and blunt, not precise and occasionally wrong.

CROSS-REFERENCE the 2026-09-13 Load Balancing subscription lapse and
rebuy (the unpublished cf-lb-sub.sh) does not itself run `terraform apply`, but if
anyone runs one against lb.tf/dns.tf near that date - to recover a pool
Cloudflare tore down under a lapsed subscription, for instance - this is the
guard to pipe the plan through first, same as any other day.

HOW TO USE IT (see terraform/README.md for the full apply procedure):

    terraform plan -out=tfplan
    terraform show -json tfplan | python3 tests/ci/tf-lb-record-ordering-guard/check.py
    # only if that prints OK:
    terraform apply tfplan

A plan that fails this MUST be split: apply the load balancer / pool change
alone first (`terraform apply -target=...`), confirm it exists and is healthy,
then apply the record change in a second, separate plan against an LB that
already exists - at which point condition (b) is false and the guard passes.
"""
import json
import sys

LB_TYPES = {"cloudflare_load_balancer", "cloudflare_load_balancer_pool"}
# v4 name kept on purpose: a plan made across the v4 -> v5 move can still carry it.
RECORD_TYPES = {"cloudflare_record", "cloudflare_dns_record"}


def actions_of(change):
    actions = change.get("change", {}).get("actions")
    if not isinstance(actions, list):
        return []
    return actions


def main():
    raw = sys.stdin.read()
    try:
        plan = json.loads(raw)
    except json.JSONDecodeError as e:
        print(f"REFUSED: stdin is not valid JSON ({e}) - expected the output "
              f"of `terraform show -json <planfile>`", file=sys.stderr)
        return 1

    if not isinstance(plan, dict) or "resource_changes" not in plan:
        print("REFUSED: input has no top-level \"resource_changes\" - this is "
              "not `terraform show -json` output", file=sys.stderr)
        return 1

    changes = plan["resource_changes"]
    if not isinstance(changes, list):
        print("REFUSED: \"resource_changes\" is not a list", file=sys.stderr)
        return 1

    destroyed_records = []
    created_lbs = []
    for rc in changes:
        if not isinstance(rc, dict):
            continue
        rtype = rc.get("type")
        addr = rc.get("address", "<unknown address>")
        actions = actions_of(rc)
        if rtype in RECORD_TYPES and "delete" in actions:
            destroyed_records.append(addr)
        elif rtype in LB_TYPES and "create" in actions:
            created_lbs.append(addr)

    if destroyed_records and created_lbs:
        print("REFUSED: this plan destroys DNS record resources in the "
              "same apply that creates (or replaces) a Cloudflare Load "
              "Balancer or pool. A replace's DESTROY is not ordered against "
              "another resource's CREATE - if the LB/pool create "
              "fails partway through, every record below is already gone.",
              file=sys.stderr)
        print("  records being destroyed:", file=sys.stderr)
        for a in destroyed_records:
            print(f"    - {a}", file=sys.stderr)
        print("  load balancer / pool resources being created or replaced:",
              file=sys.stderr)
        for a in created_lbs:
            print(f"    - {a}", file=sys.stderr)
        print("Split this into two applies: `terraform apply "
              "-target=<the LB/pool address>` first, confirm it is healthy, "
              "then apply the record change alone. See terraform/README.md.",
              file=sys.stderr)
        return 1

    print("OK: no DNS record destroy shares a plan with a "
          "cloudflare_load_balancer/pool create")
    return 0


if __name__ == "__main__":
    sys.exit(main())

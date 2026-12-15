#!/usr/bin/env python3
"""ORB-TFG: decide what CI may do with a terraform plan of terraform/ - apply
it unattended, hold it for the maintainer's approval, or leave it alone.

WHAT APPLIES UNATTENDED: creates, in-place updates, and state-only operations
(import, moved). WHAT IS HELD: any change whose actions include a delete (a
destroy or a replace), and any change at all to cloudflare_load_balancer /
_pool / _monitor (lb.tf), which sits under every app hostname at once (ticket
took all 24 down). A held plan goes red on master with a digest and applies
only when someone dispatches the workflow with that exact digest.

THE DIGEST is sha256 over the canonical JSON of the plan's real changes
(address, actions, before/after values, unknowns, sensitivity, import/move
metadata), sorted by address. Approving a digest approves exactly that change
set: if anything differs when the approval run re-plans, the digest differs
and the apply is refused. No-op and read entries are left out so that
unrelated resources refreshing do not invalidate an approval. Plan JSON
carries sensitive values in the clear; it must never be uploaded or printed.

THE ORDERING GUARD IS NOT THIS SCRIPT'S JOB and is not skipped by it:
tests/ci/tf-lb-record-ordering-guard/check.py runs first on every plan, in every
event, and a REFUSED there fails the run before this decides anything.

Usage:
    check.py PLAN_JSON --event EVENT --ref REF [--approve DIGEST]

Prints GITHUB_OUTPUT lines (verdict, digest, action, fail, message, reasons)
on stdout. Exit 0 for every valid decision (including ones the workflow then
fails on - see `fail`), exit 1 when the input is not a usable plan.
"""
import argparse
import hashlib
import json
import re
import sys

LB_TYPES = {"cloudflare_load_balancer", "cloudflare_load_balancer_pool",
            "cloudflare_load_balancer_monitor"}
MASTER = "refs/heads/master"
QUIET_ACTIONS = (["no-op"], ["read"])
DIGEST_RE = re.compile(r"^[0-9a-f]{64}$")


class Unusable(Exception):
    pass


def load_plan(path):
    try:
        with open(path) as f:
            plan = json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        raise Unusable(f"cannot read plan JSON from {path} ({e})")
    if not isinstance(plan, dict) or not isinstance(plan.get("resource_changes"), list):
        raise Unusable("input has no top-level \"resource_changes\" list - "
                       "not `terraform show -json <planfile>` output")
    if plan.get("errored") is True:
        raise Unusable("the plan errored; terraform recorded it as incomplete")
    return plan


def significant(rc):
    """A change that alters real infrastructure or state."""
    ch = rc.get("change") or {}
    actions = ch.get("actions")
    if not isinstance(actions, list) or not actions:
        raise Unusable(f"{rc.get('address', '<no address>')}: change has no actions list")
    return (actions not in QUIET_ACTIONS
            or ch.get("importing") is not None
            or rc.get("previous_address") is not None)


def why_gated(rc):
    """None when this one change may apply unattended, else a short reason."""
    addr, actions = rc.get("address", "<no address>"), rc["change"]["actions"]
    if rc.get("mode") == "data":
        return None
    if rc.get("type") in LB_TYPES:
        return f"{addr}: load balancer {'+'.join(actions)}"
    if "delete" in actions:
        return f"{addr}: {'+'.join(actions)}"
    return None


def digest_of(changes):
    keys = ("before", "after", "after_unknown", "before_sensitive",
            "after_sensitive", "importing", "replace_paths")
    canon = []
    for rc in sorted(changes, key=lambda r: r.get("address", "")):
        ch = rc["change"]
        canon.append({
            "address": rc.get("address"),
            "previous_address": rc.get("previous_address"),
            "actions": ch["actions"],
            **{k: ch.get(k) for k in keys},
        })
    blob = json.dumps(canon, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode()).hexdigest()


def classify(plan):
    changes = [rc for rc in plan.get("resource_changes", []) if significant(rc)]
    if not changes:
        return "none", digest_of([]), []
    reasons = [r for r in (why_gated(rc) for rc in changes) if r]
    return ("gated" if reasons else "auto"), digest_of(changes), reasons


def decide(verdict, digest, event, ref, approve):
    """-> (action, fail, message). action: comment|nothing|apply|await-approval|refuse"""
    if event == "pull_request":
        return "comment", False, {
            "none": "no changes on merge",
            "auto": "merging applies this unattended (no destroy, replace or load balancer change)",
            "gated": "after merge this needs the maintainer's approval before it is applied",
        }[verdict]
    if event not in ("push", "workflow_dispatch"):
        return "refuse", True, f"unsupported event {event!r}"
    if ref != MASTER:
        if event == "workflow_dispatch" and not approve:
            return "await-approval" if verdict != "none" else "nothing", False, (
                f"dry run on {ref}: nothing is applied off master")
        return "refuse", True, f"refusing to apply from {ref}; only {MASTER} applies"
    if verdict == "none":
        return "nothing", False, "no changes; nothing to apply"
    if event == "push":
        if verdict == "auto":
            return "apply", False, "no destroy, replace or load balancer change: applying"
        return "await-approval", True, (
            "this plan needs approval; dispatch the terraform workflow on master "
            f"with approve={digest}")
    # workflow_dispatch on master
    if not approve:
        return "await-approval", False, (
            f"dry run; to apply exactly this plan dispatch again with approve={digest}")
    approve = approve.strip().lower()
    if not DIGEST_RE.match(approve):
        return "refuse", True, "approve must be the full 64-character plan digest"
    if approve != digest:
        return "refuse", True, (
            f"the plan changed since it was approved (approved {approve[:12]}, "
            f"planned {digest[:12]}); review the new plan and approve its digest")
    return "apply", False, "approved digest matches the plan: applying"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("plan")
    ap.add_argument("--event", required=True)
    ap.add_argument("--ref", required=True)
    ap.add_argument("--approve", default="")
    a = ap.parse_args()
    try:
        verdict, digest, reasons = classify(load_plan(a.plan))
    except Unusable as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 1
    action, fail, message = decide(verdict, digest, a.event, a.ref, a.approve)
    print(f"verdict={verdict}")
    print(f"digest={digest}")
    print(f"action={action}")
    print(f"fail={'true' if fail else 'false'}")
    print(f"message={message}")
    print(f"reasons={'; '.join(reasons)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Every CronJob must carry a ttlSecondsAfterFinished of at least JobFailed's
own window, so failed Jobs expire instead of accumulating for ever.

WHY THIS EXISTS. failedJobsHistoryLimit is an EVICTION rule, not an expiry: the
CronJob controller trims to N only when it creates a NEW Job of that outcome. So
the FINAL failures of a run of failures are never evicted - once the check goes
green again there is no newer failure to push them out, and they sit in the
namespace for ever. That is why cluster-health read six Error pods as live
breakage more than seven hours after the cause was fixed, and why a
live survey found 30 failed Job objects across 5 namespaces, the oldest 11 days
old.

WHY 21600 AND NOT A ROUNDER NUMBER. It is exactly JobFailed's own window:

    kube_job_status_failed > 0
      and on(namespace, job_name) time() - kube_job_created < 21600

(infrastructure/controllers/monitoring/vmalert.yaml). That alert is the ONLY
consumer of Job objects in this estate - checked with a repo-wide search for
kube_job before this floor was chosen, not assumed. So the TTL deletes a failed
Job at the moment the alert stops caring about it.

THE FLOOR IS ONE-SIDED, DELIBERATELY. Shorter than 21600 is the dangerous
direction and is rejected: it would delete the evidence out from under an alert
that is still firing on it, which is a worse bug than the clutter it fixes.
LONGER is allowed - it only means a Job object outlives the alert that reads it,
which costs tidiness and nothing else. A guard that pinned the value exactly
would be asserting a preference; this one asserts the property that matters.
"""
import sys
import pathlib

import yaml

FLOOR = 21600


def offenders(root):
    """Yield (path, name, problem) for every CronJob that fails the floor."""
    out = []
    for path in sorted(pathlib.Path(root).rglob("*.y*ml")):
        try:
            docs = list(yaml.safe_load_all(path.read_text()))
        except yaml.YAMLError as exc:
            out.append((path, "<unparseable>", "not valid YAML: %s" % exc))
            continue
        for doc in docs:
            if not isinstance(doc, dict) or doc.get("kind") != "CronJob":
                continue
            name = (doc.get("metadata") or {}).get("name", "<unnamed>")
            spec = ((doc.get("spec") or {}).get("jobTemplate") or {}).get("spec") or {}
            ttl = spec.get("ttlSecondsAfterFinished")
            if ttl is None:
                out.append((path, name, "no ttlSecondsAfterFinished - its failed "
                                        "Jobs accumulate for ever"))
            elif not isinstance(ttl, int):
                out.append((path, name, "ttlSecondsAfterFinished is %r, not an "
                                        "integer number of seconds" % (ttl,)))
            elif ttl < FLOOR:
                out.append((path, name, "ttlSecondsAfterFinished is %d, below the "
                                        "%d floor - it would delete a failed Job "
                                        "while JobFailed is still firing on it"
                                        % (ttl, FLOOR)))
    return out


def main(argv):
    roots = argv[1:]
    if not roots:
        print("usage: check.py <root> [<root> ...]", file=sys.stderr)
        return 2

    # "Scanned nothing" is a failure, not a quiet pass - the same rule
    # run-suites.sh applies to itself. A guard that can go green by finding no
    # subjects is the vacuous check this repo keeps refusing.
    seen = 0
    for root in roots:
        if not pathlib.Path(root).exists():
            print("FAIL: root %s does not exist" % root, file=sys.stderr)
            return 1
        for path in pathlib.Path(root).rglob("*.y*ml"):
            try:
                docs = list(yaml.safe_load_all(path.read_text()))
            except yaml.YAMLError:
                continue
            seen += sum(1 for d in docs
                        if isinstance(d, dict) and d.get("kind") == "CronJob")

    bad = []
    for root in roots:
        bad.extend(offenders(root))

    if seen == 0:
        print("FAIL: scanned %s and found NO CronJob at all. This guard passing "
              "on an empty subject set would be vacuous." % ", ".join(roots),
              file=sys.stderr)
        return 1

    if bad:
        print("FAIL: %d of %d CronJob(s) are below the ttlSecondsAfterFinished "
              "floor of %ds:" % (len(bad), seen, FLOOR), file=sys.stderr)
        for path, name, problem in bad:
            print("  %s (%s): %s" % (name, path, problem), file=sys.stderr)
        return 1

    print("ok: all %d CronJob(s) carry ttlSecondsAfterFinished >= %ds"
          % (seen, FLOOR))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

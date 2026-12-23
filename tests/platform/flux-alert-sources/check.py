#!/usr/bin/env python3
"""Every Flux object of a WATCHED kind is an event source of the flux-failures Alert.

HelmRepository and GitRepository are not watched: FluxResourceNotReady alerts on
both, from the readiness kube-state-metrics exports.

notification-controller matches an eventSource's `namespace` EXACTLY (an empty
one means the Alert's own). `namespace: "*"` is not a wildcard: it matched
nothing, and every HelmRelease and ImageRepository event was discarded as "no
alerts found" until 2026-11. So HelmReleases, which live in their apps'
namespaces, need one source per namespace, and this fails when a new namespace
gets a HelmRelease (or a watched kind) without one.

  python3 tests/platform/flux-alert-sources/check.py [--selftest]
"""
import glob
import os
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
ALERT = "clusters/prod/notifications.yaml"
# kind -> API group: kustomize.config.k8s.io also has a `Kustomization`.
WATCHED = {
    "Kustomization": "kustomize.toolkit.fluxcd.io",
    "HelmRelease": "helm.toolkit.fluxcd.io",
    "OCIRepository": "source.toolkit.fluxcd.io",
    "ImageRepository": "image.toolkit.fluxcd.io",
    "ImagePolicy": "image.toolkit.fluxcd.io",
    "ImageUpdateAutomation": "image.toolkit.fluxcd.io",
}


def declared():
    out = set()
    for d in ("apps", "infrastructure", "clusters"):
        for path in glob.glob(os.path.join(ROOT, d, "**", "*.yaml"), recursive=True):
            text = open(path).read()
            if not any(f"kind: {k}" in text for k in WATCHED):
                continue
            for doc in yaml.safe_load_all(text):
                if not isinstance(doc, dict) or WATCHED.get(doc.get("kind")) != str(doc.get("apiVersion", "")).split("/")[0]:
                    continue
                ns = (doc.get("metadata") or {}).get("namespace")
                if not ns:
                    sys.exit(f"FAIL: {os.path.relpath(path, ROOT)} declares {doc['kind']} {doc['metadata'].get('name')} with no namespace - cannot tell which Alert source covers it")
                out.add((doc["kind"], ns))
    return out


def problems(alert, objects):
    ns0 = alert["metadata"]["namespace"]
    srcs = alert["spec"]["eventSources"]
    errs = [f"eventSource {s} uses namespace \"*\", which matches nothing" for s in srcs if s.get("namespace") == "*"]
    covered = {(s["kind"], s.get("namespace") or ns0) for s in srcs if s.get("name") == "*"}
    errs += [f"{k} objects in namespace {ns} are not an event source of {alert['metadata']['name']}" for k, ns in sorted(objects - covered)]
    return errs


def main():
    alert = next(d for d in yaml.safe_load_all(open(os.path.join(ROOT, ALERT))) if d and d["kind"] == "Alert")
    if "--selftest" in sys.argv:
        bad = {"metadata": {"name": "a", "namespace": "flux-system"},
               "spec": {"eventSources": [{"kind": "HelmRelease", "name": "*", "namespace": "*"}, {"kind": "OCIRepository", "name": "*"}]}}
        got = problems(bad, {("HelmRelease", "garage"), ("OCIRepository", "flux-system")})
        assert len(got) == 2 and "matches nothing" in got[0] and "garage" in got[1], got
        print("OK: selftest - a wildcard namespace and an uncovered HelmRelease namespace both fail")
        return
    objects = declared()
    assert len({ns for k, ns in objects if k == "HelmRelease"}) > 1, "found HelmReleases in at most one namespace - the scan is broken"
    errs = problems(alert, objects)
    for e in errs:
        print("FAIL:", e)
    if errs:
        sys.exit(1)
    print(f"OK: {len(objects)} (kind, namespace) pairs declared, every one an event source of {alert['metadata']['name']}")


main()

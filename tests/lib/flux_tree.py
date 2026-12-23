"""The Flux tree as kustomize-controller applies it, walked from its root.

Each root is a Flux Kustomization in a `gotk-sync.yaml`. walk() runs
`kustomize build` on its spec.path, then on the path of every Flux Kustomization
that render holds, and so on. applied_before() and namespace_order() read the
order Flux applies that tree in on a cluster that starts empty.

Used by the unpublished showcase-export check (an exported tree names only what it
defines) and the unpublished flux-namespace-order check (no Kustomization applies into a
namespace before one that declares it).

The walk starts at the root on purpose, unlike tests/lib/flux_render.py, which
collects every Kustomization file in the tree: there, a ks.yaml that no parent
renders still counts as defined, and that is the export's failure shape (a
dependency whose parent entry was dropped with the rest of a directory).
ORB-NSO-07 fails when the two disagree about this tree.
"""
import os
import shutil
import subprocess

import yaml

FLUX_KS = "kustomize.toolkit.fluxcd.io"
# Namespaces every cluster has before anything is applied.
BUILTIN_NS = {"default", "kube-system", "kube-public", "kube-node-lease"}
KUSTOMIZE = ["kustomize", "build"] if shutil.which("kustomize") else ["kubectl", "kustomize"]


def is_flux_ks(d):
    return d.get("kind") == "Kustomization" and str(d.get("apiVersion", "")).startswith(FLUX_KS + "/")


def ident(d):
    m = d.get("metadata") or {}
    return m.get("namespace"), m.get("name")


def roots(tree):
    for dp, dn, fns in os.walk(tree):
        dn[:] = sorted(d for d in dn if d != ".git")
        if "gotk-sync.yaml" in fns:
            with open(os.path.join(dp, "gotk-sync.yaml")) as f:
                for d in yaml.safe_load_all(f):
                    if isinstance(d, dict) and is_flux_ks(d):
                        yield os.path.relpath(os.path.join(dp, "gotk-sync.yaml"), tree), d


def render(tree, path):
    out = subprocess.run(KUSTOMIZE + [os.path.join(tree, path)], capture_output=True, text=True)
    if out.returncode:
        return None, out.stderr.strip().splitlines()[-1:] or ["kustomize failed"]
    return [d for d in yaml.safe_load_all(out.stdout) if isinstance(d, dict)], None


def walk(tree, root):
    """Every Flux Kustomization reachable from root, with what its path renders.

    A path without a kustomization.yaml is reported rather than followed: Flux
    would generate one that applies every manifest below the path, which is not
    the tree as written.
    """
    seen, queue, problems = {}, [root], []
    while queue:
        ks = queue.pop(0)
        key = ident(ks)
        if key in seen:
            continue
        path = os.path.normpath(((ks.get("spec") or {}).get("path") or ".").lstrip("/"))
        where = os.path.join(tree, path)
        if not any(os.path.isfile(os.path.join(where, k)) for k in ("kustomization.yaml", "kustomization.yml")):
            problems.append(f"{key[1]}: path ./{path} has no kustomization.yaml")
            seen[key] = (ks, [])
            continue
        docs, err = render(tree, path)
        if docs is None:
            problems.append(f"{key[1]}: path ./{path} does not render: {err[0]}")
            seen[key] = (ks, [])
            continue
        seen[key] = (ks, docs)
        queue.extend(d for d in docs if is_flux_ks(d) and ident(d) not in seen)
    return seen, problems


def applies_into(ks, rendered):
    """The namespaces a Kustomization's rendered objects land in."""
    target = (ks.get("spec") or {}).get("targetNamespace")
    return {target or ident(d)[0] for d in rendered if ident(d)[0] or target} - {None}


def parents(seen):
    """Each Kustomization's parent: the one whose render holds it. The root renders itself."""
    out = {}
    for key, (_, docs) in seen.items():
        for d in docs:
            if is_flux_ks(d) and ident(d) != key:
                out.setdefault(ident(d), key)
    return out


def applied_before(seen):
    """For each Kustomization, the Kustomizations Flux has made Ready before it first applies.

    A Kustomization exists only once its parent has applied it, which is after
    everything the parent waited for, and it applies only once each dependsOn is
    Ready. A dependency is Ready after what it waited for; with wait: true also
    after every Kustomization it applied, since kstatus reads their Ready
    condition. Without wait those children may still be applying.

    Every approximation here makes a set smaller, never larger: a healthChecks
    entry is not read, and a dependency that is undefined or in a cycle adds
    nothing. A smaller set can only report more, so the order is never assumed.
    """
    parent = parents(seen)
    # An entry is set to the empty set while it is being computed, so a cycle
    # reads nothing from it. Only a cycle reaches one: ready_with(P) finishes
    # before_of(P) before it visits P's children, which read before_of(P).
    before, ready = {}, {}

    def ready_with(key):
        if key in ready:
            return ready[key]
        if key not in seen:
            return set()
        ready[key] = set()
        ks, docs = seen[key]
        out = {key} | before_of(key)
        if (ks.get("spec") or {}).get("wait"):
            for d in docs:
                if is_flux_ks(d) and ident(d) != key:
                    out |= ready_with(ident(d))
        ready[key] = out
        return out

    def before_of(key):
        if key in before:
            return before[key]
        before[key] = set()
        ks, _ = seen[key]
        out = before_of(parent[key]) if key in parent else set()
        for dep in (ks.get("spec") or {}).get("dependsOn") or []:
            out = out | ready_with((dep.get("namespace", key[0]), dep.get("name")))
        before[key] = out
        return out

    return {key: before_of(key) for key in seen}


def namespace_order(seen):
    """One line per namespace a Kustomization applies into before a Kustomization declaring it has applied.

    The namespace is there when the cluster starts with it, when the
    Kustomization itself or a parent above it declares it (Flux applies
    Namespaces before the other objects of the same apply), or when a
    Kustomization applied_before() names declares it. Otherwise the apply fails
    with `namespaces ... not found` on a fresh cluster, and every Kustomization
    that waits on this one waits for good. A namespace no Kustomization declares
    is not judged here: the unpublished namespace-sweep check owns that.
    """
    parent = parents(seen)
    before = applied_before(seen)
    declared_by = {}
    for key, (_, docs) in seen.items():
        for d in docs:
            if d.get("kind") == "Namespace":
                declared_by.setdefault(ident(d)[1], set()).add(key)
    out = []
    for key, (ks, docs) in sorted(seen.items(), key=lambda kv: kv[0][1]):
        up, above = key, set()
        while up in parent and parent[up] not in above:
            up = parent[up]
            above.add(up)
        there = {key} | above | before[key]
        for ns in sorted(applies_into(ks, docs) - BUILTIN_NS):
            owners = declared_by.get(ns, set())
            if owners and not owners & there:
                out.append(f"{key[1]}: applies into namespace {ns} before {', '.join(sorted(o[1] for o in owners))} declares it")
    return out

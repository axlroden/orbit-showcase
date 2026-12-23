"""What the cluster ACTUALLY gets, for guards that must not judge parked files.

WHY THIS IS A SHARED MODULE AND NOT COPIED INTO EACH GUARD.
The defect it exists to close is subtle and was found the hard way: an
instrument that ENUMERATES the file tree answers honestly about a scope WIDER
than the claim built on it. A manifest in no kustomization is not in the
cluster, but it is still a file, so a file-walking guard judges it and reports a
fault about something that does not exist - and, worse, a real workload can be
removed from a kustomization and the guard keeps reporting it as covered.

Two guards now need this, and a third will. Two copies of a subtle function
drift, and the copy that drifts is the one nobody re-derived. The identity match
below in particular carries a stated precondition; a duplicate of it would carry
a stale copy of that precondition.

THE FAILURE DIRECTION THAT MATTERS is calling a LIVE workload parked, because a
parked workload is exempted from judging. Everything here therefore fails LOUD -
Blind is raised, never swallowed - rather than returning a smaller answer. A
guard that quietly reads less always passes.
"""
import os
import subprocess

import yaml


class Blind(Exception):
    """The render could not be read. NOT the same as 'nothing was found'.

    Raised rather than returning an empty set, because an empty set flows
    downstream as 'no workloads to judge' and every check then passes. This is
    the distinction between a check that found nothing and a check that could
    not look, which is the whole reason these guards needed changing.
    """


SKIP_DIRS = {".git", ".worktrees", "node_modules", ".terraform", "vendor", "tests", "docs"}


def read_docs(root, path):
    """The documents in one YAML file. One that does not parse is Blind, never skipped."""
    try:
        with open(path, encoding="utf-8") as f:
            return list(yaml.safe_load_all(f))
    except (yaml.YAMLError, UnicodeDecodeError) as e:
        raise Blind("%s does not parse as YAML: %s" % (os.path.relpath(path, root), e))


def flux_paths(root):
    """Paths Flux actually applies, read from every Kustomization CR in the tree.

    A Kustomization file that no parent lists is still counted here, although
    Flux never applies it. ORB-NSO-07 (the unpublished flux-namespace-order check)
    fails on one, so these paths are what the cluster has while CI is green.

    Read rather than hardcoded. A literal list of roots would be an enumeration,
    and the next path somebody adds would simply not be covered.

    REPO-WIDE, NOT clusters/ ONLY, since the per-app split
    (the unpublished gitops-structure.md): the Kustomizations under clusters/ are parents
    that render only their children's ks.yaml files, and the children - one per
    app, controller and config group, each a Flux Kustomization CR in its own
    directory's ks.yaml - are what apply the manifests. A walk limited to
    clusters/ would see five paths that render nothing but Kustomization CRs,
    and every guard built on it would judge an empty estate as clean. Same
    rule as the unpublished kustomize-entrypoints check, which derives CI's render
    list the same way.
    """
    paths = set()
    if not os.path.isdir(os.path.join(root, "clusters")):
        raise Blind("no clusters/ directory - cannot tell what is applied")
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        # clusters/local is the laptop demo: its own Flux, on a cluster that
        # only exists while someone runs `make demo`. Its Kustomizations are not
        # what the cluster has, and counting them would hold the demo's stand-ins
        # (NodePort Traefik, no reloader) to production's rules. test/demo-cluster
        # owns what the demo must satisfy.
        if os.path.normpath(dirpath) == os.path.join(os.path.normpath(root), "clusters"):
            dirnames[:] = [d for d in dirnames if d != "local"]
        for fn in filenames:
            if not fn.endswith((".yaml", ".yml")):
                continue
            for d in read_docs(root, os.path.join(dirpath, fn)):
                # kind alone is not enough: gotk-components.yaml carries many
                # unrelated documents with a path: somewhere inside them.
                if not isinstance(d, dict) or d.get("kind") != "Kustomization":
                    continue
                if not str(d.get("apiVersion", "")).startswith("kustomize.toolkit.fluxcd.io/"):
                    continue
                pth = ((d.get("spec") or {}).get("path") or "").strip()
                if pth:
                    paths.add(os.path.normpath(pth.lstrip("./")) or ".")
    if not paths:
        raise Blind("no Flux Kustomization named a path - cannot tell what is applied")
    return sorted(paths)


def rendered_docs(root, paths):
    """Every document the cluster actually gets, across all Flux paths."""
    docs = []
    for rel in paths:
        full = os.path.join(root, rel)
        if not os.path.isdir(full):
            raise Blind("Flux path %s is not a directory - whatever it applies cannot be read" % rel)
        # A Flux path need not be a kustomize root: Flux applies the YAML in a
        # directory without a kustomization.yaml directly. No path here is one
        # today. Treating it as a build failure would have been this same bug
        # again - refusing to read the thing rather than reading it the way it
        # is actually applied.
        if os.path.exists(os.path.join(full, "kustomization.yaml")) or \
           os.path.exists(os.path.join(full, "kustomization.yml")):
            try:
                out = subprocess.run(["kustomize", "build", full],
                                     capture_output=True, text=True, timeout=300)
            except FileNotFoundError:
                raise Blind("kustomize is not on PATH - the render cannot be read")
            if out.returncode != 0:
                raise Blind("kustomize build %s failed: %s" % (rel, out.stderr.strip()[:300]))
            docs.extend(yaml.safe_load_all(out.stdout))
        else:
            for dirpath, dirnames, filenames in os.walk(full):
                dirnames[:] = [d for d in dirnames if d != ".git"]
                for fn in filenames:
                    if not fn.endswith((".yaml", ".yml")) or ".sops." in fn:
                        continue
                    docs.extend(read_docs(root, os.path.join(dirpath, fn)))
    return docs


def rendered_ids(root, paths, kinds):
    """(kind, namespace, name) of every rendered object of the given kinds.

    Every workload manifest in this repo carries an explicit metadata.namespace
    (measured 2026-08-25: 36 of 36) and no kustomization uses namePrefix or
    nameSuffix, so this identity is exact: a file cannot be mistaken for parked
    because kustomize supplied a namespace it omitted. IF EITHER STOPS BEING
    TRUE THIS MATCH MUST BE REVISITED BEFORE IT IS TRUSTED, because the failure
    mode is calling a LIVE workload parked, which is the silent direction.
    """
    ids = set()
    for d in rendered_docs(root, paths):
        if isinstance(d, dict) and d.get("kind") in kinds:
            m = d.get("metadata") or {}
            ids.add((d["kind"], m.get("namespace"), m.get("name")))
    if not ids:
        raise Blind("the render contains no objects of kinds %s at all - a broken "
                    "read, not an empty cluster" % (sorted(kinds),))
    return ids

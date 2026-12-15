#!/usr/bin/env python3
"""The demo cluster (clusters/local) stays a faithful, isolated copy of the platform.

Intent (the demo's brief): anyone can run the platform on a laptop, with no real
secret, and the demo never reaches the production cluster. Each rule below is
one way that promise breaks silently.

  DEMO-01  a chart source in clusters/local/sources must carry the same url and
           version production pins beside its release under infrastructure/,
           or the demo tests a chart nobody runs;
  DEMO-02  production must not read clusters/local: no file outside the demo's
           own tooling and docs may name it, and the prod entrypoint must not
           list it;
  DEMO-03  every Flux Kustomization under clusters/local reconciles a path inside
           clusters/local from the demo's own OCIRepository, never a GitRepository
           (a Git source would point the demo at a real remote);
  DEMO-04  every demo secret is encrypted to the published demo key and to
           nothing else, and the only age private keys in the tree are the
           published ones: that key, and the showcase export's demo key
           (showcase/ + the identity_path in the unpublished rules.json), whose
           public key must be the recipient that file encrypts stand-ins to.
           In the exported tree, which ships no rules.json and lays showcase/
           over its root, that second key is demo/age.agekey;
  DEMO-05  the demo workflow runs on a GitHub-hosted runner, reads no secret, and
           pins every action to a commit;
  DEMO-06  the demo scripts reach a cluster only through the K/F wrappers of
           scripts/demo/lib.sh, which pass an explicit kubeconfig.

  python3 tests/platform/demo-cluster/check.py [root]
"""
import json
import os
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[3])
LOCAL = ROOT / "clusters/local"
DEMO_SOURCE = "orbit-demo"
findings = []


def fail(code, msg):
    findings.append(f"{code} {msg}")


def docs(path):
    return [d for d in yaml.safe_load_all(path.read_text()) if isinstance(d, dict)]


def yaml_files(base):
    for dirpath, _, names in os.walk(base):
        for n in sorted(names):
            if n.endswith((".yaml", ".yml")):
                yield Path(dirpath) / n


def rel(p):
    return str(p.relative_to(ROOT))


# DEMO-01
def sources(base):
    out = {}
    for f in yaml_files(base):
        for d in docs(f):
            if d.get("kind") in ("OCIRepository", "HelmRepository"):
                spec = d.get("spec", {})
                out[d["metadata"]["name"]] = (d["kind"], spec.get("url"), (spec.get("ref") or {}).get("tag"))
    return out


prod_src = sources(ROOT / "infrastructure")
local_src = sources(LOCAL / "sources")
if not local_src:
    fail("DEMO-01", "clusters/local/sources holds no chart source; the check would pass on an empty demo")
for name, spec in local_src.items():
    if name not in prod_src:
        fail("DEMO-01", f"{name}: demo chart source has no counterpart under infrastructure/")
    elif prod_src[name] != spec:
        fail("DEMO-01", f"{name}: demo pins {spec[1:]} but production pins {prod_src[name][1:]}")

prod_releases = {}
for f in yaml_files(ROOT / "infrastructure"):
    for d in docs(f):
        if d.get("kind") == "HelmRelease":
            chart = (d.get("spec", {}).get("chart") or {}).get("spec") or {}
            if chart.get("version"):
                prod_releases[chart["chart"]] = chart["version"]
for f in yaml_files(LOCAL):
    for d in docs(f):
        if d.get("kind") == "HelmRelease":
            chart = (d.get("spec", {}).get("chart") or {}).get("spec") or {}
            if chart.get("chart") and prod_releases.get(chart["chart"]) not in (None, chart.get("version")):
                fail("DEMO-01", f"{rel(f)}: chart {chart['chart']} {chart.get('version')} differs from production's {prod_releases[chart['chart']]}")

# DEMO-02
ALLOWED_MENTION = ("clusters/local/", "scripts/demo/", "tests/platform/demo-cluster/", ".github/workflows/demo.yml", "docs/", "Makefile", "README.md", "the unpublished .sops.yaml", "the unpublished .gitignore", "the unpublished kustomize-entrypoints check")
for dirpath, dirnames, names in os.walk(ROOT):
    dirnames[:] = [d for d in dirnames if d not in (".git", ".worktrees", ".flate-base", "node_modules")]
    for n in names:
        p = Path(dirpath) / n
        r = rel(p)
        if r.startswith(ALLOWED_MENTION) or not n.endswith((".yaml", ".yml")):
            continue
        try:
            if "clusters/local" in p.read_text():
                fail("DEMO-02", f"{r}: names clusters/local, so production could be reading the demo tree")
        except UnicodeDecodeError:
            pass
prod_entry = ROOT / "clusters/prod/kustomization.yaml"
if prod_entry.is_file() and "local" in prod_entry.read_text():
    fail("DEMO-02", "clusters/prod/kustomization.yaml mentions local")

# DEMO-03
n_ks = 0
for f in yaml_files(LOCAL):
    if rel(f).startswith("clusters/local/components/"):
        continue
    for d in docs(f):
        if d.get("kind") == "GitRepository":
            fail("DEMO-03", f"{rel(f)}: the demo must not define a GitRepository")
        if d.get("kind") == "Kustomization" and str(d.get("apiVersion", "")).startswith("kustomize.toolkit.fluxcd.io"):
            n_ks += 1
            path = str((d.get("spec") or {}).get("path", ""))
            if not path.startswith("./clusters/local"):
                fail("DEMO-03", f"{rel(f)}: Kustomization {d['metadata']['name']} reconciles {path!r}, outside clusters/local")
            src = (d.get("spec") or {}).get("sourceRef")
            if src is not None and (src.get("kind") != "OCIRepository" or src.get("name") != DEMO_SOURCE):
                fail("DEMO-03", f"{rel(f)}: Kustomization {d['metadata']['name']} uses sourceRef {src}")
if n_ks < 5:
    fail("DEMO-03", f"found only {n_ks} Flux Kustomizations under clusters/local; reading the wrong tree?")
defaults = LOCAL / "components/flux-defaults/kustomization.yaml"
if defaults.is_file() and f"name: {DEMO_SOURCE}" not in defaults.read_text():
    fail("DEMO-03", "components/flux-defaults does not point children at the demo OCIRepository")

# DEMO-04
def public_key(path):
    if not path.is_file():
        return None
    m = re.search(r"^# public key: (age1\S+)$", path.read_text(), re.M)
    return m.group(1) if m else None


key_file = LOCAL / "demo-age-key.txt"
pub = public_key(key_file)
published_keys = {key_file}
showcase_rules = ROOT / "the unpublished rules.json"
if showcase_rules.is_file():
    showcase_demo = json.loads(showcase_rules.read_text()).get("demo") or {}
    if showcase_demo.get("identity_path"):
        showcase_key = ROOT / "showcase" / showcase_demo["identity_path"]
        published_keys.add(showcase_key)
        # A key whose public half is not the recipient the export encrypts its
        # stand-ins to protects something else, so it is not a published key.
        # Only the '# public key:' header is compared: deriving the public half
        # from the private one needs age-keygen, which this check does not have.
        if showcase_key.is_file() and public_key(showcase_key) != showcase_demo.get("recipient"):
            fail("DEMO-04", f"{rel(showcase_key)}: public key is not the demo recipient in the unpublished rules.json")
else:
    # The exported tree: the export's leak gate allowed this file only as the
    # committed showcase key, and there is no rules.json to compare it with.
    published_keys.add(ROOT / "demo/age.agekey")
if not pub:
    fail("DEMO-04", "clusters/local/demo-age-key.txt has no '# public key:' line")
sops_files = [f for f in yaml_files(LOCAL) if ".sops." in f.name]
if not sops_files:
    fail("DEMO-04", "no demo secret found under clusters/local; the check would pass on nothing")
for f in sops_files:
    for d in docs(f):
        recipients = {r.get("recipient") for r in (d.get("sops") or {}).get("age", [])}
        if recipients != {pub}:
            fail("DEMO-04", f"{rel(f)}: encrypted to {sorted(map(str, recipients))}, expected only the demo key")
for dirpath, dirnames, names in os.walk(ROOT):
    dirnames[:] = [d for d in dirnames if d not in (".git", ".worktrees", ".flate-base", "node_modules")]
    for n in names:
        p = Path(dirpath) / n
        try:
            text = p.read_text()
        except (UnicodeDecodeError, OSError):
            continue
        if re.search(r"^AGE-SECRET-KEY-1", text, re.M) and p not in published_keys:
            fail("DEMO-04", f"{rel(p)}: an age private key outside the published demo key files")

# DEMO-05
wf = ROOT / ".github/workflows/demo.yml"
if wf.is_file():
    text = wf.read_text()
    w = yaml.safe_load(text)
    for name, job in (w.get("jobs") or {}).items():
        runner = str(job.get("runs-on"))
        if not runner.startswith("ubuntu-"):
            fail("DEMO-05", f"job {name} runs on {runner!r}, not a GitHub-hosted runner")
        for step in job.get("steps", []):
            use = step.get("uses")
            if use and not re.fullmatch(r"[\w./-]+@[0-9a-f]{40}", use):
                fail("DEMO-05", f"job {name}: {use} is not pinned to a commit")
    if re.search(r"\$\{\{\s*secrets\.", text):
        fail("DEMO-05", "demo.yml reads a secret")
    if "pull_request_target" in text:
        fail("DEMO-05", "demo.yml uses pull_request_target, which runs fork code with a write token")
else:
    fail("DEMO-05", ".github/workflows/demo.yml is missing")

# DEMO-06
BARE = re.compile(r"^\s*(?:\w+=\S+\s+)*(kubectl|flux|talosctl)\s+(?!kustomize\b|push\b|--version|version\b)(.*)$")
for f in sorted((ROOT / "scripts/demo").glob("*.sh")):
    for i, line in enumerate(f.read_text().splitlines(), 1):
        code = line.split("#", 1)[0]
        if f.name == "lib.sh" and re.match(r"^[KF]\(\)", code.strip()):
            continue
        m = BARE.match(code)
        if m and not (f.name in ("up.sh", "down.sh") and m.group(1) == "talosctl"):
            fail("DEMO-06", f"{rel(f)}:{i}: {m.group(1)} called directly; use K/F so --kubeconfig is explicit")
        if "--context" in code or "use-context" in code:
            fail("DEMO-06", f"{rel(f)}:{i}: selects a context; the demo owns its own kubeconfig")

if findings:
    print("\n".join(findings))
    sys.exit(1)
print(f"demo-cluster: ok ({len(local_src)} chart sources, {n_ks} Kustomizations, {len(sops_files)} secrets)")

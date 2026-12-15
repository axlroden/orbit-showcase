#!/usr/bin/env python3
"""Every secret in the tree is SOPS-encrypted, checked WITHOUT the age key.

Decrypting every file shows each one still opens, but that needs the age key,
so it runs on a laptop, and schema validation in CI skips `Secret:/sops`.
Nothing on the merge path asked the other question: is this file encrypted at
all? A hand-written `foo.sops.yaml` that never went through `sops -e`, or a
Secret in a file without `.sops.`, has no `sops:` block, so Flux's
kustomize-controller applies it as plain YAML. The value is then live AND in
git history for good.

Rules, per tracked file under apps/, infrastructure/, clusters/, talos/,
secrets/:
  1. a `kind: Secret` document carrying data or stringData lives in a
     `*.sops.yaml` file;
  2. every `*.sops.(yaml|yml|json)` document has a top-level `sops:` block;
  3. the values sops encrypts are `ENC[...]`: in a Kubernetes Secret, every
     data/stringData value (an empty string is allowed - it holds nothing);
     in any other sops file, every scalar outside the `sops:` block.

  python3 tests/security/secrets-encrypted/check.py            # the tree
  python3 tests/security/secrets-encrypted/check.py --selftest # the rules can fail
"""
import subprocess
import sys

import yaml

ROOTS = ("apps/", "infrastructure/", "clusters/", "talos/", "secrets/")
# 124 encrypted files on 2026-12-14, and the public showcase export, which runs
# this check as well, carries 46 stand-ins. A scan that finds far fewer is
# reading the wrong tree, and an empty corpus must not report clean.
FLOOR = 40


def leaves(node, path=""):
    if isinstance(node, dict):
        for k, v in node.items():
            yield from leaves(v, "%s.%s" % (path, k) if path else str(k))
    elif isinstance(node, list):
        for i, v in enumerate(node):
            yield from leaves(v, "%s[%d]" % (path, i))
    else:
        yield path, node


def encrypted(v):
    return isinstance(v, str) and v.startswith("ENC[") and v.endswith("]")


def problems_in(path, text):
    out = []
    is_sops = ".sops." in path.rsplit("/", 1)[-1]
    try:
        docs = [d for d in yaml.safe_load_all(text) if d is not None]
    except yaml.YAMLError as e:
        return ["%s: not parseable YAML (%s)" % (path, str(e).splitlines()[0])]
    for n, doc in enumerate(docs):
        where = "%s (document %d)" % (path, n + 1)
        if not isinstance(doc, dict):
            if is_sops:
                out.append("%s: not a mapping, so not a sops document" % where)
            continue
        k8s_secret = doc.get("kind") == "Secret"
        payload = {k: doc[k] for k in ("data", "stringData") if doc.get(k)}
        if k8s_secret and payload and not is_sops:
            out.append("%s: a Secret with %s in a file that is not *.sops.yaml - it is "
                       "plaintext in git" % (where, "/".join(payload)))
            continue
        if not is_sops:
            continue
        if not isinstance(doc.get("sops"), dict):
            out.append("%s: no top-level `sops:` block - this file was never encrypted, "
                       "and Flux would apply it as plain YAML" % where)
            continue
        body = payload if k8s_secret else {k: v for k, v in doc.items() if k != "sops"}
        for key, v in leaves(body):
            if k8s_secret and v == "":
                continue
            if not encrypted(v):
                out.append("%s: %s is not ENC[...] - a plaintext value in an encrypted file"
                           % (where, key))
    return out


def tracked():
    files = subprocess.run(["git", "ls-files", "-z", "--", *ROOTS],
                           capture_output=True, text=True, check=True).stdout.split("\0")
    return [f for f in files if f.endswith((".yaml", ".yml", ".json"))]


def selftest():
    enc = "ENC[AES256_GCM,data:x,iv:y,tag:z,type:str]"
    sops = "sops:\n  age: []\n  mac: %s\n" % enc
    cases = [
        ("plain Secret outside .sops", "apps/x/secret.yaml",
         "kind: Secret\nstringData:\n  password: hunter2\n", True),
        ("sops file never encrypted", "apps/x/s.sops.yaml",
         "kind: Secret\nstringData:\n  password: hunter2\n", True),
        ("one plaintext value beside sops", "apps/x/s.sops.yaml",
         "kind: Secret\nstringData:\n  a: %s\n  b: hunter2\n%s" % (enc, sops), True),
        ("non-k8s sops file with a plain leaf", "secrets/s.sops.yaml",
         "cloudflare:\n  token: hunter2\n%s" % sops, True),
        ("encrypted Secret", "apps/x/s.sops.yaml",
         "kind: Secret\nmetadata:\n  name: s\nstringData:\n  a: %s\n  b: \"\"\n%s" % (enc, sops), False),
        ("encrypted non-k8s file", "secrets/s.sops.yaml",
         "cloudflare:\n  token: %s\n%s" % (enc, sops), False),
        ("Secret with no payload", "apps/x/sa-token.yaml",
         "kind: Secret\ntype: kubernetes.io/service-account-token\nmetadata:\n  name: t\n", False),
        ("ConfigMap", "apps/x/cm.yaml", "kind: ConfigMap\ndata:\n  a: b\n", False),
    ]
    bad = 0
    for name, path, text, want in cases:
        got = bool(problems_in(path, text))
        if got != want:
            bad += 1
            print("  FAIL - %s: %s" % (name, "missed" if want else "false alarm"))
        else:
            print("  ok   - %s" % name)
    return bad


def main():
    if "--selftest" in sys.argv[1:]:
        return 1 if selftest() else 0
    files = tracked()
    n_sops = sum(1 for f in files if ".sops." in f.rsplit("/", 1)[-1])
    if n_sops < FLOOR:
        print("FAIL: found %d sops files, floor is %d - this is not reading the tree it "
              "thinks it is" % (n_sops, FLOOR))
        return 1
    problems = []
    for f in files:
        with open(f, encoding="utf-8") as fh:
            problems += problems_in(f, fh.read())
    for p in problems:
        print("FAIL: " + p)
    if problems:
        return 1
    print("OK: %d sops files encrypted, no plaintext Secret in %d manifests" % (n_sops, len(files)))
    return 0


if __name__ == "__main__":
    sys.exit(main())

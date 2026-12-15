#!/usr/bin/env bash
# Control for check.py, and the behavioural test of the demo's isolation guard.
# check.py must fail on each way the demo's promises break (mutations of a copy
# of the real tree) and pass on the real one; guard_local must refuse every
# kubeconfig that does not belong to the demo cluster.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

echo "demo-cluster: the demo stays isolated, secret-free and in step with production"

out="$(python3 "$HERE/check.py" "$ROOT" 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "the real tree passes: $out" || bad "the real tree fails" "$out"

# The showcase export's rules and demo key folder: the unpublished demo here, demo/ in
# the exported tree, which lays showcase/ over its root and ships no rules.json.
# The export rewrites a path it does not ship into words ("the unpublished
# demo"), so each such path is named once, quoted, and used through these.
SHOWCASE_RULES="$ROOT/hack/showcase/rules.json"
if [ -f "$SHOWCASE_RULES" ]; then SHOWCASE_DEMO="the unpublished demo"; else SHOWCASE_RULES=""; SHOWCASE_DEMO="demo"; fi

fresh() { # a copy of exactly what check.py reads
  local d="$WORK/$1"; rm -rf "$d"; mkdir -p "$d/.github/workflows" "$d/clusters/prod" "$d/infrastructure" "$d/$(dirname "$SHOWCASE_DEMO")"
  cp -r "$ROOT/clusters/local" "$d/clusters/"
  if [ -n "$SHOWCASE_RULES" ]; then
    mkdir -p "$d/hack/showcase" && cp "$SHOWCASE_RULES" "$d/hack/showcase/"
  fi
  cp -r "$ROOT/$SHOWCASE_DEMO" "$d/$SHOWCASE_DEMO"
  cp -r "$ROOT/infrastructure/controllers" "$d/infrastructure/"
  cp -r "$ROOT/scripts" "$d/scripts"
  cp "$ROOT/.github/workflows/demo.yml" "$d/.github/workflows/"
  cp "$ROOT/clusters/prod/kustomization.yaml" "$d/clusters/prod/"
  printf '%s' "$d"
}
expect() { # name code mutation-command-run-in-fixture [text-the-finding-must-contain]
  local d; d="$(fresh "$1")"
  (cd "$d" && eval "$3")
  out="$(python3 "$HERE/check.py" "$d" 2>&1)"; rc=$?
  [ $rc -eq 1 ] && grep -q "^$2 " <<<"$out" && grep -qF -- "$2 ${4:-}" <<<"$out" && ok "$2 fires: $1" || bad "$2 did not fire: $1 (rc=$rc)" "$out"
}

# Every case below asserts only that its code fires, so the unmutated fixture
# must be clean: a finding already in it would make those cases pass on nothing.
d="$(fresh unmutated)"
out="$(python3 "$HERE/check.py" "$d" 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "the unmutated fixture passes" || bad "the unmutated fixture fails" "$out"

expect "chart version drifts from production" DEMO-01 \
  "sed -i 's/tag: \"42.1.3\"/tag: \"42.0.0\"/' clusters/local/sources/traefik.yaml"
expect "production file names the demo tree" DEMO-02 \
  "printf 'path: ./clusters/local\n' > infrastructure/uses-demo.yaml"
expect "demo adds a GitRepository" DEMO-03 \
  "printf 'apiVersion: source.toolkit.fluxcd.io/v1\nkind: GitRepository\nmetadata: {name: g, namespace: flux-system}\nspec: {url: ssh://git@example.net/x.git}\n' > clusters/local/git.yaml"
expect "demo Kustomization escapes the demo tree" DEMO-03 \
  "sed -i 's#path: ./clusters/local/policies#path: ./apps#' clusters/local/infrastructure.yaml"
expect "demo secret encrypted to another recipient" DEMO-04 \
  "sed -i 's/recipient: age1yxa9j2tqkft0v8a6x3ddykmehwhry66zt539tsqz8maescsm8acsl0reum/recipient: age1other/' clusters/local/s3/s3-root.sops.yaml"
expect "second private key in the tree" DEMO-04 \
  "printf 'AGE-SECRET-KEY-1ABCDEF\n' > clusters/local/other.txt" \
  "clusters/local/other.txt: an age private key outside"
expect "private key beside the showcase demo key" DEMO-04 \
  "printf 'AGE-SECRET-KEY-1ABCDEF\n' > $SHOWCASE_DEMO/second.agekey" \
  "$SHOWCASE_DEMO/second.agekey: an age private key outside"
# The exported tree ships no rules.json, so there is no recipient to compare
# its key with.
if [ -n "$SHOWCASE_RULES" ]; then
  expect "showcase demo key is not the export's recipient" DEMO-04 \
    "sed -i 's/^# public key: age1.*/# public key: age1other/' $SHOWCASE_DEMO/age.agekey" \
    "$SHOWCASE_DEMO/age.agekey: public key is not the demo recipient"
fi
expect "workflow moves to a self-hosted runner" DEMO-05 \
  "sed -i 's/runs-on: ubuntu-24.04/runs-on: orbit-repo-runners/' .github/workflows/demo.yml"
expect "workflow reads a secret" DEMO-05 \
  "printf '      - run: echo \${{ secrets.TOKEN }}\n' >> .github/workflows/demo.yml"
expect "an action loses its pin" DEMO-05 \
  "sed -i 's#actions/checkout@[0-9a-f]*#actions/checkout@v7#' .github/workflows/demo.yml"
expect "script calls kubectl without the wrapper" DEMO-06 \
  "printf 'kubectl get pods -A\n' >> scripts/demo/status.sh"
expect "script selects a context" DEMO-06 \
  "printf 'K --context prod get ns\n' >> scripts/demo/verify.sh"

# guard_local: refuses a kubeconfig that is not the demo's, accepts the demo's.
guard() { # name expected-rc server context
  local st="$WORK/state-$1"; mkdir -p "$st"
  [ "$3" = none ] || printf 'clusters:\n- cluster:\n    server: %s\n  name: c\ncurrent-context: %s\n' "$3" "$4" > "$st/kubeconfig"
  (DEMO_STATE="$st" bash -c ". '$ROOT/scripts/demo/lib.sh'; guard_local" >"$st/out" 2>&1); rc=$?
  if [ "$rc" = "$2" ]; then ok "guard_local $1"; else bad "guard_local $1: rc=$rc, expected $2" "$(cat "$st/out")"; fi
}
guard "refuses a missing kubeconfig"           1 none ""
guard "refuses a public API server"            1 https://203.0.113.10:6443 kind-orbit-demo
guard "refuses a hostname API server"          1 https://prod.example.net:6443 kind-orbit-demo
guard "refuses a context that is not the demo" 1 https://127.0.0.1:40000 admin@prod
guard "accepts the kind demo cluster"          0 https://127.0.0.1:40000 kind-orbit-demo
guard "accepts the Talos demo cluster"         0 https://10.5.0.2:6443 admin@orbit-demo

echo "demo-cluster: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

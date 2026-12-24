#!/usr/bin/env bash
# make demo-verify: prove the running demo does what the README says, using
# only its public behaviour. Exits non-zero on the first failed check.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
need kubectl curl jq
guard_local

pass() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*" >&2; exit 1; }
# --resolve instead of relying on *.localhost resolution, which varies by libc.
web() { curl -ksS --max-time 15 --resolve "$1:8443:127.0.0.1" "https://$1:8443$2"; }

say "reference apps"
health="$(web web.demo.localhost /healthz)"
[ "$health" = ok ] || fail "web app did not answer /healthz through Traefik"
pass "web: Traefik routes https://web.demo.localhost:8443 to the stateless app"
health="$(curl -sS --max-time 15 --resolve web.demo.localhost:8080:127.0.0.1 http://web.demo.localhost:8080/healthz)"
[ "$health" = ok ] \
  || fail "web app did not answer on the plain-HTTP NodePort"
pass "web: plain HTTP NodePort 8080 answers"
issuer="$(K -n demo-web get certificate web-tls -o jsonpath='{.spec.issuerRef.name}')"
[ "$issuer" = demo-selfsigned ] || fail "web-tls was issued by '$issuer', not the self-signed stand-in"
pass "web: certificate issued by demo-selfsigned (cert-manager)"

rows="$(web notes.demo.localhost /notes | jq length)"
[ "$rows" -eq 3 ] || fail "notes API returned $rows rows, expected 3"
pass "notes: API reads 3 rows from CloudNativePG"
code="$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 15 --resolve notes.demo.localhost:8443:127.0.0.1 \
  -X POST -H 'Content-Type: application/json' -d '{"body":"x"}' https://notes.demo.localhost:8443/notes)"
[ "$code" = 401 ] || [ "$code" = 403 ] || fail "anonymous write returned $code, expected 401 or 403"
pass "notes: anonymous writes are refused ($code)"

job="verify-$(date +%s)"
K -n demo-link-check create job "$job" --from=cronjob/link-check >/dev/null
K -n demo-link-check wait --for=condition=complete "job/$job" --timeout=90s >/dev/null \
  || fail "link-check CronJob run did not complete"
pass "link-check: a CronJob run reached the web app and completed"
K -n demo-link-check delete job "$job" >/dev/null

say "database backup"
# The ScheduledBackup's immediate run can race the database's first start, so
# the check takes its own backup and waits for that one.
backup="verify-$(date +%s)"
K -n demo-db apply -f - >/dev/null <<EOT
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $backup
  namespace: demo-db
spec:
  cluster:
    name: demo-pg
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOT
for _ in $(seq 1 60); do
  phase="$(K -n demo-db get backup "$backup" -o jsonpath='{.status.phase}')"
  case "$phase" in completed|failed) break ;; esac
  sleep 5
done
[ "$phase" = completed ] || fail "CloudNativePG backup $backup ended as '${phase:-unknown}': $(K -n demo-db get backup "$backup" -o jsonpath='{.status.error}')"
pass "demo-pg: a base backup completed to the in-cluster S3"
K -n demo-db delete backup "$backup" >/dev/null

say "platform"
cond="$(K get clusterissuer demo-selfsigned -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
[ "$cond" = True ] || fail "ClusterIssuer demo-selfsigned is not Ready"
pass "cert-manager: self-signed ClusterIssuer is Ready"
web grafana.demo.localhost /api/health | jq -e '.database == "ok"' >/dev/null || fail "Grafana health is not ok"
pass "grafana: healthy behind Traefik"
up="$(K get --raw '/api/v1/namespaces/monitoring/services/vm-victoria-metrics-single-server:8428/proxy/api/v1/query?query=count(up==1)' \
  | jq -r '.data.result[0].value[1] // "0"')"
[ "$up" -ge 3 ] || fail "VictoriaMetrics sees only $up healthy scrape targets"
pass "monitoring: VictoriaMetrics scrapes $up healthy targets"

say "admission"
# Every probe passes Pod Security (`restricted`), so a refusal can only come
# from the demo's own policies. Admission stops at the first policy that
# denies, hence one probe per policy, each breaking exactly one, plus a probe
# that breaks none and must be admitted.
probe_err="$(mktemp)"
trap 'rm -f "$probe_err"' EXIT
pinned=docker.io/library/busybox:1.38.0
probe() { # image readOnlyRootFilesystem resources-json
  local overrides
  overrides="{\"spec\":{\"securityContext\":{\"runAsNonRoot\":true,\"runAsUser\":1000,\"seccompProfile\":{\"type\":\"RuntimeDefault\"}},\"containers\":[{\"name\":\"probe\",\"image\":\"$1\",\"securityContext\":{\"allowPrivilegeEscalation\":false,\"readOnlyRootFilesystem\":$2,\"capabilities\":{\"drop\":[\"ALL\"]}},\"resources\":$3}]}}"
  K -n demo-web run policy-probe --image="$1" --overrides="$overrides" --dry-run=server -o name 2>"$probe_err"
}
limits='{"limits":{"memory":"16Mi"}}'
probe "$pinned" true "$limits" >/dev/null || { cat "$probe_err" >&2; fail "a compliant pod was refused"; }
pass "policy: a pod that meets every policy is admitted"
refused() { # policy image readOnlyRootFilesystem resources
  if probe "$2" "$3" "$4" >/dev/null; then fail "a pod breaking $1 was admitted"; fi
  grep -q "ValidatingAdmissionPolicy '$1'" "$probe_err" || { cat "$probe_err" >&2; fail "the pod breaking $1 was refused by something else"; }
  pass "policy: $1 refuses its violation"
}
refused require-memory-limit "$pinned" true '{}'
refused disallow-mutable-image-tags docker.io/library/busybox:latest true "$limits"
refused require-readonly-rootfs "$pinned" false "$limits"

echo; echo "demo verified"

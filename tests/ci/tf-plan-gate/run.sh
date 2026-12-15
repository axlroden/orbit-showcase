#!/usr/bin/env bash
# Control for check.py (ORB-TFG): proves creates, in-place updates and
# state-only operations apply unattended, and that destroys, replaces and any
# LB/pool/monitor change are held for approval. Proves the digest pins exactly
# the change set (order-free,
# blind to no-op refreshes, sensitive to any value), that the event/ref/approve
# decision never applies from a pull request or off master or on a stale
# approval, and that unusable input fails closed rather than reading as "no
# changes".
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/check.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FAILS=0; RAN=0; EXPECTED=16
MASTER=refs/heads/master

rc() { # rc <address> <type> <actions-json> [extra-json-fields] [after-json]
  printf '{"address":"%s","mode":"managed","type":"%s","change":{"actions":%s,"before":null,"after":%s}%s}' \
    "${1//\"/\\\"}" "$2" "$3" "${5:-{\}}" "${4:+,$4}"
}
plan() { local IFS=,; printf '{"resource_changes":[%s]}' "$*"; }
gate() { # gate <plan-json> <event> <ref> [approve] -> key=value lines, rc in $GATE_RC
  printf '%s' "$1" > "$TMP/plan.json"
  GATE_OUT="$(python3 "$CHECK" "$TMP/plan.json" --event "$2" --ref "$3" --approve "${4:-}" 2>&1)"; GATE_RC=$?
}
field() { printf '%s\n' "$GATE_OUT" | sed -n "s/^$1=//p"; }
expect() { # expect <name> <condition-description> <test-expression...>
  local name="$1"; shift; RAN=$((RAN+1))
  if "$@"; then echo "  ok   $name"
  else echo "  FAIL $name"; printf '%s\n' "$GATE_OUT" | sed 's/^/      /'; FAILS=$((FAILS+1)); fi
}
is() { [ "$(field "$1")" = "$2" ]; }
# Here-string, not a pipe: under pipefail an early-exiting grep -q SIGPIPEs the writer.
has() { grep -qF -- "$2" <<<"$(field "$1")"; }

NOOP="$(rc cloudflare_dns_record.mg_spf cloudflare_dns_record '["no-op"]')"
READ="$(rc data.cloudflare_zone.cc cloudflare_zone '["read"]')"
API_CREATE="$(rc 'cloudflare_dns_record.app["api"]' cloudflare_dns_record '["create"]' '' '{"name":"api","type":"CNAME","content":"lb.example.com"}')"
REC_UPDATE="$(rc 'cloudflare_dns_record.app["admin"]' cloudflare_dns_record '["update"]')"
REC_REPLACE="$(rc 'cloudflare_dns_record.app["admin"]' cloudflare_dns_record '["delete","create"]')"
REC_DELETE="$(rc 'cloudflare_dns_record.app["old"]' cloudflare_dns_record '["delete"]')"
LB_CREATE="$(rc cloudflare_load_balancer.http_app cloudflare_load_balancer '["create"]')"
POOL_UPDATE="$(rc cloudflare_load_balancer_pool.controlplane cloudflare_load_balancer_pool '["update"]')"
VULTR_CREATE="$(rc vultr_instance.talos_in vultr_instance '["create"]')"
IMPORT='{"address":"cloudflare_dns_record.mg_dkim","mode":"managed","type":"cloudflare_dns_record","change":{"actions":["no-op"],"before":{},"after":{},"importing":{"id":"abc"}}}'
MOVED="$(rc 'cloudflare_dns_record.app["x"]' cloudflare_dns_record '["no-op"]' '"previous_address":"cloudflare_dns_record.x"')"

# ORB-TFG-01: nothing but no-op refreshes and data reads -> verdict none, nothing applied
gate "$(plan "$NOOP" "$READ")" push "$MASTER"
expect "ORB-TFG-01 no-op/read only plan is 'none' and applies nothing" \
  eval 'is verdict none && is action nothing && is fail false'

# ORB-TFG-02: the ticket shape - one new record (alongside no-ops) -> auto, applied on push to master
gate "$(plan "$NOOP" "$API_CREATE" "$READ")" push "$MASTER"
expect "ORB-TFG-02 a cloudflare_dns_record create applies on push to master" \
  eval 'is verdict auto && is action apply && is fail false'

# ORB-TFG-03: an in-place update and a non-record create apply unattended
gate "$(plan "$API_CREATE" "$REC_UPDATE" "$VULTR_CREATE")" push "$MASTER"
expect "ORB-TFG-03 updates and creates of any non-LB type apply on push to master" \
  eval 'is verdict auto && is action apply && is fail false'

# ORB-TFG-04: replace and plain destroy are held, named
gate "$(plan "$API_CREATE" "$REC_REPLACE")" push "$MASTER"
expect "ORB-TFG-04a a record replace holds the whole plan" \
  eval 'is verdict gated && is action await-approval && is fail true && has reasons "app[\"admin\"]: delete+create"'
gate "$(plan "$REC_DELETE")" push "$MASTER"
expect "ORB-TFG-04b a record destroy is held" eval 'is verdict gated && has reasons ": delete"'

# ORB-TFG-05: any lb.tf change is held, even a pure create and even an update
gate "$(plan "$LB_CREATE")" push "$MASTER"
expect "ORB-TFG-05a an LB create is held" eval 'is verdict gated && has reasons "load balancer create"'
gate "$(plan "$POOL_UPDATE")" push "$MASTER"
expect "ORB-TFG-05b a pool update is held" eval 'is verdict gated'

# ORB-TFG-07: state-only operations apply unattended
gate "$(plan "$IMPORT" "$MOVED")" push "$MASTER"
expect "ORB-TFG-07 import and moved apply unattended" eval 'is verdict auto && is action apply'

# ORB-TFG-08: digest ignores order and no-ops, but moves with any changed value
gate "$(plan "$API_CREATE" "$REC_UPDATE")" push "$MASTER"; D1="$(field digest)"
gate "$(plan "$NOOP" "$REC_UPDATE" "$READ" "$API_CREATE")" push "$MASTER"; D2="$(field digest)"
API_OTHER="$(rc 'cloudflare_dns_record.app["api"]' cloudflare_dns_record '["create"]' '' '{"name":"api","type":"CNAME","content":"evil.example"}')"
gate "$(plan "$API_OTHER" "$REC_UPDATE")" push "$MASTER"; D3="$(field digest)"
expect "ORB-TFG-08 digest is order-free and no-op-blind, yet changes with a value" \
  eval '[ "$D1" = "$D2" ] && [ "$D1" != "$D3" ] && [ ${#D1} -eq 64 ]'

# ORB-TFG-09: a pull request never applies, whatever the verdict
gate "$(plan "$API_CREATE")" pull_request refs/pull/1/merge "$D1"
expect "ORB-TFG-09 pull_request only ever comments" eval 'is action comment && is fail false'

# ORB-TFG-10: a push off master (the trigger is master-only; pinned anyway) never applies, even a routine plan
gate "$(plan "$API_CREATE")" push refs/heads/feature
expect "ORB-TFG-10 nothing applies from a ref other than master" eval 'is action refuse && is fail true'

# ORB-TFG-11: dispatch without approve is a dry run that hands out the digest
gate "$(plan "$REC_DELETE")" workflow_dispatch "$MASTER"
expect "ORB-TFG-11 dispatch with no approve is a green dry run naming the digest" \
  eval 'is action await-approval && is fail false && has message "$(field digest)"'

# ORB-TFG-12: dispatch with the matching digest applies - including a gated plan
gate "$(plan "$REC_DELETE")" workflow_dispatch "$MASTER"; D="$(field digest)"
gate "$(plan "$REC_DELETE")" workflow_dispatch "$MASTER" "$D"
expect "ORB-TFG-12 an approved digest applies a gated plan" eval 'is action apply && is fail false'

# ORB-TFG-13: a stale or malformed approval is refused, and so is approving off master
gate "$(plan "$REC_DELETE" "$API_CREATE")" workflow_dispatch "$MASTER" "$D"
expect "ORB-TFG-13a an approval for a different plan is refused" \
  eval 'is action refuse && is fail true && has message "changed since it was approved"'
gate "$(plan "$REC_DELETE")" workflow_dispatch refs/heads/feature "$D"
expect "ORB-TFG-13b an approval dispatched on a branch is refused" eval 'is action refuse && is fail true'

# ORB-TFG-14: unusable input fails closed (exit 1), never "no changes"
gate 'Plan: 1 to add, 0 to change, 0 to destroy.' push "$MASTER"; R1=$GATE_RC
gate '{"format_version":"1.2"}' push "$MASTER"; R2=$GATE_RC
gate '{"errored":true,"resource_changes":[]}' push "$MASTER"; R3=$GATE_RC
expect "ORB-TFG-14 malformed, change-less or errored plan JSON is refused" \
  eval '[ $R1 -eq 1 ] && [ $R2 -eq 1 ] && [ $R3 -eq 1 ]'

echo
if [ "$RAN" -ne "$EXPECTED" ]; then echo "== INCOMPLETE: $RAN of $EXPECTED control cases ran"; exit 1; fi
if [ "$FAILS" -ne 0 ]; then echo "== $FAILS of $EXPECTED control case(s) FAILED"; exit 1; fi
echo "== COMPLETE: all $EXPECTED control cases behaved as aimed"

#!/usr/bin/env bash
# Control for check.py: proves the guard REFUSES the exact plan shape that
# caused the 2026-09-05 outage - a cloudflare_dns_record destroy sharing
# a plan with a cloudflare_load_balancer/pool create - and PASSES every safe
# shape it must not block: an LB/pool create with no record touched, a record
# replace against an LB that already exists (in-place update or no-op), an
# unrelated plan, and a genuinely empty plan. Also proves it fails closed on
# input that is not `terraform show -json` output at all, rather than passing
# silently over something it could not parse.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/check.py"
FAILS=0; RAN=0; EXPECTED=8

rc_json() { # rc_json <address> <type> <action1> [action2]
  local addr="${1//\"/\\\"}" type="$2"; shift 2
  local actions_json="[$(printf '"%s",' "$@" | sed 's/,$//')]"
  printf '{"address":"%s","type":"%s","change":{"actions":%s}}' "$addr" "$type" "$actions_json"
}

plan() { # plan <rc_json...> -> {"resource_changes":[...]}
  local IFS=,; printf '{"resource_changes":[%s]}' "$*"
}

run_case() { # run_case <name> <pass|fail> <input> [needle-if-fail]
  local name="$1" want="$2" input="$3" needle="${4:-}"; RAN=$((RAN+1))
  local out rc; out="$(printf '%s' "$input" | python3 "$CHECK" 2>&1)"; rc=$?
  if [ "$want" = fail ] && [ "$rc" -ne 0 ] && grep -qF "$needle" <<<"$out"; then echo "  ok   $name"
  elif [ "$want" = pass ] && [ "$rc" -eq 0 ]; then echo "  ok   $name"
  else echo "  FAIL $name (wanted $want, rc=$rc)"; printf '%s\n' "$out" | sed 's/^/      /'; FAILS=$((FAILS+1)); fi
}

# 1. the real 2026-09-05 shape: 24 records replaced (A -> CNAME, delete+create)
#    while http_app is freshly created -> MUST refuse
APP_RECORD="$(rc_json 'cloudflare_dns_record.app["admin"]' cloudflare_dns_record delete create)"
LB_CREATE="$(rc_json cloudflare_load_balancer.http_app cloudflare_load_balancer create)"
run_case "record replace + new LB create is refused" fail \
  "$(plan "$APP_RECORD" "$LB_CREATE")" 'cloudflare_dns_record.app["admin"]'

# 2. the same LB create, but no record is destroyed (LB/pool stood up alone,
#    e.g. via -target, before any record change) -> MUST pass
POOL_CREATE="$(rc_json cloudflare_load_balancer_pool.controlplane cloudflare_load_balancer_pool create)"
run_case "LB/pool create with no record destroyed passes" pass \
  "$(plan "$LB_CREATE" "$POOL_CREATE")"

# 3. a record replaced (canary-style) while the LB it points at is only
#    updated in place (already exists) -> MUST pass, this is the documented
#    safe two-phase second apply
LB_UPDATE="$(rc_json cloudflare_load_balancer.http_app cloudflare_load_balancer update)"
run_case "record replace against an already-existing LB passes" pass \
  "$(plan "$APP_RECORD" "$LB_UPDATE")"

# 4. a plain record delete (no replace) sharing a plan with a pool replace
#    (delete+create) -> MUST refuse, same hazard either action order
POOL_REPLACE="$(rc_json cloudflare_load_balancer_pool.controlplane cloudflare_load_balancer_pool delete create)"
RECORD_DELETE="$(rc_json 'cloudflare_dns_record.portal_app["portal"]' cloudflare_dns_record delete)"
run_case "plain record delete + pool replace is refused" fail \
  "$(plan "$RECORD_DELETE" "$POOL_REPLACE")" "portal_app"

# 4b. the v4 type name still counts (a plan made across the v4 -> v5 move)
V4_DELETE="$(rc_json 'cloudflare_record.app["admin"]' cloudflare_record delete)"
run_case "v4-named record delete + pool replace is refused" fail \
  "$(plan "$V4_DELETE" "$POOL_REPLACE")" 'cloudflare_record.app'

# 5. an unrelated plan (some other resource entirely) -> MUST pass
OTHER="$(rc_json cloudflare_dns_record.mg_spf cloudflare_dns_record update)"
run_case "an unrelated update-only plan passes" pass "$(plan "$OTHER")"

# 6. a genuinely empty plan -> MUST pass (a legitimate no-op is not the empty
#    set this guard needs to fail closed over; see check.py header)
run_case "an empty resource_changes list passes" pass '{"resource_changes":[]}'

# 7. input that is not terraform plan JSON at all -> MUST fail closed
run_case "malformed input is refused, not silently passed" fail \
  'Plan: 3 to add, 0 to change, 0 to destroy.' "not valid JSON"

echo
if [ "$RAN" -ne "$EXPECTED" ]; then echo "== INCOMPLETE: $RAN of $EXPECTED control cases ran"; exit 1; fi
if [ "$FAILS" -ne 0 ]; then echo "== $FAILS of $EXPECTED control case(s) FAILED"; exit 1; fi
echo "== COMPLETE: all $EXPECTED control cases behaved as aimed"

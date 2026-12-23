#!/usr/bin/env bash
# Control for check.py: a guard that has never been seen to refuse is the class
# it exists to remove. Proves the guard FAILS on a new origin-pointing record
# added proxied=false without a reason - directly, one hop through a CNAME to
# one of our own Load Balancers, and fanned out over our own address list with
# `content = each.value` - PASSES when the same record is proxied or
# exempted, does NOT flag an off-origin record (the mg_tracking shape), a CNAME
# to a Load Balancer that is not ours, or a fan-out over a list that is not
# ours, and still fails closed when NO origin-pointing record can be found at
# all or an address comes from an undeclared variable - then runs the real scan
# of terraform/*.tf.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/check.py"
FAILS=0; RAN=0; EXPECTED=10

# One HCL record block, multi-line to match the real dns.tf shape the parser
# targets (a one-line block would not parse - and that is the real file's shape).
rec() { # rec <name> <type> <content> <proxied>
  printf 'resource "cloudflare_dns_record" "%s" {\n  type    = "%s"\n  content = %s\n  proxied = %s\n}\n\n' "$1" "$2" "$3" "$4"
}
# The FANNED-OUT shape (ticket's lb/k8s underlay): one resource that renders
# one record per address in a list, so `content` is `each.value` and the origin
# is named only in the for_each. Written as its own helper because the whole
# point of the arms below is that the guard must decide this shape on the LIST
# it iterates, exactly as it decides the LB shape on the pool's origins.
rec_fanout() { # rec_fanout <name> <type> <for_each> <proxied>
  printf 'resource "cloudflare_dns_record" "%s" {\n  for_each = %s\n\n  type    = "%s"\n  content = each.value\n  proxied = %s\n}\n\n' "$1" "$3" "$2" "$4"
}
# The eight real origin records, in the MIXED shape production actually has
# (the unpublished ha-plan.md item 1): app / hotspot_login / garage_web_wildcard CNAME at
# the health-checked LB, while the captive-portal records stay direct A records
# at var.ingress_ipv4 because a mikrotik walled garden allows the portal by
# address (terraform/dns.tf local.walled_garden_hosts), and the ticket
# lb/k8s underlay fans a plain A out over var.controlplane_ipv4s. All three
# shapes have to be recognised as origin-pointing here, or the "not reading the
# file" and stale-exempt guards would not behave as they do in production.
#
# THIS LIST MUST TRACK EXEMPT, and that coupling is not incidental: check.py
# reads the REAL EXEMPT file in every arm below (there is no override for it),
# and an EXEMPT entry naming a record that is not a candidate in the fixture is
# reported STALE - which reds every `pass` arm at once. So a name added to
# EXEMPT gets added here in the same change. That is what the two underlay
# lines below are.
base_tf() {
  rec app CNAME cloudflare_load_balancer.http_app.name false
  rec hotspot_login CNAME cloudflare_load_balancer.http_app.name false
  rec garage_web_wildcard CNAME cloudflare_load_balancer.http_app.name false
  rec portal_app A var.ingress_ipv4 false
  rec portal_wildcard A var.ingress_ipv4 false
  rec demo_portal_wildcard A var.ingress_ipv4 false
  rec_fanout lb_underlay A 'toset(var.controlplane_ipv4s)' false
  rec_fanout k8s_underlay A 'toset(var.controlplane_ipv4s)' false
  # liftoff's per-session KVM origins (#323) and the WireGuard hub name
  # (ha-plan item 2 step 1): both exempt, so both must be candidates here.
  rec liftoff_wildcard CNAME cloudflare_load_balancer.http_app.name false
  rec hub A var.ingress_ipv4 false
  rec hub2 A var.ingress_ipv4 false
  rec india A var.india_ipv4 false
  rec india_portal_wildcard A var.india_ipv4 false
}

# One HCL load-balancer + pool pair, multi-line to match lb.tf's real shape.
# <origin_var> is what the guard must resolve through to decide "ours".
lb() { # lb <lb_name> <pool_name> <origin_var>
  printf 'resource "cloudflare_load_balancer_pool" "%s" {\n  origins = [\n    for ip in %s : {\n      address = ip\n    }\n  ]\n}\n\n' "$2" "$3"
  printf 'resource "cloudflare_load_balancer" "%s" {\n  default_pools    = [cloudflare_load_balancer_pool.%s.id]\n}\n\n' "$1" "$2"
}
# The real topology: cloudflare_load_balancer.http_app fronts a pool drawn
# from var.controlplane_ipv4s - our own nodes (lb.tf).
base_lb_tf() {
  lb http_app traefik var.controlplane_ipv4s
}

run_case() { # run_case <name> <pass|fail> <needle-if-fail>
  local name="$1" want="$2" needle="${3:-}"; RAN=$((RAN+1))
  local out rc; out="$(TF_DIR="$DIR" python3 "$CHECK" 2>&1)"; rc=$?
  if [ "$want" = fail ] && [ "$rc" -ne 0 ] && grep -q "$needle" <<<"$out"; then echo "  ok   $name"
  elif [ "$want" = pass ] && [ "$rc" -eq 0 ]; then echo "  ok   $name"
  else echo "  FAIL $name (wanted $want, rc=$rc)"; printf '%s\n' "$out" | sed 's/^/      /'; FAILS=$((FAILS+1)); fi
}

DIR="$(mktemp -d)"; TF="$DIR/dns.tf"; LB="$DIR/lb.tf"; trap 'rm -rf "$DIR"' EXIT
base_lb_tf > "$LB"

# 1. ORB-CFP-01: a NEW origin-pointing record (CNAME to our LB), proxied=false, no
#    exemption -> MUST fail
{ base_tf; rec newthing CNAME cloudflare_load_balancer.http_app.name false; } > "$TF"
run_case "a new origin record proxied=false with no reason is refused" fail "newthing"

# 2. ORB-CFP-02: same record proxied=true -> MUST pass (WAF/DDoS, the compliant path)
{ base_tf; rec newthing CNAME cloudflare_load_balancer.http_app.name true; } > "$TF"
run_case "the same record proxied=true passes" pass

# 3. ORB-CFP-03: an OFF-ORIGIN record proxied=false (the mg_tracking shape) -> NOT flagged
{ base_tf; rec mg_tracking CNAME '"eu.mailgun.org"' false; } > "$TF"
run_case "an off-origin CNAME proxied=false is not flagged (exposes nothing of ours)" pass

# 4. ORB-CFP-05: a CNAME to a Load Balancer that is NOT ours (its pool draws from some
#    other var, e.g. a third-party service) -> NOT flagged. This is the case
#    that guards against "fixing" the empty-subject-set failure by widening
#    the match to any cloudflare_load_balancer reference instead of actually
#    resolving what the pool points at.
{ base_tf; rec vendor_thing CNAME cloudflare_load_balancer.vendor.name false; } > "$TF"
lb vendor vendor_pool var.some_vendor_ips >> "$LB"
run_case "a CNAME to a Load Balancer whose pool is not ours is not flagged" pass
base_lb_tf > "$LB"

# 5. ORB-CFP-04: a stale EXEMPT entry (app removed, so its EXEMPT line names a non-candidate) -> fail
{ base_tf | awk 'BEGIN{RS="";ORS="\n\n"} !/"app"/'; } > "$TF"
run_case "a stale exempt entry (app removed) is refused" fail "Stale EXEMPT"

# 6. ORB-CFP-06: NO origin-pointing record at all (only an off-origin one) -> MUST fail
#    closed, not report a pass over an empty set. This is exactly the
#    regression that closed orbit#54: the CNAME-to-LB conversion made the
#    old A/var.ingress_ipv4-only match see zero candidates.
rec mg_tracking CNAME '"eu.mailgun.org"' false > "$TF"
run_case "an empty candidate set fails closed rather than passing" fail "not one origin-pointing record found"

# 7. ORB-CFP-07: the FANNED-OUT origin record (ticket's lb/k8s underlay
#    shape) - `for_each = toset(var.controlplane_ipv4s)`, `content =
#    each.value`, proxied=false, no exemption -> MUST fail. Before ticket
#    this passed SILENTLY: content was neither var.ingress_ipv4 nor an LB
#    reference, so the record was not a candidate at all and the guard printed
#    nothing about it. An origin record that no branch classifies is the one
#    outcome this guard must never have, because it is indistinguishable from
#    a clean estate.
#    (named `newfanout` rather than `underlay` so the needle cannot be
#    satisfied by the lb_underlay/k8s_underlay lines base_tf already carries.)
{ base_tf; rec_fanout newfanout A 'toset(var.controlplane_ipv4s)' false; } > "$TF"
run_case "a fanned-out origin record proxied=false with no reason is refused" fail "newfanout"

# 8. ORB-CFP-08: the same fan-out over a list that is NOT ours -> NOT flagged.
#    This is the negative control for case 07 and the reason 07 is a mechanism
#    test rather than a widening: "has a for_each and content = each.value" is
#    not the property that matters, "iterates OUR addresses" is. Without this
#    arm, matching any fan-out at all would look identically green.
{ base_tf; rec_fanout vendor_fanout A 'toset(var.some_vendor_ips)' false; } > "$TF"
run_case "a fan-out over a list that is not ours is not flagged" pass

# 9. ORB-CFP-09: the record of case 01 in another file of terraform/ -> MUST fail.
base_tf > "$TF"
rec elsewhere A var.ingress_ipv4 false > "$DIR/india.tf"
run_case "an origin record in a file other than dns.tf is refused" fail "elsewhere"
rm "$DIR/india.tf"

# 10. ORB-CFP-10: an address from a variable nobody declared ours or not -> MUST fail.
{ base_tf; rec newregion A var.new_region_ipv4 false; } > "$TF"
run_case "an address from an undeclared variable is refused" fail "newregion"

echo
if [ "$RAN" -ne "$EXPECTED" ]; then echo "== INCOMPLETE: $RAN of $EXPECTED control cases ran"; exit 1; fi
if [ "$FAILS" -ne 0 ]; then echo "== $FAILS of $EXPECTED control case(s) FAILED"; exit 1; fi
echo "== COMPLETE: all $EXPECTED control cases behaved as aimed"
echo
echo "== the real scan of terraform/*.tf =="
python3 "$CHECK"

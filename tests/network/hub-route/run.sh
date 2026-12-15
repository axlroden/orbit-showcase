#!/usr/bin/env bash
# Tests for wg-hub-route: the route loop (route.sh) and the masquerade
# exemption that lets off-hub pollers reach the admin LANs with their own pod IP
# (no-masq.sh). Runnable with no cluster, no ip and no iptables: both scripts
# are EXTRACTED FROM THE SHIPPING ConfigMap and run against stubs on PATH.
#
# `ip` keeps a routing table in a file, `iptables` keeps nat POSTROUTING in a
# file (seeded with flanneld's jump), `curl` serves the API. `sleep` is the
# end-of-pass marker, as in the unpublished hub-admin-guard check.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
MANIFEST="${MANIFEST:-$ROOT/infrastructure/controllers/wg-portal/hub-route.yaml}"
WORK="$(mktemp -d)"
PID=
trap 'kill $PID 2>/dev/null; rm -rf "$WORK"' EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   - %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL - %s\n' "$1"; [ $# -gt 1 ] && printf '         %s\n' "$2"; }

extract() {
python3 - "$MANIFEST" "$1" "$2" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
key = sys.argv[2] + ": |"
start = next((i for i, l in enumerate(lines) if l.strip() == key), None)
if start is None:
    sys.exit("could not find '" + key + "' in " + sys.argv[1])
body, indent = [], None
for line in lines[start + 1:]:
    if line.strip() == "":
        body.append(""); continue
    cur = len(line) - len(line.lstrip())
    if indent is None: indent = cur
    if cur < indent: break
    body.append(line[indent:])
open(sys.argv[3], "w").write("\n".join(body).rstrip() + "\n")
PY
}
extract route.sh "$WORK/route.sh"; extract no-masq.sh "$WORK/no-masq.sh"
[ -s "$WORK/route.sh" ] && [ -s "$WORK/no-masq.sh" ] || { echo "extraction produced nothing"; exit 1; }
# The ConfigMap's own values, so the test cannot drift from what ships.
cm() { python3 - "$MANIFEST" "$1" <<'PY'
import sys, re
for l in open(sys.argv[1]):
    m = re.match(r'\s+' + re.escape(sys.argv[2]) + r':\s+"(.*)"\s*$', l)
    if m: print(m.group(1)); break
PY
}
PREFIXES=$(cm PREFIXES); OWNERS=$(cm OWNERS); POD_NETWORK=$(cm POD_NETWORK); ADMIN_RANGE=$(cm ADMIN_RANGE)
[ "$ADMIN_RANGE" = 10.64.0.0/14 ] && ok "ADMIN_RANGE is the admin pool 10.64.0.0/14" || bad "ADMIN_RANGE" "$ADMIN_RANGE"
[ "$POD_NETWORK" = 10.244.0.0/16 ] && ok "POD_NETWORK is flannel's Network" || bad "POD_NETWORK" "$POD_NETWORK"
case " $PREFIXES " in *" 10.15.0.0/24 "*) ok "PREFIXES routes 10.15.0.0/24" ;; *) bad "PREFIXES routes 10.15.0.0/24" "$PREFIXES" ;; esac
case " $PREFIXES " in *" 10.15.1.0/24 "*) ok "PREFIXES routes 10.15.1.0/24 (hub 2)" ;; *) bad "PREFIXES routes 10.15.1.0/24" "$PREFIXES" ;; esac
# Every prefix has an owner entry, and the owner list covers site 1 for the old prefixes.
for p in $PREFIXES; do case " $OWNERS " in *" $p="*) ok "OWNERS has an entry for $p" ;; *) bad "OWNERS has an entry for $p" "$OWNERS" ;; esac; done
case " $OWNERS " in *" 10.15.0.0/24=1 "*) ok "10.15.0.0/24 is owned by site 1" ;; *) bad "10.15.0.0/24 is owned by site 1" "$OWNERS" ;; esac
case " $OWNERS " in *" 10.15.1.0/24=2 "*) ok "10.15.1.0/24 is owned by site 2" ;; *) bad "10.15.1.0/24 is owned by site 2" "$OWNERS" ;; esac
case " $OWNERS " in *" $ADMIN_RANGE=1 "*|*" $ADMIN_RANGE=1") ok "the admin range is site 1 ONLY (no failover to hub 2 until its admin path is proved)" ;; *) bad "the admin range is site 1 only" "$OWNERS" ;; esac
# The failover MECHANISM stays tested with a list that carries it, so re-enabling it later is a one-word change.
OWNERS_SHIPPED=$OWNERS
OWNERS_FAILOVER=$(printf '%s' "$OWNERS" | sed "s#$ADMIN_RANGE=1#$ADMIN_RANGE=1,2#")
S1PREFIXES=$(for t in $OWNERS; do case "${t#*=}" in 1|1,*) echo "${t%%=*}";; esac; done)
case " $PREFIXES " in *" $ADMIN_RANGE "*) ok "PREFIXES routes the admin range" ;; *) bad "PREFIXES routes the admin range" "$PREFIXES" ;; esac
grep -q '"Network": "10.244.0.0/16"' "$ROOT/infrastructure/controllers/flannel-cfg/configmap.yaml" \
  && ok "flannel's Network matches POD_NETWORK" || bad "flannel's Network matches POD_NETWORK"

mkdir -p "$WORK/bin" "$WORK/sa"
: > "$WORK/sa/ca.crt"; echo tok > "$WORK/sa/token"
cat > "$WORK/bin/curl" <<'STUB'
#!/bin/sh
for a in "$@"; do url=$a; done
[ "$(cat "$FIX/mode")" = down ] && exit 22
case "$url" in
  */namespaces/wg-portal/pods*) cat "$FIX/pods" ;;
  */nodes/*) n=${url##*/}; if [ -s "$FIX/cidr.$n" ]; then c=$(cat "$FIX/cidr.$n"); else c=$(cat "$FIX/cidr"); fi
             printf '{"spec":{"podCIDR":"%s"}}\n' "$c" ;;
  *) exit 22 ;;
esac
STUB
# Table lines are "<prefix>|<proto>|<rest>"; show prints "<prefix> <rest>".
cat > "$WORK/bin/ip" <<'STUB'
#!/bin/sh
echo "ip $*" >> "$FIX/ip.log"
T="$FIX/routes"; touch "$T"
[ "$1" = route ] || exit 1
op=$2; p=$3; shift 3
case "$op" in
  show)
    if [ "${1:-}" = proto ]; then
      awk -F'|' -v p="$p" -v pr="$2" '$1==p && $2==pr { print $1 " " $3 }' "$T"
    else
      awk -F'|' -v p="$p" '$1==p { print $1 " " $3 }' "$T"
    fi ;;
  replace)
    # ip route replace P via GW dev D onlink proto N
    gw=$2; dev=$4; pr=$7
    grep -v "^$p|" "$T" > "$T.new"; mv "$T.new" "$T"
    echo "$p|$pr|via $gw dev $dev proto isis scope link onlink" >> "$T" ;;
  del)
    grep -q "^$p|$2|" "$T" || exit 2
    grep -v "^$p|$2|" "$T" > "$T.new"; mv "$T.new" "$T" ;;
esac
STUB
# nat POSTROUTING as `iptables -S` prints it, one rule per line.
cat > "$WORK/bin/iptables" <<'STUB'
#!/bin/sh
echo "iptables $*" >> "$FIX/ipt.log"
[ "$1" = -t ] && [ "$2" = nat ] || { echo "$*" >> "$FIX/nonnat"; exit 1; }
shift 2
C="$FIX/postrouting"; touch "$C"
op=$1; chain=$2; shift 2
[ "$chain" = POSTROUTING ] || { echo "$op $chain $*" >> "$FIX/nonnat"; exit 1; }
case "$op" in
  -S) echo "-P POSTROUTING ACCEPT"; cat "$C" ;;
  -C) grep -qxF -- "-A POSTROUTING $*" "$C" ;;
  -I) shift; { echo "-A POSTROUTING $*"; cat "$C"; } > "$C.new"; mv "$C.new" "$C" ;;
  -D) awk -v r="-A POSTROUTING $*" '$0==r && !d { d=1; next } { print } END { exit !d }' "$C" > "$C.new"
      rc=$?; mv "$C.new" "$C"; exit $rc ;;
  *) exit 1 ;;
esac
STUB
REAL_SLEEP=$(command -v sleep)
cat > "$WORK/bin/sleep" <<STUB
#!/bin/sh
echo pass >> "\$FIX/passes"
exec $REAL_SLEEP "\$@"
STUB
chmod +x "$WORK/bin/"*

passes() { [ -e "$FIX/passes" ] && wc -l < "$FIX/passes" | tr -d ' ' || echo 0; }
settle() {
  local want=$(( $(passes) + ${1:-2} )) deadline=$((SECONDS + 120))  # a bound for a hang, not a pass budget: host load stretches passes
  while [ "$(passes)" -lt "$want" ]; do
    kill -0 "$PID" 2>/dev/null || { bad "script is still running" "exited at $(passes)/$want: $(tail -3 "$WORK"/out.log)"; return 1; }
    [ "$SECONDS" -ge "$deadline" ] && { bad "script completed a pass within 120s" "stuck at $(passes)/$want: $(tail -3 "$WORK"/out.log)"; return 1; }
    "$REAL_SLEEP" 0.05
  done
}
start() {  # start <script> <node>: fresh FIX, the given node name
  kill $PID 2>/dev/null; wait $PID 2>/dev/null
  export FIX="$WORK/fix.$1.$2"; rm -rf "$FIX"; mkdir -p "$FIX"; echo up > "$FIX/mode"
  : > "$FIX/routes"; : > "$FIX/ip.log"; : > "$FIX/ipt.log"; rm -rf "$SEEN"
}
run() { NODE_NAME=$2 sh "$WORK/$1" > "$WORK/out.log" 2>&1 & PID=$!; }
# wg-portal pods, pretty-printed as the API serves them: run on these nodes.
pods() {
  local items="" n
  for n in "$@"; do
    items="$items${items:+,}{\"metadata\":{\"name\":\"wg-portal-$n\",\"labels\":{\"app.kubernetes.io/name\":\"wg-portal\"}},\"spec\":{\"nodeName\":\"$n\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]}}"
  done
  printf '{"items":[%s]}\n' "$items" | jq . > "$FIX/pods"
}

# hub agent pods: wg-hub-agent-hub-<node> on <node> (label app), plus an unrelated pod that must never count.
agentpods() {
  local items="" n
  for n in "$@"; do
    items="$items${items:+,}{\"metadata\":{\"name\":\"wg-hub-agent-hub-$n\",\"labels\":{\"app\":\"wg-hub-agent-hub\"}},\"spec\":{\"nodeName\":\"$n\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]}}"
  done
  items="$items,{\"metadata\":{\"name\":\"wg-hub-agent-node-zz\",\"labels\":{\"app\":\"wg-hub-agent-node\"}},\"spec\":{\"nodeName\":\"decoy\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]}}"
  printf '{"items":[%s]}\n' "$items" | jq . > "$FIX/pods"
}

export PATH="$WORK/bin:$PATH" SA="$WORK/sa" API=http://stub ALIVE="$WORK/alive"
export INTERVAL=1 CONFIRM=2 PREFIXES OWNERS POD_NETWORK ADMIN_RANGE SEEN="$WORK/seen"

echo "== route.sh on a node that is not the hub"
start route.sh n1; pods hub; echo 10.244.1.0/24 > "$FIX/cidr"
run route.sh n1; settle 1
for p in $S1PREFIXES; do
  grep -qxF "$p|187|via 10.244.1.0 dev flannel.1 proto isis scope link onlink" "$FIX/routes" \
    && ok "$p routed via the hub's flannel gateway, proto 187" || bad "$p routed via the hub" "$(cat "$FIX/routes")"
done
grep -qF "ip route replace $ADMIN_RANGE via 10.244.1.0 dev flannel.1 onlink proto 187" "$FIX/ip.log" \
  && ok "admin range: ip route replace ... dev flannel.1 onlink proto 187" || bad "admin range replace" "$(cat "$FIX/ip.log")"
: > "$FIX/ip.log"; settle
grep -q 'replace\|del' "$FIX/ip.log" && bad "re-run is idempotent (no replace or del)" "$(cat "$FIX/ip.log")" \
  || ok "re-run is idempotent (no replace or del)"

echo "== route.sh: the hub moves, then the API is unreadable"
echo 10.244.2.0/24 > "$FIX/cidr"; pods hub2; settle
grep -qxF "$ADMIN_RANGE|187|via 10.244.2.0 dev flannel.1 proto isis scope link onlink" "$FIX/routes" \
  && ok "admin range follows the hub to its new gateway" || bad "admin range follows the hub" "$(cat "$FIX/routes")"
echo down > "$FIX/mode"; : > "$FIX/ip.log"; settle
grep -q 'replace\|del' "$FIX/ip.log" && bad "unreadable API leaves routes alone" "$(cat "$FIX/ip.log")" || ok "unreadable API leaves routes alone"
echo up > "$FIX/mode"; pods hub hub2; : > "$FIX/ip.log"; settle
grep -q 'replace\|del' "$FIX/ip.log" && bad "two ready wg-portal pods leave routes alone" "$(cat "$FIX/ip.log")" || ok "two ready wg-portal pods leave routes alone"

echo "== route.sh: wg-portal is gone, the hub agent pod is the hub (window 2)"
start route.sh n1; agentpods hub; echo 10.244.1.0/24 > "$FIX/cidr"
run route.sh n1; settle 1
grep -qxF "$ADMIN_RANGE|187|via 10.244.1.0 dev flannel.1 proto isis scope link onlink" "$FIX/routes" \
  && ok "with no wg-portal pod the hub agent's node is the hub, and a node-role pod elsewhere is ignored" || bad "routes follow the hub agent pod" "$(cat "$FIX/routes")"
: > "$FIX/ip.log"; echo 10.244.2.0/24 > "$FIX/cidr"; agentpods hub hub2; settle
grep -q 'replace\|del' "$FIX/ip.log" && bad "two ready hub agent pods leave routes alone" "$(cat "$FIX/ip.log")" || ok "two ready hub agent pods leave routes alone"
: > "$FIX/ip.log"; pods hub; items=$(jq -c '.items[0]' "$FIX/pods"); agentpods hub; jq --argjson w "$items" '.items += [$w]' "$FIX/pods" > "$FIX/pods.2" && mv "$FIX/pods.2" "$FIX/pods"; echo 10.244.3.0/24 > "$FIX/cidr"; settle
# the routes still point at 10.244.1.0 (the case above left them alone); hub's gateway is now 10.244.3.0. With both pods on
# `hub` the loop must move the routes there, which only happens when the one node counts once (counted twice, n=2 leaves them).
grep -qxF "$ADMIN_RANGE|187|via 10.244.3.0 dev flannel.1 proto isis scope link onlink" "$FIX/routes" \
  && ok "wg-portal and the hub agent on one node count once (routes follow it)" || bad "wg-portal and the hub agent on one node count once" "$(cat "$FIX/routes")"

echo "== route.sh: a foreign admin-range route is never replaced"
start route.sh n1; pods hub; echo 10.244.1.0/24 > "$FIX/cidr"
echo "$ADMIN_RANGE|static|via 192.0.2.1 dev eth9" > "$FIX/routes"
run route.sh n1; settle
grep -qxF "$ADMIN_RANGE|static|via 192.0.2.1 dev eth9" "$FIX/routes" && ! grep -q "^$ADMIN_RANGE|187|" "$FIX/routes" \
  && ok "foreign route kept, none of ours added beside it" || bad "foreign route kept" "$(cat "$FIX/routes")"
grep -q "$ADMIN_RANGE has a route not owned by wg-hub-route" "$WORK/out.log" && ok "foreign route is logged" || bad "foreign route is logged"

echo "== route.sh on the hub"
start route.sh hub; pods hub; echo 10.244.1.0/24 > "$FIX/cidr"
run route.sh hub; settle 3
grep -q replace "$FIX/ip.log" && bad "hub adds no route" "$(cat "$FIX/ip.log")" || ok "hub adds no route"
[ ! -s "$FIX/routes" ] && ok "hub routing table untouched" || bad "hub routing table untouched" "$(cat "$FIX/routes")"
# A node that just became the hub: its old routes go after CONFIRM passes, a foreign one stays.
start route.sh hub; pods hub; echo 10.244.1.0/24 > "$FIX/cidr"
{ echo "10.15.0.0/24|187|via 10.244.0.0 dev flannel.1 proto isis scope link onlink"
  echo "$ADMIN_RANGE|187|via 10.244.0.0 dev flannel.1 proto isis scope link onlink"
  echo "10.64.9.0/24|static|dev wg0 scope link"; } > "$FIX/routes"
run route.sh hub; settle 1
grep -q "^$ADMIN_RANGE|187|" "$FIX/routes" && ok "first hub pass keeps routes (CONFIRM)" || bad "first hub pass keeps routes (CONFIRM)"
settle 3
grep -q '|187|' "$FIX/routes" && bad "new hub drops its proto 187 routes" "$(cat "$FIX/routes")" || ok "new hub drops its proto 187 routes, admin range included"
grep -qxF "10.64.9.0/24|static|dev wg0 scope link" "$FIX/routes" && ok "new hub keeps a foreign route" || bad "new hub keeps a foreign route"
grep -q replace "$FIX/ip.log" && bad "new hub adds nothing" "$(cat "$FIX/ip.log")" || ok "new hub adds nothing"

echo "== route.sh: two hubs"
export OWNERS="$OWNERS_FAILOVER"  # the failover mechanism, not the shipped list (that is checked below)
# pods by site: hubpods <site-1 node|-> <site-2 node|-> [<second site-2 node>]
hubpods() {
  local items="" n
  [ "$1" != - ] && items="{\"metadata\":{\"name\":\"wg-hub-agent-hub-$1\",\"labels\":{\"app\":\"wg-hub-agent-hub\"}},\"spec\":{\"nodeName\":\"$1\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]}}"
  shift
  for n in "$@"; do
    [ "$n" = - ] && continue
    items="$items${items:+,}{\"metadata\":{\"name\":\"wg-hub-agent-hub-2-$n\",\"labels\":{\"app\":\"wg-hub-agent-hub-2\"}},\"spec\":{\"nodeName\":\"$n\"},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"True\"}]}}"
  done
  printf '{"items":[%s]}\n' "$items" | jq . > "$FIX/pods"
}
R1="via 10.244.1.0 dev flannel.1 proto isis scope link onlink"
R2="via 10.244.2.0 dev flannel.1 proto isis scope link onlink"
twohubs() { echo 10.244.0.0/24 > "$FIX/cidr"; echo 10.244.1.0/24 > "$FIX/cidr.hub1"; echo 10.244.2.0/24 > "$FIX/cidr.hub2"; }
start route.sh n3; twohubs; hubpods hub1 hub2
run route.sh n3; settle 2
grep -qxF "10.15.0.0/24|187|$R1" "$FIX/routes" && ok "a third node routes 10.15.0.0/24 to the hub 1 node" || bad "10.15.0.0/24 to hub 1" "$(cat "$FIX/routes")"
grep -qxF "10.15.1.0/24|187|$R2" "$FIX/routes" && ok "a third node routes 10.15.1.0/24 to the hub 2 node" || bad "10.15.1.0/24 to hub 2" "$(cat "$FIX/routes")"
grep -qxF "$ADMIN_RANGE|187|$R1" "$FIX/routes" && ok "the admin range goes to hub 1 while hub 1 is Ready" || bad "admin range to hub 1" "$(cat "$FIX/routes")"
: > "$FIX/ip.log"; settle
grep -q 'replace\|del' "$FIX/ip.log" && bad "two Ready hubs: re-run is idempotent" "$(cat "$FIX/ip.log")" || ok "two Ready hubs: re-run is idempotent (the old script froze here)"
hubpods - hub2; settle 2
grep -qxF "$ADMIN_RANGE|187|$R2" "$FIX/routes" && ok "hub 1 gone: the admin range fails over to hub 2" || bad "admin range fails over to hub 2" "$(cat "$FIX/routes")"
grep -qxF "10.15.0.0/24|187|$R1" "$FIX/routes" && ok "hub 1 gone: 10.15.0.0/24 is left as it was" || bad "10.15.0.0/24 left alone" "$(cat "$FIX/routes")"
: > "$FIX/ip.log"; hubpods hub1 hub2 hub2b; settle 2
grep -q "replace 10.15.1.0/24\|del 10.15.1.0/24" "$FIX/ip.log" && bad "two hub 2 nodes leave 10.15.1.0/24 alone" "$(cat "$FIX/ip.log")" || ok "two hub 2 nodes leave 10.15.1.0/24 alone"

echo "== route.sh: two site-1 nodes plus a Ready hub 2 never fail the admin range over (review)"
start route.sh n3; twohubs
pod1() { printf '{"metadata":{"name":"p-%s","labels":{"app":"%s"}},"spec":{"nodeName":"%s"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}' "$2" "$1" "$2"; }
printf '{"items":[%s,%s,%s]}\n' "$(pod1 wg-hub-agent-hub hub1)" "$(pod1 wg-hub-agent-hub hubx)" "$(pod1 wg-hub-agent-hub-2 hub2)" | jq . > "$FIX/pods"
run route.sh n3; settle 3
grep -q "^$ADMIN_RANGE|" "$FIX/routes" && bad "ambiguous site 1 leaves the admin range alone" "$(cat "$FIX/routes")" || ok "ambiguous site 1 (two nodes) leaves the admin range alone, it does not fall through to hub 2"
grep -q "^10.15.0.0/24|" "$FIX/routes" && bad "ambiguous site 1 leaves 10.15.0.0/24 alone" || ok "ambiguous site 1 leaves 10.15.0.0/24 alone"
grep -qxF "10.15.1.0/24|187|$R2" "$FIX/routes" && ok "hub 2's own prefix is still routed" || bad "hub 2's own prefix is still routed" "$(cat "$FIX/routes")"

export OWNERS="$OWNERS_SHIPPED"
echo "== route.sh with the SHIPPED owners: hub 1 not Ready does not move the admin range (review of #705)"
start route.sh n3; twohubs; hubpods hub1 hub2
run route.sh n3; settle 2
grep -qxF "$ADMIN_RANGE|187|$R1" "$FIX/routes" && ok "admin range goes to hub 1" || bad "admin range goes to hub 1" "$(cat "$FIX/routes")"
hubpods - hub2; : > "$FIX/ip.log"; settle 3
grep -qxF "$ADMIN_RANGE|187|$R1" "$FIX/routes" && ok "hub 1 pod gone (a Recreate): the admin range stays on hub 1's node, not umb-39t" || bad "admin range stays on hub 1" "$(cat "$FIX/routes")"
grep -q "replace $ADMIN_RANGE" "$FIX/ip.log" && bad "no replace of the admin range while hub 1 is down" "$(cat "$FIX/ip.log")" || ok "no replace of the admin range while hub 1 is down"

echo "== route.sh on each hub node of a two-hub cluster"
start route.sh hub1; twohubs; hubpods hub1 hub2
{ echo "10.15.0.0/24|187|via 10.244.9.0 dev flannel.1 proto isis scope link onlink"
  echo "10.15.1.0/24|187|$R2"; echo "$ADMIN_RANGE|187|via 10.244.9.0 dev flannel.1 proto isis scope link onlink"; } > "$FIX/routes"
run route.sh hub1; settle 4
grep -q '^10.15.0.0/24|187|' "$FIX/routes" && bad "hub 1 drops its own prefix" "$(cat "$FIX/routes")" || ok "hub 1 drops the route for its own gateway prefix"
grep -q "^$ADMIN_RANGE|187|" "$FIX/routes" && bad "hub 1 drops the admin range" "$(cat "$FIX/routes")" || ok "hub 1 drops the admin range it owns"
grep -qxF "10.15.1.0/24|187|$R2" "$FIX/routes" && ok "hub 1 keeps the route to hub 2's prefix" || bad "hub 1 keeps hub 2's prefix route" "$(cat "$FIX/routes")"
start route.sh hub2; twohubs; hubpods hub1 hub2
{ echo "10.15.0.0/24|187|$R1"; echo "10.15.1.0/24|187|via 10.244.9.0 dev flannel.1 proto isis scope link onlink"; echo "$ADMIN_RANGE|187|$R1"; } > "$FIX/routes"
run route.sh hub2; settle 4
grep -q '^10.15.1.0/24|187|' "$FIX/routes" && bad "hub 2 drops its own prefix" "$(cat "$FIX/routes")" || ok "hub 2 drops the route for its own gateway prefix"
grep -qxF "10.15.0.0/24|187|$R1" "$FIX/routes" && grep -qxF "$ADMIN_RANGE|187|$R1" "$FIX/routes" && ok "hub 2 keeps routes to hub 1's prefix and the admin range" || bad "hub 2 keeps hub 1 routes" "$(cat "$FIX/routes")"

echo "== no-masq.sh"
FLANNEL='-A POSTROUTING -m comment --comment "flanneld masq" -j FLANNEL-POSTRTG'
OURS="-A POSTROUTING -s $POD_NETWORK -d $ADMIN_RANGE -o flannel.1 -m comment --comment wg-hub-route-no-masq -j RETURN"
start no-masq.sh n1; echo "$FLANNEL" > "$FIX/postrouting"
run no-masq.sh n1; settle 1
[ "$(head -1 "$FIX/postrouting")" = "$OURS" ] && ok "exemption is POSTROUTING rule 1, ahead of flanneld's jump" \
  || bad "exemption is rule 1" "$(cat "$FIX/postrouting")"
[ "$(sed -n 2p "$FIX/postrouting")" = "$FLANNEL" ] && ok "flanneld's jump untouched, second" || bad "flanneld's jump untouched" "$(cat "$FIX/postrouting")"
# Exactly what it matches: pod sources, the admin range, out flannel.1, RETURN (no NAT), nothing else.
[ "$(grep -c 'wg-hub-route-no-masq' "$FIX/postrouting")" -eq 1 ] && ok "one copy" || bad "one copy" "$(cat "$FIX/postrouting")"
for w in "-d 10.64.0.0/14" "-o flannel.1" "-s 10.244.0.0/16" "-j RETURN"; do
  grep -qF -- " $w" <<<"$(grep -F -- "wg-hub-route-no-masq" "$FIX/postrouting")" && ok "rule carries $w" || bad "rule carries $w"
done
: > "$FIX/ipt.log"; settle
grep -qE -- ' -(I|D) ' "$FIX/ipt.log" && bad "re-run is idempotent (no -I or -D)" "$(cat "$FIX/ipt.log")" || ok "re-run is idempotent (no -I or -D)"
# Something re-orders the chain: ours lands behind flannel's jump, where it never matches.
{ echo "$FLANNEL"; echo "$OURS"; } > "$FIX/postrouting"; settle
[ "$(cat "$FIX/postrouting")" = "$(printf '%s\n%s' "$OURS" "$FLANNEL")" ] \
  && ok "re-seated ahead of flanneld's jump, one copy" || bad "re-seated ahead of flanneld" "$(cat "$FIX/postrouting")"
# Something flushes it.
echo "$FLANNEL" > "$FIX/postrouting"; settle
[ "$(head -1 "$FIX/postrouting")" = "$OURS" ] && ok "re-inserted after a flush" || bad "re-inserted after a flush" "$(cat "$FIX/postrouting")"
[ ! -e "$FIX/nonnat" ] && ok "only nat POSTROUTING touched" || bad "only nat POSTROUTING touched" "$(cat "$FIX/nonnat")"
kill -TERM $PID; wait $PID 2>/dev/null; PID=
[ "$(cat "$FIX/postrouting")" = "$FLANNEL" ] && ok "TERM removes the exemption and only it (revert leaves nothing)" \
  || bad "TERM removes the exemption" "$(cat "$FIX/postrouting")"

echo
echo "hub-route: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

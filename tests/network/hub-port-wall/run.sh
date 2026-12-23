#!/usr/bin/env bash
# Tests for wg-portal-port-wall (infrastructure/controllers/wg-portal/hub-port-wall.yaml),
# runnable with no cluster and no iptables. The script under test is EXTRACTED
# FROM THE SHIPPING ConfigMap, and the ConfigMap's own values are used, so this
# cannot pass against a wall that is not the one deployed.
#
# The question: do 8888 and 8787 answer only lo, the nodes and the pod network,
# and does the node list match the declared node addresses? A node replaced
# without updating NODE_IPS would leave Traefik on that node unable to reach
# wg-portal on another one.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
MANIFEST="${MANIFEST:-$ROOT/infrastructure/controllers/wg-portal/hub-port-wall.yaml}"
NODE_FILE="$ROOT/infrastructure/configs/checks/networkpolicy-node-ips.txt"
WORK="$(mktemp -d)"
trap 'kill $GPID 2>/dev/null; rm -rf "$WORK"' EXIT
GPID=

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   - %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL - %s\n' "$1"; [ $# -gt 1 ] && printf '         %s\n' "$2"; }

python3 - "$MANIFEST" "$WORK" <<'PY'
import sys, yaml, shlex
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cm = next(d for d in docs if d["kind"] == "ConfigMap")
open(sys.argv[2] + "/wall.sh", "w").write(cm["data"]["wall.sh"])
with open(sys.argv[2] + "/env", "w") as f:
    for k, v in cm["data"].items():
        if k != "wall.sh":
            f.write("export %s=%s\n" % (k, shlex.quote(v)))
PY
[ -s "$WORK/wall.sh" ] || { echo "extraction produced nothing"; exit 1; }
# shellcheck disable=SC1091
. "$WORK/env"

# The declared node addresses and the wall's node list must be the same set.
declared=$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$NODE_FILE" | tr -d ' \t' | sort -u | tr '\n' ' ')
walled=$(printf '%s\n' $NODE_IPS | sort -u | tr '\n' ' ')
[ "$declared" = "$walled" ] && ok "NODE_IPS equals networkpolicy-node-ips.txt" \
  || bad "NODE_IPS equals networkpolicy-node-ips.txt" "declared: $declared walled: $walled"
case ",$PORTS," in *,8888,*) ok "UI port 8888 walled" ;; *) bad "UI port 8888 walled" "PORTS=$PORTS" ;; esac
case ",$PORTS," in *,8787,*) ok "metrics port 8787 walled" ;; *) bad "metrics port 8787 walled" "PORTS=$PORTS" ;; esac

mkdir -p "$WORK/bin" "$WORK/fix"
for t in iptables ip6tables; do
  cat > "$WORK/bin/$t-restore" <<STUB
#!/bin/sh
[ -e "\$FIX/$t.restore-fails" ] && { cat > /dev/null; exit 4; }
cat > "\$FIX/$t.restore.\$(ls "\$FIX"/$t.restore.* 2>/dev/null | wc -l | tr -d ' ')"; : > "\$FIX/$t.chain"
STUB
  cat > "$WORK/bin/$t" <<STUB
#!/bin/sh
echo "\$*" >> "\$FIX/$t.log"
shift 2
case "\$1" in
  -S) [ -e "\$FIX/$t.chain" ]; exit \$? ;;
  -C) [ -e "\$FIX/$t.jump" ]; exit \$? ;;
  -I) : > "\$FIX/$t.jump"; exit 0 ;;
esac
STUB
done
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
    kill -0 "$GPID" 2>/dev/null || { bad "wall is still running" "exited at $(passes)/$want: $(tail -3 "$WORK/out.log")"; return 1; }
    [ "$SECONDS" -ge "$deadline" ] && { bad "wall completed a pass within 120s" "$(tail -3 "$WORK/out.log")"; return 1; }
    "$REAL_SLEEP" 0.05
  done
}

export FIX="$WORK/fix" PATH="$WORK/bin:$PATH" ALIVE="$WORK/alive" INTERVAL=1
sh "$WORK/wall.sh" > "$WORK/out.log" 2>&1 &
GPID=$!
settle 1
R4="$FIX/iptables.restore.0"; R6="$FIX/ip6tables.restore.0"

[ -s "$R4" ] && ok "IPv4 chain loaded" || bad "IPv4 chain loaded"
grep -q '^\*mangle' "$R4" && ok "IPv4 chain is in the mangle table" || bad "IPv4 chain is in the mangle table"
grep -qxF -- "-A WG-PORTAL-PORTS -i lo -j ACCEPT" "$R4" && ok "IPv4 lo accepted" || bad "IPv4 lo accepted"
for s in $NODE_IPS $POD_CIDR; do
  grep -qxF -- "-A WG-PORTAL-PORTS -s $s -j ACCEPT" "$R4" && ok "IPv4 $s accepted" || bad "IPv4 $s accepted"
done
[ "$(grep -- '^-A' "$R4" | tail -1)" = "-A WG-PORTAL-PORTS -j DROP" ] && ok "IPv4 DROP is last" || bad "IPv4 DROP is last" "$(tail -3 "$R4")"
# lo + nodes + pod CIDR + DROP, nothing else: an extra ACCEPT is an opening.
want=$(( $(printf '%s\n' $NODE_IPS | wc -l) + 3 ))
[ "$(grep -c -- '^-A' "$R4")" -eq "$want" ] && ok "IPv4 has exactly $want rules" || bad "IPv4 rule count" "$(grep -c -- '^-A' "$R4") != $want"
[ "$(grep -- '^-A' "$R6")" = "$(printf '%s\n' '-A WG-PORTAL-PORTS -i lo -j ACCEPT' '-A WG-PORTAL-PORTS -j DROP')" ] \
  && ok "IPv6 allows only lo" || bad "IPv6 allows only lo" "$(cat "$R6")"
for t in iptables ip6tables; do
  grep -qxF -- "-t mangle -I INPUT 1 -p tcp -m multiport --dports $PORTS -j WG-PORTAL-PORTS" "$FIX/$t.log" \
    && ok "$t jump inserted first in mangle INPUT" || bad "$t jump inserted first in mangle INPUT" "$(cat "$FIX/$t.log")"
done
grep -v -- '^-t mangle ' "$FIX/iptables.log" "$FIX/ip6tables.log" >/dev/null && bad "only the mangle table is touched" || ok "only the mangle table is touched"

# Steady state: chain present, jump present -> nothing reloaded or re-inserted.
: > "$FIX/iptables.log"; n=$(ls "$FIX"/*.restore.* | wc -l); settle
[ "$(ls "$FIX"/*.restore.* | wc -l)" -eq "$n" ] && ok "steady state does not reload" || bad "steady state does not reload"
grep -q -- ' -I ' "$FIX/iptables.log" && bad "steady state leaves the jump alone" || ok "steady state leaves the jump alone"

# A flushed table (node reboot, someone's -X) is rebuilt on the next pass.
rm -f "$FIX/iptables.chain" "$FIX/iptables.jump"; settle
[ -e "$FIX/iptables.restore.1" ] && ok "missing chain is rebuilt" || bad "missing chain is rebuilt"
[ -e "$FIX/iptables.jump" ] && ok "missing jump is re-inserted" || bad "missing jump is re-inserted"

# The chain outlives the pod, so a pod restarted with a changed allow-list must
# replace the chain it finds, also when the first load fails.
kill $GPID; wait $GPID 2>/dev/null
: > "$FIX/iptables.restore-fails"; rm -f "$FIX"/iptables.restore.*
NODE_IPS="203.0.113.7/32" sh "$WORK/wall.sh" > "$WORK/out.log" 2>&1 &
GPID=$!
settle 1
grep -q 'iptables: restore FAILED' "$WORK/out.log" && ok "failed reload is logged" || bad "failed reload is logged" "$(cat "$WORK/out.log")"
rm -f "$FIX/iptables.restore-fails"; settle
got=$(grep -- ' -s ' "$R4" 2>/dev/null)
[ "$got" = "$(printf -- '-A WG-PORTAL-PORTS -s %s -j ACCEPT\n' 203.0.113.7/32 "$POD_CIDR")" ] \
  && ok "changed NODE_IPS replaces the chain already loaded" || bad "changed NODE_IPS replaces the chain already loaded" "got: $got"
settle
[ -e "$FIX/iptables.restore.1" ] && bad "changed list is loaded once" || ok "changed list is loaded once"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]

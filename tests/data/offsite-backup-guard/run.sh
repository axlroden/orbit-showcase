#!/usr/bin/env bash
# Drives the SHIPPED offsite-backup script (extracted from the CronJob, not a
# retyped copy) against a fake rclone, to prove the shrink guard (ORB-OBS):
# a wiped or shrunken source is never synced over the B2 copy, the job fails
# loudly when it refuses, and a normal night still syncs every bucket.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
MANIFEST="$REPO/infrastructure/configs/backups/offsite-backup.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

python3 - "$MANIFEST" "$WORK/script.sh" <<'PY' || exit 1
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "CronJob" and d["metadata"]["name"] == "offsite-backup":
        c = d["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
        assert c["command"] == ["/bin/sh", "-eu", "-c"], c["command"]
        open(sys.argv[2], "w").write(c["args"][0]); break
else:
    sys.exit("no offsite-backup CronJob in %s" % sys.argv[1])
PY

# Fake rclone: `size` answers from $COUNTS/<remote:path with / and : as _>
# (absent file = exit 3, directory not found; content "ERR" = exit 1), `sync`
# is logged, `obscure` echoes.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/rclone" <<'SH'
#!/bin/sh
case "$1" in
  obscure) echo "obscured"; exit 0 ;;
  size) for a; do t="$a"; done
        f="$COUNTS/$(printf '%s' "$t" | tr '/:' '__')"
        [ -f "$f" ] || exit 3
        [ "$(cat "$f")" = ERR ] && { echo "fake: list failed" >&2; exit 1; }
        printf '{"count":%s,"bytes":1,"sizeless":0}\n' "$(cat "$f")" ;;
  sync) echo "$2 -> $3" >> "$SYNCS"; echo "$*" >> "$SYNCS.args" ;;
  *) echo "fake rclone: unexpected $*" >&2; exit 99 ;;
esac
SH
chmod +x "$WORK/bin/rclone"

# scenario <name> <r2 tf> <dst tf> <outline> <dst outline>
scenario() {
  local d="$WORK/$1"; mkdir -p "$d"; shift
  local names="r2_orbit-terraform-state dst_terraform-state src_outline dst_outline"
  for n in $names; do [ "$1" = "-" ] || printf '%s' "$1" > "$d/$n"; shift; done
  : > "$d/syncs"
  OUT="$(COUNTS="$d" SYNCS="$d/syncs" PATH="$WORK/bin:$PATH" \
    B2_BUCKET=b B2_KEY_ID=k B2_APP_KEY=k B2_ENDPOINT=e B2_CRYPT_PASSPHRASE=p B2_CRYPT_SALT=s \
    R2_KEY_ID=k R2_APP_KEY=k R2_ENDPOINT=e OL_KEY=k OL_SECRET=s \
    sh -eu -c "$(cat "$WORK/script.sh")" 2>&1)"; RC=$?
  SYNCED="$(cat "$d/syncs")"
}
synced() { grep -qx "$1" <<<"$SYNCED"; }

echo "offsite-backup shrink guard"

scenario normal 3 3 120 118
if [ $RC -eq 0 ] && [ "$(wc -l <<<"$SYNCED" | tr -d ' ')" -eq 2 ]; then
  ok "[ORB-OBS-01] a normal night syncs both buckets and succeeds"
else bad "[ORB-OBS-01] normal night did not sync everything (rc=$RC)" "$OUT"; fi

scenario empty 3 3 0 118
if [ $RC -ne 0 ] && ! synced "src:outline -> dst:outline" && grep -q "REFUSED src:outline" <<<"$OUT"; then
  ok "[ORB-OBS-02] an empty source (Garage recreated outline) is refused and the job fails"
else bad "[ORB-OBS-02] empty source was synced or the job passed (rc=$RC)" "$OUT"; fi

scenario shrunk 1 10 120 118
if [ $RC -ne 0 ] && ! synced "r2:orbit-terraform-state -> dst:terraform-state" && grep -q "REFUSED r2:orbit-terraform-state" <<<"$OUT" \
   && synced "src:outline -> dst:outline"; then
  ok "[ORB-OBS-03] a source under half of B2 is refused, the job fails, and later buckets still sync"
else bad "[ORB-OBS-03] shrunken source handling wrong (rc=$RC)" "$OUT"; fi

scenario half 3 3 59 118
[ $RC -eq 0 ] && synced "src:outline -> dst:outline" \
  && ok "[ORB-OBS-04] exactly half of B2 (normal deletion headroom) still syncs" \
  || bad "[ORB-OBS-04] the 50% boundary refused (rc=$RC)" "$OUT"

scenario unreadable 3 3 ERR 118
[ $RC -ne 0 ] && ! synced "src:outline -> dst:outline" && grep -q "could not read object counts" <<<"$OUT" \
  && ok "[ORB-OBS-05] an unreadable source count is refused, not treated as fine" \
  || bad "[ORB-OBS-05] unreadable count was synced (rc=$RC)" "$OUT"

scenario fresh 3 3 120 -
[ $RC -eq 0 ] && synced "src:outline -> dst:outline" \
  && ok "[ORB-OBS-06] a destination never synced before (rclone exit 3) is seeded" \
  || bad "[ORB-OBS-06] a fresh destination was refused (rc=$RC)" "$OUT"

# li-central's ~30k objects cost one Class B HeadObject each per night
# and burned the daily cap. li-central is no longer mirrored (board, ticket).
scenario noli 3 3 120 118
if ! grep -q 'li-central' "$WORK/script.sh" && ! grep -q 'li-central' "$WORK/noli/syncs"; then
  ok "[ORB-OBS-07] li-central is not synced off-site"
else bad "[ORB-OBS-07] li-central is back in the off-site mirror" "$SYNCED"; fi

# The two small buckets are the only ones allowed without --size-only; any other
# sync_bucket call must carry it, so a new bucket cannot bring back per-object
# Class B. BLIND arm: the extractor must see the two known calls, or it is
# matching nothing and the check proves nothing.
calls="$(grep -c -E '^[[:space:]]*sync_bucket [a-z0-9]+ ' "$WORK/script.sh")"
[ "$calls" -ge 2 ] \
  && ok "[ORB-OBS-08a] the call extractor sees the shipped sync_bucket calls ($calls)" \
  || bad "[ORB-OBS-08a] extractor is blind: saw $calls sync_bucket calls"
unflagged="$(grep -E '^[[:space:]]*sync_bucket [a-z0-9]+ ' "$WORK/script.sh" \
  | grep -v -E 'sync_bucket (r2 orbit-terraform-state terraform-state|src outline outline)$' \
  | grep -v -- '--size-only')"
[ -z "$unflagged" ] \
  && ok "[ORB-OBS-08] every other synced bucket carries --size-only" \
  || bad "[ORB-OBS-08] sync_bucket call without --size-only" "$unflagged"

echo "offsite-backup-guard: $pass passed, $fail failed"
[ $fail -eq 0 ] && [ $pass -eq 9 ]

#!/usr/bin/env bash
# Every arm in run.sh must be defeated by breaking the thing it targets.
#
# ORB-PLC is small - two arms - and small is where a mutation check earns most,
# because a two-arm guard looks obviously correct and so nobody checks it. Its
# subject is real: a REPLACE-WITH placeholder in a GitOps repo does not sit
# there looking unfinished, Flux applies it, and a backup silently stops
# happening hours later in a component nobody watches.
#
# The marker is written WITHOUT ITS TRAILING HYPHEN everywhere in this prose,
# because the guard greps for the hyphenated form and this file is not the one
# path it excludes. That is not pedantry: the self-check below caught the first
# draft, which spelled it properly while explaining what it was.
#
# THE MARKER IS ASSEMBLED, NEVER WRITTEN WHOLE. run.sh scans every tracked
# .yaml/.yml/.sh/.py for it and excludes exactly ONE path by name - its own.
# This file is not that path, so spelling the marker here would make the
# placeholder guard fail on the placeholder guard's own mutation check.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
GUARD="$HERE/run.sh"
cd "$REPO"

MARK="REPLACE""-WITH-"      # assembled - see the header
P="zz-plcmut"
Y="test/$P-probe.yaml"      # a scanned extension
S="test/$P-probe.sh"        # another scanned extension
TF="terraform/$P-probe.tf"  # NOT a scanned extension - see B1
NEAR="test/$P-near.yaml"    # a near-miss string that must not fire
GHOST="test/$P-ghost.yaml"  # tracked in the index, absent from the worktree

WORK="$(mktemp -d "${TMPDIR:-/tmp}/plc-mutation.XXXXXX" 2>/dev/null)" || WORK=""
if [ -z "$WORK" ] || [ ! -d "$WORK" ]; then
  echo "FATAL: could not create a scratch directory (TMPDIR=${TMPDIR:-unset})." >&2
  echo "Refusing to run: this harness edits the guard in place." >&2
  exit 3
fi

fails=0
PLANTED="$Y $S $TF $NEAR $GHOST"
cp "$GUARD" "$WORK/guard.orig"
digest() { shasum -a 256 "$1" | awk '{print $1}'; }
GUARD_SHA="$(digest "$GUARD")"

put() { cp -p "$1" "$2.mut-tmp"; mv -f "$2.mut-tmp" "$2"; }
restore() {
  put "$WORK/guard.orig" "$GUARD"
  local p
  for p in $PLANTED; do
    git reset -q -- "$p" 2>/dev/null || true
    rm -f "$REPO/$p"
  done
  rmdir "$REPO/terraform" 2>/dev/null || true
}
trap 'restore; rm -rf "$WORK"' EXIT INT TERM

# --- self-check: this file must not carry the marker it plants --------------
if grep -q -- "$MARK" "$0"; then
  echo "FATAL: this harness spells the placeholder marker out in full. run.sh" >&2
  echo "excludes only its own path, so the literal makes the guard fail on this" >&2
  echo "file. Assemble it from \$MARK instead." >&2
  exit 3
fi

# run.sh reads the INDEX (git ls-files), so planting means adding. Unlike
# shared-path-guard, where the same construct is a defect, that is CORRECT here
# and C4 below is the row that says so.
plant() {   # plant <repo-relative-path> ; content on stdin
  mkdir -p "$(dirname "$REPO/$1")"
  cat > "$REPO/$1"
  git add -N "$1" 2>/dev/null || true
}

run_guard() { bash "$GUARD" > "$WORK/$1.out" 2>&1; echo $?; }
flagged() { grep -q "ORB-PLC-01 $2" "$1"; }

mutate() {
  python3 - "$GUARD" "$1" <<'PY'
import os, sys, tempfile
target, progfile = sys.argv[1], sys.argv[2]
text = open(target).read()
old, new = open(progfile).read().split("\n===\n")
old, new = old.rstrip("\n"), new.rstrip("\n")
if old not in text:
    sys.exit("MUTATION ANCHOR NOT FOUND in %s - it changed shape. Anchor was:\n%s" % (target, old))
d = os.path.dirname(os.path.abspath(target)) or "."
fd, tmp = tempfile.mkstemp(dir=d)
with os.fdopen(fd, "w") as fh:
    fh.write(text.replace(old, new, 1))
os.chmod(tmp, os.stat(target).st_mode & 0o7777)
os.replace(tmp, target)
PY
}

must_flag() {
  if flagged "$2" "$3"; then printf '  ok   - FIRE  %-30s names %s\n' "$1" "$3"
  else printf '  MISS - FIRE  %-30s did NOT name %s\n' "$1" "$3"; fails=$((fails+1)); fi
}
must_say() {
  if grep -q "$3" "$2"; then printf '  ok   - FIRE  %-30s says "%s"\n' "$1" "$3"
  else printf '  MISS - FIRE  %-30s did NOT say "%s"\n' "$1" "$3"; fails=$((fails+1)); fi
}
must_be_green() {
  local name="$1" rc="$2" out="$3"
  if [ "$rc" -eq 0 ]; then printf '  ok   - CTRL  %-30s stays green, as it must\n' "$name"
  else printf '  MISS - CTRL  %-30s went RED on a legitimate tree (rc=%s)\n' "$name" "$rc"
       grep "FAIL" "$out" | head -3 | sed 's/^/           /'; fails=$((fails+1)); fi
}

echo "no-placeholders: mutation coverage"
echo "each mutant must fire the arm it is aimed at - not merely go red"
echo

base_rc="$(run_guard baseline)"
if [ "$base_rc" -ne 0 ]; then
  echo "FATAL: the guard does not pass on an unmutated tree (rc=$base_rc)."
  echo "Every row below would be meaningless, so none was run. Output:"
  sed 's/^/    /' "$WORK/baseline.out"; exit 2
fi
echo "  baseline: clean tree is green"
echo

# ============================================================================
# MUST-FIRE
# ============================================================================

# F1: the subject. A placeholder in a manifest Flux will apply.
plant "$Y" <<EOF
destinationPath: "s3://${MARK}BUCKET/nova"
EOF
rc="$(run_guard f1)"; must_flag placeholder-in-a-manifest "$WORK/f1.out" "$Y"
restore

# F2: the same in a script. The corpus is four extensions and a row that only
# ever plants one of them says nothing about the other three.
plant "$S" <<EOF
#!/usr/bin/env bash
bucket="${MARK}BUCKET"
EOF
rc="$(run_guard f2)"; must_flag placeholder-in-a-script "$WORK/f2.out" "$S"
restore

# F3: ORB-PLC-00. The corpus matches nothing and the guard says so instead of
# reporting a clean tree - "the reader is broken, not the tree". The single most
# important arm in any scanner, and the one a passing run cannot be told from a
# clean tree without.
cat > "$WORK/f3" <<'MUT'
mapfile -d '' -t files < <(git ls-files -z -- '*.yaml' '*.yml' '*.sh' '*.py' 2>/dev/null)
===
mapfile -d '' -t files < <(git ls-files -z -- '*.nothing-matches-this' 2>/dev/null)
MUT
mutate "$WORK/f3" || { echo "  MISS - f3 anchor gone"; fails=$((fails+1)); }
rc="$(run_guard f3)"; must_say corpus-matches-nothing "$WORK/f3.out" "scanned 0 tracked files"
restore

# ============================================================================
# MUST-NOT-FIRE
# ============================================================================

# C1: a near miss. The marker is a fixed string; a file mentioning something
# merely similar must not be flagged, or the guard becomes noise and gets
# switched off - which is indistinguishable from never having written it.
plant "$NEAR" <<EOF
note: "REPLACE WITH the real bucket once the name is decided (REPLACEWITH-X)"
EOF
rc="$(run_guard c1)"; must_be_green near-miss-string "$rc" "$WORK/c1.out"
restore

# C2: AN UNTRACKED FILE CARRYING THE MARKER MUST NOT BE FLAGGED, AND THAT IS
# CORRECT HERE - the opposite of the same construct in shared-path-guard, where
# scanning only the index is a defect I filed.
#
# The difference is the subject, not the code. ORB-PLC asks what can reach
# master, and an untracked file cannot; shared-path-guard asks whether a harness
# can be run twice at once right now, and an untracked one certainly can.
# This row exists so that nobody "fixes" this guard to -c -o by pattern-matching
# that finding onto this file.
mkdir -p "$(dirname "$REPO/$Y")"
cat > "$REPO/$Y" <<EOF
destinationPath: "s3://${MARK}BUCKET/nova"
EOF
rc="$(run_guard c2)"; must_be_green untracked-file-not-scanned "$rc" "$WORK/c2.out"
rm -f "$REPO/$Y"
restore

# ============================================================================
# SOURCE - the narrowing is load-bearing
# ============================================================================

# S1: the self-exclusion goes, so the guard flags its own file. It necessarily
# contains the marker it hunts, and the exclusion is by exact path rather than a
# pattern - which is right, but only while something proves it is still doing
# work.
cat > "$WORK/s1" <<'MUT'
  case "$f" in tests/security/no-placeholders/run.sh) continue ;; esac
===
  case "$f" in zz-nothing-is-excluded) continue ;; esac
MUT
mutate "$WORK/s1" || { echo "  MISS - s1 anchor gone"; fails=$((fails+1)); }
rc="$(run_guard s1)"; must_flag self-exclusion-removed "$WORK/s1.out" "tests/security/no-placeholders/run.sh"
restore

# S2: the empty-corpus floor goes. Paired with F3's empty corpus: with the floor
# removed a scan of NOTHING reports a clean tree, which is the vacuous pass the
# arm exists to refuse.
mutate "$WORK/f3" || { echo "  MISS - s2 corpus anchor gone"; fails=$((fails+1)); }
cat > "$WORK/s2" <<'MUT'
if [ "$scanned" -eq 0 ]; then
===
if false; then
MUT
mutate "$WORK/s2" || { echo "  MISS - s2 floor anchor gone"; fails=$((fails+1)); }
rc="$(run_guard s2)"
if [ "$rc" -eq 0 ]; then
  printf '  ok   - SRC   %-30s a scan of NOTHING reports 0 problems, so the floor is load-bearing\n' "empty-corpus-floor"
else
  printf '  MISS - SRC   %-30s still red with the floor removed (rc=%s)\n' "empty-corpus-floor" "$rc"
  fails=$((fails+1))
fi
restore

# ============================================================================
# BUG ROWS - inverted direction. Read the comment before flipping.
# ============================================================================

# B1: the corpus is four extensions, so a placeholder in terraform reaches master
# unnoticed. 110 tracked files are outside it, including 6 .tf, 1 .hcl, 9 .json,
# 2 Dockerfiles and the Makefile.
#
# This is not a hypothetical shape. The guard exists because a CNPG
# destinationPath cannot be templated from a secret and needs a bucket name
# inline - and bucket names are declared in terraform in this repo too.
#
# PINNED WITH ITS CONTROL: the same marker in a .yaml must still be caught in
# the same run, so the row cannot pass by the guard having stopped working.
# CURRENT: .tf MISSED, .yaml CAUGHT.
plant "$TF" <<EOF
resource "b2_bucket" "nova" {
  bucket_name = "${MARK}BUCKET"
}
EOF
rc="$(run_guard b1tf)"; tf_caught=1; flagged "$WORK/b1tf.out" "$TF" || tf_caught=0
restore
plant "$Y" <<EOF
destinationPath: "s3://${MARK}BUCKET/nova"
EOF
rc="$(run_guard b1yml)"; yml_caught=1; flagged "$WORK/b1yml.out" "$Y" || yml_caught=0
restore
if [ "$yml_caught" -eq 0 ]; then
  printf '  MISS - BUG   %-30s the .yaml control was missed too - the guard is not working at all\n' "unscanned-extensions"
  fails=$((fails+1))
elif [ "$tf_caught" -eq 1 ]; then
  printf '  FLIP - BUG   %-30s now CAUGHT - the corpus was widened; make this an ordinary row\n' "unscanned-extensions"
  fails=$((fails+1))
else
  printf '  ok   - BUG   %-30s .tf MISSED, .yaml CAUGHT (known gap, pinned)\n' "unscanned-extensions"
fi

# B2: "scanned N tracked files" is the number LISTED, not the number READ. The
# count comes from git ls-files; the loop then skips anything absent from the
# worktree with [ -f ]. A file tracked but not present is counted as scanned and
# never opened.
#
# It matters because that line is this guard's entire coverage claim, and a
# guard that overstates its coverage is the shape the whole floor is about, one
# notch down. Reproduced without touching any real file: plant, add to the
# index, then remove from the worktree.
#
# CURRENT: the count does not change. When it does, flip this row.
before="$(run_guard b2a >/dev/null; grep -o 'scanned [0-9]* tracked' "$WORK/b2a.out")"
plant "$GHOST" <<EOF
placeholder-free content
EOF
rm -f "$REPO/$GHOST"
after="$(run_guard b2b >/dev/null; grep -o 'scanned [0-9]* tracked' "$WORK/b2b.out")"
b_n="${before#scanned }"; b_n="${b_n% tracked}"
a_n="${after#scanned }";  a_n="${a_n% tracked}"
restore
if [ "$a_n" -eq "$((b_n + 1))" ]; then
  printf '  ok   - BUG   %-30s counts an absent tracked file as scanned (%s -> %s, known, pinned)\n' \
    "coverage-count-is-listed" "$b_n" "$a_n"
elif [ "$a_n" -eq "$b_n" ]; then
  printf '  FLIP - BUG   %-30s the count now excludes an unreadable file (%s -> %s) - flip this row\n' \
    "coverage-count-is-listed" "$b_n" "$a_n"
  fails=$((fails+1))
else
  printf '  MISS - BUG   %-30s unexpected counts %s -> %s\n' "coverage-count-is-listed" "$b_n" "$a_n"
  fails=$((fails+1))
fi

# ============================================================================
echo
if [ "$(digest "$GUARD")" != "$GUARD_SHA" ]; then
  echo "FATAL: the guard was not restored to its original content."; fails=$((fails+1))
fi
leftover="$(cd "$REPO" && git status --porcelain | grep -F -- "$P" || true)"
if [ -n "$leftover" ]; then
  echo "FATAL: planted files left in the tree or index:"; echo "$leftover" | sed 's/^/    /'
  fails=$((fails+1))
fi
echo "  restored: the guard matches its pre-run digest; no planted files remain"
echo "            in the tree or the index"

echo
if [ "$fails" -ne 0 ]; then
  echo "MUTATION CHECK FAILED: $fails row(s) did not behave as recorded."
  exit 1
fi
echo "mutation check OK: both arms fire for their own defect, the exclusion and"
echo "the floor are load-bearing, and a legitimate tree stays green."

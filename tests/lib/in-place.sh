# For a mutation check that edits tracked files in place: however the run ends,
# the files go back. Sourced, not executed.
#
#   WORK="$(mktemp -d)"
#   . "$ROOT/tests/lib/in-place.sh"
#   protect <file>...     # before the first edit; needs $WORK, and removes it at exit
#   ...edit a file, run the suite, then `restore`...
#   check_restored || fails=$((fails+1))
#
# INT and TERM must EXIT: after a handler that only cleans up, bash carries on
# with the next row and edits the files again with the originals already gone.
# A SIGKILL skips all of this; `git checkout -- <file>` is then the repair.

protect() {
  local i
  PROTECTED=("$@"); FINGERPRINTS=()
  for i in "${!PROTECTED[@]}"; do
    cp -p "${PROTECTED[$i]}" "$WORK/protected.$i" || { echo "FATAL: cannot back up ${PROTECTED[$i]}, refusing to edit it." >&2; exit 3; }
    FINGERPRINTS+=("$(fingerprint "${PROTECTED[$i]}")")
  done
  trap 'trap "" INT TERM HUP; restore && rm -rf "$WORK" || echo "FATAL: not everything was restored; the originals are in $WORK" >&2' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# By rename: a shell reads its script as it runs, so a file must never be half written.
restore_protected() {
  local i rc=0
  for i in "${!PROTECTED[@]}"; do
    cp -p "$WORK/protected.$i" "${PROTECTED[$i]}.mut-tmp" && mv -f "${PROTECTED[$i]}.mut-tmp" "${PROTECTED[$i]}" || rc=1
  done
  return "$rc"
}

# A harness that also plants files redefines this, ending on restore_protected.
restore() { restore_protected; }

# Content and mode. Compared with the file as this run found it, not with git:
# the file may hold somebody's uncommitted edit.
fingerprint() { shasum -a 256 < "$1"; ls -l "$1" | cut -c1-10; }

check_restored() {
  local i rc=0
  for i in "${!PROTECTED[@]}"; do
    [ "$(fingerprint "${PROTECTED[$i]}")" = "${FINGERPRINTS[$i]}" ] && continue
    echo "FATAL: ${PROTECTED[$i]} was not restored to its original content and mode."
    rc=1
  done
  return "$rc"
}

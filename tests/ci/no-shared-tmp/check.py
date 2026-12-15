#!/usr/bin/env python3
# Repo-level guard: no tests/ script may WRITE to a shared literal /tmp path.
#
# The gateway-contact and meridian-fleet-stuck suites raced on a shared literal
# /tmp: on a machine with many worktrees, two concurrent runs read each other's
# fixtures, and it needs only one person because a mutation check re-invokes the
# runner many times. Ryan fixed both; four suites now carry a per-suite guard.
# This is the class guard - it exists so a FIFTH suite cannot acquire the
# antipattern quietly, the way the four that had it did.
#
# WHY THIS IS NOT A BLANKET BAN. Naming /tmp is fine and common here: a comment,
# a suite whose SUBJECT is the container's writable /tmp, the container-local
# /tmp of a suite that runs inside `docker run --rm`, the shipped script's own
# container path quoted inside a mutant heredoc, or a deliberate rewrite of
# /tmp into an isolated dir. What is NOT fine is a live top-level line that
# WRITES to a bare /tmp path this process shares with every other checkout.
#
# So this flags only WRITE constructs on LIVE lines: it skips comment lines and
# it skips heredoc bodies (where extracted container paths legitimately live).
# A genuinely intended live /tmp write - vmalert-isolation manipulates the real
# shared path on purpose, because testing whether other suites touch it is its
# whole subject - carries an inline `# tmp-ok: <reason still true in six
# months>` marker, the same standard as an EXEMPT line.
#
# HOW IT ALERTS: by exit 1 listing every unexempted write. Its own control is
# tests/ci/no-shared-tmp/run.sh, which feeds it a file that writes to /tmp and
# confirms it FATALs, then the isolated form and confirms it passes - because a
# guard that has never been seen to fire is exactly the class being removed.
import os, re, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
# Default target is the repo's tests/ tree. A directory argument overrides it,
# which is how run.sh points the check at an isolated fixture dir so the control
# never scans the repo (or its own fixture-writing source) by accident.
TESTDIR = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "tests")

# WRITE-shaped uses of a literal /tmp path. Reads (cat, grep, source) do not
# create the collision; writes do. `mktemp` answers a private dir and is never a
# literal /tmp path, so it is not matched here.
# A path may be quoted - `> "/tmp/x"` is the same write as `> /tmp/x`, and
# missing the quoted form was a real blind spot (vmalert-isolation:112 wrote
# `cat > "/tmp/..."` and went unseen). Q is an optional single or double quote
# allowed between the operator and the path in every pattern below.
Q = r'["\x27]?'
WRITE_PATTERNS = [
    re.compile(r'>>?\s*' + Q + r'/tmp/'),           # > /tmp/x   >> "/tmp/x"
    re.compile(r'-o\s*' + Q + r'/tmp/'),            # curl -o /tmp/x  |  -o "/tmp/x"
    re.compile(r'--output[= ]' + Q + r'/tmp/'),
    re.compile(r'\btee\s+(-a\s+)?' + Q + r'/tmp/'),
    re.compile(r'\bmkdir\b[^\n]*\s' + Q + r'/tmp/'),
    re.compile(r'\b(cp|mv|install)\b[^\n]*\s' + Q + r'/tmp/\S*' + Q + r'\s*$'),  # /tmp as destination
    re.compile(r'(^|[^A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*=' + Q + r'/tmp/'),  # VAR=/tmp/x  VAR="/tmp/x"
    re.compile(r':\s*>\s*' + Q + r'/tmp/'),         # : > /tmp/x  (truncate)
]

def is_quoted(line, position):
    """Return whether position is inside a single- or double-quoted word.

    The guard examines shell source rather than executing it.  A write-shaped
    string in a quoted grep pattern is data for grep, not shell syntax, so it
    must not be treated as a redirect by this lexical check.
    """
    quote = None
    escaped = False
    for char in line[:position]:
        if quote == "'":
            if char == "'":
                quote = None
            continue
        if escaped:
            escaped = False
            continue
        if char == "\\":
            escaped = True
        elif quote is None and char in "'\"":
            quote = char
        elif char == quote:
            quote = None
    return quote is not None

def live_lines(text):
    """Yield (lineno, line) for lines that are neither comments nor heredoc
    bodies. Heredoc bodies are where extracted container scripts legitimately
    name /tmp, so they must not be scanned."""
    heredoc_delim = None
    for n, line in enumerate(text.splitlines(), 1):
        if heredoc_delim is not None:
            if line.strip() == heredoc_delim:
                heredoc_delim = None
            continue
        # open a heredoc? match <<'DELIM' / <<"DELIM" / <<DELIM / <<-DELIM
        m = re.search(r'<<-?\s*([\'"]?)([A-Za-z_][A-Za-z0-9_]*)\1', line)
        if m:
            heredoc_delim = m.group(2)
            # the line itself may still carry a write before the <<; scan it
        stripped = line.lstrip()
        if stripped.startswith("#"):
            continue
        yield n, line

def main():
    offenders = []
    for dirpath, _, files in os.walk(TESTDIR):
        for f in files:
            if not f.endswith(".sh"):
                continue
            p = os.path.join(dirpath, f)
            text = open(p, encoding="utf-8", errors="replace").read()
            # A whole file may be exempt when its /tmp is not shared at all -
            # e.g. it executes entirely inside `docker run --rm`, where /tmp is
            # the container's own and dies with it. The reason must be on the
            # marker line and must still be true in six months.
            if "tmp-ok-file:" in text:
                continue
            for n, line in live_lines(text):
                if "tmp-ok" in line:
                    continue
                if any(match and not is_quoted(line, match.start())
                       for pat in WRITE_PATTERNS
                       for match in [pat.search(line)]):
                    offenders.append((os.path.relpath(p, ROOT), n, line.strip()))
    if offenders:
        print("FAIL: test scripts write to a shared literal /tmp path.")
        print("A path under /tmp is shared across every checkout on the host, so")
        print("two concurrent runs collide. Write under a `mktemp -d` instead, or")
        print("if the write is genuinely intended add `# tmp-ok: <reason>`.")
        print()
        for path, n, line in offenders:
            print(f"  {path}:{n}: {line}")
        return 1
    print(f"OK: no test script writes to a shared literal /tmp path "
          f"({_count_sh()} .sh files scanned)")
    return 0

def _count_sh():
    c = 0
    for dp, _, fs in os.walk(TESTDIR):
        c += sum(1 for f in fs if f.endswith(".sh"))
    return c

if __name__ == "__main__":
    sys.exit(main())

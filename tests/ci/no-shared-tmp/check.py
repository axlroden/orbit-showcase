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
# whole subject - carries a `# tmp-ok: <reason still true in six months>`
# marker, on the line or as a comment right above it, the same standard as an
# EXEMPT line. Python suites are read by their syntax tree (python_writes).
#
# HOW IT ALERTS: by exit 1 listing every unexempted write. Its own control is
# tests/ci/no-shared-tmp/run.sh, which feeds it a file that writes to /tmp and
# confirms it FATALs, then the isolated form and confirms it passes - because a
# guard that has never been seen to fire is exactly the class being removed.
import ast, os, re, sys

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
    must not be treated as a redirect by this lexical check.  A command
    substitution inside double quotes is shell syntax again.
    """
    opened = [""]
    i = 0
    while i < position:
        char, inside = line[i], opened[-1]
        if inside == "'":
            if char == "'":
                opened.pop()
        elif char == "\\":
            i += 1
        elif char == '"' and inside == '"' or char == ")" and inside == "(":
            opened.pop()
        elif char == '"' or char == "'" and inside != '"':
            opened.append(char)
        elif char == "(" and (inside == "(" or line[i - 1:i] == "$"):
            opened.append(char)
        i += 1
    return opened[-1] in ("'", '"')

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
        if line.lstrip().startswith("#"):
            continue
        # open a heredoc? match <<'DELIM' / <<"DELIM" / <<DELIM / <<-DELIM, not <<<word
        for m in re.finditer(r'(?<!<)<<-?\s*([\'"]?)([A-Za-z_][A-Za-z0-9_]*)\1', line):
            if not is_quoted(line, m.start()):
                heredoc_delim = m.group(2)
                # the line itself may still carry a write before the <<; scan it
        yield n, line

def shell_writes(text):
    """Line numbers of the live writes to a literal /tmp path in a shell script."""
    return [n for n, line in live_lines(text)
            if any(not is_quoted(line, m.start()) for pat in WRITE_PATTERNS for m in pat.finditer(line))]

def is_tmp_literal(node):
    if isinstance(node, ast.JoinedStr) and node.values:
        node = node.values[0]
    return isinstance(node, ast.Constant) and str(node.value).startswith("/tmp/")

def python_writes(text):
    """The same for a Python script: a literal /tmp path that is opened for
    writing, created, copied to, wrapped in a Path, or bound to a name (as
    VAR=/tmp/x is above). A string that only mentions one is data."""
    lines = []
    for node in ast.walk(ast.parse(text)):
        if isinstance(node, (ast.Assign, ast.AnnAssign)):
            targets = [node.value]
        elif isinstance(node, ast.Call):
            func = getattr(node.func, "attr", getattr(node.func, "id", ""))
            mode = [a for a in node.args[1:2] + [k.value for k in node.keywords if k.arg == "mode"]
                    if isinstance(a, ast.Constant)]
            if func == "open" and any(set(str(a.value)) & set("wax+") for a in mode) \
                    or func in ("Path", "mkdir", "makedirs"):
                targets = node.args[:1]
            elif func in ("copy", "copy2", "copyfile", "copytree", "move", "rename"):
                targets = node.args[1:2]
            else:
                continue
        else:
            continue
        if any(is_tmp_literal(t) for t in targets):
            lines.append(node.lineno)
    return lines

SCANNERS = {".sh": shell_writes, ".py": python_writes}

def main():
    offenders = []
    scanned = 0
    for dirpath, _, files in os.walk(TESTDIR):
        for f in files:
            writes = SCANNERS.get(os.path.splitext(f)[1])
            if not writes:
                continue
            scanned += 1
            p = os.path.join(dirpath, f)
            text = open(p, encoding="utf-8", errors="replace").read()
            # A whole file may be exempt when its /tmp is not shared at all -
            # e.g. it executes entirely inside `docker run --rm`, where /tmp is
            # the container's own and dies with it. The reason must be on the
            # marker line and must still be true in six months.
            if "tmp-ok-file:" in text:
                continue
            lines = [""] + text.splitlines()
            for n in writes(text):
                line, above = lines[n], lines[n - 1].lstrip()
                if "tmp-ok" not in line and not (above.startswith("#") and "tmp-ok" in above):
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
          f"({scanned} .sh and .py files scanned)")
    return 0

if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
# Repo-level guard: a shell script that sets pipefail must not pipe into an
# early-exiting `grep -q`.
#
# THE RACE. `printf '%s' "$OUT" | grep -q X` can report FAILURE although X is
# present: grep exits on its first match, the writer's next write takes SIGPIPE,
# and pipefail reports the writer's 141 instead of grep's 0. Whether it fires
# depends on scheduling and on how much output is left after the match, so it
# passes locally and goes red in CI - `suites (1)` did, on 2026-11-11, with
# "printf: write error: Broken pipe" (fixed in #671, swept repo-wide after).
#
# THE FIXES, which this guard does not flag:
#   positive check:        grep -q PATTERN <<<"$OUT"
#   "no line lacks X":     [ "$(grep -cv X file)" -eq 0 ]
# Not `grep -qv` (ugrep, which is `grep` on macOS here, answers it differently
# from GNU grep) and not `! grep -v X | grep -q .` (passes falsely when the
# writer is the one that fails).
#
# WHAT IT SCANS. Every .sh file, and every file with a sh/bash shebang, under the
# root (default: the repo), that has `pipefail` on a non-comment line. In those it
# flags any non-comment `| grep` / `| egrep` / `| fgrep` / `| rg` whose leading
# options carry q (-q, -qF, -Eq, --quiet, --silent). A pipe continued onto the
# next line counts. Quoted text is NOT skipped: an `expect '... | grep -q x'`
# string is eval'd under the same pipefail. A heredoc body is its own script
# (`docker run ... sh -s <<'IN'`), so it is judged by its OWN pipefail, not the
# file's. A line that is text and never runs - a mutation check quoting the
# shipped code as a sed target - carries `# pipefail-grep-q-ok: <reason>`.
#
# Usage: check.py [ROOT]     scan ROOT (default: the repo); exit 1 on a finding
#        check.py --selftest plant the pattern and its fixes in a temp dir, and
#                            prove the scan catches the one and passes the others
import os, re, sys, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
SKIP_DIRS = {".git", ".claude", "node_modules", ".terraform"}

PIPE_INTO_GREP = re.compile(
    r'(?<!\|)\|(?!\|)\s*(?:\\\n\s*)?(?:[ef]?grep|rg)\b((?:[ \t]+-[-A-Za-z0-9=]*)*)')
QUIET = re.compile(r'^(-[A-Za-z0-9]*q[A-Za-z0-9]*|--quiet|--silent)$')
PIPEFAIL = re.compile(r'^\s*[^#\s].*\bpipefail\b|^\s*set\s.*\bpipefail\b', re.M)


def is_shell(path):
    if path.endswith(".sh"):
        return True
    try:
        with open(path, "rb") as f:
            first = f.readline(200)
    except OSError:
        return False
    return first.startswith(b"#!") and re.search(rb'\b(ba)?sh\b', first) is not None


HEREDOC = re.compile(r'(?<!<)<<(?!<)-?\s*([\'"]?)([A-Za-z_][A-Za-z0-9_]*)\1')


def scripts(text):
    """Split a file into the scripts it holds: the file itself, and each heredoc
    body, every one as full-length text (other lines blanked) so line numbers
    hold, with comment lines blanked too."""
    lines = text.split("\n")
    outer, bodies, delim = list(lines), [], None
    for i, line in enumerate(lines):
        if delim is not None:
            outer[i] = ""
            if line.strip() == delim:
                delim = None
            else:
                bodies[-1][i] = line
            continue
        m = HEREDOC.search(line)
        if m and not line.lstrip().startswith("#"):
            delim = m.group(2)
            bodies.append([""] * len(lines))
    return ["\n".join("" if l.lstrip().startswith("#") else l for l in s)
            for s in [outer] + bodies]


def offenders(root):
    found, scanned = [], 0
    for dirpath, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for f in files:
            p = os.path.join(dirpath, f)
            if not is_shell(p):
                continue
            for body in scripts(open(p, encoding="utf-8", errors="replace").read()):
                if not PIPEFAIL.search(body):
                    continue
                scanned += 1
                for m in PIPE_INTO_GREP.finditer(body):
                    n = body.count("\n", 0, m.start()) + 1
                    line = body.split("\n")[n - 1]
                    if "pipefail-grep-q-ok:" in line:
                        continue
                    if any(QUIET.match(o) for o in m.group(1).split()):
                        found.append((os.path.relpath(p, root), n, line.strip()))
    return found, scanned


def main(root):
    found, scanned = offenders(root)
    if found:
        print("FAIL: a pipefail script pipes into an early-exiting grep -q.")
        print("grep exits on its first match, the writer takes SIGPIPE and pipefail")
        print("reports 141 although the pattern was there. Grep a here-string")
        print('instead, `grep -q X <<<"$OUT"`, or count: `[ "$(grep -cv X f)" -eq 0 ]`.')
        print()
        for path, n, line in found:
            print(f"  {path}:{n}: {line}")
        return 1
    print(f"OK: no pipefail script pipes into grep -q ({scanned} pipefail scripts and heredocs scanned)")
    return 0


def selftest():
    bad = '#!/usr/bin/env bash\nset -euo pipefail\nprintf "%s" "$OUT" |\n  grep -qF -- x\n'
    good = ('#!/usr/bin/env bash\nset -euo pipefail\n'
            'grep -qF -- x <<<"$OUT"\n'
            '[ "$(grep -cv -- x "$f")" -eq 0 ]\n'
            'printf "%s" "$OUT" | grep -c x || true\n'
            'a || grep -q x f\n'
            '# printf x | grep -q x\n')
    no_pipefail = '#!/bin/sh\nprintf x | grep -q x\n'
    # the outer file sets pipefail, the heredoc runs under a shell that does not
    heredoc = ('#!/usr/bin/env bash\nset -uo pipefail\ndocker run i sh -s <<\'IN\'\n'
               'printf x | grep -q x\nIN\nm \'x | grep -q y\'  # pipefail-grep-q-ok: sed target\n')
    cases = [("bad.sh", bad, 1), ("good.sh", good, 0), ("no-pipefail", no_pipefail, 0),
             ("heredoc.sh", heredoc, 0)]
    fails = 0
    for name, text, want in cases:
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, name), "w") as f:
                f.write(text)
            found, scanned = offenders(d)
            ok = len(found) == want and (want == 0 or found[0][1] == 3)
            print(f"  {'ok  ' if ok else 'FAIL'} {name}: {len(found)} finding(s), wanted {want}")
            fails += not ok
    print("== selftest " + ("FAILED" if fails else "COMPLETE: the guard fires on the planted pipe"))
    return 1 if fails else 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        sys.exit(selftest())
    sys.exit(main(os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else ROOT))

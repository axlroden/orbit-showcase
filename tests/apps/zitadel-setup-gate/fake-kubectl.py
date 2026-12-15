#!/usr/bin/env python3
"""Fake kubectl for the wait-for-setup gate: `get <kind> <name> -o jsonpath=<expr>`
answered from $FIXTURES/<kind>-<name>.json (absent = NotFound, exit 1).

Evaluates the subset of kubectl JSONPath the gate uses - dotted fields with
escaped dots, [N], [*] and [?(@.name=="x")] - joining multiple results with a
space and printing a missing field as empty, as kubectl does.
"""
import json
import os
import re
import sys


def walk(nodes, seg):
    m = re.fullmatch(r"([^\[]*)((?:\[[^\]]*\])*)", seg)
    field, filters = m.group(1).replace("\\.", "."), re.findall(r"\[([^\]]*)\]", m.group(2))
    out = [n[field] for n in nodes if isinstance(n, dict) and field in n] if field else nodes
    for f in filters:
        lists = [n for n in out if isinstance(n, list)]
        if f == "*":
            out = [x for l in lists for x in l]
        elif f.isdigit():
            out = [l[int(f)] for l in lists if len(l) > int(f)]
        else:
            key, want = re.fullmatch(r'\?\(@\.(\w+)=="([^"]*)"\)', f).groups()
            out = [x for l in lists for x in l if isinstance(x, dict) and x.get(key) == want]
    return out


def evaluate(obj, expr):
    def one(m):
        nodes = [obj]
        for seg in re.split(r"(?<!\\)\.(?![^\[]*\])", m.group(1).lstrip(".")):
            nodes = walk(nodes, seg)
        return " ".join(str(n) for n in nodes)
    return re.sub(r"\{([^}]*)\}", one, expr)


args = sys.argv[1:]
if args[:1] != ["get"] or "-o" not in args:
    sys.exit("fake kubectl: unexpected invocation %r" % args)
kind, name = args[1], args[2]
expr = args[args.index("-o") + 1]
assert expr.startswith("jsonpath="), expr
path = os.path.join(os.environ["FIXTURES"], "%s-%s.json" % (kind, name))
if not os.path.exists(path):
    sys.exit('Error from server (NotFound): %s "%s" not found' % (kind, name))
sys.stdout.write(evaluate(json.load(open(path)), expr[len("jsonpath="):]))

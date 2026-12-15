"""The hostnames terraform/dns.tf PUBLISHES at our own origin.

WHY THIS IS A SHARED MODULE. Two checks need this list and they are deliberately
different in kind: the unpublished dns-app-hostname-coverage check judges it against the Flux
render with no cluster, and the unpublished check-app-hostname-tls.sh dials it on every
node with certificate verification on. If each carried its own extractor they
would drift, and the drift would be silent in the worst direction - a hostname
one of them stopped seeing is a hostname it reports nothing about, which reads
exactly like a hostname with no problem.

WHAT COUNTS AS PUBLISHED, by mechanism: an A/AAAA/CNAME record whose content is
our ingress address, one of our own load balancers, or a fan-out over one of our
own address lists. A TXT carries no host a browser can reach; a CNAME to
eu.mailgun.org carries someone else's, and it is not our Traefik that has to
answer for it.

`content` IS DECIDED, NEVER SHRUGGED AT. Until then this asked one
question - "is this string one of two literals, or a reference to one of our
load balancers?" - and answered NO to everything else, silently. ticket added
cloudflare_dns_record.lb_underlay / k8s_underlay, whose content is `each.value` over
`for_each = toset(var.controlplane_ipv4s)`: origin addresses written as a cursor
into a list rather than as a literal. That matched nothing, so the records were
not subjects, and there was no output saying so. The records themselves are
infrastructure names and that outcome was fine; the MECHANISM was not, because
the same shape used for a future app hostname would have escaped this guard
entirely and shipped published, unrouted, on Traefik's self-signed default -
ticket's exact defect walking past the guard built to catch it. An absence
reads as compliance.

So content is now sorted into three outcomes rather than two:

  ORIGIN      a literal in origin_values, a CNAME to one of our load balancers,
              or `each.value` over a for_each iterating one of origin_pool_vars.
  OFF-ORIGIN  a decidable value that is not ours: a quoted literal (someone
              else's hostname, a TXT payload), a `var.X` this call was not told
              is an origin, or a fan-out over a list named in
              OFF_ORIGIN_POOL_VARS. A reader can look at any of them and judge.
  BLIND       anything else - an interpolation, a function call, a local ref, or
              an `each.value` whose for_each iterates a collection nobody has
              declared either way. These are not "not ours", they are UNREAD,
              and the difference is the whole point of this module.

Note the shape of the third outcome, because it is the fix and not a detail: an
unrecognised fan-out RAISES rather than quietly answering NO. Answering NO is
what the old code did, and it is what made the hole invisible - so a version of
this that merely learned var.controlplane_ipv4s would have moved the blindness
one variable to the left rather than ending it.

tests/dns/cloudflare-proxy-guard reached the same conclusion about the same records
from the other side (its ORIGIN_POOL_VARS shape (b), ORB-CFP-07/08); the two
guards judge different things about a record but must not disagree about whose
address it carries.

Blind is raised, never swallowed. An empty list flows downstream as "no
hostnames to check" and every caller then passes.
"""
import os
import re


class Blind(Exception):
    """The declarations could not be read - NOT the same as 'nothing is published'."""


ORIGIN_VALUES = {"var.ingress_ipv4", "var.ingress_ipv6"}
# Our own address LISTS, for the fan-out shape: `for_each` over one of these
# with `content = each.value` renders one record per address, every one of them
# ours. Same mechanism test as ORIGIN_VALUES, one indirection later - and NOT a
# blanket "any each.value is ours", which would swallow a record fanned out over
# a third party's addresses just as readily.
ORIGIN_POOL_VARS = {"var.controlplane_ipv4s"}
# Address lists we have DECIDED are somebody else's. This exists so that "not
# ours" is a statement in this file rather than the absence of one: without it,
# the fan-out branch would answer an unrecognised list the way the whole module
# used to answer `each.value` - by matching nothing and saying nothing - and
# ticket would have moved the blindness one level up instead of ending it. It
# is module-level and not per-region because a terraform variable name is
# global to the terraform directory, unlike a zone or an ingress address.
# Empty today: every list in terraform/ is ours.
OFF_ORIGIN_POOL_VARS = set()
ADDRESS_TYPES = {"A", "AAAA", "CNAME"}
_VAR_REF = re.compile(r"var\.[A-Za-z0-9_]+")
_VAR_ONLY = re.compile(r"^var\.[A-Za-z0-9_]+$")
_LB_REF = re.compile(r"^cloudflare_load_balancer\.([A-Za-z0-9_-]+)\.name$")


def _block_at(text, open_idx):
    """Body of the {...} block whose opening brace is at open_idx."""
    depth, i = 0, open_idx
    while i < len(text):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[open_idx + 1:i]
        i += 1
    return None


def zone_of(root):
    path = os.path.join(root, "terraform", "variables.tf")
    try:
        src = open(path, encoding="utf-8").read()
    except OSError as exc:
        raise Blind("cannot read %s: %s" % (path, exc))
    m = re.search(r'variable\s+"zone"[^{]*\{[^}]*default\s*=\s*"([^"]+)"', src)
    if not m:
        raise Blind("no default for variable \"zone\" - the fqdns cannot be built")
    return m.group(1)


def zone_from_data_source(tf_path):
    """Zone name from a literal `data "cloudflare_zone" "..." { name = "..." }` block.

    A second region (ticket, India) does not carry `variable "zone"` at all -
    its zone is a literal in its own .tf file. zone_of() reads a variable
    default and would raise Blind against that file for the right reason (no
    such variable); this reads the other declaration shape rather than
    hardcoding the zone name past the file that states it.
    """
    try:
        src = open(tf_path, encoding="utf-8").read()
    except OSError as exc:
        raise Blind("cannot read %s: %s" % (tf_path, exc))
    m = re.search(r'data\s+"cloudflare_zone"\s+"[A-Za-z0-9_-]+"\s*\{[^}]*name\s*=\s*"([^"]+)"', src, re.S)
    if not m:
        raise Blind('no data "cloudflare_zone" block with a literal name in %s' % tf_path)
    return m.group(1)


def published_hostnames(root, dns_tf=None, lb_tf=None, records_local="records",
                         origin_values=None, zone=None, origin_pool_vars=None):
    """{fqdn: cloudflare_dns_record resource name} for every origin-pointing record.

    records_local, origin_values and zone default to the EU declarations
    (local.records in dns.tf, var.ingress_ipv4/6, variable "zone"). A second
    region passes its own triple rather than this module growing a hardcoded
    second set of names - the India call site is in
    the unpublished dns-app-hostname-coverage check.

    origin_pool_vars is the fourth member of that per-region set: the address
    LISTS a `for_each` may iterate for its records to count as ours. It defaults
    to the EU list for the same reason the other three default to EU, and a
    region that passes an empty set is not opting out of the check - a fan-out
    there raises Blind, naming the var it found, because "this region declares
    no address list" and "this region's fan-out is over somebody else's list"
    must not produce the same silence.
    """
    dns_tf = dns_tf or os.path.join(root, "terraform", "dns.tf")
    lb_tf = lb_tf or os.path.join(root, "terraform", "lb.tf")
    origin_values = origin_values or ORIGIN_VALUES
    origin_pool_vars = ORIGIN_POOL_VARS if origin_pool_vars is None else origin_pool_vars
    try:
        tf = open(dns_tf, encoding="utf-8").read()
        lb_src = open(lb_tf, encoding="utf-8").read()
    except OSError as exc:
        raise Blind("cannot read the terraform DNS declarations: %s" % exc)

    zone = zone or zone_of(root)
    lb_names = set(re.findall(r'resource\s+"cloudflare_load_balancer"\s+"([A-Za-z0-9_-]+)"', lb_src))

    m = re.search(r"\b%s\s*=\s*\{" % re.escape(records_local), tf)
    if not m:
        raise Blind("no local.%s map in %s - the subject list cannot be built" % (records_local, dns_tf))
    body = _block_at(tf, m.end() - 1)
    if body is None:
        raise Blind("local.%s is not brace-balanced - refusing to guess at it" % records_local)
    record_map = dict(re.findall(r"^\s*([A-Za-z0-9_-]+)\s*=\s*\"([^\"]+)\"", body, re.M))
    if not record_map:
        raise Blind("local.%s parsed to zero entries - the extractor matched nothing, "
                    "which reports every future estate clean" % records_local)

    def origin_pointing(rbody, rname):
        """ORIGIN (True) / OFF-ORIGIN (False) / BLIND (raise) - see the module docstring.

        The three-way split is the ticket fix. Every `return False` below is a
        DECISION about a value a reader can look at; everything a reader would
        have to run terraform to resolve raises instead.
        """
        c = re.search(r"^\s*content\s*=\s*(.+?)\s*$", rbody, re.M)
        if not c:
            # An A/AAAA/CNAME with no content attribute at all is malformed, not
            # off-origin. Saying "not a subject" here would drop a real record.
            raise Blind('resource "cloudflare_dns_record" "%s" is an address record with no content '
                        "attribute - it cannot be judged, and it is not thereby off-origin" % rname)
        val = c.group(1).strip()

        # --- ORIGIN, written as a literal we were told is ours
        if val in origin_values:
            return True

        # --- ORIGIN, one hop away: a CNAME at one of our own load balancers
        lb = _LB_REF.match(val)
        if lb:
            if lb.group(1) not in lb_names:
                raise Blind("%s points at cloudflare_load_balancer.%s, which lb.tf does not define"
                            % (rname, lb.group(1)))
            return True

        # --- ORIGIN, fanned out: `each.value` is a CURSOR, not a value, so the
        # collection it walks is the thing to judge (ticket's lb/k8s underlay).
        if val == "each.value":
            fe = re.search(r"^\s*for_each\s*=\s*(.+?)\s*$", rbody, re.M)
            if not fe:
                raise Blind('"%s" sets content = each.value with no for_each in the same block - '
                            "there is no collection to resolve it against" % rname)
            found = set(_VAR_REF.findall(fe.group(1)))
            if found & set(origin_pool_vars):
                return True
            if found and found <= OFF_ORIGIN_POOL_VARS:
                return False
            raise Blind(
                '"%s" fans content out over %s, which nothing has said is ours (this region\'s '
                "origin lists: %s) or anyone else's. That is UNREAD, not off-origin, and this "
                "guard reports absences - so it stops here rather than dropping a published name "
                "with no output. Add the list to tests/lib/dns_records.ORIGIN_POOL_VARS if it is "
                "ours, or to OFF_ORIGIN_POOL_VARS if it is a third party's."
                % (rname, ", ".join(sorted(found)) or fe.group(1).strip(),
                   ", ".join(sorted(origin_pool_vars)) or "none for this region"))

        # --- OFF-ORIGIN, decidably: a quoted literal is a value written down.
        # An INTERPOLATED literal is not - "${...}" is an expression wearing
        # quotes, and reading it as a plain string is how this would go blind
        # again in the one place the reader would never look.
        if val.startswith('"') and val.endswith('"'):
            if "${" in val:
                raise Blind('"%s" has an interpolated content (%s) this extractor cannot resolve; '
                            "widen it rather than letting a published name go unjudged"
                            % (rname, val))
            return False

        # --- OFF-ORIGIN, decidably: a var reference this call was not told is
        # an origin. The declaration is legible in variables.tf and the origin
        # set is the decided list, so this is a judgement, not a shrug.
        if _VAR_ONLY.match(val):
            return False

        raise Blind('"%s" has a computed content (%s) this extractor cannot resolve; widen it '
                    "rather than letting a published name go unjudged" % (rname, val))

    subject = {}
    for rm in re.finditer(r'resource\s+"cloudflare_dns_record"\s+"([A-Za-z0-9_-]+)"\s*\{', tf):
        name = rm.group(1)
        rbody = _block_at(tf, rm.end() - 1)
        if rbody is None:
            raise Blind('resource "cloudflare_dns_record" "%s" is not brace-balanced' % name)
        typ = re.search(r'^\s*type\s*=\s*"([^"]+)"', rbody, re.M)
        if not typ or typ.group(1).upper() not in ADDRESS_TYPES:
            continue
        if not origin_pointing(rbody, name):
            continue
        nm = re.search(r"^\s*name\s*=\s*(.+?)\s*$", rbody, re.M)
        if not nm:
            raise Blind('resource "cloudflare_dns_record" "%s" has no name attribute' % name)
        val = nm.group(1).strip()
        if val == "each.value":
            if ("local.%s" % records_local) not in rbody:
                raise Blind('"%s" uses each.value over something other than local.%s - '
                            "this cannot tell which hostnames it publishes" % (name, records_local))
            # "@" is the apex in a map value exactly as in a literal name
            # (put the apex in local.records); without this it read
            # as the non-name "@.<zone>" and the apex went unjudged.
            for sub in record_map.values():
                subject.setdefault(zone if sub == "@" else "%s.%s" % (sub, zone), name)
        elif val.startswith('"'):
            sub = val.strip('"')
            subject.setdefault(zone if sub == "@" else "%s.%s" % (sub, zone), name)
        else:
            raise Blind('"%s" has a computed name (%s) this extractor cannot resolve; widen it '
                        "rather than letting a published name go unjudged" % (name, val))

    if not subject:
        raise Blind("no origin-pointing hostname found in dns.tf at all - a broken read, not an "
                    "estate with no app hostnames")
    return subject


def read_exempt(path):
    """{fqdn: mechanism reason} from an EXEMPT file. Raises on a shapeless entry."""
    exempt = {}
    if not os.path.exists(path):
        return exempt
    for raw in open(path, encoding="utf-8").read().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "::" not in line:
            raise Blind("EXEMPT line is not '<hostname> :: <mechanism reason>': %r" % line)
        host, reason = (p.strip() for p in line.split("::", 1))
        if len(reason) < 40:
            raise Blind("EXEMPT entry for %s gives no mechanism, only a label: %r. A category "
                        "('internal', 'legacy') is not decidable by the next reader." % (host, reason))
        exempt[host] = reason
    return exempt


if __name__ == "__main__":
    import sys
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", "..")
    try:
        for host, res in sorted(published_hostnames(os.path.abspath(root)).items()):
            print("%s\t%s" % (host, res))
    except Blind as exc:
        sys.exit("dns_records: BLIND - %s" % exc)

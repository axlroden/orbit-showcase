#!/usr/bin/env python3
# Guard: every Cloudflare A/AAAA record that points at our ORIGIN - directly,
# or via a CNAME to one of our own health-checked Load Balancers - must be
# proxied=true, or carry an explicit mechanism-reasoned exemption.
#
# WHAT THIS DOES NOT DO, STATED FIRST BECAUSE IT IS THE HONEST FINDING (SEC-05):
# it does NOT hide the origin IP, and it must never be cited as if it did. Every
# origin-pointing record here resolves to the SAME controlplane node addresses
# (var.ingress_ipv4 directly, or var.controlplane_ipv4s via a Load Balancer
# pool - the unpublished ha-plan.md item 1, "Ingress HA DNS"), and three of them - the
# captive-portal records - MUST stay unproxied (see EXEMPT). So the origin IP
# is readable off those records no matter what the others do: ON THIS
# SINGLE-IP-FAMILY DESIGN, ORIGIN-IP HIDING IS UNACHIEVABLE. Hiding it would
# take putting the captive portal on a different address from the proxied
# services - an architecture change that is the maintainer's call, filed with the finding,
# deliberately out of scope here.
#
# WHAT IT DOES DO: two things worth having even though hiding is off the table.
#   1. Proxied hostnames get Cloudflare's WAF and DDoS absorption for THEIR OWN
#      traffic - a real protection gain that is not IP hiding.
#   2. It refuses a NEW origin-pointing record added proxied=false without a
#      written reason - the careless-addition path, which is how an exposure
#      that nobody decided ends up shipped.
#
# WHY off-origin records are not candidates, by mechanism not by name: a record
# whose content is not our origin (a CNAME to Mailgun, a TXT, an A to some
# third party, or a CNAME to a Load Balancer whose pool origins are not ours)
# carries none of OUR IPs, so proxying it protects nothing of ours and its
# proxied flag is not this guard's business. mg_tracking (CNAME ->
# eu.mailgun.org, proxied=false) is exactly this: a genuine non-finding,
# excluded because it points OFF-ORIGIN, not because it is allowlisted.
#
# WHY THE LB HOP MATTERS: the unpublished ha-plan.md item 1 converts app hostnames from
# a direct A record to a CNAME at a health-checked cloudflare_load_balancer
# (terraform/lb.tf), so a dead node stops serving in DNS. That CNAME's
# `content` is no longer one of var.ingress_ipv4/var.ingress_ipv6 - it is a
# reference like `cloudflare_load_balancer.http_app.name` - so a check that
# only recognized those two literal values would see zero candidates and, on
# an empty subject set, MUST fail closed rather than report a pass over
# nothing (see the "not one origin-pointing record found" branch below). The
# fix is not to widen ORIGIN_VALUES to swallow the LB reference too: that
# would also pass a CNAME to an unrelated third-party Cloudflare LB whose pool
# origins are not ours. Instead, follow the reference into lb.tf: resolve the
# named load balancer to its pool(s), and treat the record as origin-pointing
# only if that pool's origins are drawn from one of ORIGIN_POOL_VARS - the
# same mechanism test as the direct-record case, one hop later.
#
# WHICH FILES: every terraform/*.tf. It used to read dns.tf alone, so the India
# records in india.tf, and any record added in another file, were never seen.
import glob, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
TF_DIR = os.environ.get("TF_DIR", os.path.join(ROOT, "terraform"))
EXEMPT_FILE = os.path.join(HERE, "EXEMPT")

# The origin. A record whose address is one of these points at our own ingress
# (india_ipv4: the Mumbai node's) and is a candidate.
ORIGIN_VALUES = {"var.ingress_ipv4", "var.ingress_ipv6", "var.india_ipv4"}
# Address variables that are somebody else's. An A/AAAA record whose content is
# a reference in neither set fails, so a new region's variable cannot go unseen.
OFF_ORIGIN_VALUES = set()
# Same idea one hop removed, and used for TWO shapes. (a) A Load Balancer pool
# whose origins are drawn from one of these vars is built over our own machines
# (every node runs Traefik as a hostNetwork DaemonSet - terraform/lb.tf), not a
# third party's. (b) A plain A/AAAA record FANNED OUT over the same list -
# `for_each = toset(var.controlplane_ipv4s)` with `content = each.value` - is
# the same origin addresses with no hop at all, just written as an expression
# rather than a literal var reference.
#
# SHAPE (b) WAS A HOLE UNTIL ticket ADDED THE lb/k8s UNDERLAY, and it is worth
# saying why the hole was invisible: ORIGIN_VALUES is a set of literal strings
# matched against `content`, so a record whose content is `each.value` matched
# nothing and was silently NOT A CANDIDATE - no violation, no exemption
# required, no output at all. That is this guard's own failure direction (an
# absence reads as compliance), on the exact path it exists to police: a new
# origin-pointing record added proxied=false with nobody made to write down
# why. Resolving the fan-out is the same MECHANISM test as the other two
# branches, not a widening: the for_each has to iterate a list that is
# ours, and a record fanned out over somebody else's addresses is still not
# this guard's business (run.sh proves that arm).
ORIGIN_POOL_VARS = {"var.controlplane_ipv4s"}
ADDRESS_TYPES = {"A", "AAAA"}
LB_REF_RE = re.compile(r'^cloudflare_load_balancer\.([A-Za-z0-9_]+)\.name$')
VAR_REF_RE = re.compile(r'var\.[A-Za-z0-9_]+')


def records(text):
    for m in re.finditer(r'resource\s+"cloudflare_dns_record"\s+"([^"]+)"\s*\{(.*?)\n\}', text, re.S):
        name, body = m.group(1), m.group(2)
        def field(k):
            mm = re.search(rf'^\s*{k}\s*=\s*(.+?)\s*$', body, re.M)
            return mm.group(1).strip() if mm else None
        rtype = (field("type") or "").strip('"')
        addr = field("content") or field("value")
        proxied = field("proxied")
        for_each = field("for_each")
        yield name, rtype, addr, proxied, for_each


def load_balancers(text):
    """cloudflare_load_balancer resource name -> set of origin vars its
    pool(s) draw from, e.g. {"http_app": {"var.controlplane_ipv4s"}}."""
    if not text:
        return {}

    pools = {}
    for m in re.finditer(r'resource\s+"cloudflare_load_balancer_pool"\s+"([^"]+)"\s*\{(.*?)\n\}', text, re.S):
        pool_name, body = m.group(1), m.group(2)
        pools[pool_name] = set(re.findall(r'origins\s*=\s*\[\s*for\s+\w+\s+in\s+(var\.[A-Za-z0-9_]+)\s*:', body))

    lbs = {}
    for m in re.finditer(r'resource\s+"cloudflare_load_balancer"\s+"([^"]+)"\s*\{(.*?)\n\}', text, re.S):
        lb_name, body = m.group(1), m.group(2)
        origin_vars = set()
        for pool_ref in re.findall(r'cloudflare_load_balancer_pool\.([A-Za-z0-9_]+)\.id', body):
            origin_vars |= pools.get(pool_ref, set())
        lbs[lb_name] = origin_vars
    return lbs


def is_origin_candidate(rtype, addr, lbs, for_each=None):
    if rtype in ADDRESS_TYPES and addr in ORIGIN_VALUES:
        return True
    # Shape (b) above: content is `each.value` over a for_each that iterates one
    # of OUR address lists, so every rendered record carries an origin IP.
    if rtype in ADDRESS_TYPES and addr == "each.value" and for_each:
        if set(VAR_REF_RE.findall(for_each)) & ORIGIN_POOL_VARS:
            return True
    if rtype == "CNAME" and addr:
        m = LB_REF_RE.match(addr)
        if m and lbs.get(m.group(1), set()) & ORIGIN_POOL_VARS:
            return True
    return False


def is_undeclared(rtype, addr):
    """An A/AAAA content that is a reference nobody has said is ours or not."""
    return (rtype in ADDRESS_TYPES and addr not in ORIGIN_VALUES | OFF_ORIGIN_VALUES
            and addr != "each.value" and not (addr or "").startswith('"'))


def load_exempt():
    """`<resource_name> :: <mechanism reason>` per line. Reason mandatory."""
    exempt, errs = {}, []
    if not os.path.exists(EXEMPT_FILE):
        return exempt, errs
    for n, raw in enumerate(open(EXEMPT_FILE, encoding="utf-8"), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "::" not in line:
            errs.append("EXEMPT:%d: no '::' separator, so no reason: %s" % (n, line))
            continue
        name, reason = (p.strip() for p in line.split("::", 1))
        if not reason:
            errs.append("EXEMPT:%d: empty reason for %s" % (n, name))
            continue
        exempt[name] = reason
    return exempt, errs


def main():
    text = "\n".join(open(f, encoding="utf-8").read() for f in sorted(glob.glob(os.path.join(TF_DIR, "*.tf"))))
    lbs = load_balancers(text)
    exempt, errs = load_exempt()
    recs = list(records(text))
    if not recs:
        print("FAIL: no cloudflare_dns_record resources parsed from %s/*.tf - the files moved or changed "
              "shape, and an empty result is not a pass" % TF_DIR)
        return 1

    candidates = [(n, t, a, p) for (n, t, a, p, fe) in recs if is_origin_candidate(t, a, lbs, fe)]
    if not candidates:
        print("FAIL: not one origin-pointing record found - this guard is not reading the "
              "file(s) it thinks it is (expected an A/AAAA record with content = "
              "var.ingress_ipv4, an A/AAAA record fanned out with content = each.value over a "
              "for_each iterating var.controlplane_ipv4s, or a CNAME to a "
              "cloudflare_load_balancer in %s whose pool origins are var.controlplane_ipv4s)"
              % TF_DIR)
        return 1

    undeclared = [(n, a) for (n, t, a, _, _) in recs if is_undeclared(t, a)]
    violations = []
    # An exemption that names a record which is no longer a candidate is stale
    # and must be removed, or the list rots into one nobody trusts.
    stale = [name for name in exempt if name not in {n for (n, _, _, _) in candidates}]

    for name, rtype, addr, proxied in candidates:
        if proxied == "true":
            continue
        if name in exempt:
            continue
        violations.append(name)

    ok = True
    if errs:
        ok = False
        print("EXEMPT file errors:")
        for e in errs:
            print("  " + e)
    if stale:
        ok = False
        print("Stale EXEMPT entries (no longer an origin-pointing record): " + ", ".join(stale))
    if undeclared:
        ok = False
        print("FAIL: address record(s) whose content this guard cannot place - add the reference to "
              "ORIGIN_VALUES if the address is ours, to OFF_ORIGIN_VALUES if it is not:")
        for n, a in undeclared:
            print("  %s -> content=%s" % (n, a))
    if violations:
        ok = False
        candidates_by_name = {n: (t, a) for (n, t, a, _) in candidates}
        print("FAIL: origin-pointing record(s) are proxied=false with no reason:")
        for v in violations:
            rtype, addr = candidates_by_name[v]
            print("  %s -> type=%s content=%s, proxied=false, not in EXEMPT" % (v, rtype, addr))
        print("Either set proxied=true (Cloudflare WAF/DDoS for that hostname's own traffic - NOT")
        print("origin-IP hiding, which is unachievable here), or add an EXEMPT entry stating the")
        print("MECHANISM that requires it stay direct.")

    if not ok:
        return 1
    print("OK: every origin-pointing record is proxied or exempt with a reason "
          "(%d candidate(s), %d exempt). This does NOT hide the origin IP; see the header." %
          (len(candidates), len([n for (n, _, _, _) in candidates if n in exempt])))
    return 0


if __name__ == "__main__":
    sys.exit(main())

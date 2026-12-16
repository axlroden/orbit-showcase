#!/usr/bin/env python3
"""The ci-watch exporter must be right about the things it is easy to be wrong about.

WHAT IS UNDER TEST IS THE SHIPPED TEXT. The script is extracted from the
ConfigMap in infrastructure/controllers/monitoring/ci-watch.yaml, not from a
copy kept beside this file. A copy drifts, and a test against a drifted copy is
a test of nothing - this repo has been bitten by hand-maintained duplicates
(the unpublished .gitignore binary list).

HERMETIC: no network, no GitHub token. The GitHub API is a stub HTTP server
bound to port 0, so this suite cannot collide with another agent's fixture and
cannot depend on a credential that only some machines have.
"""
import http.server
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MANIFEST = os.path.join(REPO, "infrastructure/controllers/monitoring/ci-watch.yaml")

EXPECTED_CASES = 20
AUTOMATION = os.path.join(REPO, "clusters/prod/image-automation.yaml")
SHA_A, SHA_B, SHA_C, SHA_E = ("a" * 40), ("b" * 40), ("c" * 40), ("e" * 40)
STUB_TOKEN = "stub-token-not-a-real-credential"
STUB_PACKAGES_TOKEN = "stub-packages-token-not-a-real-credential"
_ran = []
_bad = []


def ok(cid, msg):
    print("  ok   %s %s" % (cid, msg))
    _ran.append(cid)


def bad(cid, msg, detail=""):
    print("  FAIL %s %s\n       %s" % (cid, msg, detail))
    _ran.append(cid)
    _bad.append(cid)


def load_shipped_script():
    """Pull exporter.py out of the ConfigMap that actually ships."""
    import yaml
    for doc in yaml.safe_load_all(open(MANIFEST)):
        if doc and doc.get("kind") == "ConfigMap" and "exporter.py" in (doc.get("data") or {}):
            return doc["data"]["exporter.py"]
    raise SystemExit("FAIL: no ConfigMap carrying exporter.py in %s" % MANIFEST)


class StubGitHub(http.server.BaseHTTPRequestHandler):
    """Just enough GitHub to answer the calls the exporter makes: the org repo
    list, each repo's latest SUCCESS run (for the timestamp), each repo's
    single latest run of ANY status (for the zero-steps discriminator), and
    that run's jobs sub-resource when it is a candidate."""
    repos = [{"name": "nova", "archived": False},
             {"name": "attic", "archived": True},
             {"name": "neverbuilt", "archived": False},
             {"name": "blocked", "archived": False},
             {"name": "fastfail", "archived": False},
             {"name": "queuetimeout", "archived": False},
             {"name": "cancelled", "archived": False}]
    # ?status=success&per_page=1
    success_runs = {
        "nova": [{"updated_at": "2026-08-19T13:12:23Z"}],
        "neverbuilt": [],
        "blocked": [],
        "fastfail": [],
        "queuetimeout": [],
        "cancelled": [],
    }
    # ?per_page=1, no status filter - the single most recent run either way
    latest_runs = {
        "nova": [{"id": 1, "status": "completed", "conclusion": "success",
                  "created_at": "2026-08-19T13:12:20Z", "updated_at": "2026-08-19T13:12:23Z"}],
        "neverbuilt": [],
        # THE SIGNATURE: completed, failed, 2s, and (per `jobs` below) a job that
        # concluded failure with zero steps.
        "blocked": [{"id": 2, "status": "completed", "conclusion": "failure",
                     "created_at": "2026-09-04T10:00:00Z", "updated_at": "2026-09-04T10:00:02Z"}],
        # A REAL fast failure - also completed/failed/fast, but its jobs recorded
        # real steps. Must NOT be misread as blocked.
        "fastfail": [{"id": 3, "status": "completed", "conclusion": "failure",
                      "created_at": "2026-09-04T10:00:00Z", "updated_at": "2026-09-04T10:00:03Z"}],
        # meridian run 33382005549 / beacon run 33381196516 - a dead
        # runner label queues the job to GitHub's 24h limit (86402s here) before
        # it fails with zero steps. The discriminator this replaced rejected
        # both for exceeding INSTANT_FAIL_SECONDS=15; this is the regression it
        # must not repeat.
        "queuetimeout": [{"id": 4, "status": "completed", "conclusion": "failure",
                          "created_at": "2026-08-31T00:00:00Z", "updated_at": "2026-09-01T00:00:02Z"}],
        # comet run 29018635528 (966s) - a human cancelled the run.
        # Its jobs recorded zero steps too (cancelled/skipped never ran), so a
        # discriminator that ignores each job's own conclusion misreads this
        # exactly like queuetimeout above. This is the false positive
        # INSTANT_FAIL_SECONDS used to prevent, now prevented by the per-job
        # conclusion test instead of a duration one.
        "cancelled": [{"id": 5, "status": "completed", "conclusion": "failure",
                       "created_at": "2026-07-09T00:00:00Z", "updated_at": "2026-07-09T00:16:06Z"}],
    }
    # Run 2's zero-step failure is the THIRD job: past the first page at the
    # stub's page size, so reading only page one misses it (see ORB-CIW-10).
    jobs = {
        2: {"jobs": [{"conclusion": "success", "steps": [{"name": "a"}]},
                     {"conclusion": "success", "steps": [{"name": "b"}]},
                     {"conclusion": "failure", "steps": []}]},
        3: {"jobs": [{"conclusion": "failure", "steps": [{"name": "checkout"}, {"name": "run"}]}]},
        4: {"jobs": [{"conclusion": "failure", "steps": []},
                     {"conclusion": "failure", "steps": []}]},
        5: {"jobs": [{"conclusion": "cancelled", "steps": []},
                     {"conclusion": "skipped", "steps": []}]},
    }

    # Image provenance. nova: build-9 is listed FIRST but build-10 is the
    # higher number, so list order must not decide; its commit is on nova's
    # default branch, which is named "trunk" so a hardcoded "master" misses.
    # beacon: a branch run pushed build-99999. comet: a build no commit tag
    # vouches for. liftoff: a commit sha the repo does not have (compare 404).
    # almanac-site: the package read itself fails.
    packages = {
        "nova": [{"metadata": {"container": {"tags": ["build-9", SHA_A]}}},
                 {"metadata": {"container": {"tags": ["latest"]}}},
                 {"metadata": {"container": {"tags": ["build-10", SHA_B]}}},
                 {"metadata": {"container": {"tags": []}}}],
        "beacon": [{"metadata": {"container": {"tags": ["build-99999", SHA_C]}}},
                   {"metadata": {"container": {"tags": ["build-300", SHA_A]}}}],
        "comet": [{"metadata": {"container": {"tags": ["build-96"]}}}],
        "liftoff": [{"metadata": {"container": {"tags": ["build-4", SHA_E]}}}],
    }
    default_branch = {"nova": "trunk", "beacon": "master", "comet": "master", "liftoff": "master",
                      "almanac": "master"}
    compare = {("nova", "trunk", SHA_B): "behind", ("nova", "trunk", SHA_A): "behind",
               ("beacon", "master", SHA_C): "diverged", ("beacon", "master", SHA_A): "behind"}

    PAGE = 2  # tiny on purpose: every list above spans pages

    # (path, Authorization header) of every request, for ORB-CIW-20.
    seen = []

    def _page(self, items):
        """Slice a list the way GitHub does, with a Link rel="next" header."""
        q = urllib.parse.urlsplit(self.path)
        params = urllib.parse.parse_qs(q.query)
        n = int(params.get("page", ["1"])[0])
        chunk = items[(n - 1) * self.PAGE:n * self.PAGE]
        nxt = None
        if n * self.PAGE < len(items):
            params["page"] = [str(n + 1)]
            nxt = "http://%s:%d%s?%s" % (self.server.server_address[0], self.server.server_address[1],
                                         q.path, urllib.parse.urlencode(params, doseq=True))
        return chunk, nxt

    def do_GET(self):  # noqa: N802
        nxt = None
        path = urllib.parse.urlsplit(self.path).path
        StubGitHub.seen.append((path, self.headers.get("Authorization")))
        parts = path.strip("/").split("/")
        if "/packages/container/" in path:
            pkg = parts[4]
            if pkg not in self.packages:
                self.send_error(500)
                return
            payload, nxt = self._page(self.packages[pkg])
        elif "/compare/" in path:
            base, head = parts[4].split("...")
            status = self.compare.get((parts[2], base, head))
            if status is None:
                self.send_error(404)
                return
            payload = {"status": status}
        elif len(parts) == 3 and parts[0] == "repos":
            payload = {"default_branch": self.default_branch[parts[2]]}
        elif "/repos?" in self.path:
            payload, nxt = self._page(self.repos)
        elif "/jobs" in self.path:
            run_id = int(urllib.parse.urlsplit(self.path).path.rstrip("/").split("/")[-2])
            chunk, nxt = self._page(self.jobs.get(run_id, {"jobs": []})["jobs"])
            payload = {"jobs": chunk}
        elif "status=success" in self.path:
            name = self.path.split("/repos/")[1].split("/")[1]
            payload = {"workflow_runs": self.success_runs.get(name, [])}
        elif "/actions/runs" in self.path:
            name = self.path.split("/repos/")[1].split("/")[1]
            payload = {"workflow_runs": self.latest_runs.get(name, [])}
        else:
            self.send_error(404)
            return
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        if nxt:
            self.send_header("Link", '<%s>; rel="next"' % nxt)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_a):
        pass


def main():
    script = load_shipped_script()

    # ---- 1. the shipped text is a valid program ----------------------------
    tmp = tempfile.mkdtemp()
    path = os.path.join(tmp, "exporter.py")
    open(path, "w").write(script)
    try:
        compile(script, path, "exec")
        ok("ORB-CIW-01", "the script embedded in the ConfigMap parses as Python")
    except SyntaxError as exc:
        bad("ORB-CIW-01", "the embedded script parses", str(exc))
        return finish()

    # BEFORE the import, not after. The exporter reads GITHUB_TOKEN at module
    # scope, so setting it afterwards leaves mod.TOKEN as whatever the
    # environment held at import - usually empty. ORB-CIW-08 then asserts that a
    # string which was never in play is absent, and PASSES AGAINST A REAL LEAK.
    # Found by planting one: the mutant emitted the token into /metrics and the
    # case stayed green. A negative assertion is only worth what its subject is.
    os.environ["GITHUB_TOKEN"] = STUB_TOKEN
    os.environ["GITHUB_PACKAGES_TOKEN"] = STUB_PACKAGES_TOKEN

    spec = importlib.util.spec_from_file_location("shipped_exporter", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    # ---- 2. a stub GitHub, so the rest is hermetic --------------------------
    srv = http.server.HTTPServer(("127.0.0.1", 0), StubGitHub)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    mod.API = "http://127.0.0.1:%d" % port
    assert (mod.TOKEN, mod.PACKAGES_TOKEN) == (STUB_TOKEN, STUB_PACKAGES_TOKEN), \
        "the module did not pick up the test tokens, so ORB-CIW-08 and ORB-CIW-20 would be vacuous"

    text, good = mod.collect()
    lines = text.splitlines()

    def value(metric):
        for line in lines:
            if line.startswith(metric + " "):
                return line.split()[-1]
        return None

    # ---- 3. THE BUG THAT ALMOST SHIPPED ------------------------------------
    # The first version parsed the stamp with time.mktime(strptime(...)) minus
    # time.timezone, which ignores DST and read every timestamp 3600s early on a
    # host in summer. It looked entirely plausible; only comparing against a
    # known instant found it. 2026-08-19T13:12:23Z is 1787145143.
    stamp = None
    for line in lines:
        if line.startswith('ci_last_success_timestamp_seconds{repo="nova"}'):
            stamp = int(line.split()[-1])
    if stamp == 1787145143:
        ok("ORB-CIW-02", "the run timestamp is exact (no DST or local-offset drift)")
    else:
        bad("ORB-CIW-02", "the run timestamp is exact",
            "got %s, expected 1787145143 for 2026-08-19T13:12:23Z (delta %s s)"
            % (stamp, None if stamp is None else stamp - 1787145143))

    # ---- 4. archived repos are not scanned ---------------------------------
    if value("ci_watch_repos_scanned") == "6":
        ok("ORB-CIW-03", "archived repos are skipped (6 of 7 scanned)")
    else:
        bad("ORB-CIW-03", "archived repos are skipped",
            "repos_scanned=%s, expected 6" % value("ci_watch_repos_scanned"))

    # ---- 5. never-built repos are counted, NOT stamped with 0 --------------
    # A 0 here would read as 1970 and hold the staleness alert firing forever.
    # Scoped to the SUCCESS-timestamp metric specifically: "neverbuilt" also
    # legitimately appears in ci_watch_repo_blocked{repo="neverbuilt"} (its
    # value there is a real 0, not a stand-in for "unknown" - see ORB-CIW-10),
    # so a bare substring check would false-positive on that unrelated series.
    never_stamped = any(l.startswith('ci_last_success_timestamp_seconds{repo="neverbuilt"}') for l in lines)
    if value("ci_watch_repos_without_success") == "5" and not never_stamped:
        ok("ORB-CIW-04", "a repo with no successful run is counted, not stamped 0")
    else:
        bad("ORB-CIW-04", "a repo with no successful run is counted, not stamped 0",
            "without_success=%s, expected 5, emitted a timestamp for it: %s"
            % (value("ci_watch_repos_without_success"), never_stamped))

    # ---- 6. the healthy path really produced series ------------------------
    # Without this, cases 7 and 8 below are satisfied by a collector that always
    # returns nothing.
    if good == 1 and stamp is not None:
        ok("ORB-CIW-05", "the healthy path publishes query_success 1 and a real timestamp")
    else:
        bad("ORB-CIW-05", "the healthy path publishes a timestamp", "ok=%s stamp=%s" % (good, stamp))

    # ---- 7. THE DISCRIMINATOR: a zero-steps run is BLOCKED -----------------
    # "blocked"'s latest run is completed/failed/2s with a job that concluded
    # failure recording zero steps - the org billing-block's exact signature.
    # repos_blocked is 2 here: "blocked" and "queuetimeout" (case 9 below) both
    # count; "cancelled" (case 10) must not.
    if value('ci_watch_repo_blocked{repo="blocked"}') == "1" and value("ci_watch_repos_blocked") == "2":
        ok("ORB-CIW-10", "a run with a failed zero-step job is read as blocked, and counted")
    else:
        bad("ORB-CIW-10", "a run with a failed zero-step job is read as blocked",
            'repo_blocked{repo="blocked"}=%s repos_blocked=%s'
            % (value('ci_watch_repo_blocked{repo="blocked"}'), value("ci_watch_repos_blocked")))

    # ---- 8. AND A REAL FAST FAILURE IS NEVER MISREAD AS BLOCKED ------------
    # "fastfail" is also completed/failed/fast, but its jobs recorded real
    # steps - duration alone must never be the decider. "nova" (a real success)
    # must also read 0: a healthy repo is not a repo that merely wasn't checked.
    if value('ci_watch_repo_blocked{repo="fastfail"}') == "0" and value('ci_watch_repo_blocked{repo="nova"}') == "0":
        ok("ORB-CIW-11", "a real fast failure with recorded steps is not misread as blocked")
    else:
        bad("ORB-CIW-11", "a real fast failure with recorded steps is not misread as blocked",
            'repo_blocked{repo="fastfail"}=%s repo_blocked{repo="nova"}=%s'
            % (value('ci_watch_repo_blocked{repo="fastfail"}'), value('ci_watch_repo_blocked{repo="nova"}')))

    # ---- 9. a run queued to GitHub's 24h limit is still blocked ---
    # "queuetimeout" took 86402s (24h+2s) to fail with zero recorded steps.
    # The duration-based discriminator this replaced rejected it for exceeding
    # INSTANT_FAIL_SECONDS=15 - this is the regression the change exists to fix.
    if value('ci_watch_repo_blocked{repo="queuetimeout"}') == "1":
        ok("ORB-CIW-12", "a run that queued 24h before failing with zero steps is still read as blocked")
    else:
        bad("ORB-CIW-12", "a run that queued 24h before failing with zero steps is still read as blocked",
            'repo_blocked{repo="queuetimeout"}=%s' % value('ci_watch_repo_blocked{repo="queuetimeout"}'))

    # ---- 10. a human-cancelled run is never misread as blocked ----
    # "cancelled" also recorded zero steps on every job (cancelled/skipped jobs
    # never run), so a discriminator that drops the duration test AND ignores
    # each job's own conclusion would misread it exactly like queuetimeout
    # above - the false positive INSTANT_FAIL_SECONDS used to prevent.
    if value('ci_watch_repo_blocked{repo="cancelled"}') == "0":
        ok("ORB-CIW-13", "a human-cancelled run with no failed job is never misread as blocked")
    else:
        bad("ORB-CIW-13", "a human-cancelled run with no failed job is never misread as blocked",
            'repo_blocked{repo="cancelled"}=%s' % value('ci_watch_repo_blocked{repo="cancelled"}'))

    # ---- image provenance (ORB-CIW-14..19) ---------------------------------
    if value('ci_image_provenance_reviewed{app="nova",tag="build-10"}') == "1":
        ok("ORB-CIW-14", "the highest build NUMBER is checked, and a commit on the default branch reads reviewed")
    else:
        bad("ORB-CIW-14", "nova build-10 on the default branch reads reviewed 1",
            [l for l in lines if "provenance" in l])
    if value('ci_image_provenance_reviewed{app="beacon",tag="build-99999"}') == "0":
        ok("ORB-CIW-15", "a build-99999 pushed from a branch reads unreviewed, naming the tag Flux would deploy")
    else:
        bad("ORB-CIW-15", "a branch build-99999 reads 0", [l for l in lines if "provenance" in l])
    if value('ci_image_provenance_reviewed{app="comet",tag="build-96"}') == "0":
        ok("ORB-CIW-16", "a build no commit-sha tag vouches for reads unreviewed, never assumed fine")
    else:
        bad("ORB-CIW-16", "an untraceable build reads 0", [l for l in lines if "provenance" in l])
    if value('ci_image_provenance_reviewed{app="liftoff",tag="build-4"}') == "0" \
            and value('ci_image_provenance_query_success{app="liftoff"}') == "1":
        ok("ORB-CIW-17", "a commit the repo does not have reads unreviewed, not a blind query")
    else:
        bad("ORB-CIW-17", "an unknown commit reads 0 with query_success 1", [l for l in lines if "provenance" in l])
    almanac_verdict = any(l.startswith('ci_image_provenance_reviewed{app="almanac"') for l in lines)

    # ---- each GitHub call carries the token that can make it ----------------
    # GitHub's package-version list takes only a classic token, and a classic
    # token reads private repos only with the repo scope, which can also push.
    # So the exporter holds two read-only tokens: the classic read:packages one
    # for the package list, the fine-grained one for everything else. Swap them
    # and production goes blind on that half with every unit of logic intact.
    pkg_auth = {a for p, a in StubGitHub.seen if "/packages/container/" in p}
    other_auth = {a for p, a in StubGitHub.seen if "/packages/container/" not in p}
    if pkg_auth == {"Bearer " + STUB_PACKAGES_TOKEN} and other_auth == {"Bearer " + STUB_TOKEN}:
        ok("ORB-CIW-20", "package-version reads carry GITHUB_PACKAGES_TOKEN and every other call GITHUB_TOKEN")
    else:
        bad("ORB-CIW-20", "each call carries its own token",
            "package reads sent %s; other calls sent %s" % (sorted(map(str, pkg_auth)), sorted(map(str, other_auth))))

    # ---- 11. AND THE FAILING PATH: loud, not silent -------------------------
    srv.shutdown()
    srv.server_close()  # refuse at once; a bound but unserved socket costs a 20s timeout per call
    text2, good2 = mod.collect()
    stamps2 = [l for l in text2.splitlines() if l.startswith("ci_last_success_timestamp_seconds{")]
    if good2 == 0 and "ci_watch_query_success 0" in text2:
        ok("ORB-CIW-06", "an unreachable API publishes query_success 0 rather than going silent")
    else:
        bad("ORB-CIW-06", "an unreachable API publishes query_success 0",
            "ok=%s" % good2)

    # ---- 12. and it must NOT keep serving the last good timestamps ---------
    # This is the property ORB-ALERT-PLAT-81 depends on: a blind watcher must
    # withdraw its timestamps, so the estate is told "the alarm cannot see"
    # instead of the unearned claim "the pipeline is dead".
    if not stamps2:
        ok("ORB-CIW-07", "a blind collection withdraws its timestamps instead of freezing them")
    else:
        bad("ORB-CIW-07", "a blind collection withdraws its timestamps",
            "it still published %d timestamp series" % len(stamps2))

    # ---- one unreadable package blinds only its own app; no API blinds all --
    lines2 = text2.splitlines()
    blind_all = all('ci_image_provenance_query_success{app="%s"} 0' % a in lines2 for a in mod.IMAGES) \
        and not any(l.startswith("ci_image_provenance_reviewed{") for l in lines2)
    if value('ci_image_provenance_query_success{app="almanac"}') == "0" and not almanac_verdict \
            and value('ci_image_provenance_query_success{app="nova"}') == "1" and blind_all:
        ok("ORB-CIW-18", "a failed read withdraws only that app's verdict (query_success 0); an unreachable API withdraws all")
    else:
        bad("ORB-CIW-18", "blind provenance is per app and loud",
            "almanac verdict present=%s; after shutdown: %s" % (almanac_verdict,
                                                                [l for l in lines2 if "provenance" in l]))

    # ---- the map covers exactly what Flux auto-deploys -------------------
    import yaml
    docs = [d for d in yaml.safe_load_all(open(AUTOMATION)) if d]
    images = {d["metadata"]["name"]: d["spec"]["image"] for d in docs if d["kind"] == "ImageRepository"}
    policies = {d["metadata"]["name"]: images[d["spec"]["imageRepositoryRef"]["name"]].rsplit("/", 1)[-1]
                for d in docs if d["kind"] == "ImagePolicy"}
    shipped = {app: pkg for app, (pkg, _repo) in mod.IMAGES.items()}
    if policies and policies == shipped:
        ok("ORB-CIW-19", "IMAGES equals the ImagePolicies in clusters/prod/image-automation.yaml, package for package")
    else:
        bad("ORB-CIW-19", "IMAGES matches image-automation.yaml", "policies=%s exporter=%s" % (policies, shipped))

    # ---- 13. no token ever appears anywhere ---------------------------------
    if not any(t in out for t in (STUB_TOKEN, STUB_PACKAGES_TOKEN) for out in (text, text2)):
        ok("ORB-CIW-08", "neither token appears in the metrics output, on either path")
    else:
        bad("ORB-CIW-08", "neither token appears in the metrics output")

    # ---- 14. the HTTP surface is exactly two paths --------------------------
    mod._state["text"] = text
    hsrv = http.server.HTTPServer(("127.0.0.1", 0), mod.Handler)
    hport = hsrv.server_address[1]
    threading.Thread(target=hsrv.serve_forever, daemon=True).start()
    seen = {}
    for p in ("/metrics", "/healthz", "/../etc/passwd", "/debug"):
        try:
            with urllib.request.urlopen("http://127.0.0.1:%d%s" % (hport, p), timeout=5) as r:
                seen[p] = r.status
        except urllib.error.HTTPError as exc:
            seen[p] = exc.code
    hsrv.shutdown()
    if seen.get("/metrics") == 200 and seen.get("/healthz") == 200 \
            and seen.get("/debug") == 404 and seen.get("/../etc/passwd") == 404:
        ok("ORB-CIW-09", "serves /metrics and /healthz, refuses everything else")
    else:
        bad("ORB-CIW-09", "serves only /metrics and /healthz", str(seen))

    return finish()


def finish():
    print("\nci-watch: %d passed, %d failed (of %d cases)"
          % (len(_ran) - len(_bad), len(_bad), EXPECTED_CASES))
    if len(_ran) != EXPECTED_CASES:
        print("INCOMPLETE: %d case(s) ran, expected %d" % (len(_ran), EXPECTED_CASES))
        return 1
    return 1 if _bad else 0


if __name__ == "__main__":
    sys.exit(main())

# Run the test suites that ship with this tree. No cluster needed: the suites
# read the manifests and stub whatever else they touch.
#
#   make test        every tests/*/*/run.sh, run.py, or check.py (when a directory has no runner)
#   make validate    schema-validate the Flux entrypoints (needs the flux CLI + flux-schema plugin)

TEST_SH := $(wildcard tests/*/*/run.sh)
TEST_PY := $(filter-out $(patsubst %.sh,%.py,$(TEST_SH)),$(wildcard tests/*/*/run.py))
TEST_CHECK := $(foreach f,$(wildcard tests/*/*/check.py),$(if $(wildcard $(dir $(f))run.sh $(dir $(f))run.py),,$(f)))

.PHONY: test
test:
	@bash hack/ci/run-suites.sh test \
	  $(foreach f,$(TEST_SH),"bash $(f)") \
	  $(foreach f,$(TEST_PY),"python3 $(f)") \
	  $(foreach f,$(TEST_CHECK),"python3 $(f)")

.PHONY: validate
validate:
	@for d in clusters/prod infrastructure/configs infrastructure/controllers apps apps/tenancy apps/zitadel apps/renovate; do \
	  echo "== $$d"; \
	  flux schema validate "$$d" --schema-location default --schema-location ecosystem \
	    --skip-missing-schemas --skip-json-path 'Secret:/sops' || exit 1; \
	done

# The demo cluster: clusters/local on kind (or Talos in Docker), reconciled by
# Flux with stand-ins for everything that needs a real secret or domain. Needs
# docker, kind (or talosctl), kubectl, flux, jq and curl; no account and no
# secret. It only ever talks to the cluster it creates (scripts/demo/lib.sh).
# See clusters/local/README.md.
#
#   demo         create the cluster and wait until every Kustomization is Ready
#   demo-sync    push local edits (uncommitted too) to the running demo
#   demo-verify  prove the apps, backup, certificate, metrics and policies work
#   demo-status  URLs and credentials
#   demo-down    remove the cluster, the registry and the state
.PHONY: demo demo-sync demo-verify demo-status demo-down
demo:
	@bash scripts/demo/up.sh
demo-sync:
	@bash scripts/demo/sync.sh
demo-verify:
	@bash scripts/demo/verify.sh
demo-status:
	@bash scripts/demo/status.sh
demo-down:
	@bash scripts/demo/down.sh

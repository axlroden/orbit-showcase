# 0010. Repository guards must be able to fail

Status: Accepted

## Context

Most of the safety in this repository is not in Kubernetes. It is in checks that
read the manifests and refuse a change: a policy that names only one address
family, a Secret that is not encrypted, a HelmRelease that is missing a reload
annotation. Those checks are code, and code written against a clean tree has one
characteristic failure: it examines an empty set, finds nothing wrong, and
reports success.

That failure is silent. A glob that no longer matches, a renamed directory or a
renderer that returns nothing all make a guard pass for the wrong reason.

## Decision

- A check that sees nothing to check is fatal, not a pass.
- Every guard has a control: a fixture or a mutation that breaks the thing the
  guard watches and requires the guard to go red, asserting on the specific
  diagnostic rather than on the exit code.
- Guards extract the scripts and fragments under test from the shipping
  manifests instead of keeping a copy, so the test cannot drift from what is
  deployed.
- A suite whose prerequisite is missing reports "not run" and the summary says so.
  A run with a red suite is not a pass with a footnote.
- Case identifiers are never reused, so a failing id means the same thing in
  every log it appears in.
- Tests are grouped by domain under `tests/<domain>/<suite>/`, and a new suite is
  picked up by the Makefile glob by existing.

## Consequences

- Writing a guard costs roughly double: the check and the proof that it can fail.
- The mutation arm is slower than the regular run, so CI runs it nightly rather
  than on every pull request.
- The suites are many and specific. The cost of that is a longer tree; the
  benefit is that each one names the single question it answers.

## Enforced by

- `make test`, through `hack/ci/run-suites.sh`, which prints a per-suite
  verdict and fails on any red suite
- `tests/ci/no-shared-tmp/` and `tests/ci/pipefail-grep-q/` are repository-level
  guards against two recurring ways a test lies

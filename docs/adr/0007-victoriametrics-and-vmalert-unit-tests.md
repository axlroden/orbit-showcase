# 0007. VictoriaMetrics, with every alert rule unit-tested by vmalert

Status: Accepted

## Context

Three small nodes have to run metrics, logs, dashboards and alerting without
that stack becoming the main tenant. Prometheus with its operator stack is
heavier than the platform can spare, and its operator CRDs are another API
surface to keep consistent.

An alert rule has two ways to fail quietly. It can fail to parse, in which case
the group stops evaluating. Or it can parse and be unable to fire: a threshold
above the lookback window, or a selector that matches a series that no longer
exists. Neither shows up until the incident the rule was written for.

## Decision

- Use VictoriaMetrics (single-node), vmalert, Alertmanager, Grafana and Loki.
  Rules are plain files in the repository, not operator CRDs.
- Every rule group that matters has a `vmalert-tool` unit test with a modelled
  input series and the expected alert. Two suites own two different questions:
  one asks whether the whole rules file parses, including groups without tests
  yet; the other asks whether a rule fires when it should, for modelled groups.
- Tests run the `vmalert-tool-prod` binary that CI installs at a pinned
  version,
  so a rule is tested with the evaluator that ships rather than a developer's
  local build.
- Where a suite cannot run because a prerequisite is missing, it reports that it
  did not run. It never reports a pass.

## Consequences

- An alert change that cannot fire fails in the pull request.
- Writing the input series for a unit test costs more than writing the rule. That
  cost is accepted for rules that page someone.
- Single-node VictoriaMetrics has no horizontal scaling story; the platform is
  far from needing one, and the data is re-creatable from scrapes.

## Enforced by

- `infrastructure/controllers/monitoring/`

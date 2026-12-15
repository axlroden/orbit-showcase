#!/usr/bin/env bash
# What to read when the demo does not come up. CI runs this on failure.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
guard_local
say "flux get all"; F get all -A 2>&1 | head -80
say "not-ready pods"; K get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded 2>&1 | head -40
say "warning events"; K get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -40
say "helmreleases"; K get helmreleases -A -o wide 2>&1 | head -30

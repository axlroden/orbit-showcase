#!/usr/bin/env bash
# Wrapper so this suite is invoked the same way as every other one here.
set -uo pipefail
exec python3 "$(dirname "${BASH_SOURCE[0]}")/run.py"

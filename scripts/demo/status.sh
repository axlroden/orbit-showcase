#!/usr/bin/env bash
# make demo-status: where to point a browser, and the demo credentials.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
guard_local
F get kustomizations
cat <<EOT

Reference apps (self-signed certificate: accept the warning, or curl -k):
  web      https://web.demo.localhost:8443     http://web.demo.localhost:8080
  notes    https://notes.demo.localhost:8443/notes
  grafana  https://grafana.demo.localhost:8443  (admin / demo-admin-password)

Use kubectl on this cluster only:  export KUBECONFIG=$KUBECONFIG
Check everything works:         make demo-verify
Push local edits:               make demo-sync
Remove it all:                  make demo-down
EOT

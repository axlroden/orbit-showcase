#!/usr/bin/env bash
# Render the demo cluster at the pull request's base and head and write the
# difference as Markdown, for a pull request comment. No cluster is needed:
# flate (https://github.com/home-operations/flate) renders Kustomizations and
# HelmReleases offline, charts included, so a chart bump shows the Deployment
# fields it changes and not just a version number.
#
#   scripts/demo/pr-diff.sh <base-ref> <output.md>
#
# Secrets are left out by flate by default, so nothing here can print a value.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$DEMO_ROOT"
need flate git

base="${1:?usage: pr-diff.sh <base-ref> <output.md>}"
out="${2:?usage: pr-diff.sh <base-ref> <output.md>}"
marker='<!-- orbit-demo-diff -->'
limit=60000   # GitHub rejects a comment over 65536 characters

emit() { { echo "$marker"; echo "### Demo cluster: rendered-manifest diff"; echo; cat; } > "$out"; }

# The first pull request that adds clusters/local has nothing to compare with.
if ! git cat-file -e "$base:clusters/local/kustomization.yaml" 2>/dev/null; then
  emit <<'EOT'
`clusters/local` does not exist at the base commit, so there is no earlier render to compare with. Later pull requests get a diff here.
EOT
  exit 0
fi

diff_file="$(mktemp)"
trap 'rm -f "$diff_file"' EXIT
# Start at the bootstrap objects, not clusters/local: the OCIRepository the
# --source-root names is defined only in flux-system/sync.yaml, which
# clusters/local/kustomization.yaml does not list, so a render from there finds
# no source to map and flate exits with "did not match a source".
if ! flate diff --base "$base" --path clusters/local/flux-system --source-root flux-system/orbit-demo=. \
      --output github --no-progress >"$diff_file" 2>"$diff_file.err"; then
  emit <<EOT
flate could not render the demo cluster:

\`\`\`
$(tail -n 40 "$diff_file.err")
\`\`\`
EOT
  rm -f "$diff_file.err"
  exit 1
fi
rm -f "$diff_file.err"

if [ ! -s "$diff_file" ]; then
  emit <<'EOT'
No change to what the demo cluster renders. Docs, tests and production-only files change nothing here.
EOT
  exit 0
fi

body="$(head -c "$limit" "$diff_file")"
note=""
[ "$(wc -c <"$diff_file")" -gt "$limit" ] && note=$'\n\n_Truncated: the full diff is in the workflow run._'
emit <<EOT
Rendered with \`flate diff\` against \`$base\`: Kustomizations and HelmReleases, charts included, Secrets omitted.

\`\`\`diff
$body
\`\`\`$note
EOT

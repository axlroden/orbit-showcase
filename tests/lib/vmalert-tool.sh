# Single source of truth for locating vmalert-tool-prod. Source it, then call
# resolve_vmalert_tool: on success TOOL holds the binary and VMALERT_TOOL is
# exported; on failure it returns 1 and the CALLER decides what that means.
#
# Shared so every harness that needs the binary resolves it the same way
# (~/ci-tools included), and exported so a harness that invokes another hands
# down the binary it resolved. Whether a missing tool is a SKIP (exit 77 via
# tests/lib/not-runnable.sh) or a failure is the caller's decision.
resolve_vmalert_tool() {
  if [ -n "${VMALERT_TOOL:-}" ]; then
    # An explicit request wins even if it is wrong: silently substituting a
    # different binary for the one someone named is how a run reports on
    # something other than what was asked for.
    TOOL="$VMALERT_TOOL"
  elif command -v vmalert-tool-prod >/dev/null 2>&1; then
    TOOL=vmalert-tool-prod
  elif [ -x "$HOME/ci-tools/vmalert-tool-prod" ]; then
    TOOL="$HOME/ci-tools/vmalert-tool-prod"
  else
    return 1
  fi
  export VMALERT_TOOL="$TOOL"
  return 0
}

# Printed by whichever caller hit the miss, so the message says the same thing
# everywhere instead of three harnesses describing one condition three ways.
# Keep this to what is true now: CI installs the tool via
# the unpublished install-vmalert-tool.sh in every leg of validate.yml's `suites`
# job, and a NOT RUN there fails the leg. It once said CI did not
# install it at all, which stopped being true when the tool came back.
vmalert_tool_install_hint() {
  echo "vmalert-tool-prod is not on PATH and is not in ~/ci-tools."
  echo "This is a MISSING TOOL, not a failing rule - nothing was tested."
  echo "CI installs it (validate.yml suites). To run it here:"
  echo
  echo "  bash the unpublished install-vmalert-tool.sh"
  echo
  echo "That fetches the pinned version into ~/ci-tools and verifies both the"
  echo "tarball and the extracted binary against checksums. Or point"
  echo "VMALERT_TOOL at an existing binary."
}

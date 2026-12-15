# The ONE way a suite says "I could not run". Sourced, not executed.
#
# WHY A HELPER AND NOT A LINE PER SUITE. A vmalert harness once shipped a
# skip that printed "Not-runnable, not passed." and then `exit 0` - the sentence
# and the exit code said opposite things, and the only half any machine reads
# was the wrong one. Nothing could have caught that, because the two halves were
# written independently four lines apart and both looked right on their own.
# Here they are ONE call: you cannot get the message without the code or the
# code without the message, so they cannot drift apart again.
#
# 77 is the exit code, not 0 and not 1. It is autoconf/automake's long-standing
# SKIP convention rather than a number invented here, and it is reserved: no
# suite in this repo returns 77 for anything else. hack/ci/run-suites.sh reads
# it as a THIRD verdict - counted separately from passed, printed as NOT RUN in
# the summary, and deliberately NOT a failure, because a laptop without docker
# must be able to report honestly instead of either lying green or breaking the
# gate for everyone.

NOT_RUNNABLE_RC=77

# not_runnable <label> <reason> [<extra detail block>...]
# Prints the standard announcement and EXITS. Never returns.
not_runnable() {
  local label="$1" reason="$2"; shift 2
  echo "== $label: NOT RUN - $reason"
  local extra
  for extra in "$@"; do
    [ -n "$extra" ] && printf '%s\n' "$extra" | sed 's/^/   /'
  done
  echo "   This is 'not-runnable', not 'passed' - it is counted separately by"
  echo "   hack/ci/run-suites.sh and is not a verdict on the tree."
  exit "$NOT_RUNNABLE_RC"
}

# no_verdict <label> <reason> [<extra detail block>...]
# Same code, different sentence: for a suite that DID run but could not reach a
# verdict on everything it was asked - a partial assessment. "Not run" would be
# wrong for it and "passed" would be worse, because the half it could not judge
# is exactly the half a reader would assume it had. The runner has one bucket
# for both (NOT RUN in the summary); this keeps the suite's own line honest
# about which of the two it is. Also exits. Never returns.
no_verdict() {
  local label="$1" reason="$2"; shift 2
  echo "== $label: NO VERDICT - $reason" >&2
  local extra
  for extra in "$@"; do
    [ -n "$extra" ] && printf '%s\n' "$extra" | sed 's/^/   /' >&2
  done
  echo "   Reported as NOT RUN rather than passed: this run does not answer the" >&2
  echo "   question this suite exists to answer." >&2
  exit "$NOT_RUNNABLE_RC"
}

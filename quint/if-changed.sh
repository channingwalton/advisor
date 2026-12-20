#!/usr/bin/env bash
# Runs check.sh or generate-traces.sh only when its result can change.
#
# The seed is fixed, so the result of each script depends only on the specs,
# the scripts, the settings and the versions of Quint and jq. This script
# makes a key from those. When a run passes, it keeps the key in
# build/quint-stamps/. The next run with the same key does nothing. `traces`
# also runs when a manifest is missing.
#
# The script always runs when FORCE=1, when OUT is set (a live run writes
# its own corpus), and when QUINT_REPORT is set (the report needs the output
# of each run). The commit check uses this script; `mise run quint-check`
# and `mise run quint-traces` always run. CI has the same rule, with the
# cache of GitHub Actions (.github/workflows/ci.yml).
#
# Usage: if-changed.sh check|traces
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")"
# shellcheck source=settings.sh
source settings.sh

case ${1-} in
check)
  command=(bash check.sh)
  needs=()
  ;;
traces)
  command=(bash generate-traces.sh)
  needs=(../App/Tests/Traces/manifest.txt ../sidecar/test/traces/manifest.txt)
  ;;
*)
  echo 'Usage: if-changed.sh check|traces' >&2
  exit 2
  ;;
esac

# digest: the SHA-256 of the input, with the tool that the system has.
digest() {
  if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1
}

key=$(
  {
    quint --version
    jq --version
    echo "$MISS_CHANCE $SEED $SIMULATION_SAMPLES $SIMULATION_STEPS"
    echo "$TRACE_STEPS $RATE_SAMPLES $MIN_TRACES $MAX_TRACES ${CHECK_REPLAY_COVERAGE-}"
    for f in *.qnt *.sh; do
      echo "$f"
      cat "$f"
    done
  } | digest
)

stamp=../build/quint-stamps/$1
run=false
if [[ ${FORCE-} == 1 || -n ${OUT-} || -n ${QUINT_REPORT-} ]]; then run=true; fi
if [[ ! -f $stamp || $(<"$stamp") != "$key" ]]; then run=true; fi
for f in ${needs[@]+"${needs[@]}"}; do
  if [[ ! -s $f ]]; then run=true; fi
done

if ! $run; then
  echo "Quint $1: no change to the specs, the scripts, the settings or the tools since the last run that passed. FORCE=1 runs it."
  exit 0
fi
rm -f "$stamp"
"${command[@]}"
mkdir -p "$(dirname "$stamp")"
echo "$key" >"$stamp"

#!/usr/bin/env bash
# Replays a new trace corpus without a change to the fixed traces: the seed
# comes from QUINT_SEED, or is random. The script prints the seed, and on a
# failure the command that repeats the run. Passed or failed, it adds the
# line `SEED<tab>YYYY-MM-DD HH:MM<tab>passed|failed` to live-runs.tsv in the
# report folder (QUINT_REPORT, by default build/quint-report), for report.mjs.
# `mise run quint-live-test` runs this script.
set -euo pipefail
cd "$(dirname "$0")/.."

seed=${QUINT_SEED:-$(od -An -N4 -tu4 /dev/urandom | tr -d '[:space:]')}
report=${QUINT_REPORT:-$PWD/build/quint-report}
# The report shows the fixed corpus, so a live run keeps no Quint output there.
unset QUINT_REPORT
out=$(mktemp -d "${TMPDIR:-/tmp}/advisor-quint.XXXXXX")
trap 'rm -rf "$out"' EXIT
echo "Quint live replay seed: $seed"
result=passed
if ! SEED="$seed" OUT="$out" CHECK_REPLAY_COVERAGE=0 bash quint/generate-traces.sh ||
   ! QUINT_TRACES="$out" mise run quint-replay; then
  result=failed
fi
mkdir -p "$report"
printf '%s\t%s\t%s\n' "$seed" "$(date -u '+%Y-%m-%d %H:%M')" "$result" >>"$report/live-runs.tsv"
if [[ $result == failed ]]; then
  printf 'Repeat with: QUINT_SEED=%q mise run quint-live-test\n' "$seed" >&2
  exit 1
fi

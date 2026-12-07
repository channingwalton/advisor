#!/usr/bin/env bash
# Explore a new trace corpus without changing the fixed traces.
set -euo pipefail
cd "$(dirname "$0")/.."

seed=${QUINT_SEED:-$(od -An -N4 -tu4 /dev/urandom | tr -d '[:space:]')}
out=$(mktemp -d "${TMPDIR:-/tmp}/advisor-quint.XXXXXX")
trap 'rm -rf "$out"' EXIT
echo "Quint live replay seed: $seed"
if ! SEED="$seed" OUT="$out" CHECK_REPLAY_COVERAGE=0 bash quint/generate-traces.sh ||
   ! QUINT_TRACES="$out" mise run quint-replay; then
  printf 'Repeat with: QUINT_SEED=%q mise run quint-live-test\n' "$seed" >&2
  exit 1
fi

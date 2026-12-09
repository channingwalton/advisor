#!/usr/bin/env bash
# Usage: bash verify-replay.sh MANIFEST TEST_COMMAND [ARGS...]
# The replay driver records one file per successful trace, under the receipt
# directory, named from the trace's path relative to the manifest directory.
#
# When QUINT_REPORT names a folder, the script keeps there, for report.mjs,
# the traces that the replay expects and the traces that it replayed.
# QUINT_REPORT_SIDE (app or sidecar) names the side of the manifest: it goes
# in front of each path and in the names of the two lists, so that the two
# sides keep separate lists.
set -euo pipefail
[[ $# -ge 2 ]] || { echo 'Usage: verify-replay.sh MANIFEST TEST_COMMAND [ARGS...]' >&2; exit 2; }
manifest=$1
shift
[[ -s $manifest ]] || { echo "Missing or empty replay manifest: $manifest" >&2; exit 1; }
QUINT_REPLAY_ROOT=$(cd "$(dirname "$manifest")" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/quint-receipts.XXXXXX")
trap 'rm -rf "$work"' EXIT
QUINT_RECEIPTS="$work/replayed"
mkdir "$QUINT_RECEIPTS"
export QUINT_REPLAY_ROOT QUINT_RECEIPTS
LC_ALL=C sort "$manifest" > "$work/expected"
side=${QUINT_REPORT_SIDE:+.$QUINT_REPORT_SIDE}
prefix=${QUINT_REPORT_SIDE:+$QUINT_REPORT_SIDE/}
# For report.mjs: the traces that the replay expects, and below, the traces
# that it replayed. A failed run leaves no list of replayed traces.
if [[ -n ${QUINT_REPORT-} ]]; then
  mkdir -p "$QUINT_REPORT"
  sed "s|^|$prefix|" "$work/expected" > "$QUINT_REPORT/expected$side.txt"
  rm -f "$QUINT_REPORT/replayed$side.txt"
fi
"$@"
(cd "$QUINT_RECEIPTS" && find . -type f | sed 's|^\./||' | LC_ALL=C sort) > "$work/actual"
if [[ -n ${QUINT_REPORT-} ]]; then sed "s|^|$prefix|" "$work/actual" > "$QUINT_REPORT/replayed$side.txt"; fi
if ! diff -u -L 'expected traces' -L 'replayed traces' "$work/expected" "$work/actual"; then
  echo 'Quint replay receipts do not match the manifest' >&2
  exit 1
fi
echo "Verified $(wc -l < "$work/actual" | tr -d ' ') Quint replay receipts"

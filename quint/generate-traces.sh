#!/usr/bin/env bash
# Writes the Quint traces that the trace-replay tests read:
#   sidecar/test/traces/<Spec>/  (node --test, sidecar/src/*.trace.test.ts)
#   App/Tests/Traces/<Spec>/     (swift test, App/Tests/AdvisorTests/*TraceTests.swift)
#
# Git ignores the traces. Run it before a plain `npm test` or `swift test`, and
# after a change to a replayed spec; the commit check and CI run it before
# their tests. The fixed corpus checks invariants and observation coverage.
# Live replay uses SEED and an absolute OUT, with separate app/sidecar folders.
# CHECK_REPLAY_COVERAGE=0 disables random coverage enforcement for live replay.
# `mise run quint-traces` runs this script.
#
# Usage: generate-traces.sh [SPEC...]   (no SPEC: every replayed spec)
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")"

TRACES=${TRACES:-20}
STEPS=${STEPS:-40}
SEED=${SEED:-1}
ONLY=("$@")
generated=()

selected() {
  local spec
  [[ ${#ONLY[@]} == 0 ]] && return 0
  for spec in "${ONLY[@]}"; do
    [[ $spec == "$1" ]] && return 0
  done
  return 1
}

fail() {
  local dir=$1
  shift
  rm -rf "$dir"
  echo "FAIL: $*" >&2
  exit 1
}

strip_metadata() {
  local f
  for f in "$1"/*.itf.json; do
    jq -c 'del(."#meta".description, ."#meta".timestamp)' "$f" >"$f.tmp"
    mv "$f.tmp" "$f"
    generated+=("$f")
  done
}

write_manifest() {
  local root=$1 file
  for file in "${generated[@]}"; do
    if [[ $file == "$root/"* ]]; then printf '%s\n' "${file#"$root/"}"; fi
  done | LC_ALL=C sort > "$root/manifest.txt.tmp"
  mv "$root/manifest.txt.tmp" "$root/manifest.txt"
}

# generate FILE MODULE FOLDER [TRACES] [STEPS] [OBSERVATION COVERED BY SCENARIO]
generate() {
  local file=$1 main=$2 dir=$3 n=${4:-$TRACES} steps=${5:-$STEPS} scenario=${6:-}
  local out counts missed min initial
  selected "${file%.qnt}" || return 0
  rm -rf "$dir"
  mkdir -p "$dir"
  out=$(quint run "$file" --main="$main" --mbt --seed="$SEED" \
    --max-steps="$steps" --max-samples="$n" --n-traces="$n" \
    --out-itf="$dir/trace_{seq}.itf.json" 2>&1) || { echo "$out" >&2; fail "$dir" "$main: quint run failed"; }
  grep -q '^Checked invariants: .' <<<"$out" || fail "$dir" "$main: no invariant was checked"
  counts=$(awk '$2 == "was" && $3 == "observed" && $4 == "in" && $5 ~ /^[0-9]+$/ { print $1, $5 }' <<<"$out")
  [[ -n $counts ]] || fail "$dir" "$main: no observation was counted"
  min=$(sed -n 's/^Trace length statistics:.*min=\([0-9][0-9]*\).*/\1/p' <<<"$out")
  [[ $min == "$((steps + 1))" ]] || fail "$dir" "$main: shortest replay has ${min:-an unknown number of} states, expected $((steps + 1))"
  initial=$(quint run "$file" --main="$main" --seed="$SEED" --max-steps=0 --max-samples=100 2>&1) || {
    echo "$initial" >&2; fail "$dir" "$main: initial state check failed"
  }
  missed=$(awk '$2 == "was" && $3 == "observed" && $4 == "in" && $5 > 0 { printf " %s", $1 }' <<<"$initial")
  [[ -z $missed ]] || fail "$dir" "$main: observations true in state 0:$missed"
  if [[ -n $scenario ]]; then
    awk -v name="$scenario" '$1 == name { found = 1 } END { exit !found }' <<<"$counts" ||
      fail "$dir" "$main: unknown observation $scenario"
  fi
  if [[ ${CHECK_REPLAY_COVERAGE:-1} != 0 ]]; then
    missed=$(awk -v scenario="$scenario" '$1 != scenario && $2 == 0 { printf " %s", $1 }' <<<"$counts")
    [[ -z $missed ]] || fail "$dir" "$main: replay traces miss observations:$missed"
  fi
  if [[ ${VERBOSE:-0} == 1 ]]; then grep 'was observed in' <<<"$out"; fi
  set -- "$dir"/trace_*.itf.json
  [[ $# == "$n" ]] || fail "$dir" "$main: expected $n traces, got $#"
  strip_metadata "$dir"
  echo "Wrote $n traces to $dir"
}

generate_quit_scenario() {
  local dir=$1 test=quitSavesTheTailFinalsTest out
  rm -rf "$dir"
  mkdir -p "$dir"
  out=$(quint test RecordingClose_test.qnt --main=RecordingCloseScenario_test --seed=1 \
    --match="^$test$" --out-itf="$dir/{test}.itf.json" 2>&1) || {
      echo "$out" >&2; fail "$dir" "Quint scenario $test failed"
    }
  jq -e 'any(.states[]; any(to_entries[];
    (.key | endswith("::lastCall") or . == "lastCall") and (.value.tag? == "QuitCloseDoneCall")))' \
    "$dir/$test.itf.json" >/dev/null || fail "$dir" "$test has no quitCloseDone call to replay"
  bash verify-witness.sh RecordingClose_test.qnt RecordingCloseScenario_test "$test" \
    quitCloseReturned "$dir/$test.itf.json" 1 || fail "$dir" "$test does not cover quitCloseReturned"
  strip_metadata "$dir"
  echo "Wrote $test to $dir (covers quitCloseReturned)"
}

if [[ -n ${OUT:-} ]]; then
  [[ $OUT == /* ]] || { echo 'OUT must be an absolute path' >&2; exit 1; }
  APP="$OUT/app"
  SIDECAR="$OUT/sidecar"
else
  APP=../App/Tests/Traces
  SIDECAR=../sidecar/test/traces
fi
rm -f "$APP/manifest.txt" "$SIDECAR/manifest.txt"

generate AsyncQueue.qnt AsyncQueueSmall "$SIDECAR/AsyncQueue"
generate Transcript.qnt TranscriptSmall "$SIDECAR/Transcript"
generate LanePool.qnt LanePoolSmall "$SIDECAR/LanePool"
generate QueryLanes.qnt QueryLanesSmall "$SIDECAR/QueryLanes"
generate ClassifierSession.qnt ClassifierSessionSmall "$SIDECAR/ClassifierSession"
# AutoPipeline gets more and longer runs: a given-up window needs three
# failed passes in one session.
generate AutoPipeline.qnt AutoPipelineReplay "$SIDECAR/AutoPipeline" $((TRACES * 2)) $((STEPS * 3 / 2))

generate WriteDebounce.qnt WriteDebounceSmall "$APP/WriteDebounce"
generate RestartBudget.qnt RestartBudgetSmall "$APP/RestartBudget"
generate StallDetector.qnt StallDetectorReplay "$APP/StallDetector"
generate DocumentRequestHandlers.qnt DocumentRequestHandlersSmall "$APP/DocumentRequestHandlers"
generate TranscriptAutoScroll.qnt TranscriptAutoScrollSmall "$APP/TranscriptAutoScroll"
generate RecordingControl.qnt RecordingControlGuarded "$APP/RecordingControl"
generate SessionWriter.qnt SessionWriterGuarded "$APP/SessionWriter"
# A healthy close during ⌘Q has a named scenario. The remaining observations
# must be reached in random replay. A close and ⌘Q are rare in this instance.
if selected RecordingClose; then
  generate_quit_scenario "$APP/RecordingClose-scenarios"
  generate RecordingClose.qnt RecordingCloseReplay "$APP/RecordingClose" \
    $((TRACES * 2)) $((STEPS * 3 / 2)) quitCloseReturned
fi

# A partial generation is for inspecting one spec. Only a complete run can
# publish the manifests that the build uses.
if [[ ${#ONLY[@]} == 0 ]]; then
  write_manifest "$APP"
  write_manifest "$SIDECAR"
fi

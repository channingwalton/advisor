#!/usr/bin/env bash
# Writes the Quint traces that the trace-replay tests read:
#   sidecar/test/traces/<Spec>/  (node --test, sidecar/src/*.trace.test.ts)
#   App/Tests/Traces/<Spec>/     (swift test, App/Tests/AdvisorTests/*TraceTests.swift)
#
# Git ignores the traces. Run it before a plain `npm test` or `swift test`, and
# after a change to a replayed spec; the commit check and CI run it before
# their tests. The seed is fixed, so the same spec gives the same traces.
# Quint checks every invariant of the instance while it writes the traces, so a
# spec that breaks an invariant gives no traces.
# `mise run quint-traces` runs this script.
#
# Usage: generate-traces.sh [SPEC...]   (no SPEC: every replayed spec)
set -euo pipefail
cd "$(dirname "$0")"

TRACES=${TRACES:-20}
STEPS=${STEPS:-40}
ONLY=("$@")

# generate FILE MODULE FOLDER [TRACES] [STEPS]
generate() {
  local file=$1 main=$2 dir=$3 n=${4:-$TRACES} steps=${5:-$STEPS} out
  if [ ${#ONLY[@]} -gt 0 ] && [[ ! " ${ONLY[*]} " == *" ${file%.qnt} "* ]]; then return; fi
  rm -rf "$dir"
  mkdir -p "$dir"
  out=$(quint run "$file" --main="$main" --mbt --seed=1 \
    --max-steps="$steps" --max-samples="$n" --n-traces="$n" \
    --out-itf="$dir/trace_{seq}.itf.json" 2>&1) || { echo "$out" >&2; exit 1; }
  # Remove the creation time, so that a file changes only when its trace does.
  for f in "$dir"/*.itf.json; do
    jq -c 'del(."#meta".description, ."#meta".timestamp)' "$f" >"$f.tmp"
    mv "$f.tmp" "$f"
  done
  echo "Wrote $(find "$dir" -name '*.itf.json' | wc -l | tr -d ' ') traces to $dir"
}

SIDECAR=../sidecar/test/traces
generate AsyncQueue.qnt AsyncQueueSmall "$SIDECAR/AsyncQueue"
generate Transcript.qnt TranscriptSmall "$SIDECAR/Transcript"
generate LanePool.qnt LanePoolSmall "$SIDECAR/LanePool"
generate QueryLanes.qnt QueryLanesSmall "$SIDECAR/QueryLanes"
generate ClassifierSession.qnt ClassifierSessionSmall "$SIDECAR/ClassifierSession"
# AutoPipeline gets more and longer runs: a given-up window needs three
# failed passes in one session.
generate AutoPipeline.qnt AutoPipelineReplay "$SIDECAR/AutoPipeline" $((TRACES * 2)) $((STEPS * 3 / 2))

APP=../App/Tests/Traces
generate WriteDebounce.qnt WriteDebounceSmall "$APP/WriteDebounce"
generate RestartBudget.qnt RestartBudgetSmall "$APP/RestartBudget"
generate StallDetector.qnt StallDetectorReplay "$APP/StallDetector"
generate DocumentRequestHandlers.qnt DocumentRequestHandlersSmall "$APP/DocumentRequestHandlers"
generate TranscriptAutoScroll.qnt TranscriptAutoScrollSmall "$APP/TranscriptAutoScroll"
generate RecordingControl.qnt RecordingControlGuarded "$APP/RecordingControl"
generate SessionWriter.qnt SessionWriterGuarded "$APP/SessionWriter"
# RecordingClose gets more and longer runs, in an instance where a close
# and ⌘Q are rare.
generate RecordingClose.qnt RecordingCloseReplay "$APP/RecordingClose" $((TRACES * 2)) $((STEPS * 3 / 2))

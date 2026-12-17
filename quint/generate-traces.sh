#!/usr/bin/env bash
# Writes the Quint traces that the replay suites read, in the Informal Trace
# Format (ITF):
#   app/<Spec>      App/Tests/Traces/<Spec>/     (swift test, App/Tests/AdvisorTests/*TraceTests.swift)
#   sidecar/<Spec>  sidecar/test/traces/<Spec>/  (node --test, sidecar/src/*.trace.test.ts)
# Each side has its own root and its own manifest.txt. A live run sets OUT to
# an absolute temporary folder, and the roots are then OUT/app and
# OUT/sidecar, which the replay suites read through QUINT_TRACES.
#
# - A `generate` line writes random traces of an instance with
#   `quint run --mbt`. First, a rate run of RATE_SAMPLES random runs measures
#   how often the runs reach each observation that the line does not map to
#   a scenario. From these rates, the script calculates the number of traces
#   that meets the miss chance, and writes that number, but not fewer than
#   MIN_TRACES. It fails when MAX_TRACES traces do not meet the miss chance:
#   raise the weight of the branch of the rarest observation, or name a
#   scenario that exercises it, using OBSERVATION=FOLDER/TEST. Generate that
#   scenario earlier in this invocation. Quint checks every invariant while
#   it writes the traces, so the script fails when a spec breaks an
#   invariant. The script also fails when an observation is reached in none
#   of the written traces: the replay then misses that state. A line can set
#   its own trace length: `TRACE_STEPS=60 generate ...`.
# - A `scenarios` line writes one trace for each scenario test of a test
#   module with `quint test`. These traces record no actions, so the replay
#   reads each action from the `lastCall` variable of the spec. The script
#   fails when a selected scenario is missing or has no calls. An unselected
#   test with no calls is left out of the replay.
#
# When the script fails for an instance, it deletes the traces of that
# instance, so that no rejected trace stays in the folder.
#
# settings.sh holds the miss chance, the seed and the numbers of runs and
# traces. The seed is fixed, so the same specs give the same rates, counts
# and traces. A live run sets SEED to a random value and OUT to a temporary
# folder. Set CHECK_REPLAY_COVERAGE=0 for live exploration only: a line over
# the miss chance then writes MAX_TRACES traces, and a trace set that misses
# an observation passes. The fixed corpus must still pass with coverage
# enabled. VERBOSE=1 prints the random coverage.
#
# When QUINT_REPORT names a folder, the script keeps the output of each Quint
# run there, for report.mjs.
#
# Git ignores the traces. Run this script before a plain `npm test` or
# `swift test`, and after a change to a replayed spec; the commit check and
# CI run it before their tests. `mise run quint-traces` runs it.
#
# Usage: generate-traces.sh [SPEC...]   (no SPEC: every replayed spec)
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")"
# shellcheck source=settings.sh
source settings.sh

if [[ -n ${OUT-} ]]; then
  [[ $OUT == /* ]] || { echo 'FAIL: OUT must be an absolute path'; exit 1; }
  APP_ROOT=$OUT/app
  SIDECAR_ROOT=$OUT/sidecar
else
  APP_ROOT=../App/Tests/Traces
  SIDECAR_ROOT=../sidecar/test/traces
fi
CHECK_REPLAY_COVERAGE=${CHECK_REPLAY_COVERAGE:-1}
ONLY=("$@")
written_scenarios=()
scenario_files=()
scenario_modules=()
generated=()
if (( MIN_TRACES > MAX_TRACES )); then
  echo "FAIL: MIN_TRACES ($MIN_TRACES) is more than MAX_TRACES ($MAX_TRACES)"
  exit 1
fi
# A partial or failed run leaves no manifest, so the build cannot use it.
rm -f "$APP_ROOT/manifest.txt" "$SIDECAR_ROOT/manifest.txt"

# keep NAME: when QUINT_REPORT names a folder, keep the input there as NAME,
# for report.mjs.
keep() {
  if [[ -n ${QUINT_REPORT-} ]]; then
    mkdir -p "$QUINT_REPORT"
    cat >"$QUINT_REPORT/$1"
  else
    cat >/dev/null
  fi
}

if [[ -n ${QUINT_REPORT-} ]]; then rm -f "$QUINT_REPORT"/{generate,scenarios,rates}.*.txt; fi

# fail FOLDER MESSAGE: delete the traces in FOLDER, then stop.
fail() {
  rm -rf "$1"
  echo "FAIL: $2"
  exit 1
}

# selected SPEC: no SPEC was named, or SPEC was.
selected() {
  local spec
  [[ ${#ONLY[@]} == 0 ]] && return 0
  for spec in "${ONLY[@]}"; do
    [[ $spec == "$1" ]] && return 0
  done
  return 1
}

# where FOLDER: the folder on disk of the trace folder FOLDER (app/... or sidecar/...).
where() {
  case $1 in
  app/*) echo "$APP_ROOT/${1#app/}" ;;
  sidecar/*) echo "$SIDECAR_ROOT/${1#sidecar/}" ;;
  *) echo "FAIL: $1: a trace folder starts with app/ or sidecar/" >&2; return 1 ;;
  esac
}

# strip FOLDER: remove the creation time, so that a file changes only when
# its trace does.
strip() {
  local folder=$1 dir f
  dir=$(where "$folder")
  for f in "$dir"/*.itf.json; do
    jq -c 'del(."#meta".description, ."#meta".timestamp)' "$f" >"$f.tmp"
    mv "$f.tmp" "$f"
    generated+=("$folder/${f##*/}")
  done
}

# write_manifest SIDE: list the traces of SIDE (app or sidecar) in the
# manifest of its root, by path relative to that root.
write_manifest() {
  local side=$1 root entry entries=()
  case $side in
  app) root=$APP_ROOT ;;
  sidecar) root=$SIDECAR_ROOT ;;
  esac
  for entry in ${generated[@]+"${generated[@]}"}; do
    if [[ $entry == "$side/"* ]]; then entries+=("${entry#"$side/"}"); fi
  done
  [[ -n ${entries[*]-} ]] || { echo "FAIL: no $side replay traces were generated"; exit 1; }
  printf '%s\n' "${entries[@]}" | LC_ALL=C sort >"$root/manifest.txt.tmp"
  mv "$root/manifest.txt.tmp" "$root/manifest.txt"
}

# observed: the lines `NAME COUNT` of the observations in the output of a
# Quint run.
observed() {
  awk '$2 == "was" && $3 == "observed" && $4 == "in" && $5 ~ /^[0-9]+$/ { print $1, $5 }'
}

# generate FILE MODULE FOLDER [OBSERVATION=FOLDER/TEST ...]
generate() {
  local file=$1 main=$2 folder=$3 dir steps=$TRACE_STEPS output traces line needed status=ok
  local counts name count assignment scenario i min initial found mappings
  local -a missing=()
  selected "${file%.qnt}" || return 0
  dir=$(where "$folder") || exit 1
  shift 3
  mappings="$*"
  for assignment in "$@"; do
    [[ $assignment == *=* ]] || fail "$dir" "$main: expected OBSERVATION=FOLDER/TEST, got $assignment"
  done
  # The rate run: how often the random runs reach each observation that no
  # scenario covers, and from that, the number of traces to write.
  if ! output=$(quint run "$file" --main="$main" --seed="$SEED" \
    --max-steps="$steps" --max-samples="$RATE_SAMPLES" 2>&1); then
    echo "$output"
    fail "$dir" "$main: quint run of the rate run failed"
  fi
  counts=$(observed <<<"$output")
  for assignment in "$@"; do
    counts=$(awk -v name="${assignment%%=*}" '$1 != name' <<<"$counts")
  done
  if line=$(bash miss-chance.sh "$RATE_SAMPLES" "$MAX_TRACES" <<<"$counts"); then
    needed=$(sed -n 's/.* \([0-9][0-9]*\) traces meet it.*/\1/p' <<<"$line")
    traces=$(( ${needed:-0} > MIN_TRACES ? ${needed:-0} : MIN_TRACES ))
    line=$(bash miss-chance.sh "$RATE_SAMPLES" "$traces" <<<"$counts")
  else
    status=over
    traces=$MAX_TRACES
  fi
  printf '# rates %s %s %s %s\n%s\n' "$file" "$main" "$traces" "$status" "$line" | keep "rates.$main.txt"
  if [[ $status == over && $CHECK_REPLAY_COVERAGE != 0 ]]; then
    fail "$dir" "$main: over the miss chance with MAX_TRACES traces: $line. Raise the weight of the branch of the rarest observation, or map that observation to a scenario."
  fi
  echo "$main: $line"
  # Delete the old traces: a smaller run leaves old files with higher numbers.
  rm -rf "$dir"
  mkdir -p "$dir"
  if ! output=$(quint run "$file" --main="$main" --mbt --seed="$SEED" \
    --max-steps="$steps" --max-samples="$traces" --n-traces="$traces" \
    --out-itf="$dir/trace_{seq}.itf.json" 2>&1); then
    echo "$output"
    fail "$dir" "$main: quint run failed"
  fi
  grep -q '^Checked invariants: .\{1,\}' <<<"$output" || fail "$dir" "$main: no invariant was checked"
  counts=$(observed <<<"$output")
  [ -n "$counts" ] || fail "$dir" "$main: no observation was counted"
  min=$(sed -n 's/^Trace length statistics:.*min=\([0-9][0-9]*\).*/\1/p' <<<"$output")
  [[ $min == "$((steps + 1))" ]] || fail "$dir" "$main: shortest replay has ${min:-an unknown number of} states, expected $((steps + 1))"
  initial=$(quint run "$file" --main="$main" --seed="$SEED" --max-steps=0 --max-samples=100 2>&1) || {
    echo "$initial" >&2; fail "$dir" "$main: initial state check failed"
  }
  if grep -Eq 'was observed in [1-9]' <<<"$initial"; then
    fail "$dir" "$main: an observation holds in state 0"
  fi
  if [[ ${VERBOSE:-0} == 1 ]]; then grep 'was observed in' <<<"$output"; fi
  for assignment in "$@"; do
    name=${assignment%%=*}
    scenario=${assignment#*=}
    awk -v name="$name" '$1 == name { found = 1 } END { exit !found }' <<<"$counts" ||
      fail "$dir" "$main: unknown observation $name"
    found=false
    for i in "${!written_scenarios[@]}"; do
      if [[ ${written_scenarios[$i]} == "$scenario" ]]; then
        found=true
        bash verify-witness.sh "${scenario_files[$i]}" "${scenario_modules[$i]}" "${scenario##*/}" \
          "$name" "$(where "$scenario").itf.json" "$SEED" || fail "$dir" "$main: invalid scenario witness for $name"
        break
      fi
    done
    $found || fail "$dir" "$main: scenario $scenario was not generated in this run"
    echo "$main: $scenario witnesses $name"
  done
  if [[ $CHECK_REPLAY_COVERAGE != 0 ]]; then
    while read -r name count; do
      if [[ $count != 0 ]]; then continue; fi
      found=false
      for assignment in "$@"; do
        if [[ ${assignment%%=*} == "$name" ]]; then found=true; break; fi
      done
      if ! $found; then missing+=("$name"); fi
    done <<<"$counts"
    if [[ -n ${missing[*]-} ]]; then
      fail "$dir" "$main: the replay traces miss observations: ${missing[*]}"
    fi
  fi
  set -- "$dir"/trace_*.itf.json
  [[ $# == "$traces" ]] || fail "$dir" "$main: expected $traces random traces, got $#"
  strip "$folder"
  printf '# generate %s %s %s %s %s %s %s\n%s\n' "$file" "$main" "$folder" "$traces" "$steps" "$SEED" "$mappings" "$output" |
    keep "generate.$main.txt"
  echo "Wrote $(find "$dir" -name '*.itf.json' | wc -l | tr -d ' ') traces of $steps steps to $dir"
}

# scenarios FILE MODULE FOLDER [REQUIRED_TEST ...]
scenarios() {
  local file=$1 main=$2 folder=$3 dir output f test_name
  selected "${file%_test.qnt}" || return 0
  dir=$(where "$folder") || exit 1
  shift 3
  printf '# scenarios %s %s %s %s\n' "$file" "$main" "$folder" "$*" | keep "scenarios.$main.txt"
  rm -rf "$dir"
  mkdir -p "$dir"
  if ! output=$(quint test "$file" --main="$main" --seed="$SEED" \
    --out-itf="$dir/{test}.itf.json" 2>&1); then
    echo "$output"
    fail "$dir" "$main: quint test failed"
  fi
  for f in "$dir"/*.itf.json; do
    if jq -e '(.vars | length) == 0 or (.states | length) < 2' "$f" >/dev/null; then
      rm "$f"
    elif ! jq -e '.vars | any(. == "lastCall" or endswith("::lastCall"))' "$f" >/dev/null; then
      fail "$dir" "$main: $(basename "$f") has no lastCall variable, so the replay cannot read its actions."
    elif ! jq -e 'any(.states[1:][]; any(to_entries[];
        (.key == "lastCall" or (.key | endswith("::lastCall"))) and (.value.tag? // "NoCall") != "NoCall"))' "$f" >/dev/null; then
      rm "$f"
    fi
  done
  for test_name in "$@"; do
    [[ -f $dir/$test_name.itf.json ]] || fail "$dir" "$main: missing scenario trace $test_name"
  done
  set -- "$dir"/*.itf.json
  (( $# > 0 )) || fail "$dir" "$main: no replayable scenario traces"
  strip "$folder"
  for f in "$@"; do
    test_name=${f##*/}
    written_scenarios+=("$folder/${test_name%.itf.json}")
    scenario_files+=("$file")
    scenario_modules+=("$main")
  done
  echo "Wrote $(find "$dir" -name '*.itf.json' | wc -l | tr -d ' ') scenario traces to $dir"
}

# One line for each replayed instance, and for each test module to replay.
generate AsyncQueue.qnt AsyncQueueSmall sidecar/AsyncQueue
generate Transcript.qnt TranscriptSmall sidecar/Transcript
generate LanePool.qnt LanePoolSmall sidecar/LanePool
generate QueryLanes.qnt QueryLanesSmall sidecar/QueryLanes
generate ClassifierSession.qnt ClassifierSessionSmall sidecar/ClassifierSession
generate OneShotLanes.qnt OneShotLanesSmall sidecar/OneShotLanes
generate CardFrames.qnt CardFramesSmall sidecar/CardFrames
# AutoPipeline gets longer runs: a given-up window needs three failed passes
# in one session.
TRACE_STEPS=60 generate AutoPipeline.qnt AutoPipelineReplay sidecar/AutoPipeline

generate WriteDebounce.qnt WriteDebounceSmall app/WriteDebounce
generate RestartBudget.qnt RestartBudgetSmall app/RestartBudget
generate StallDetector.qnt StallDetectorReplay app/StallDetector
generate DocumentRequestHandlers.qnt DocumentRequestHandlersSmall app/DocumentRequestHandlers
generate TranscriptAutoScroll.qnt TranscriptAutoScrollSmall app/TranscriptAutoScroll
generate RecordingControl.qnt RecordingControlGuarded app/RecordingControl
generate RecorderLifecycle.qnt RecorderLifecycleReplay app/RecorderLifecycle
# A spent restart budget is rare, so the runs are longer.
TRACE_STEPS=60 generate SidecarSupervisor.qnt SidecarSupervisorSmall app/SidecarSupervisor
generate SessionWriter.qnt SessionWriterGuarded app/SessionWriter
# A healthy close during ⌘Q has a named scenario, which the replay drives
# through its quitCloseDone call. The other observations must be reached by
# the random traces. A close and ⌘Q are rare in this instance, so its runs
# are longer.
scenarios RecordingClose_test.qnt RecordingCloseScenario_test app/RecordingClose-scenarios quitSavesTheTailFinalsTest
if selected RecordingClose; then
  jq -e 'any(.states[]; any(to_entries[];
    (.key | endswith("::lastCall") or . == "lastCall") and (.value.tag? == "QuitCloseDoneCall")))' \
    "$(where app/RecordingClose-scenarios)/quitSavesTheTailFinalsTest.itf.json" >/dev/null ||
    fail "$(where app/RecordingClose-scenarios)" "quitSavesTheTailFinalsTest has no quitCloseDone call to replay"
fi
TRACE_STEPS=60 generate RecordingClose.qnt RecordingCloseReplay app/RecordingClose \
  quitCloseReturned=app/RecordingClose-scenarios/quitSavesTheTailFinalsTest

# Only a complete run publishes the manifests that the build uses.
if [[ ${#ONLY[@]} == 0 ]]; then
  write_manifest app
  write_manifest sidecar
fi

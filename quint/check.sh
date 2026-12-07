#!/usr/bin/env bash
# Checks every Quint spec in this folder:
#   1. typecheck every spec and test file;
#   2. run the scenario tests (`quint test`) of every test module;
#   3. simulate each instance (`quint run`). Quint checks every `invariant`
#      definition of the instance after every step, and counts the runs that
#      reach each `observation` definition. The script fails when no invariant
#      is checked, when no observation is counted, or when an observation is
#      reached in 0 runs, when an observation holds at init, or when a
#      run stops before STEPS. A model with a terminal state idles there;
#   4. simulate each counterexample instance with the invariants that it must
#      break, and fail when it finds no violation.
#
# Environment:
#   STEPS    the length of each run (default 30)
#   SAMPLES  the number of runs for each instance (default 10000)
#   SEED     the random seed (default 1, so that the result does not change
#            from one run to the next); SEED=random takes a new seed each time
#   VERBOSE  1 prints the observation counts
#
# `mise run quint-check` runs this script. See README.md.
set -euo pipefail
cd "$(dirname "$0")"

STEPS=${STEPS:-30}
SAMPLES=${SAMPLES:-10000}
SEED=${SEED:-1}
VERBOSE=${VERBOSE:-0}

seed_args=()
if [ "$SEED" != "random" ]; then seed_args=(--seed="$SEED"); fi

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# The instances to simulate: FILE MODULE. Each spec declares its invariants and
# observations. An observation that only one instance reaches is declared in
# the module of that instance.
SIMULATE=(
  "AsyncQueue.qnt AsyncQueueSmall"
  "Transcript.qnt TranscriptSmall"
  "LanePool.qnt LanePoolSmall"
  "QueryLanes.qnt QueryLanesSmall"
  "ClassifierSession.qnt ClassifierSessionSmall"
  "AutoPipeline.qnt AutoPipelineLocked"
  "AutoPipeline.qnt AutoPipelineReplay"
  "AgentSession.qnt AgentSessionSmall"
  "AgentSession.qnt AgentSessionWarmUpCli"
  "CodexSession.qnt CodexSessionLocked"
  "CardFrames.qnt CardFramesSmall"
  "CardFrames.qnt CardFramesLive"
  "WriteDebounce.qnt WriteDebounceSmall"
  "RestartBudget.qnt RestartBudgetSmall"
  "StallDetector.qnt StallDetectorSmall"
  "StallDetector.qnt StallDetectorReplay"
  "MainThreadWatchdog.qnt MainThreadWatchdogLocked"
  "DocumentRequestHandlers.qnt DocumentRequestHandlersSmall"
  "SidecarSupervisor.qnt SidecarSupervisorSmall"
  "SidecarSupervisor.qnt SidecarSupervisorLive"
  "RecorderLifecycle.qnt RecorderLifecycleGuarded"
  "RecordingClose.qnt RecordingCloseGuarded"
  "RecordingClose.qnt RecordingCloseReplay"
  "RecordingClose.qnt RecordingCloseLive"
  "RecordingControl.qnt RecordingControlGuarded"
  "SessionWriter.qnt SessionWriterGuarded"
  "TranscriptAutoScroll.qnt TranscriptAutoScrollSmall"
  "SessionFolderWatch.qnt SessionFolderWatchGuarded"
  "OneShotLanes.qnt OneShotLanesSmall"
  "OneShotLanes.qnt OneShotLanesLive"
)

# The counterexample instances, which must find a violation: FILE MODULE | INVARIANTS.
# The run checks only the invariants that are named.
VIOLATE=(
  "AutoPipeline.qnt AutoPipelineUnlocked
   | noDoubleJudge linesAccounted currentPassAtCursor"
  "ClassifierSession.qnt ClassifierSessionLostColdTurn
   | knownContextIsHeld"
  "MainThreadWatchdog.qnt MainThreadWatchdogUnlocked
   | pendingIsTheWaitingBlock reportedIsTheBlockReport noFalseStall"
  "RecorderLifecycle.qnt RecorderLifecycleUnguarded
   | samplesNeedSinks stoppedIsSilent listeningIsLive"
  "CodexSession.qnt CodexSessionUnlocked
   | atMostOneRunning"
  "AgentSession.qnt AgentSessionWarmUp
   | noLostResult"
  "SidecarSupervisor.qnt SidecarSupervisorNoFailOnExit
   | requestsSettleInTime"
  "SidecarSupervisor.qnt SidecarSupervisorNoFailOnDiscard
   | requestsSettleInTime"
  "SidecarSupervisor.qnt SidecarSupervisorNoFailUnsent
   | requestsSettleInTime"
  "SidecarSupervisor.qnt SidecarSupervisorSilent
   | requestsSettleInTime"
  "SidecarSupervisor.qnt SidecarSupervisorNoSpawnRetry
   | supervisorSettlesInTime"
  "SidecarSupervisor.qnt SidecarSupervisorNoBackoff
   | supervisorSettlesInTime"
  "SidecarSupervisor.qnt SidecarSupervisorNoBudget
   | supervisorSettlesInTime"
  "RecordingClose.qnt RecordingCloseUncancelled
   | endOnlyOwnNote endedOnce"
  "RecordingClose.qnt RecordingCloseNoGeneration
   | storeHoldsCurrentLines notesHoldOwnLines"
  "RecordingClose.qnt RecordingCloseUnreleased
   | noSilentLoss"
  "RecordingClose.qnt RecordingCloseUnshared
   | endedOnce endOnlyOwnNote"
  "RecordingClose.qnt RecordingCloseNoDeadline
   | closeEndsInTime windowSetsUpInTime"
  "RecordingClose.qnt RecordingCloseNoDeadlines
   | quitExitsInTime"
  "RecordingClose.qnt RecordingCloseNoBackstop
   | closeEndsInTime"
  "RecordingControl.qnt RecordingControlNoStartId
   | startingAgrees"
  "RecordingControl.qnt RecordingControlLateShift
   | timerAgrees"
  "SessionWriter.qnt SessionWriterUnchecked
   | writerHoldsIntent"
  "SessionWriter.qnt SessionWriterNoRefresh
   | browserAgrees"
  "SessionWriter.qnt SessionWriterRenameNoRefresh
   | browserAgrees"
  "TranscriptAutoScroll.qnt TranscriptAutoScrollNoClampCheck
   | followAgrees layoutKeepsFollow"
  "SessionFolderWatch.qnt SessionFolderWatchUndeferred
   | noStopInsideCallback"
  "CardFrames.qnt CardFramesNoTimeout
   | runsEndInTime cardsSettleInTime"
  "CardFrames.qnt CardFramesNoFailedFrame
   | cardsSettleInTime"
  "CardFrames.qnt CardFramesNoThrottleCancel
   | cardsSettleInTime"
  "CardFrames.qnt CardFramesNoCancelFrame
   | cardsSettleInTime"
  "CardFrames.qnt CardFramesNoCleanup
   | runsEndInTime"
  "OneShotLanes.qnt OneShotLanesUnregistered
   | noFrameAfterCancel"
  "OneShotLanes.qnt OneShotLanesNoCleanup
   | cancelledBounded endedRunAnswered"
  "OneShotLanes.qnt OneShotLanesUnguardedLane
   | everyRequestAnswered fieldsAgree"
  "OneShotLanes.qnt OneShotLanesNoTimeout
   | requestsSettleInTime"
  "OneShotLanes.qnt OneShotLanesNoSlotRelease
   | requestsSettleInTime"
)

# ---------------------------------------------------------------------------
echo "== typecheck"
for f in *.qnt; do
  quint typecheck "$f" >/dev/null || fail "typecheck $f"
  if [[ $f != *_test.qnt ]]; then
    found=false
    for entry in "${SIMULATE[@]}"; do
      if [[ ${entry%% *} == "$f" ]]; then found=true; break; fi
    done
    $found || fail "$f: no simulation instance registered"
  fi
done

echo "== scenario tests"
for f in *_test.qnt; do
  for m in $(grep -E '^module ' "$f" | awk '{print $2}'); do
    out=$(quint test "$f" --main="$m" 2>&1) || { echo "$out" >&2; fail "quint test $f --main=$m"; }
    echo "  $m: $(echo "$out" | grep -E '[0-9]+ passing' | sed 's/^ *//')"
  done
done

echo "== simulation (STEPS=$STEPS SAMPLES=$SAMPLES SEED=$SEED)"
for entry in "${SIMULATE[@]}"; do
  read -r file module <<<"$entry"
  out=$(quint run "$file" --main="$module" --max-steps="$STEPS" --max-samples="$SAMPLES" "${seed_args[@]}" 2>&1) || {
    echo "$out" >&2
    fail "$module: an invariant failed, or quint stopped with an error"
  }
  # A line reads: "Checked invariants: <name>, <name>, ..."
  checked=$(echo "$out" | sed -n 's/^Checked invariants: //p')
  [ -n "$checked" ] || { echo "$out" >&2; fail "$module: no invariant was checked"; }
  # A line reads: "<name> was observed in <count> trace(s) out of <total> explored (<percent>)"
  counts=$(echo "$out" | grep -E '^[A-Za-z_][A-Za-z0-9_]* was observed in [0-9]+ trace' || true)
  [ -n "$counts" ] || { echo "$out" >&2; fail "$module: no observation was counted"; }
  unreached=$(echo "$counts" | awk '$5 == 0 { printf " %s", $1 }')
  [ -z "$unreached" ] || fail "$module: observations reached in 0 runs:$unreached"
  min=$(sed -n 's/^Trace length statistics:.*min=\([0-9][0-9]*\).*/\1/p' <<<"$out")
  [[ $min == "$((STEPS + 1))" ]] || fail "$module: shortest run has ${min:-an unknown number of} states, expected $((STEPS + 1))"
  initial=$(quint run "$file" --main="$module" --max-steps=0 --max-samples=100 "${seed_args[@]}" 2>&1) || {
    echo "$initial" >&2
    fail "$module: initial state check failed"
  }
  observedAtInit=$(awk '$2 == "was" && $3 == "observed" && $4 == "in" && $5 > 0 { printf " %s", $1 }' <<<"$initial")
  [[ -z $observedAtInit ]] || fail "$module: observations true in state 0:$observedAtInit"
  if [ "$VERBOSE" = 1 ]; then echo "$counts" | sed 's/^/    /'; fi
  n_invariants=$(echo "$checked" | tr ',' '\n' | wc -l | tr -d ' ')
  n_observations=$(echo "$counts" | wc -l | tr -d ' ')
  echo "  $module: $n_invariants invariants hold, $n_observations observations reached"
done

echo "== counterexample instances"
for entry in "${VIOLATE[@]}"; do
  entry=$(echo "$entry" | tr '\n' ' ' | tr -s ' ')
  IFS='|' read -r head invariants <<<"$entry"
  read -r file module <<<"$head"
  read -r -a invariants <<<"$invariants"
  if out=$(quint run "$file" --main="$module" --max-steps="$STEPS" --max-samples="$SAMPLES" "${seed_args[@]}" \
    --invariants "${invariants[@]}" 2>&1); then
    fail "$module: expected a violation, found none"
  fi
  grep -q '^\[violation\]' <<<"$out" || { echo "$out" >&2; fail "$module: quint stopped with an error, not a violation"; }
  echo "  $module: violation found, as expected"
done

echo "OK: every Quint check passed"

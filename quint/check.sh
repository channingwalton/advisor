#!/usr/bin/env bash
# Typechecks, tests and simulates every Quint spec in this folder.
#
# 1. Typecheck every .qnt file.
# 2. Run `quint test` on each module of each *_test.qnt file.
# 3. Simulate each instance in INSTANCES. `quint run` checks every `invariant`
#    definition after every step, and counts the traces that reach each
#    `observation` definition. The run fails when Quint finds a violation,
#    when no invariant is checked, when no observation is counted, when an
#    observation is reached in 0 traces, when the observations are too rare
#    for the miss chance (another seed could miss one), or when a trace
#    ends before SIMULATION_STEPS steps (a deadlock). A model that
#    legitimately ends keeps running a no-op action guarded by its terminal
#    state. A run of state 0 fails when an observation holds there: it would
#    be reached in every trace, so it shows no branch. `quint run` exits with
#    0 for most of these failures, so the script reads its output.
# 4. Simulate each instance in COUNTEREXAMPLES once for each named invariant,
#    with only that invariant, so that the instance must break each one. A run
#    fails when the output has no `[violation]` line. A non-zero exit is not
#    enough: a wrong invariant or module name also exits with 1.
#
# Every spec file (a .qnt file that is not a *_test.qnt file) needs at least
# one entry in INSTANCES.
#
# settings.sh holds the miss chance, the seed, and the number and length of
# the runs. When QUINT_REPORT names a folder, the script keeps the output of
# each Quint run there, for report.mjs.
#
# `mise run quint-check` runs this script. See README.md.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=settings.sh
source settings.sh

# The instances to simulate, as FILE:MODULE. Each spec declares its
# invariants and observations. An observation that only one instance reaches
# is declared in the module of that instance.
INSTANCES=(
  AsyncQueue.qnt:AsyncQueueSmall
  Transcript.qnt:TranscriptSmall
  LanePool.qnt:LanePoolSmall
  LanePool.qnt:LanePoolLive
  QueryLanes.qnt:QueryLanesSmall
  QueryLanes.qnt:QueryLanesLive
  ClassifierSession.qnt:ClassifierSessionSmall
  AutoPipeline.qnt:AutoPipelineLocked
  AutoPipeline.qnt:AutoPipelineReplay
  AutoPipeline.qnt:AutoPipelineLive
  AgentSession.qnt:AgentSessionSmall
  AgentSession.qnt:AgentSessionWarmUpCli
  AgentSession.qnt:AgentSessionLive
  CodexSession.qnt:CodexSessionLocked
  CodexSession.qnt:CodexSessionLive
  CardFrames.qnt:CardFramesSmall
  CardFrames.qnt:CardFramesLive
  WriteDebounce.qnt:WriteDebounceSmall
  RestartBudget.qnt:RestartBudgetSmall
  StallDetector.qnt:StallDetectorSmall
  StallDetector.qnt:StallDetectorReplay
  MainThreadWatchdog.qnt:MainThreadWatchdogLocked
  MainThreadWatchdog.qnt:MainThreadWatchdogLive
  DocumentRequestHandlers.qnt:DocumentRequestHandlersSmall
  DocumentRequestHandlers.qnt:DocumentRequestHandlersLive
  SidecarSupervisor.qnt:SidecarSupervisorSmall
  SidecarSupervisor.qnt:SidecarSupervisorLive
  RecorderLifecycle.qnt:RecorderLifecycleGuarded
  RecorderLifecycle.qnt:RecorderLifecycleReplay
  RecorderLifecycle.qnt:RecorderLifecycleLive
  RecordingClose.qnt:RecordingCloseGuarded
  RecordingClose.qnt:RecordingCloseReplay
  RecordingClose.qnt:RecordingCloseLive
  RecordingControl.qnt:RecordingControlGuarded
  RecordingControl.qnt:RecordingControlLive
  SessionWriter.qnt:SessionWriterGuarded
  TranscriptAutoScroll.qnt:TranscriptAutoScrollSmall
  SessionFolderWatch.qnt:SessionFolderWatchGuarded
  SessionFolderWatch.qnt:SessionFolderWatchLive
  OneShotLanes.qnt:OneShotLanesSmall
  OneShotLanes.qnt:OneShotLanesLive
  SessionFlow.qnt:SessionFlowSmall
)

# The instances that must break invariants, as FILE:MODULE:INVARIANT[,INVARIANT...].
# Each named invariant has its own run, and the instance must break it.
# shellcheck disable=SC2054 # the commas separate the invariants of one entry
COUNTEREXAMPLES=(
  AutoPipeline.qnt:AutoPipelineUnlocked:noDoubleJudge,linesAccounted,currentPassAtCursor
  ClassifierSession.qnt:ClassifierSessionLostColdTurn:knownContextIsHeld
  MainThreadWatchdog.qnt:MainThreadWatchdogUnlocked:pendingIsTheWaitingBlock,reportedIsTheBlockReport,noFalseStall
  RecorderLifecycle.qnt:RecorderLifecycleUnguarded:samplesNeedSinks,stoppedIsSilent,listeningIsLive
  CodexSession.qnt:CodexSessionUnlocked:atMostOneRunning
  AgentSession.qnt:AgentSessionWarmUp:noLostResult
  SidecarSupervisor.qnt:SidecarSupervisorNoFailOnExit:requestsSettleInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoFailOnDiscard:requestsSettleInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoFailUnsent:requestsSettleInTime
  SidecarSupervisor.qnt:SidecarSupervisorSilent:requestsSettleInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoSpawnRetry:supervisorSettlesInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoBackoff:supervisorSettlesInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoBudget:supervisorSettlesInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoGeneration:staleCallbackChangesNothing,noSpawnAfterAStop
  SidecarSupervisor.qnt:SidecarSupervisorNoExitBackstop:discardedLeaveInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoFailResearching:noCardOnAGoneSidecar,cardsSettleInTime
  SidecarSupervisor.qnt:SidecarSupervisorNoProcessCheck:noCardOnAGoneSidecar,cardsSettleInTime,staleCallbackChangesNothing
  RecordingClose.qnt:RecordingCloseUncancelled:endOnlyOwnNote,endedOnce
  RecordingClose.qnt:RecordingCloseNoGeneration:storeHoldsCurrentLines,notesHoldOwnLines
  RecordingClose.qnt:RecordingCloseUnreleased:noSilentLoss
  RecordingClose.qnt:RecordingCloseUnshared:endedOnce,endOnlyOwnNote
  RecordingClose.qnt:RecordingCloseNoDeadline:closeEndsInTime,windowSetsUpInTime
  RecordingClose.qnt:RecordingCloseNoDeadlines:quitExitsInTime
  RecordingClose.qnt:RecordingCloseNoBackstop:closeEndsInTime
  RecordingClose.qnt:RecordingCloseLongEcho:echoLandsBeforeDeadline,closeKeepsEchoFinals
  RecordingControl.qnt:RecordingControlNoStartId:startingAgrees
  RecordingControl.qnt:RecordingControlLateShift:timerAgrees
  SessionWriter.qnt:SessionWriterUnchecked:writerHoldsIntent
  SessionWriter.qnt:SessionWriterNoRefresh:browserAgrees
  SessionWriter.qnt:SessionWriterRenameNoRefresh:browserAgrees
  TranscriptAutoScroll.qnt:TranscriptAutoScrollNoClampCheck:followAgrees,layoutKeepsFollow
  TranscriptAutoScroll.qnt:TranscriptAutoScrollNoJumpStop:followAgrees,jumpStaysOnEntry
  TranscriptAutoScroll.qnt:TranscriptAutoScrollNoEntryHold:followAgrees,entryKeepsOff
  SessionFolderWatch.qnt:SessionFolderWatchUndeferred:noStopInsideCallback
  CardFrames.qnt:CardFramesNoTimeout:runsEndInTime,cardsSettleInTime
  CardFrames.qnt:CardFramesNoFailedFrame:cardsSettleInTime
  CardFrames.qnt:CardFramesNoThrottleCancel:cardsSettleInTime
  CardFrames.qnt:CardFramesNoCancelFrame:cardsSettleInTime
  CardFrames.qnt:CardFramesNoCleanup:runsEndInTime
  CardFrames.qnt:CardFramesNoInterrupt:stoppedRunsEndInTime
  CardFrames.qnt:CardFramesStreamAfterCancel:localCancelStands
  OneShotLanes.qnt:OneShotLanesUnregistered:noFrameAfterCancel
  OneShotLanes.qnt:OneShotLanesNoCleanup:cancelledBounded,endedRunAnswered
  OneShotLanes.qnt:OneShotLanesUnguardedLane:everyRequestAnswered,fieldsAgree
  OneShotLanes.qnt:OneShotLanesNoTimeout:requestsSettleInTime
  OneShotLanes.qnt:OneShotLanesNoSlotRelease:requestsSettleInTime
  AutoPipeline.qnt:AutoPipelineNoRerun:linesSettleInTime
  AutoPipeline.qnt:AutoPipelineNoCardDrain:researchSettlesInTime
  AutoPipeline.qnt:AutoPipelineNoWarmUpDrain:researchSettlesInTime
  AgentSession.qnt:AgentSessionNoTimeout:tasksResolveInTime
  CodexSession.qnt:CodexSessionNoTimeout:tasksResolveInTime
  CodexSession.qnt:CodexSessionNoTimeout:queuedTasksStartInTime
  CodexSession.qnt:CodexSessionNoFinishDrain:queuedTasksStartInTime
  LanePool.qnt:LanePoolNoReleaseTrim:poolSettlesInTime
  LanePool.qnt:LanePoolNoReleaseDrain:waitersServedInTime
  QueryLanes.qnt:QueryLanesNoReleaseDrop:lanesSettleInTime
  DocumentRequestHandlers.qnt:DocumentRequestHandlersNoFailAll:requestsSettleInTime
  DocumentRequestHandlers.qnt:DocumentRequestHandlersSilent:requestsSettleInTime
  RecorderLifecycle.qnt:RecorderLifecycleNoBudget:lifecycleSettlesInTime
  RecorderLifecycle.qnt:RecorderLifecycleWedged:stopCompletesInTime
  RecorderLifecycle.qnt:RecorderLifecycleWedged:lifecycleSettlesInTime
  RecordingControl.qnt:RecordingControlNoStopMark:startsEndInTime
  RecordingControl.qnt:RecordingControlWedged:startsEndInTime
  SessionFolderWatch.qnt:SessionFolderWatchNoReportReload:browserSettlesInTime
  SessionFolderWatch.qnt:SessionFolderWatchNoConfigReload:browserSettlesInTime
  MainThreadWatchdog.qnt:MainThreadWatchdogRepeatedPing:stallReportedInTime
  RestartBudget.qnt:RestartBudgetNoLimit:windowBound
  RestartBudget.qnt:RestartBudgetCountsRefusals:attemptsAreRecentGrants
  RestartBudget.qnt:RestartBudgetCountsRefusals:resultAgrees
  WriteDebounce.qnt:WriteDebounceNoMaximum:writeByDeadline
  WriteDebounce.qnt:WriteDebounceNoClear:firstChangeIsOldestPending
  WriteDebounce.qnt:WriteDebounceNoClear:delayAgrees
  StallDetector.qnt:StallDetectorRepeats:oneReportPerStall
  StallDetector.qnt:StallDetectorNoReset:reportedNeedsPending
  StallDetector.qnt:StallDetectorNoReset:fieldsAgree
  AsyncQueue.qnt:AsyncQueueNoHandOver:noOvertake
  AsyncQueue.qnt:AsyncQueueNoRelease:noValueAndWaiterTogether
  Transcript.qnt:TranscriptClearKeepsCursors:cursorsInRange
  Transcript.qnt:TranscriptClearKeepsCursors:resultsAgree
  Transcript.qnt:TranscriptForgetKeepsCursor:cursorsCountReceived
  Transcript.qnt:TranscriptForgetKeepsCursor:resultsAgree
  OneShotLanes.qnt:OneShotLanesNoCap:capHolds
  CardFrames.qnt:CardFramesNoInterval:throttleSpacing
  CardFrames.qnt:CardFramesNoTrailing:textFramedInTime
  AutoPipeline.qnt:AutoPipelineNoQueueBound:queueBounded
  AutoPipeline.qnt:AutoPipelineNoWarmUpHold:noCardBehindWarmUp
  AutoPipeline.qnt:AutoPipelineNoWarmUpHold:lanesAgree
  AgentSession.qnt:AgentSessionWarmUp:ownResult
  AgentSession.qnt:AgentSessionWarmUp:ownText
  AutoPipeline.qnt:AutoPipelineNoCardDrain:queueOnlyWhenLanesBusy
  CardFrames.qnt:CardFramesNoFailedFrame:finishedHasTerminal
  CardFrames.qnt:CardFramesNoFailedFrame:appSettles
  CardFrames.qnt:CardFramesNoThrottleCancel:timerOnlyWhileRunning
  CardFrames.qnt:CardFramesNoThrottleCancel:terminalIsFinal
  CardFrames.qnt:CardFramesNoThrottleCancel:appShowsWholeAnswer
  CardFrames.qnt:CardFramesNoCancelFrame:cancelWins
  CardFrames.qnt:CardFramesNoCleanup:cancelledOnlyRunning
  ClassifierSession.qnt:ClassifierSessionLostColdTurn:okPassSawContext
  CodexSession.qnt:CodexSessionUnlocked:activeConsistent
  CodexSession.qnt:CodexSessionUnlocked:firstTurnCarriesPrompt
  CodexSession.qnt:CodexSessionUnlocked:threadIsLive
  LanePool.qnt:LanePoolNoReleaseTrim:excessLanesAreBusy
  MainThreadWatchdog.qnt:MainThreadWatchdogRepeatedPing:oneBlockQueued
  QueryLanes.qnt:QueryLanesNoReleaseDrop:transientAreBusy
  RecordingClose.qnt:RecordingCloseUnreleased:releasedAfterFinalSave
  RecordingClose.qnt:RecordingCloseUnshared:fieldsAgree
  RecordingClose.qnt:RecordingCloseUnshared:keptNoteIsEnded
  SessionFolderWatch.qnt:SessionFolderWatchNoReportReload:noLostChange
  SessionWriter.qnt:SessionWriterUnchecked:diskHasIntent
  SidecarSupervisor.qnt:SidecarSupervisorNoProcessCheck:managerConsistent
  SidecarSupervisor.qnt:SidecarSupervisorNoFailOnExit:noWaitWithoutSidecar
  SidecarSupervisor.qnt:SidecarSupervisorNoFailUnsent:awaitedAreWaiting
  SidecarSupervisor.qnt:SidecarSupervisorNoGeneration:liveSidecarUsesItsAuth
  SessionFlow.qnt:SessionFlowNoTimeout:nothingWaitsForEver
  SessionFlow.qnt:SessionFlowNoRequestCheck:noCardOfAnotherWindow
  SessionFlow.qnt:SessionFlowNoFailAwaited:everyAskShows
  SessionFlow.qnt:SessionFlowNoFailResearching:nothingWaitsForEver
  SessionFlow.qnt:SessionFlowNoFailResearching:noCardOnAGoneSidecar
  SessionFlow.qnt:SessionFlowNoSessionReplay:questionSeesItsSession
  SessionFlow.qnt:SessionFlowNoLocalCancel:closeStopsCards
  SessionFlow.qnt:SessionFlowNoReplyLock:noAnswerLost
  SessionFlow.qnt:SessionFlowQuickFollowUp:noAnswerLost
  SessionFlow.qnt:SessionFlowQuickFollowUp:closeStopsCards
  SessionFlow.qnt:SessionFlowNoProcessCheck:nothingWaitsForEver
)

fail() {
  echo "FAIL: $*"
  exit 1
}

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

if [[ -n ${QUINT_REPORT-} ]]; then rm -f "$QUINT_REPORT"/{test,simulate,counterexample}.*.txt; fi

specs=()
tests=()
for f in *.qnt; do
  case $f in
  *_test.qnt) tests+=("$f") ;;
  *) specs+=("$f") ;;
  esac
done

for f in ${specs[@]+"${specs[@]}"} ${tests[@]+"${tests[@]}"}; do
  echo "== typecheck $f"
  quint typecheck "$f"
done

for f in ${specs[@]+"${specs[@]}"}; do
  found=false
  for i in ${INSTANCES[@]+"${INSTANCES[@]}"}; do
    if [[ ${i%%:*} == "$f" ]]; then found=true; fi
  done
  if ! $found; then fail "$f has no entry in INSTANCES"; fi
done

for f in ${tests[@]+"${tests[@]}"}; do
  # shellcheck disable=SC2013 # a module name is one word
  for m in $(sed -n 's/^[[:space:]]*module[[:space:]]\{1,\}\([A-Za-z0-9_]\{1,\}\).*/\1/p' "$f"); do
    echo "== test $f $m"
    if ! output=$(quint test "$f" --main="$m" --seed="$SEED" --max-samples="$SIMULATION_SAMPLES" 2>&1); then
      echo "$output"
      fail "$f: quint test of $m failed"
    fi
    echo "$output"
    printf '# test %s %s\n%s\n' "$f" "$m" "$output" | keep "test.$m.txt"
  done
done

# simulate FILE MODULE
simulate() {
  local file=$1 main=$2 output min counts line
  echo "== simulate $main"
  if ! output=$(quint run "$file" --main="$main" --seed="$SEED" --max-steps="$SIMULATION_STEPS" --max-samples="$SIMULATION_SAMPLES" 2>&1); then
    echo "$output"
    fail "$main: quint run failed"
  fi
  grep -E '^\[ok\]|^Checked invariants|^Trace length|observed in' <<<"$output" || true
  if ! grep -q '^Checked invariants:' <<<"$output"; then fail "$main: no invariant was checked"; fi
  if ! grep -q 'was observed in' <<<"$output"; then fail "$main: no observation was counted"; fi
  if grep -q 'observed in 0 trace' <<<"$output"; then fail "$main: an observation was not reached"; fi
  counts=$(awk '$2 == "was" && $3 == "observed" && $4 == "in" && $5 ~ /^[0-9]+$/ { print $1, $5 }' <<<"$output")
  if ! line=$(bash miss-chance.sh "$SIMULATION_SAMPLES" "$SIMULATION_SAMPLES" <<<"$counts"); then
    fail "$main: an observation is too rare for the miss chance: $line. Raise SIMULATION_SAMPLES, or the weight of its branch."
  fi
  echo "$line"
  printf '# simulate %s %s %s %s %s\n%s\n' "$file" "$main" "$SIMULATION_SAMPLES" "$SIMULATION_STEPS" "$SEED" "$output" | keep "simulate.$main.txt"
  min=$(sed -n 's/^Trace length statistics:.*min=\([0-9]\{1,\}\).*/\1/p' <<<"$output")
  if [[ -z $min || $min -ne $((SIMULATION_STEPS + 1)) ]]; then
    fail "$main: a trace has ${min:-an unknown number of} states, not $((SIMULATION_STEPS + 1)). A step is disabled (a deadlock)."
  fi
  if ! output=$(quint run "$file" --main="$main" --seed="$SEED" --max-steps=0 --max-samples=100 2>&1); then
    echo "$output"
    fail "$main: quint run of state 0 failed"
  fi
  if grep -E 'was observed in [1-9]' <<<"$output"; then
    fail "$main: an observation holds in state 0. Make it false in state 0."
  fi
}

# counterexample FILE MODULE INVARIANTS (comma-separated): one run for each
# invariant, which must break it.
counterexample() {
  local file=$1 main=$2 invariant output
  local -a names
  IFS=, read -r -a names <<<"$3"
  if (( ${#names[@]} == 0 )); then fail "$main: COUNTEREXAMPLES names no invariant"; fi
  for invariant in ${names[@]+"${names[@]}"}; do
    echo "== simulate $main (expect a violation of $invariant)"
    output=$(quint run "$file" --main="$main" --seed="$SEED" --max-steps="$SIMULATION_STEPS" --max-samples="$SIMULATION_SAMPLES" \
      --invariants "$invariant" 2>&1) || true
    if ! grep -q '^\[violation\]' <<<"$output"; then
      echo "$output"
      fail "$main: expected a violation of $invariant, but found none"
    fi
    echo "[ok] Violation found, as expected."
    printf '# counterexample %s %s %s\n%s\n' "$file" "$main" "$invariant" "$output" | keep "counterexample.$main.$invariant.txt"
  done
}

for i in ${INSTANCES[@]+"${INSTANCES[@]}"}; do
  simulate "${i%%:*}" "${i#*:}"
done

for c in ${COUNTEREXAMPLES[@]+"${COUNTEREXAMPLES[@]}"}; do
  IFS=: read -r file main invariants <<<"$c"
  counterexample "$file" "$main" "$invariants"
done

echo "All Quint checks passed."

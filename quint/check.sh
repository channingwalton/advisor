#!/usr/bin/env bash
# Checks every Quint spec in this folder:
#   1. typecheck every spec and test file;
#   2. run the scenario tests (`quint test`) of every test module;
#   3. simulate each instance (`quint run`) with its invariants and witnesses,
#      and fail when a witness is reached in 0 traces;
#   4. simulate each counterexample instance, and fail when it finds no
#      violation.
#
# Environment:
#   STEPS    the length of each run (default 30)
#   SAMPLES  the number of runs for each instance (default 10000)
#   SEED     the random seed (default 1, so that the result does not change
#            from one run to the next); SEED=random takes a new seed each time
#   VERBOSE  1 prints the witness counts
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
# The instances to simulate: FILE MODULE | INVARIANTS | WITNESSES
SIMULATE=(
  "AsyncQueue.qnt AsyncQueueSmall
   | noValueAndWaiterTogether waitersAreWaiting fifo doneOnlyAfterEnd noOvertake
   | pushedToWaiter tookBufferedValue twoWaiters endReleasedWaiter valueAfterEnd"
  "Transcript.qnt TranscriptSmall
   | cursorsInRange cursorsCountReceived resultsAgree recapAndDeltaCoverAll
   | deltaAfterDelta readReturnedEntries readersApart forgottenWithEntries clearedAfterUse partialCommit"
  "LanePool.qnt LanePoolSmall
   | listedOnce namesUnique busyIsClaimed excessLanesAreBusy shedOnce freeAgrees madeAgrees
   | poolFull freeRefused excessLaneKept laneRetired twoRetired nameReused shrankIdle heldLaneLeft"
  "QueryLanes.qnt QueryLanesSmall
   | listedOnce namesUnique busyIsClaimed transientAreBusy shedOnce takeAgrees madeAgrees
   | extraLaneGranted takeRefused makeThrew busyLaneRetired idleLaneDropped busyPastCap nameReused"
  "ClassifierSession.qnt ClassifierSessionSmall
   | passesBound knownContextIsHeld recapPendingMeansFresh okPassSawContext newConversationHasNoUpdate
   | limitReset updateSent removalSent contextUnknown silentRestart warmed failedTurnKept failedTurnLost failedTurnDropped"
  "AutoPipeline.qnt AutoPipelineLocked
   | noDoubleJudge cursorInRange linesAccounted currentPassAtCursor oneClassifyAtATime queueBounded queueOnlyWhenLanesBusy noQueueWhenOff lanesAgree streakBounded noCardBehindWarmUp
   | researchStarted researchQueued queueOverflowed coveredSubjectSkipped coveredSubjectExpired windowGivenUp staleResultDropped linesSkippedByToggle rerunScheduled failedOnce allLanesBusy queuedCoverExpired warmUpRunning researchWaitsForWarmUp"
  "AutoPipeline.qnt AutoPipelineReplay
   | noDoubleJudge cursorInRange linesAccounted currentPassAtCursor oneClassifyAtATime queueBounded queueOnlyWhenLanesBusy noQueueWhenOff lanesAgree streakBounded noCardBehindWarmUp
   | researchStarted researchQueued windowGivenUp staleResultDropped linesSkippedByToggle warmUpRunning researchWaitsForWarmUp"
  "AgentSession.qnt AgentSessionSmall
   | currentConsistent cliIsSuffixOfPending endedSpawnsEmpty settledMatchesOutcome resolvesOnce unsettledTracked ownResult ownText coldIsFirst noLostResult
   | answered timedOutTask resetTask endedTask startFailedTask recycledOnSettled recycledOnFolders droppedResult staleResultIgnored cancelInterrupted loopEnded textReceived coldAfterRecycle"
  "AgentSession.qnt AgentSessionWarmUpCli
   | currentConsistent cliIsSuffixOfPending endedSpawnsEmpty settledMatchesOutcome resolvesOnce unsettledTracked ownResult ownText coldIsFirst noLostResult
   | answered timedOutTask recycledOnSettled cancelInterrupted twoWaiting textReceived"
  "CodexSession.qnt CodexSessionLocked
   | atMostOneRunning activeConsistent threadIffNotFirstTurn resolvesOnce settledMatchesOutcome pendingIsQueue startsInRunOrder firstTurnCarriesPrompt threadIsLive
   | answered failedTurn timedOut resetDone cancelled queuedTaskTakenOut staleSetupDropped warmThreadReused secondThread twoQueued"
  "CardFrames.qnt CardFramesSmall
   | laneHoldsItsCard cancelledOnlyRunning timerOnlyWhileRunning openFirst terminalIsFinal finishedHasTerminal throttleSpacing appSettles cancelWins
   | streamed activityFrame doneCard failedCard trailingFire coalescedRequest cancelWhileRunning frameSuppressed lateCancel twoLanesBusy appShowsCancelled answerAfterLocalCancel"
  "WriteDebounce.qnt WriteDebounceSmall
   | firstChangeInPast firstChangeIsOldestPending delayAgrees delayInRange writeByDeadline
   | delayCalled writtenCalled clockMoved delayShrank delayZero maximumRestarted"
  "RestartBudget.qnt RestartBudgetSmall
   | attemptsWellFormed attemptsAreRecentGrants resultAgrees windowBound
   | takeCalled clockMoved refused refilled leftAtBoundary reachedLimit"
  "StallDetector.qnt StallDetectorSmall
   | reportedNeedsPending fieldsAgree oneReportPerStall reportsPassThreshold repliedAgrees
   | pingSent pingRefused stallReported recoveryMeasured answeredInTime secondStall clockMoved"
  "StallDetector.qnt StallDetectorReplay
   | reportedNeedsPending fieldsAgree oneReportPerStall reportsPassThreshold repliedAgrees
   | stallReported recoveryMeasured secondStall"
  "MainThreadWatchdog.qnt MainThreadWatchdogLocked
   | mutualExclusion detectorConsistent pendingIsTheWaitingBlock reportedIsTheBlockReport oneBlockQueued noFalseStall oneReportPerStall
   | pinged tickInStep answered stallReported recoveryLogged clockMoved"
  "DocumentRequestHandlers.qnt DocumentRequestHandlersSmall
   | handlersRegistered handlersAreOpen noFrameAfterTerminal statusAgreesWithFrames
   | registered streamed answered removedOpen failedAll failedTwo lateFrameDropped"
  "SidecarSupervisor.qnt SidecarSupervisorSmall
   | managerConsistent awaitedAreWaiting sessionFieldsAgree oneCardPerRequest noWaitWithoutSidecar lostFailInSendOrder liveSessionReplayed oneLiveBackoff noAutomaticCardOutsideASession
   | launched spawnFailed crashed restarted exhausted resumed healthyReset staleCallback authReplaced cardShown lostFailed lostTwoInOrder notSentFailed gaveUp cardRefused autoAccepted autoRefused sessionReplayedAfterCrash stopped"
  "RecorderLifecycle.qnt RecorderLifecycleGuarded
   | flagsCoverHardware samplesNeedSinks oneQueuedStop desiredRunningAgrees stoppedIsSilent listeningIsLive
   | listened stopped permissionDenied startFailed recovered recoveryFailed micRestarted sysRestarted restartRefused restartRetried supersededStart stopDuringStart sysStartFailed listeningWithSystem quietAfterARace"
  "RecordingClose.qnt RecordingCloseGuarded
   | fieldsAgree storeHoldsCurrentLines notesHoldOwnLines noSilentLoss keptNoteIsEnded endedOnce endOnlyOwnNote unsavedIsReported noCloseWithAgentsInFlight exitEndsSession
   | opened listened stopped resumed heardLine staleDropped agentEnded closedNow terminated waitClosed waitForced endRan endSkipped drained deadlineHit closeDone recoveryKept lostAll reportedLoss debounced quitJoined quitNothing quitCloseReturned quitCutOff exited lateStop secondSession lateEndSkipped quitEndedSession"
  "RecordingClose.qnt RecordingCloseReplay
   | fieldsAgree storeHoldsCurrentLines notesHoldOwnLines noSilentLoss keptNoteIsEnded endedOnce endOnlyOwnNote unsavedIsReported noCloseWithAgentsInFlight exitEndsSession
   | listened stopped heardLine closeDone endRan endSkipped drained deadlineHit recoveryKept lostAll exited"
  "RecordingControl.qnt RecordingControlGuarded
   | fieldsAgree startingAgrees timerAgrees stoppedTimerStandsStill startNotInFuture
   | listened stoppedByUser resumed autoStopped captureStarted startFailed superseded completedLive completedStopped staleCompletion ended timerShifted resumedAfterAGap stopInTransient"
  "SessionWriter.qnt SessionWriterGuarded
   | fieldsAgree writerHoldsIntent diskHasIntent browserAgrees
   | editedInSession editedIdle ended writeFailed refreshPosted lateRewrite browserRenamed browserTagged secondSession resetKeptTitle"
  "TranscriptAutoScroll.qnt TranscriptAutoScrollSmall
   | followAgrees contentChangeEndsAtBottom scrollUpStops layoutKeepsFollow
   | stoppedByScroll restartedByScroll scrolledToBottom noScrollWhileEditing clamped shrankWhileFollowing resizedToBottom grewWhileScrolledUp"
  "SessionFolderWatch.qnt SessionFolderWatchGuarded
   | fieldsAgree watchesListed noLostChange noStopInsideCallback
   | appeared disappeared moved startFailed retriedAfterAFailure delivered onlyIgnored liveIgnored reportedChange goneJobDropped sessionEnded changeOwed reportAfterAMove"
  "OneShotLanes.qnt OneShotLanesSmall
   | capHolds fieldsAgree everyRequestAnswered cancelledBounded noFrameAfterCancel endedRunAnswered
   | refusedOverCap refusedNoAgent streamed failedRun cancelledRun lateCancel idReused summaryResent repliesFull cancelledRunEnded"
)

# The counterexample instances, which must find a violation: FILE MODULE | INVARIANTS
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
  "RecordingClose.qnt RecordingCloseUncancelled
   | endOnlyOwnNote endedOnce"
  "RecordingClose.qnt RecordingCloseNoGeneration
   | storeHoldsCurrentLines notesHoldOwnLines"
  "RecordingClose.qnt RecordingCloseUnreleased
   | noSilentLoss"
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
  "OneShotLanes.qnt OneShotLanesUnregistered
   | noFrameAfterCancel"
  "OneShotLanes.qnt OneShotLanesNoCleanup
   | cancelledBounded endedRunAnswered"
  "OneShotLanes.qnt OneShotLanesUnguardedLane
   | everyRequestAnswered fieldsAgree"
)

# ---------------------------------------------------------------------------
echo "== typecheck"
for f in *.qnt; do
  quint typecheck "$f" >/dev/null || fail "typecheck $f"
done

echo "== scenario tests"
for f in *_test.qnt; do
  for m in $(grep -E '^module ' "$f" | awk '{print $2}'); do
    out=$(quint test "$f" --main="$m" 2>&1) || { echo "$out" >&2; fail "quint test $f --main=$m"; }
    echo "  $m: $(echo "$out" | grep -E '[0-9]+ passing' | sed 's/^ *//')"
  done
done

# split ENTRY: sets file, module, invariants, witnesses.
split() {
  local entry head
  entry=$(echo "$1" | tr '\n' ' ' | tr -s ' ')
  IFS='|' read -r head invariants witnesses <<<"$entry"
  read -r file module <<<"$head"
  read -r -a invariants <<<"$invariants"
  read -r -a witnesses <<<"${witnesses:-}"
}

echo "== simulation (STEPS=$STEPS SAMPLES=$SAMPLES SEED=$SEED)"
for entry in "${SIMULATE[@]}"; do
  split "$entry"
  out=$(quint run "$file" --main="$module" --max-steps="$STEPS" --max-samples="$SAMPLES" "${seed_args[@]}" \
    --invariants "${invariants[@]}" --witnesses "${witnesses[@]}" 2>&1) || {
    echo "$out" >&2
    fail "$module: an invariant failed, or quint stopped with an error"
  }
  echo "$out" | grep -q '^\[ok\]' || { echo "$out" >&2; fail "$module: no [ok] line"; }
  for w in "${witnesses[@]}"; do
    line=$(echo "$out" | grep -E "^$w was observed in [0-9]+ trace" || true)
    [ -n "$line" ] || { echo "$out" >&2; fail "$module: no count for the witness $w"; }
    if echo "$line" | grep -qE "observed in 0 trace"; then fail "$module: the witness $w was reached in 0 traces"; fi
    if [ "$VERBOSE" = 1 ]; then echo "    $line"; fi
  done
  echo "  $module: ${#invariants[@]} invariants hold, ${#witnesses[@]} witnesses reached"
done

echo "== counterexample instances"
for entry in "${VIOLATE[@]}"; do
  split "$entry"
  if out=$(quint run "$file" --main="$module" --max-steps="$STEPS" --max-samples="$SAMPLES" "${seed_args[@]}" \
    --invariants "${invariants[@]}" 2>&1); then
    fail "$module: expected a violation, found none"
  fi
  echo "$out" | grep -q '^\[violation\]' || { echo "$out" >&2; fail "$module: quint stopped with an error, not a violation"; }
  echo "  $module: violation found, as expected"
done

echo "OK: every Quint check passed"

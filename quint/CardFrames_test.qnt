// -*- mode: Bluespec; -*-
/// Scenario tests for CardFrames.qnt. They follow sidecar/src/guardedRun.test.ts,
/// sidecar/src/cancel.test.ts, sidecar/src/throttle.test.ts and the tests of
/// `Card.apply` (CardSettledTests.swift, CardActivityTests.swift). The module
/// takes the constants of CardFramesLive.
module CardFrames_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  /// "guardedRun streams then sends the terminal outcome (issue #66)": the
  /// second chunk arrives within the interval, so the terminal frame carries
  /// it, with the rest of the result's text.
  run streamsThenTerminalTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .expect(not(coalescedRequest) and runs.get(1).timer == 2)
      .then(runEnds(1, true))
      .expect(and {
        framesOf(1) == List(Open, Stream, Done),
        bodiesOf(1) == List(0, 1, 3),
        runs.get(1).timer == NONE,
        currentCard.get(1) == 0,
        wholeTextInTerminal,
        terminalHoldsWholeText,
      })

  /// "guardedRun reports a failed turn and its state (issue #66)".
  run failedTurnTest =
    init
      .then(startCard(1))
      .then(runEnds(1, false))
      .expect(framesOf(1) == List(Open, Failed))

  /// A turn that fails after some text keeps the text, as `done`
  /// ("Stopped early").
  run failedTurnAfterTextTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(runEnds(1, false))
      .expect(framesOf(1) == List(Open, Stream, Done) and bodiesOf(1) == List(0, 1, 1))

  /// Activity before the first text shows on a pending frame.
  run activityBeforeTextTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, false))
      .expect(framesOf(1) == List(Open, Pending) and sent.get(1)[1].activity)

  /// "#card-activity activity shows on the pending card until text arrives",
  /// and `req_card_activity`: the first text replaces the activity line, a
  /// later activity shows on the streaming card, and the answer clears it.
  run theActivityLineClearsTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, false))
      .then(appReceive)
      .then(appReceive)
      .expect(app.get(1).state == APending and app.get(1).activity and activityShown)
      .then(tick)
      .then(tick)
      .then(agentEvent(1, true))
      .then(appReceive)
      .expect(app.get(1).state == AStreaming and not(app.get(1).activity))
      .then(tick)
      .then(tick)
      .then(agentEvent(1, false))
      .then(appReceive)
      .expect(app.get(1).state == AStreaming and app.get(1).activity and activityWhileStreaming)
      .then(runEnds(1, true))
      .then(appReceive)
      .expect(and {
        framesOf(1) == List(Open, Pending, Stream, Stream, Done),
        bodiesOf(1) == List(0, 0, 1, 1, 2),
        app.get(1).state == ADone,
        app.get(1).body == 2,
        not(app.get(1).activity),
        appShowsWholeAnswer,
      })

  /// "guardedRun suppresses sends for a cancelled card (issue #66)", through
  /// the app's cancel and "cancel of a running card marks and interrupts it
  /// (issue #55)".
  run cancelSuppressesLaterFramesTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(appReceive)
      .then(appReceive)
      .then(appCancel(1))
      .expect(app.get(1).state == ACancelled)
      .then(sidecarCancel(true))
      .expect(cancelledCards == Set(1) and cancelWhileRunning)
      .then(agentEvent(1, true))
      .then(tick)
      .then(tick)
      .then(timerFires(1))
      .then(runEnds(1, true))
      .expect(and {
        framesOf(1) == List(Open, Stream, Cancelled),
        cancelledCards == Set(),
        frameSuppressed,
      })
      .then(appReceive)
      .expect(app.get(1).state == ACancelled and cancelWins)

  /// "cancel of an id with no running lane does not grow cancelledCards
  /// (issue #55)": the cancel reaches the sidecar after the card ended. The
  /// app still gets "cancelled", and keeps the answer.
  run lateCancelTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(appCancel(1))
      .then(runEnds(1, true))
      .then(sidecarCancel(true))
      .expect(cancelledCards == Set() and lateCancel)
      .then(appReceive)
      .then(appReceive)
      .expect(app.get(1).state == ADone and answerAfterLocalCancel and appSettles)

  /// A stream frame in flight at Stop and Close does not show the card as
  /// streaming again. The sidecar's `cancelled` frame ends the wait.
  run aStreamFrameAfterStopAndCloseIsDroppedTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appCancel(1))
      .expect(app.get(1).state == ACancelled and app.get(1).cancelledLocally)
      .then(appReceive)
      .expect(app.get(1).state == ACancelled and frameDroppedAfterCancel and localCancelStands)
      .then(sidecarCancel(true))
      .then(appReceive)
      .expect(app.get(1).state == ACancelled and not(app.get(1).cancelledLocally))

  /// Skip sends only the cancel: the card researches until the sidecar's
  /// `cancelled` frame arrives, and the interrupt ends the run.
  run aSkippedCardTurnsCancelledByTheSidecarsFrameTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appSkip(1))
      .expect(app.get(1).state == APending and toSidecar == List(1))
      .then(appReceive)
      .expect(app.get(1).state == AStreaming)
      .then(sidecarCancel(true))
      .expect(canInterruptEnd(1))
      .then(interruptEnds(1))
      .then(appReceive)
      .expect(and {
        framesOf(1) == List(Open, Stream, Cancelled),
        app.get(1).state == ACancelled,
        skipSettled,
        interruptEnded,
        runsSettled,
        cardsSettled,
      })

  /// Delete of a card that researches sends a cancel, and the card leaves the
  /// feed. The app drops its later frames, and the interrupt frees the lane.
  run aDeletedCardFreesItsLaneTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appDelete(1))
      .expect(not(app.keys().contains(1)) and toSidecar == List(1))
      .then(appReceive)
      .expect(not(app.keys().contains(1)) and frameAfterDelete)
      .then(sidecarCancel(true))
      .then(appReceive)
      .then(interruptEnds(1))
      .expect(and {
        not(app.keys().contains(1)),
        currentCard.get(1) == 0,
        deletedRunEnded,
        runsSettled,
        cardsSettled,
      })

  /// Delete of a card that has its answer sends no cancel.
  run deletingADoneCardSendsNoCancelTest =
    init
      .then(startCard(1))
      .then(runEnds(1, true))
      .then(appReceive)
      .then(appReceive)
      .then(appDelete(1))
      .expect(toSidecar == List() and user.deletedResearching == Set())

  /// "#card-token-stream requests within the interval collapse into one
  /// trailing call".
  run trailingFrameTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .expect(framesOf(1) == List(Open, Stream) and coalescedRequest)
      .then(tick)
      .then(tick)
      .then(timerFires(1))
      .expect(and {
        framesOf(1) == List(Open, Stream, Stream),
        bodiesOf(1) == List(0, 1, 3),
        throttleTimes.get(1) == List(0, 2),
        trailingAtBound,
      })

  /// The trailing frame waits for the end of the interval.
  run noTrailingFrameBeforeIntervalTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(tick)
      .then(timerFires(1).fail())

  /// Time does not pass a throttle timer that is due, so the text of a
  /// request gets its frame within the interval.
  run timeWaitsForADueTimerTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .expect(runs.get(1).pendingSince == 0)
      .then(tick)
      .then(tick)
      .expect(anyTimerDue and textFramedInTime)
      .then(tick.fail())

  /// "#card-token-stream a request after a quiet interval runs at once".
  run quietIntervalTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(tick)
      .then(tick)
      .then(tick)
      .then(agentEvent(1, true))
      .expect(throttleTimes.get(1) == List(0, 3) and runs.get(1).timer == NONE)

  /// "#card-token-stream cancel drops the pending trailing call": the end of
  /// the run cancels the throttle.
  run endDropsTrailingFrameTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(runEnds(1, true))
      .then(tick)
      .then(tick)
      .then(timerFires(1).fail())

  /// Two lanes run two cards at once.
  run twoLanesTest =
    init
      .then(startCard(1))
      .then(startCard(2))
      .expect(twoLanesBusy)

  /// A lane runs one card at a time.
  run oneCardPerLaneTest =
    init
      .then(startCard(1))
      .then(startCard(1).fail())

  /// The session's task timeout ends a run at its deadline, with a `failed`
  /// frame when there is no text, and frees the lane.
  run theTimeoutEndsARunTest =
    init
      .then(startCard(1))
      .then(tick)
      .then(tick)
      .then(tick)
      .expect(not(canTimeOut(1)))
      .then(tick)
      .then(timeOut(1))
      .expect(and {
        framesOf(1) == List(Open, Failed),
        currentCard.get(1) == 0,
        timedOut,
      })

  /// A cancel whose interrupt the agent ignores leaves the run to the task
  /// timeout. Its frame is suppressed.
  run anIgnoredInterruptWaitsForTheTimeoutTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(appSkip(1))
      .then(sidecarCancel(false))
      .expect(not(canInterruptEnd(1)) and runs.get(1).ignored)
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(framesOf(1) == List(Open, Cancelled) and interruptIgnored)

  /// After the quiet point, no new card starts, the user stops nothing
  /// more, and the agent sends nothing more and does not end its run. A
  /// `.fail()` ends a run, so each action has its own run.
  action quietWithCard =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(goQuiet)
      .expect(quiet.on and quiet.steps == 0 and quiet.running == 1)

  run noCardAfterTheQuietPointTest = quietWithCard.then(startCard(2).fail())
  run noAgentEventAfterTheQuietPointTest = quietWithCard.then(agentEvent(1, true).fail())
  run noRunEndAfterTheQuietPointTest = quietWithCard.then(runEnds(1, true).fail())
  run noCancelAfterTheQuietPointTest = quietWithCard.then(appCancel(1).fail())
  run noSkipAfterTheQuietPointTest = quietWithCard.then(appSkip(1).fail())
  run noDeleteAfterTheQuietPointTest = quietWithCard.then(appDelete(1).fail())
  run noSecondQuietPointTest = quietWithCard.then(goQuiet.fail())

  /// After the quiet point, time does not pass while a frame waits.
  run noTickWhileAFrameWaitsTest =
    init
      .then(startCard(1))
      .then(goQuiet)
      .then(tick.fail())

  /// With nothing under way, time passes at once after the quiet point.
  run anIdleRunTicksTest =
    init
      .then(goQuiet)
      .then(tick)
      .expect(and { runsSettled, cardsSettled, quiet.steps == 1, quiet.ticks == 1 })

  /// Bounded liveness: a hung run with a trailing timer at the quiet point.
  /// The timer fires, the timeout ends the run with the text so far, and the
  /// card settles done. Time passes only when nothing else can run.
  run aHungCardSettlesByTheTimeoutTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(goQuiet)
      .expect(quiet.backlog == 2 and quiet.timerSet and anyReactionCanRun)
      .then(appReceive)
      .then(appReceive)
      .expect(not(anyReactionCanRun) and app.get(1).state == AStreaming)
      .then(tick)
      .then(tick)
      .then(timerFires(1))
      .then(appReceive)
      .expect(not(canTimeOut(1)))
      .then(tick)
      .then(tick)
      .then(timeOut(1))
      .then(appReceive)
      .expect(and {
        framesOf(1) == List(Open, Stream, Stream, Done),
        bodiesOf(1) == List(0, 1, 2, 2),
        app.get(1).state == ADone,
        timedOutWithText,
        runsSettled,
        cardsSettled,
        quiet.steps == 10,
        runsEndInTime,
        cardsSettleInTime,
      })

  /// A cancel in flight at the quiet point: the interrupt ends the run before
  /// time passes, and the card settles cancelled.
  run aCancelInFlightSettlesTheCardTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appCancel(1))
      .expect(app.get(1).state == ACancelled)
      .then(goQuiet)
      .expect(quiet.backlog == 3 and quiet.cancels == 1)
      .then(appReceive)
      .expect(app.get(1).state == ACancelled)
      .then(sidecarCancel(true))
      .expect(canInterruptEnd(1))
      .then(appReceive)
      .then(interruptEnds(1))
      .expect(and {
        framesOf(1) == List(Open, Stream, Cancelled),
        app.get(1).state == ACancelled,
        runsSettled,
        cardsSettled,
        quiet.steps == 4,
        quiet.interruptEnds == 1,
      })
      .then(tick)
      .expect(stoppedRunsEndInTime)
}

/// Each step of the liveness counterexamples: time passes until the bound.
/// With no task timeout, a hung agent holds its lane and its card's spinner.
module CardFramesNoTimeout_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = false, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aHungAgentHoldsTheCardTest =
    init
      .then(startCard(1))
      .then(goQuiet)
      .then(appReceive)
      .then(TIMEOUT.reps(_ => tick))
      .expect(not(canTimeOut(1)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { not(runsEndInTime), not(cardsSettleInTime), app.get(1).state == APending })
}

/// With no `failed` frame, a card whose run times out before any text keeps
/// its spinner.
module CardFramesNoFailedFrame_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = false, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aTimedOutCardKeepsItsSpinnerTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, false))
      .then(goQuiet)
      .then(appReceive)
      .then(appReceive)
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(framesOf(1) == List(Open, Pending) and runsSettled and not(anyReactionCanRun))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { runsEndInTime, not(cardsSettleInTime), app.get(1).state == APending })
}

/// With no `live.cancel()` at the end of a run, a trailing frame after the
/// answer shows a done card as streaming.
module CardFramesNoThrottleCancel_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = false,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aTrailingFrameAfterTheAnswerTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(runEnds(1, true))
      .expect(runs.get(1).timer == 2)
      .then(goQuiet)
      .then(appReceive)
      .then(appReceive)
      .then(appReceive)
      .expect(app.get(1).state == ADone)
      .then(tick)
      .then(tick)
      .then(timerFires(1))
      .then(appReceive)
      .expect(framesOf(1) == List(Open, Stream, Done, Stream) and app.get(1).state == AStreaming)
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { runsEndInTime, not(cardsSettleInTime) })
}

/// With no `cancelled` frame from handleCancel, a card that the user skipped
/// waits for a frame that never comes: the run's later frames are suppressed.
module CardFramesNoCancelFrame_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = false, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aSkippedCardKeepsItsSpinnerTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appSkip(1))
      .then(goQuiet)
      .then(appReceive)
      .expect(app.get(1).state == AStreaming)
      .then(sidecarCancel(true))
      .expect(cancelledCards == Set(1) and toApp == List())
      .then(interruptEnds(1))
      .expect(framesOf(1) == List(Open, Stream))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { runsEndInTime, not(cardsSettleInTime), app.get(1).state == AStreaming })
}

/// With no `cancelledCards.delete` in runCard's `finally`, the id of a
/// cancelled card stays in the set.
module CardFramesNoCleanup_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = false, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aCancelledCardStaysInTheSetTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(appCancel(1))
      .then(sidecarCancel(false))
      .then(goQuiet)
      .then(appReceive)
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(cancelledCards == Set(1) and runningCards == Set())
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { not(runsEndInTime), cardsSettleInTime, app.get(1).state == ACancelled })
}

/// When an interrupt does not end a run, a card that the user skipped holds
/// its lane while time passes, until the task timeout.
module CardFramesNoInterrupt_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = false, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aStoppedRunWaitsForTheTimeoutTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(appSkip(1))
      .then(goQuiet)
      .then(sidecarCancel(true))
      .then(appReceive)
      .expect(runs.get(1).interrupted and not(canInterruptEnd(1)) and not(anyReactionCanRun))
      .then(tick)
      .expect(and { not(stoppedRunsEndInTime), runningCards == Set(1), app.get(1).state == ACancelled })
}

/// When the app applies a stream frame to a card that it cancelled, a frame
/// in flight at Stop and Close shows the card as streaming again.
module CardFramesStreamAfterCancel_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 12,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = false,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./CardFrames"

  run aStreamFrameAfterStopAndCloseShowsStreamingTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appCancel(1))
      .expect(app.get(1).state == ACancelled)
      .then(appReceive)
      .expect(app.get(1).state == AStreaming and not(localCancelStands))
      .then(sidecarCancel(true))
      .then(appReceive)
      .expect(app.get(1).state == ACancelled and localCancelStands)
}

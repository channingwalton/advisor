// -*- mode: Bluespec; -*-
/// Scenario tests for CardFrames.qnt. They follow sidecar/src/guardedRun.test.ts,
/// sidecar/src/cancel.test.ts and sidecar/src/throttle.test.ts. The module
/// takes the constants of CardFramesLive.
module CardFrames_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  /// "guardedRun streams then sends the terminal outcome (issue #66)": the
  /// second chunk arrives within the interval, so the terminal frame carries it.
  run streamsThenTerminalTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .expect(not(coalescedRequest) and runs.get(1).timer == 2)
      .then(runEnds(1, true))
      .expect(and {
        sent.get(1) == List(Open, Stream, Done),
        runs.get(1).timer == NONE,
        currentCard.get(1) == 0,
      })

  /// "guardedRun reports a failed turn and its state (issue #66)".
  run failedTurnTest =
    init
      .then(startCard(1))
      .then(runEnds(1, false))
      .expect(sent.get(1) == List(Open, Failed))

  /// Activity before the first text shows on a pending frame.
  run activityBeforeTextTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, false))
      .expect(sent.get(1) == List(Open, Pending))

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
      .then(sidecarCancel)
      .expect(cancelledCards == Set(1) and cancelWhileRunning)
      .then(agentEvent(1, true))
      .then(tick)
      .then(tick)
      .then(timerFires(1))
      .then(runEnds(1, true))
      .expect(and {
        sent.get(1) == List(Open, Stream, Cancelled),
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
      .then(sidecarCancel)
      .expect(cancelledCards == Set() and lateCancel)
      .then(appReceive)
      .then(appReceive)
      .expect(app.get(1).state == ADone and answerAfterLocalCancel and appSettles)

  /// "#card-token-stream requests within the interval collapse into one
  /// trailing call".
  run trailingFrameTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .expect(sent.get(1) == List(Open, Stream) and coalescedRequest)
      .then(tick)
      .then(tick)
      .then(timerFires(1))
      .expect(sent.get(1) == List(Open, Stream, Stream) and throttleTimes.get(1) == List(0, 2))

  /// The trailing frame waits for the end of the interval.
  run noTrailingFrameBeforeIntervalTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(agentEvent(1, true))
      .then(tick)
      .then(timerFires(1).fail())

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
  /// frame, and frees the lane.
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
        sent.get(1) == List(Open, Failed),
        currentCard.get(1) == 0,
        timedOut,
      })

  /// After the quiet point, no new card starts, the user cancels nothing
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
  /// The timer fires, the timeout ends the run, and the card settles failed.
  /// Time passes only when nothing else can run.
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
        sent.get(1) == List(Open, Stream, Stream, Failed),
        app.get(1).state == AFailed,
        runsSettled,
        cardsSettled,
        quiet.steps == 10,
        runsEndInTime,
        cardsSettleInTime,
      })

  /// A frame that was in flight when the user cancelled puts the card back
  /// to streaming. The `cancelled` frame of handleCancel comes after it, and
  /// settles the card. The timeout ends the run, and its frame is suppressed.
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
      .expect(app.get(1).state == AStreaming)
      .then(sidecarCancel)
      .then(appReceive)
      .expect(app.get(1).state == ACancelled)
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(and {
        sent.get(1) == List(Open, Stream, Cancelled),
        app.get(1).state == ACancelled,
        runsSettled,
        cardsSettled,
        quiet.steps == 8,
      })
}

/// Each step of the liveness counterexamples: time passes until the bound.
/// With no task timeout, a hung agent holds its lane and its card's spinner.
module CardFramesNoTimeout_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = false, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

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

/// With no `failed` frame, a card whose run times out keeps its spinner.
module CardFramesNoFailedFrame_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = false, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aTimedOutCardKeepsItsSpinnerTest =
    init
      .then(startCard(1))
      .then(agentEvent(1, true))
      .then(goQuiet)
      .then(appReceive)
      .then(appReceive)
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(sent.get(1) == List(Open, Stream) and runsSettled and not(anyReactionCanRun))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { runsEndInTime, not(cardsSettleInTime), app.get(1).state == AStreaming })
}

/// With no `live.cancel()` at the end of a run, a trailing frame after the
/// answer shows a done card as streaming.
module CardFramesNoThrottleCancel_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = false,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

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
      .expect(sent.get(1) == List(Open, Stream, Done, Stream) and app.get(1).state == AStreaming)
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { runsEndInTime, not(cardsSettleInTime) })
}

/// With no `cancelled` frame from handleCancel, a frame in flight at the
/// user's cancel shows the card as streaming, and the run's later frames are
/// suppressed.
module CardFramesNoCancelFrame_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = false, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aFrameInFlightAtTheCancelTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(agentEvent(1, true))
      .then(appCancel(1))
      .then(goQuiet)
      .then(appReceive)
      .expect(app.get(1).state == AStreaming)
      .then(sidecarCancel)
      .expect(cancelledCards == Set(1) and toApp == List())
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(sent.get(1) == List(Open, Stream))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { runsEndInTime, not(cardsSettleInTime), app.get(1).state == AStreaming })
}

/// With no `cancelledCards.delete` in runCard's `finally`, the id of a
/// cancelled card stays in the set.
module CardFramesNoCleanup_test {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = false,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).* from "./CardFrames"

  run aCancelledCardStaysInTheSetTest =
    init
      .then(startCard(1))
      .then(appReceive)
      .then(appCancel(1))
      .then(sidecarCancel)
      .then(goQuiet)
      .then(appReceive)
      .then(TIMEOUT.reps(_ => tick))
      .then(timeOut(1))
      .expect(cancelledCards == Set(1) and runningCards == Set())
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { not(runsEndInTime), cardsSettleInTime, app.get(1).state == ACancelled })
}

// -*- mode: Bluespec; -*-
/// Scenario tests for CardFrames.qnt. They follow sidecar/src/guardedRun.test.ts,
/// sidecar/src/cancel.test.ts and sidecar/src/throttle.test.ts.
module CardFrames_test {
  import CardFrames(LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2).* from "./CardFrames"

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
}

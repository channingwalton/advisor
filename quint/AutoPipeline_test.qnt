// -*- mode: Bluespec; -*-
/// Scenario tests for AutoPipeline.qnt. They follow
/// sidecar/src/autoPipeline.test.ts.
module AutoPipeline_test {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).* from "./AutoPipeline"

  /// One classify pass that the classifier answers with `ts`.
  action pass(ts: List[str]): bool =
    timerFires.then(classifyEnds(st.nextPass - 1, Triggers(ts)))

  /// A session start whose warm-up has ended, so that every lane is free.
  action freshSession: bool =
    sessionStart.then(warmUpEnds(0))

  /// A classify still running when Auto cards goes off starts no card.
  run autoOffDropsRunningClassifyTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .expect(st.inflight.length() == 1)
      .then(setAuto(false))
      .then(classifyEnds(0, Triggers(List("a"))))
      .expect(ab.dispatched == List() and ab.staleResults == 1)

  /// Research waiting for a lane is dropped when Auto cards goes off, and can come up again.
  run autoOffDropsQueuedResearchTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(pass(List("b", "c")))
      .expect(st.busy == List(true, true))
      .then(utterance)
      .then(pass(List("d", "e")))
      .expect(st.queue.length() == 2)
      .then(setAuto(false))
      .expect(and {
        st.queue == List(),
        not(st.covered.keys().contains("d")),
        st.covered.keys().contains("b"),
      })

  /// A classify waiting out the pause is cancelled when Auto cards goes off.
  run autoOffCancelsTimerTest =
    init
      .then(freshSession)
      .then(utterance)
      .expect(st.timerArmed)
      .then(setAuto(false))
      .expect(not(st.timerArmed))
      .then(timerFires.fail())

  /// Turning Auto cards back on classifies only what is said from then on.
  run autoResumeNewSpeechTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(setAuto(false))
      .then(utterance)
      .then(setAuto(true))
      .expect(st.cursor == 2 and ab.skipped == Set(1, 2))
      .then(utterance)
      .then(timerFires)
      .expect(st.inflight[0].window == List(3))

  /// A classify from before an off-and-on drops its result and keeps the skip.
  run staleClassifyKeepsSkipTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(setAuto(false))
      .then(setAuto(true))
      .then(classifyEnds(0, Triggers(List("a"))))
      .expect(st.cursor == 1 and ab.judged == List() and ab.dispatched == List())

  /// A failed classify re-feeds its window; a successful one moves past it (#43).
  run failedClassifyRefeedsTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(classifyEnds(0, Failed))
      .expect(st.cursor == 0 and st.failStreak == 1)
      .then(utterance)
      .then(timerFires)
      .expect(st.inflight[0].window == List(1, 2))
      .then(classifyEnds(1, Triggers(List())))
      .expect(st.cursor == 2 and ab.judged == List(1, 2) and st.failStreak == 0)

  /// A classify still running across a session restart neither starts cards nor moves the cursor.
  run sessionRestartTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(sessionStart)
      .then(utterance)
      .then(classifyEnds(0, Triggers(List("a"))))
      .expect(st.cursor == 0 and ab.dispatched == List() and st.entries == List(2))

  /// Ending the session drops research still waiting for a lane.
  run sessionEndDropsQueueTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(pass(List("b", "c")))
      .then(utterance)
      .then(pass(List("a")))
      .expect(st.queue.length() == 1)
      .then(sessionEnd)
      .expect(st.queue == List() and not(st.timerArmed))

  /// After three failed classifies the window is given up on (#43).
  run giveUpAfterThreeFailuresTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(classifyEnds(0, Failed))
      .then(utterance)
      .then(timerFires)
      .then(classifyEnds(1, Failed))
      .then(utterance)
      .then(timerFires)
      .then(classifyEnds(2, Failed))
      .expect(st.cursor == 3 and ab.givenUp == Set(1, 2, 3) and st.failStreak == 0)

  /// A covered subject makes no second card; its cover expires after the TTL.
  run coveredSubjectTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(pass(List("a")))
      .then(utterance)
      .then(pass(List("a")))
      .expect(ab.dispatched.length() == 1 and ab.coveredSkips == 1)
      .then(tick).then(tick).then(tick)
      .then(utterance)
      .then(pass(List("e", "a")))
      .expect(ab.expired == 1 and ab.dispatched.length() == 2 and st.queue == List({ subject: "a", anchor: 3 }))

  /// A line heard while a classify runs makes it run again once it ends.
  run rerunTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(utterance)
      .then(timerFires)
      .expect(st.rerunWanted and st.inflight.length() == 1)
      .then(classifyEnds(0, Triggers(List())))
      .expect(st.timerArmed and not(st.rerunWanted) and st.cursor == 1)
      .then(timerFires)
      .expect(st.inflight[0].window == List(2))

  /// Research that the queue bound drops is not covered, so it can come up again.
  run queueOverflowTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(pass(List("b", "c")))
      .then(utterance)
      .then(pass(List("d", "e")))
      .then(utterance)
      .then(pass(List("a")))
      .expect(and {
        ab.overflows == 1,
        st.queue.length() == 2,
        not(st.covered.keys().contains("d")),
      })

  /// The warm-up at a session start holds its lane, so the first card takes
  /// another lane or waits; the end of the warm-up hands the lane to the
  /// card that waits (#168).
  run warmUpHoldsItsLaneTest =
    init
      .then(sessionStart)
      .expect(st.warming == Set(0) and st.busy == List(true, false))
      .then(utterance)
      .then(pass(List("b", "c")))
      .expect(and {
        st.researching.keys() == Set(1),
        st.queue == List({ subject: "c", anchor: 1 }),
        noCardBehindWarmUp,
      })
      .then(warmUpEnds(0))
      .expect(and {
        st.warming == Set(),
        st.queue == List(),
        st.researching.get(0).subject == "c",
      })

  /// A finished research lane takes the next queued research.
  run laneTakesQueuedResearchTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(pass(List("b", "c")))
      .then(utterance)
      .then(pass(List("a")))
      .then(researchEnds(0))
      .expect(st.queue == List() and st.researching.get(0).subject == "a")

  /// A line that comes during a classify is judged by the next pass, also
  /// when nothing more is said.
  run aLineDuringAClassifyIsJudgedInSilenceTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(utterance)
      .then(timerFires)
      .expect(st.rerunWanted)
      .then(goQuiet(false))
      .then(classifyEnds(0, Triggers(List())))
      .expect(not(linesSettled) and st.timerArmed)
      .then(timerFires)
      .then(classifyEnds(1, Triggers(List())))
      .expect(linesSettled and waitingLines == Set() and not(anyTaskCanRun))

  /// In silence, the lines of a failed pass wait for the next line (issue #43).
  run aFailedPassWaitsInSilenceTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(timerFires)
      .then(goQuiet(true))
      .expect(not(canClassifyEnd(true)))
      .then(classifyEnds(0, Failed))
      .expect(linesSettled and waitingLines == Set(1) and not(anyTaskCanRun))
      .then(tick)
      .expect(waitingLines == Set(1))

  /// The queue drains as the cards end, with no new line.
  run theQueueDrainsInSilenceTest =
    init
      .then(freshSession)
      .then(utterance)
      .then(pass(List("b", "c")))
      .then(utterance)
      .then(pass(List("d", "e")))
      .then(goQuiet(false))
      .expect(st.queue.length() == 2 and not(researchSettled))
      .then(researchEnds(0))
      .then(researchEnds(1))
      .expect(st.queue == List())
      .then(researchEnds(0))
      .then(researchEnds(1))
      .expect(researchSettled and not(anyTaskCanRun))
}

/// The race that the lock prevents, as a fixed trace.
module AutoPipelineRace_test {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = false,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).* from "./AutoPipeline"

  /// A second pass starts while the first runs, from the same cursor, so the
  /// first line goes to the classifier twice.
  run doubleJudgeWithoutLockTest =
    init
      .then(sessionStart)
      .then(utterance)
      .then(timerFires)
      .then(utterance)
      .then(timerFires)
      .expect(st.inflight.length() == 2)
      .then(classifyEnds(0, Triggers(List())))
      .then(classifyEnds(1, Triggers(List())))
      .expect(not(noDoubleJudge))
}

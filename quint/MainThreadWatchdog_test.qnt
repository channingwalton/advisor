// -*- mode: Bluespec; -*-
/// Scenario tests for MainThreadWatchdog.qnt. The class has no unit tests of
/// its own; these follow StallDetectorTests.swift through the two threads.
module MainThreadWatchdog_test {
  import MainThreadWatchdog(
    THRESHOLD = 3, MAX_TICK = 2, USE_LOCK = true, USE_PING_GUARD = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 14).* from "./MainThreadWatchdog"

  run thresholdAssumptionTest = assert(THRESHOLD > 0)

  action tick: bool = tickRead.then(tickWrite)
  action answer: bool = answerRead.then(answerWrite)

  /// A tick pings; the main thread answers; the next tick pings again.
  run aHealthyMainThreadAnswersEachPingTest =
    init
      .then(tick)
      .expect(mainQueue == 1 and detector.pending == Some(0))
      .then(answer)
      .expect(mainQueue == 0 and detector == freshDetector)
      .then(advance(1))
      .then(tick)
      .expect(detector.pending == Some(1) and reports == List())

  /// A main thread that does not run the block is reported once, and its
  /// answer logs the recovery.
  run aStallIsReportedOnceAndItsRecoveryLoggedTest =
    init
      .then(tick)
      .then(advance(2)).then(tick).expect(reports == List() and mainQueue == 1)
      .then(advance(1)).then(tick).expect(reports == List(3))
      .then(advance(2)).then(tick).expect(reports == List(3) and mainQueue == 1)
      .then(answer)
      .expect(recoveries == 1 and noFalseStall)

  /// While the watchdog is in its `withLock` body, the main thread waits.
  run theLockBlocksTheMainThreadTest =
    init
      .then(tick)
      .then(tickRead)
      .expect(lock == HeldBy(Watchdog))
      .then(answerRead.fail())

  /// One fire of the timer, after the quiet point.
  action quietTick(dt: int): bool = advance(dt).then(tickRead).then(tickWrite)

  /// The main thread gets stuck with an empty queue: the next tick sends a
  /// ping, and the stall is reported THRESHOLD later.
  run aStuckMainThreadIsReportedTest =
    init
      .then(goQuiet(true))
      .then(tickRead).then(tickWrite)
      .expect(mainQueue == 1 and not(canAnswerRead) and not(canTickRead))
      .then(quietTick(1))
      .then(quietTick(1))
      .expect(not(blockReported))
      .then(quietTick(1))
      .expect(blockReported and reports == List(3))

  /// A main thread that answers: no time passes until it did.
  run anAnsweringMainThreadIsNotReportedTest =
    init
      .then(goQuiet(false))
      .then(tickRead).then(tickWrite)
      .expect(anyTaskCanRun)
      .then(answerRead).then(answerWrite)
      .expect(not(anyTaskCanRun) and detector.pending == None)
}

/// The race that the lock prevents, as a fixed trace.
module MainThreadWatchdogRace_test {
  import MainThreadWatchdog(
    THRESHOLD = 3, MAX_TICK = 2, USE_LOCK = false, USE_PING_GUARD = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 14).* from "./MainThreadWatchdog"

  /// The main thread clears the ping while a tick holds a copy of the struct;
  /// the tick writes the old ping back. No new ping goes out, and a stall is
  /// reported while no ping block waits.
  run lostAnswerGivesAFalseStallTest =
    init
      .then(tickRead).then(tickWrite)
      .then(answerRead)
      .then(tickRead)
      .then(answerWrite)
      .then(tickWrite)
      .expect(and {
        detector.pending == Some(0),
        mainQueue == 0,
        not(pendingIsTheWaitingBlock),
      })
      .then(advance(2)).then(advance(1))
      .then(tickRead).then(tickWrite)
      .expect(and {
        reports == List(3),
        not(noFalseStall),
      })
}

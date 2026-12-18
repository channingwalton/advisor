// -*- mode: Bluespec; -*-
/// Scenario tests for StallDetector.qnt. They follow
/// App/Tests/AdvisorTests/StallDetectorTests.swift, in whole units.
module StallDetector_test {
  import StallDetector(THRESHOLD = 5, MAX_TICK = 3, REPORTS_ONCE = true, REPLY_RESETS = true).* from "./StallDetector"

  run thresholdAssumptionTest = assert(THRESHOLD > 0)

  /// req_stall_sample: one report per stall, with the measured length, and
  /// the answer gives how long the stall lasted.
  run reqStallSampleTest =
    init
      .then(ping).expect(lastPinged)
      .then(tick(1)).then(check).expect(lastStall == None)
      .then(tick(3)).then(check).expect(lastStall == None)
      .then(tick(2)).then(check).expect(lastStall == Some(6))
      .then(tick(3)).then(check).expect(lastStall == None)
      .then(tick(1)).then(replied).expect(lastReplied == Some(10))
      .expect(pending == None and not(reported))

  /// A stall that starts just after an answered ping is caught only by the next ping.
  run aStallJustAfterAnAnswerIsCaughtByTheNextPingTest =
    init
      .then(ping).then(replied).expect(lastReplied == None)
      .then(tick(1)).then(check).expect(lastStall == None)
      .then(ping).expect(lastPinged)
      .then(tick(3)).then(check).then(ping).expect(lastStall == None and not(lastPinged))
      .then(tick(2)).then(check).expect(lastStall == Some(5))

  /// Answers keep the main thread healthy.
  run answersKeepTheMainThreadHealthyTest =
    init
      .then(ping).then(replied).then(tick(1)).then(check).expect(lastStall == None)
      .then(ping).then(replied).then(tick(1)).then(check).expect(lastStall == None)
      .then(ping).then(replied).expect(lastReplied == None)

  /// A late tick is not a stall when the last ping was answered.
  run aLateTickIsNotAStallTest =
    init
      .then(ping).then(replied)
      .then(tick(3)).then(tick(3)).then(tick(3)).then(tick(1))
      .then(check).expect(lastStall == None)

  /// One unanswered ping at a time.
  run oneUnansweredPingAtATimeTest =
    init
      .then(ping).expect(lastPinged)
      .then(tick(1)).then(ping).expect(not(lastPinged))
      .then(replied)
      .then(tick(1)).then(ping).expect(lastPinged)

  /// A later stall is reported again.
  run aLaterStallIsReportedAgainTest =
    init
      .then(ping)
      .then(tick(3)).then(tick(2)).then(check).expect(lastStall == Some(5))
      .then(tick(2)).then(replied)
      .then(tick(1)).then(ping)
      .then(tick(3)).then(tick(1)).then(check).expect(lastStall == None)
      .then(tick(1)).then(check).expect(lastStall == Some(5))
      .then(tick(1)).then(check).expect(lastStall == None)
      .expect(secondStall)
}

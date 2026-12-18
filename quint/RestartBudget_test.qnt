// -*- mode: Bluespec; -*-
/// Scenario tests for RestartBudget.qnt. They follow the RestartBudget tests
/// in App/Tests/AdvisorTests/CaptureRecoveryTests.swift, with the window
/// scaled from 60 s to 6 s.
module RestartBudget_test {
  import RestartBudget(LIMIT = 2, WINDOW = 6, MAX_TICK = 4, CHECKS_LIMIT = true, REFUSAL_IS_FREE = true).* from "./RestartBudget"

  run budgetAssumptionTest = assert(LIMIT > 0 and WINDOW > 0)

  /// [0, 1, 2] → granted, granted, refused (limit 2).
  run allowsTheLimitWithinTheWindowTest =
    init
      .then(take).expect(lastGranted)
      .then(tick(1)).then(take).expect(lastGranted)
      .then(tick(1)).then(take).expect(not(lastGranted))
      .expect(attempts == List(0, 1))

  /// [0, 3, 5, 6, 7] → at 6 s the first attempt is exactly 6 s old and leaves.
  run refillsAsAttemptsLeaveTheWindowTest =
    init
      .then(take).expect(lastGranted)
      .then(tick(3)).then(take).expect(lastGranted)
      .then(tick(2)).then(take).expect(not(lastGranted))
      .then(tick(1)).then(take).expect(lastGranted)
      .expect(attempts == List(3, 6))
      .then(tick(1)).then(take).expect(not(lastGranted))

  /// A refusal does not use an attempt: [0, 0, 1, 2, 3, 4, 5, 6].
  run refusalDoesNotUseAnAttemptTest =
    init
      .then(take).then(take).expect(lastGranted)
      .then(tick(1)).then(take).expect(not(lastGranted))
      .then(tick(4)).then(take).expect(not(lastGranted))
      .then(tick(1)).then(take).expect(lastGranted)
      .expect(attempts == List(6))
}

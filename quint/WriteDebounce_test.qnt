// -*- mode: Bluespec; -*-
/// Scenario tests for WriteDebounce.qnt. They follow
/// App/Tests/AdvisorTests/WriteDebounceTests.swift (whole seconds only).
module WriteDebounce_test {
  import WriteDebounce(QUIET = 2, MAXIMUM = 10, MAX_TICK = 3, CAPS_WAIT = true, WRITE_CLEARS = true).* from "./WriteDebounce"

  /// The design needs a maximum of at least the quiet period.
  run settingsAssumptionTest = assert(QUIET > 0 and MAXIMUM >= QUIET)

  run aSingleChangeWaitsTheQuietPeriodTest =
    init.then(delay).expect(lastDelay == 2)

  run eachChangeRestartsTheQuietPeriodTest =
    init
      .then(delay)
      .then(tick(2))
      .then(delay)
      .expect(lastDelay == 2)
      .then(tick(1))
      .then(delay)
      .expect(lastDelay == 2)

  /// 9 s in: 1 s of the 10 s left, less than the 2 s quiet period.
  run theWaitShrinksToTheMaximumFromTheFirstChangeTest =
    init
      .then(delay)
      .then(tick(3))
      .then(delay)
      .then(tick(3))
      .then(delay)
      .then(tick(3))
      .then(delay)
      .expect(lastDelay == 1 and firstChange == Some(0))

  run aChangePastTheMaximumWritesAtOnceTest =
    init
      .then(delay)
      .then(tick(3)).then(tick(3)).then(tick(3)).then(tick(1))
      .then(delay)
      .expect(lastDelay == 0)
      .then(tick(2))
      .then(delay)
      .expect(lastDelay == 0)

  run aWriteStartsTheMaximumAgainTest =
    init
      .then(delay)
      .then(written)
      .expect(firstChange == None)
      .then(tick(3)).then(tick(3)).then(tick(3)).then(tick(3)).then(tick(3)).then(tick(3)).then(tick(2))
      .then(delay)
      .expect(lastDelay == 2 and firstChange == Some(20))
      .then(tick(1))
      .then(delay)
      .expect(lastDelay == 2)

  /// The clock does not stand still in a tick.
  run tickNeedsTimeTest = init.then(tick(0).fail())
}

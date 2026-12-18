// -*- mode: Bluespec; -*-
/// Scenario tests for AsyncQueue.qnt. AsyncQueue has no unit tests of its
/// own; the scenarios follow its use as the prompt stream in agent.ts and as
/// the fake event streams in agent.test.ts and codex.test.ts.
module AsyncQueue_test {
  import AsyncQueue(VALUES = Set(1, 2, 3), PUSH_SERVES_WAITER = true, END_RELEASES = true).* from "./AsyncQueue"

  /// A value that waits goes to the next call.
  run bufferedValueTest =
    init
      .then(push(1))
      .then(push(2))
      .then(callNext)
      .expect(and { results.get(0) == Value(1), items == List(2), fifo })

  /// A call that waits gets the next pushed value.
  run waitingCallTest =
    init
      .then(callNext)
      .expect(resolvers == List(0) and results.get(0) == Waiting)
      .then(push(3))
      .expect(and { results.get(0) == Value(3), resolvers == List(), items == List() })

  /// Two waiting calls get the values in call order.
  run waitersInOrderTest =
    init
      .then(callNext)
      .then(callNext)
      .then(push(1))
      .then(push(2))
      .expect(results.get(0) == Value(1) and results.get(1) == Value(2))

  /// `end()` releases every waiting call with done, and later calls get done.
  run endReleasesWaitersTest =
    init
      .then(callNext)
      .then(callNext)
      .then(end)
      .expect(and { results.get(0) == Done, results.get(1) == Done, resolvers == List(), endReleasedWaiter })
      .then(callNext)
      .expect(results.get(2) == Done)

  run nextAfterEndIsNotAReleasedWaiterTest =
    init
      .then(end)
      .then(callNext)
      .expect(results.get(0) == Done and not(endReleasedWaiter))

  /// A value that waits when `end()` comes still goes to the next call.
  run valueBeforeEndTest =
    init
      .then(push(2))
      .then(end)
      .then(callNext)
      .expect(results.get(0) == Value(2))
      .then(callNext)
      .expect(results.get(1) == Done)
}

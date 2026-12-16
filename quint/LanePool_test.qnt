// -*- mode: Bluespec; -*-
/// Scenario tests for LanePool.qnt. They follow the #lane-pool tests in
/// sidecar/src/lanes.test.ts.
module LanePool_test {
  import LanePool(
    SIZES = Set(1, 2, 3), INITIAL_SIZE = 2, MAX_WAITING = 2,
    USE_RELEASE_TRIM = true, USE_RELEASE_DRAIN = true, QUIET_ODDS = 0, SETTLE_STEPS = 2).* from "./LanePool"

  /// Grows lazily to its size and hands out idle lanes within it.
  run growsLazilyTest =
    init
      .expect(pool.made == List())
      .then(claim)
      .expect(pool.made == List(0, 1) and lastFree == 0)
      .then(claim)
      .expect(lastFree == 1)
      .then(claim)
      .expect(lastFree == -1 and freeAgrees)

  /// Shrinking resets idle excess lanes at once, and sheds them.
  run shrinkDropsIdleExcessTest =
    init
      .then(resize(3))
      .then(free)
      .then(resize(1))
      .expect(and {
        pool.lanes == List(0),
        pool.shed == List(1, 2),
        pool.resets.get(0) == 0,
      })

  /// A busy excess lane finishes its card, is never dispatched to, then goes at release.
  run busyExcessGoesAtReleaseTest =
    init
      .then(claim)
      .then(claim)
      .then(resize(1))
      .expect(pool.lanes == List(0, 1) and pool.resets.get(1) == 0)
      .then(release(0))
      .then(claim)
      .expect(lastFree == 0)
      .then(release(1))
      .expect(pool.lanes == List(0) and pool.shed == List(1) and pool.resets.get(1) == 1)

  /// A grow after a shrink never mints a name still in use.
  run growAfterShrinkTest =
    init
      .then(resize(3))
      .then(claim)
      .then(claim)
      .then(claim)
      .then(release(1))
      .then(resize(1))
      .then(resize(3))
      .then(claim)
      .expect(namesUnique and pool.info.get(lastFree).name == 1)

  /// A session start mid-card aborts the busy lane but keeps it listed until it releases.
  run resetRetiresBusyLaneTest =
    init
      .then(resize(1))
      .then(claim)
      .then(reset)
      .expect(and {
        pool.retired == List(0),
        pool.shed == List(0),
        pool.resets.get(0) == 1,
        pool.lanes == List(1),
        pool.info.get(1).name == 1,
      })
      .then(release(0))
      .expect(pool.retired == List() and pool.shed == List(0))

  /// A second session start while a lane is retired retires the next, and drops each once.
  run secondResetTest =
    init
      .then(resize(1))
      .then(claim)
      .then(reset)
      .then(claim)
      .then(reset)
      .expect(and {
        pool.retired == List(0, 1),
        pool.shed == List(0, 1),
        pool.info.get(2).name == 2,
        shedOnce,
      })

  /// Reset drops every session and rebuilds to size.
  run resetRebuildsTest =
    init
      .then(free)
      .then(reset)
      .expect(and {
        pool.made == List(0, 1, 0, 1),
        pool.shed == List(0, 1),
        pool.lanes == List(2, 3),
      })

  /// Release of a lane that the caller does not hold is disabled.
  run releaseIdleIsDisabledTest =
    init
      .then(free)
      .expect(pool.lanes == List(0, 1))
      .then(release(0).fail())

  /// A card that waits gets the lane of the next card that ends.
  run aFreedLaneGoesToTheWaiterTest =
    init
      .then(claim)
      .then(claim)
      .then(claim)
      .expect(waiting == 1 and lastFree == -1)
      .then(goQuiet)
      .expect(not(canDrain))
      .then(release(1))
      .expect(canDrain)
      .then(claimWaiting)
      .expect(waiting == 0 and lastFree == 1 and claimed == Set(0, 1))
      .then(release(0))
      .then(release(1))
      .expect(not(anyTaskCanRun) and claimed == Set())
      .then(tick)

  /// The lane that comes free is past the new size: the card waits for one
  /// within it.
  run aWaiterIsNotServedByAnExcessLaneTest =
    init
      .then(claim)
      .then(claim)
      .then(claim)
      .then(resize(1))
      .then(goQuiet)
      .then(release(1))
      .expect(pool.lanes == List(0))
      .then(claimWaiting)
      .expect(waiting == 1 and lastFree == -1 and not(canDrain))
      .then(release(0))
      .then(claimWaiting)
      .expect(waiting == 0 and lastFree == 0)
}

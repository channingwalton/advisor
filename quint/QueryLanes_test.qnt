// -*- mode: Bluespec; -*-
/// Scenario tests for QueryLanes.qnt. They follow the #query-lane and
/// #query-busy tests in sidecar/src/lanes.test.ts (with MAX = 3, as there).
module QueryLanes_test {
  import QueryLanes(MAX = 3, USE_RELEASE_DROP = true, QUIET_ODDS = 0, SETTLE_STEPS = 1).* from "./QueryLanes"

  /// A session start retires a query lane mid-answer, which is dropped after its card.
  run resetRetiresBusyLaneTest =
    init
      .then(take(true))
      .then(reset(true))
      .expect(and {
        lanes.resets.get(0) == 0,
        lanes.current == 1,
        lanes.info.get(1) == { name: 1, busy: false },
        lanes.transient == List(0),
      })
      .then(release(0))
      .expect(lanes.resets.get(0) == 1 and lanes.transient == List())

  /// A session start drops an idle query lane at once; a release keeps the current lane warm.
  run resetDropsIdleLaneTest =
    init
      .then(reset(true))
      .expect(lanes.resets.get(0) == 1 and lanes.current == 1 and lanes.shed == List(0))
      .then(take(true))
      .then(release(1))
      .expect(lanes.info.get(1).busy == false and lanes.resets.get(1) == 0)

  /// A retired lane's name is free again once its card is over.
  run retiredNameFreedTest =
    init
      .then(take(true))
      .then(reset(true))
      .expect(lanes.info.get(0).name == 0 and lanes.info.get(1).name == 1)
      .then(release(0))
      .then(reset(true))
      .expect(lanes.info.get(lanes.current).name == 0)

  /// A fresh lane that cannot be made leaves the lanes as they were.
  run resetMakeThrowsTest =
    init
      .then(take(true))
      .then(reset(false))
      .expect(lanes.current == 0 and lanes.transient == List() and lanes.resets.get(0) == 0)

  /// A query while the current lane answers gets an extra lane, dropped when its card is over.
  run extraLaneTest =
    init
      .then(take(true))
      .then(take(true))
      .expect(lastTake == Granted(1) and lanes.info.get(1).name == 1 and lanes.current == 0)
      .then(release(1))
      .expect(lanes.resets.get(1) == 1 and lanes.shed == List(1) and lanes.transient == List())
      .then(release(0))
      .expect(lanes.resets.get(0) == 0)

  /// No lane past the cap of busy query lanes.
  run capTest =
    init
      .then(take(true))
      .then(take(true))
      .then(take(true))
      .then(take(true))
      .expect(lastTake == Refused and lanes.made.length() == 3)
      .then(release(1))
      .then(take(true))
      .expect(lanes.info.get(3).name == 1)

  /// After a session start, its own lane runs, and the cap counts retired lanes.
  run ownLaneAfterResetTest =
    init
      .then(take(true))
      .then(take(true))
      .then(take(true))
      .then(reset(true))
      .then(take(true))
      .expect(lastTake == Granted(lanes.current))
      .then(take(true))
      .expect(lastTake == Refused and busyPastCap)

  /// An extra lane that cannot be made: the take fails and nothing changes.
  run extraMakeThrowsTest =
    init
      .then(take(true))
      .then(take(false))
      .expect(lastTake == Threw and lanes.transient == List() and lanes.made == List(0))

  /// The cards end in silence: only the current lane is left, and it is idle.
  run theLanesComeBackTest =
    init
      .then(take(true))
      .then(reset(true))
      .then(take(true))
      .then(take(true))
      .then(goQuiet)
      .expect(quiet.backlog == 3 and lanes.transient == List(0, 2))
      .then(release(0))
      .then(release(1))
      .then(release(2))
      .expect(lanes.transient == List() and not(needsExtra(lanes)) and not(anyTaskCanRun))
      .then(tick)
}

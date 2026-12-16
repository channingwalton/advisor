// -*- mode: Bluespec; -*-
/**
 * The research pool: persistent card lanes, `research0…`, grown lazily to a
 * size that the app can change.
 *
 * Source: sidecar/src/lanes.ts, class LanePool.
 *
 * The code state mirrors the private fields `lanes`, `retired` and `max`.
 * A lane is an object with a name and a `busy` flag; the model keys each
 * lane by an id in creation order (`info`), and a name `n` is `research<n>`.
 * The pool also records what the injected functions see: the names that
 * `make` minted (`made`), the lanes that `shed` got (`shed`), and the session
 * resets of each lane (`resets`).
 *
 * The abstract model is the set of lanes that the caller holds (`claimed`):
 * AutoPipeline marks a lane busy after `free()` returns it (the `claim`
 * action here), and gives it back through `release`.
 *
 * Main properties: lane names are unique across the pool and the retired
 * lanes, because a name keys a transcript cursor; a claimed lane stays listed
 * (in `all`) until its release; each lane that leaves is reset and shed
 * exactly once; `free()` returns only an idle lane within the size.
 *
 * Bounded liveness (issue #170; see README.md). The pool itself starts
 * nothing: it answers the calls of AutoPipeline. So the check also models the
 * caller's part: a card that gets no lane waits (`waiting`), and the caller
 * asks again (`claimWaiting`, its `drain()`) after each release and each
 * resize (`drainDue`); a session start empties its queue. The safety and
 * replay instances have MAX_WAITING = 0, so no card waits in them.
 * At the quiet point (`goQuiet`), no new card, resize or session start comes,
 * and each card that holds a lane still ends (CardFrames.qnt). After it only
 * releases and the caller's drains run, and `tick` (time passes) fires only
 * when none of them can. Then, within SETTLE_STEPS steps plus two steps for
 * each card that held a lane or waited at the quiet point (`backlog`: its
 * release, and the drain after it, which can find no lane):
 * - each card that waited got a lane (`waitersServedInTime`);
 * - every lane is idle, the pool is within its size, and no retired lane is
 *   listed (`poolSettlesInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 1 step beyond the backlog, and SETTLE_STEPS = 2 adds a margin.
 * Two constants take out a guard that these invariants depend on:
 * - USE_RELEASE_TRIM = false removes the `trim()` of `release`: an excess lane
 *   stays, with its CLI, until the next dispatch.
 * - USE_RELEASE_DRAIN = false removes the caller's `drain()` after a release:
 *   a card waits for ever on a free lane.
 *
 * Left out: a session reset that throws (the unit test "a drop that throws
 * at reset still retires that lane once" covers it), and the sessions
 * themselves (a reset is a count).
 */
module LanePool {
  /// The sizes that the app can set.
  const SIZES: Set[int]
  /// The size at construction.
  const INITIAL_SIZE: int
  /// The most cards that wait for a lane (0: no card waits).
  const MAX_WAITING: int
  /// true models `trim()` in `release`.
  const USE_RELEASE_TRIM: bool
  /// true models the caller's `drain()` after a release.
  const USE_RELEASE_DRAIN: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet
  /// point, on top of the backlog.
  const SETTLE_STEPS: int

  type LaneId = int
  /// `name` is n in `research<n>`.
  type LaneRec = { name: int, busy: bool }

  type Pool = {
    lanes: List[LaneId],
    retired: List[LaneId],
    max: int,
    info: LaneId -> LaneRec,
    shed: List[LaneId],
    resets: LaneId -> int,
    made: List[int],
    nextId: LaneId,
  }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // The steps after the quiet point.
    steps: int,
    // Two steps for each card that held a lane or waited for one at the
    // quiet point: its release, and the drain after it.
    backlog: int,
    // What went on at the quiet point (for the observations).
    waited: bool,
    excess: bool,
    retired: bool,
  }

  var pool: Pool
  /// The lanes that the caller holds (the abstract model).
  var claimed: Set[LaneId]
  /// Every lane that the caller ever held.
  var everClaimed: Set[LaneId]
  /// The lane that the last `free()` returned, or -1 for undefined.
  var lastFree: LaneId
  /// The last `free()` result agreed with the abstract rule (`freeRule`).
  var lastFreeValid: bool
  /// The cards that wait for a lane, in the caller's queue.
  var waiting: int
  /// The caller drains its queue next.
  var drainDue: bool
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def minOf(a: int, b: int): int = if (a < b) a else b

  pure def allIds(p: Pool): List[LaneId] = p.lanes.concat(p.retired)

  pure def listHas(l: List[LaneId], id: LaneId): bool = l.foldl(false, (f, x) => f or x == id)

  pure def namesOf(p: Pool): Set[int] = allIds(p).foldl(Set(), (s, id) => s.union(Set(p.info.get(id).name)))

  /// The lowest name that no listed lane holds.
  pure def nextName(p: Pool): int =
    range(0, allIds(p).length() + 1).foldl(-1, (f, i) =>
      if (f >= 0) f else if (namesOf(p).contains(i)) -1 else i)

  /// `make(nextName())`, appended to the pool.
  pure def makeLane(p: Pool): Pool = {
    val n = nextName(p)
    {
      ...p,
      lanes: p.lanes.append(p.nextId),
      info: p.info.put(p.nextId, { name: n, busy: false }),
      resets: p.resets.put(p.nextId, 0),
      made: p.made.append(n),
      nextId: p.nextId + 1,
    }
  }

  /// `drop(lane)`: reset its session, then shed it.
  pure def dropLane(p: Pool, id: LaneId): Pool =
    { ...p, resets: p.resets.setBy(id, x => x + 1), shed: p.shed.append(id) }

  /// `trim()`: keep the lanes within the size; past it, keep the busy ones
  /// and drop the idle ones.
  pure def trim(p: Pool): Pool = {
    val cut = minOf(p.max, p.lanes.length())
    p.lanes.slice(cut, p.lanes.length()).foldl({ ...p, lanes: p.lanes.slice(0, cut) }, (q, id) =>
      if (q.info.get(id).busy) { ...q, lanes: q.lanes.append(id) } else dropLane(q, id))
  }

  /// Grow the pool to its size.
  pure def grow(p: Pool): Pool =
    range(0, p.max).foldl(p, (q, _) => if (q.lanes.length() < q.max) makeLane(q) else q)

  /// The first idle lane within the size, or -1.
  pure def firstIdle(p: Pool): LaneId =
    p.lanes.slice(0, minOf(p.max, p.lanes.length())).foldl(-1, (f, id) =>
      if (f >= 0) f else if (p.info.get(id).busy) -1 else id)

  /// The abstract rule for the result of `free()` on the grown pool `q`:
  /// an idle lane within the size, or undefined only when every lane within
  /// the size is busy.
  pure def freeRule(q: Pool, id: LaneId): bool =
    if (id >= 0)
      q.lanes.indices().exists(i => i < q.max and q.lanes[i] == id) and not(q.info.get(id).busy)
    else
      q.lanes.length() >= q.max and q.lanes.indices().forall(i => i < q.max implies q.info.get(q.lanes[i]).busy)

  /// The state change of `free()`: trim, then grow.
  pure def applyFree(p: Pool): Pool = grow(trim(p))

  pure def setBusy(p: Pool, id: LaneId, b: bool): Pool =
    { ...p, info: p.info.setBy(id, r => { ...r, busy: b }) }

  /// The guard of `release`: the caller gives back a lane that it holds.
  pure def canRelease(p: Pool, id: LaneId): bool =
    listHas(allIds(p), id) and p.info.get(id).busy

  pure def applyRelease(p: Pool, id: LaneId): Pool = {
    val q = setBusy(p, id, false)
    if (listHas(q.lanes, id)) (if (USE_RELEASE_TRIM) trim(q) else q) else { ...q, retired: q.retired.select(x => x != id) }
  }

  pure def applyResize(p: Pool, n: int): Pool = trim({ ...p, max: n })

  /// `reset()`: retire each busy lane, drop every lane, rebuild to size.
  pure def applyReset(p: Pool): Pool = {
    val q = p.lanes.foldl(p, (q, id) => {
      val q1 = if (q.info.get(id).busy) { ...q, retired: q.retired.append(id) } else q
      dropLane(q1, id)
    })
    applyFree({ ...q, lanes: List() })
  }

  pure def emptyPool(initialSize: int): Pool = {
    lanes: List(), retired: List(), max: initialSize, info: Map(), shed: List(), resets: Map(), made: List(), nextId: 0,
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    pool' = emptyPool(INITIAL_SIZE),
    claimed' = Set(),
    everClaimed' = Set(),
    lastFree' = -1,
    lastFreeValid' = true,
    waiting' = 0,
    drainDue' = false,
    quiet' = { on: false, steps: 0, backlog: 0, waited: false, excess: false, retired: false },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point: a card
  // ends (`canRelease`), and the caller drains. `tick` fires only when none
  // of them holds.

  def canDrain: bool = drainDue and waiting > 0

  def anyTaskCanRun: bool = canDrain or pool.info.keys().exists(id => canRelease(pool, id))

  /// `free()` without a claim (a caller that only looks).
  action free: bool = {
    val q = applyFree(pool)
    all {
      outside,
      waiting' = waiting,
      drainDue' = drainDue,
      pool' = q,
      claimed' = claimed,
      everClaimed' = everClaimed,
      lastFree' = firstIdle(q),
      lastFreeValid' = freeRule(q, firstIdle(q)),
    }
  }

  /// `free()`, then `lane.busy = true` on the result (AutoPipeline.drain).
  action claimLane: bool = {
    val q = applyFree(pool)
    val id = firstIdle(q)
    all {
      pool' = if (id >= 0) setBusy(q, id, true) else q,
      claimed' = if (id >= 0) claimed.union(Set(id)) else claimed,
      everClaimed' = if (id >= 0) everClaimed.union(Set(id)) else everClaimed,
      lastFree' = id,
      lastFreeValid' = freeRule(q, id),
    }
  }

  /// A new card asks for a lane. With no lane, it waits.
  action claim: bool = all {
    outside,
    claimLane,
    waiting' = if (firstIdle(applyFree(pool)) < 0 and waiting < MAX_WAITING) waiting + 1 else waiting,
    drainDue' = drainDue,
  }

  /// The caller's `drain()`: a card that waits asks again. With no lane, the
  /// caller waits for the next release.
  action claimWaiting: bool = {
    val served = firstIdle(applyFree(pool)) >= 0
    all {
      canDrain,
      countStep,
      claimLane,
      waiting' = if (served) waiting - 1 else waiting,
      drainDue' = served,
    }
  }

  action release(id: LaneId): bool = all {
    canRelease(pool, id),
    countStep,
    waiting' = waiting,
    drainDue' = (drainDue or (USE_RELEASE_DRAIN and waiting > 0)),
    pool' = applyRelease(pool, id),
    claimed' = claimed.exclude(Set(id)),
    everClaimed' = everClaimed,
    lastFree' = lastFree,
    lastFreeValid' = lastFreeValid,
  }

  /// A change of the size; main.ts then calls `pipeline.drain()`.
  action resize(n: int): bool = all {
    outside,
    waiting' = waiting,
    drainDue' = (drainDue or waiting > 0),
    pool' = applyResize(pool, n),
    claimed' = claimed,
    everClaimed' = everClaimed,
    lastFree' = lastFree,
    lastFreeValid' = lastFreeValid,
  }

  /// A session start. The caller's `start()` empties its queue.
  action reset: bool = all {
    outside,
    waiting' = 0,
    drainDue' = false,
    pool' = applyReset(pool),
    claimed' = claimed,
    everClaimed' = everClaimed,
    lastFree' = lastFree,
    lastFreeValid' = lastFreeValid,
  }

  action samePool: bool = all {
    pool' = pool,
    claimed' = claimed,
    everClaimed' = everClaimed,
    lastFree' = lastFree,
    lastFreeValid' = lastFreeValid,
    waiting' = waiting,
    drainDue' = drainDue,
  }

  /// The quiet point: from here on no new card, resize or session start comes.
  action goQuiet: bool = all {
    not(quiet.on),
    samePool,
    quiet' = {
      on: true, steps: 0, backlog: 2 * (claimed.size() + waiting), waited: waiting > 0,
      excess: pool.lanes.length() > pool.max, retired: pool.retired.length() > 0,
    },
  }

  /// Time passes, after the quiet point, when no reaction can run. A hang
  /// makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    samePool,
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet n = SIZES.oneOf()
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet id = 0.to(pool.nextId).oneOf()
    any {
      free,
      claim,
      release(id),
      claimWaiting,
      resize(n),
      reset,
      all { quietPick == 1, goQuiet },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  val listed: List[LaneId] = allIds(pool)

  /// No lane is listed twice, and only made lanes are listed.
  invariant listedOnce: bool = and {
    listed.indices().forall(i => listed.indices().forall(j => i != j implies listed[i] != listed[j])),
    listed.foldl(true, (ok, id) => ok and pool.info.keys().contains(id)),
  }

  /// Lane names are unique across the pool and the retired lanes: a name
  /// keys a transcript cursor.
  invariant namesUnique: bool =
    listed.indices().forall(i => listed.indices().forall(j =>
      i != j implies pool.info.get(listed[i]).name != pool.info.get(listed[j]).name))

  /// The abstraction function: a lane is busy exactly when the caller holds
  /// it, and a held lane stays listed until its release.
  invariant busyIsClaimed: bool = and {
    pool.info.keys().forall(id => pool.info.get(id).busy iff claimed.contains(id)),
    claimed.forall(id => listHas(listed, id)),
  }

  /// A lane past the size is one that still finishes its card.
  invariant excessLanesAreBusy: bool =
    pool.lanes.indices().forall(i => i >= pool.max implies pool.info.get(pool.lanes[i]).busy)

  /// Each lane that leaves is reset and shed exactly once. A retired lane is
  /// already shed; a lane in the pool proper is not.
  invariant shedOnce: bool = and {
    pool.shed.indices().forall(i => pool.shed.indices().forall(j => i != j implies pool.shed[i] != pool.shed[j])),
    pool.info.keys().forall(id => pool.resets.get(id) == (if (listHas(pool.shed, id)) 1 else 0)),
    pool.retired.foldl(true, (ok, id) => ok and listHas(pool.shed, id)),
    pool.lanes.foldl(true, (ok, id) => ok and not(listHas(pool.shed, id))),
    pool.info.keys().forall(id => listHas(listed, id) or listHas(pool.shed, id)),
  }

  /// `free()` returns an idle lane within the size, or undefined only when
  /// every lane within the size is busy (the pool is grown to its size).
  invariant freeAgrees: bool = lastFreeValid

  /// The names that `make` minted are the names of the lanes, in creation order.
  invariant madeAgrees: bool =
    pool.made.length() == pool.nextId
      and pool.info.keys().forall(id => pool.made[id] == pool.info.get(id).name)

  /// The liveness invariants hold from SETTLE_STEPS steps after the
  /// quiet point, plus the backlog.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS + quiet.backlog

  /// Each card that waits for a lane gets one.
  invariant waitersServedInTime: bool = settleDue implies waiting == 0

  /// Every lane is idle, the pool is within its size, and no retired lane is
  /// listed: each excess and retired lane left, with its CLI.
  invariant poolSettlesInTime: bool = settleDue implies and {
    claimed == Set(),
    listed.foldl(true, (ok, id) => ok and not(pool.info.get(id).busy)),
    pool.lanes.length() <= pool.max,
    pool.retired == List(),
  }

  // ---------------------------------------------------------------- observations

  observation poolFull: bool = pool.lanes.length() == pool.max and pool.lanes.foldl(true, (ok, id) => ok and pool.info.get(id).busy)
  observation freeRefused: bool = lastFree == -1 and pool.lanes.length() > 0
  observation excessLaneKept: bool = pool.lanes.length() > pool.max
  observation laneRetired: bool = pool.retired.length() > 0
  observation twoRetired: bool = pool.retired.length() >= 2
  observation nameReused: bool = pool.made.indices().exists(i => pool.made.indices().exists(j => i < j and pool.made[i] == pool.made[j]))
  observation shrankIdle: bool = pool.shed.length() > 0 and pool.retired.length() == 0 and pool.max < 3
  /// A lane that the caller held left the pool at its release or later, not at a reset.
  observation heldLaneLeft: bool = everClaimed.exists(id => listHas(pool.shed, id) and not(listHas(pool.retired, id)) and not(claimed.contains(id)))
}

/// The instance that `quint run` uses.
module LanePoolSmall {
  import LanePool(
    SIZES = Set(1, 2, 3), INITIAL_SIZE = 2, MAX_WAITING = 0,
    USE_RELEASE_TRIM = true, USE_RELEASE_DRAIN = true, QUIET_ODDS = 0, SETTLE_STEPS = 2).*
}

/// The instance of the liveness invariants: cards can wait for a lane, runs go
/// quiet, and most of them reach the bound.
module LanePoolLive {
  import LanePool(
    SIZES = Set(1, 2, 3), INITIAL_SIZE = 2, MAX_WAITING = 2,
    USE_RELEASE_TRIM = true, USE_RELEASE_DRAIN = true, QUIET_ODDS = 10, SETTLE_STEPS = 2).*

  /// Cards waited at the quiet point, and each one got a lane.
  observation quietWaitersServed: bool = quiet.waited and settleDue
  /// An excess lane still had its card at the quiet point, and left.
  observation quietExcessLeft: bool = quiet.excess and settleDue
  /// A retired lane still had its card at the quiet point, and left.
  observation quietRetiredLeft: bool = quiet.retired and settleDue
}

/// Counterexample demo: a release does not trim the pool. An excess lane stays.
module LanePoolNoReleaseTrim {
  import LanePool(
    SIZES = Set(1, 2, 3), INITIAL_SIZE = 2, MAX_WAITING = 2,
    USE_RELEASE_TRIM = false, USE_RELEASE_DRAIN = true, QUIET_ODDS = 10, SETTLE_STEPS = 2).*
}

/// Counterexample demo: the caller does not drain after a release. A card that
/// waits never gets the lane that came free.
module LanePoolNoReleaseDrain {
  import LanePool(
    SIZES = Set(1, 2, 3), INITIAL_SIZE = 2, MAX_WAITING = 2,
    USE_RELEASE_TRIM = true, USE_RELEASE_DRAIN = false, QUIET_ODDS = 10, SETTLE_STEPS = 2).*
}

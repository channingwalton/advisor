// -*- mode: Bluespec; -*-
/**
 * The user's query lanes (Ask and right-click actions).
 *
 * Source: sidecar/src/lanes.ts, class QueryLanes.
 *
 * The code state mirrors the private fields `current` and `transient`, and
 * the constructor argument `max`. A lane is an object with a name and a
 * `busy` flag; the model keys each lane by an id in creation order (`info`),
 * and a name `n` is `query<n>`. The lanes also record what the injected
 * functions see: the names that `make` minted (`made`), the lanes that
 * `shed` got (`shed`), and the session resets of each lane (`resets`).
 *
 * The abstract model is the set of queries in flight (`claimed`): `take()`
 * claims a lane for a query, and `release` gives it back when its card is
 * over. `take()` follows this rule (#104, #110): the current lane when it is
 * free; else an extra lane while fewer than `max` query lanes are busy,
 * retired lanes included; else undefined. A `make` that throws changes
 * nothing (`claimQueryLane` turns the throw into a failed card).
 *
 * Main properties: lane names are unique across all lanes, because a name
 * keys a transcript cursor; a claimed lane stays listed (in `all`) until its
 * release; each lane that leaves is reset and shed exactly once; the current
 * lane is never dropped; `take()` follows its rule.
 *
 * The number of busy lanes can pass `max`: a session start retires a busy
 * current lane and gives the session a fresh one, which `take()` grants
 * without the cap (#104). The observation `busyPastCap` shows it.
 *
 * Bounded liveness (issue #170; see README.md). No query waits for a lane:
 * `take()` grants one or refuses at once. What must come back is the room
 * under the cap. At the quiet point (`goQuiet`), no new query and no session
 * start comes, and each card that holds a lane still ends (CardFrames.qnt).
 * After it only releases run, and `tick` (time passes) fires only when no
 * lane is held. Then, within SETTLE_STEPS steps plus one step for each query
 * in flight at the quiet point (`backlog`), only the current lane is left,
 * and it is idle, so the next `take()` is granted (`lanesSettleInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took no step beyond the backlog, and SETTLE_STEPS = 1 adds a margin.
 * USE_RELEASE_DROP = false removes the drop of an extra or retired lane from
 * `release`: the lane stays listed, with its CLI, for ever.
 *
 * Left out: a session reset that throws (the lane is shed all the same, so
 * the state is the same), and the sessions themselves (a reset is a count).
 */
module QueryLanes {
  /// The cap on busy query lanes (`max`).
  const MAX: int
  /// true: `release` drops an extra or retired lane.
  const USE_RELEASE_DROP: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariant: the steps after the quiet
  /// point, on top of the backlog.
  const SETTLE_STEPS: int

  type LaneId = int
  /// `name` is n in `query<n>`.
  type LaneRec = { name: int, busy: bool }

  type Lanes = {
    current: LaneId,
    transient: List[LaneId],
    info: LaneId -> LaneRec,
    shed: List[LaneId],
    resets: LaneId -> int,
    made: List[int],
    nextId: LaneId,
  }

  /// The result of `take()`.
  type TakeResult =
    | NoTake                 // no take yet
    | Granted(LaneId)        // the lane that take() returned
    | Refused                // undefined: past the cap
    | Threw                  // `make` threw

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // The steps after the quiet point.
    steps: int,
    // The queries in flight at the quiet point.
    backlog: int,
    // An extra or retired lane still answered at the quiet point.
    hadExtra: bool,
  }

  var lanes: Lanes
  /// The queries in flight (the abstract model): the lanes that `take()` gave out.
  var claimed: Set[LaneId]
  var lastTake: TakeResult
  /// The last `take()` followed the abstract rule (`takeRule`).
  var lastTakeValid: bool
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def listHas(l: List[LaneId], id: LaneId): bool = l.foldl(false, (f, x) => f or x == id)

  pure def allIds(q: Lanes): List[LaneId] = List(q.current).concat(q.transient)

  pure def busyCount(q: Lanes): int = allIds(q).foldl(0, (n, id) => if (q.info.get(id).busy) n + 1 else n)

  /// The lowest `query<n>` that none of `ids` holds.
  pure def freeName(q: Lanes, ids: List[LaneId]): int = {
    val taken = ids.foldl(Set(), (s, id) => s.union(Set(q.info.get(id).name)))
    range(0, ids.length() + 1).foldl(-1, (f, i) => if (f >= 0) f else if (taken.contains(i)) -1 else i)
  }

  /// `make(name)`: a new idle lane, not yet listed.
  pure def makeLane(q: Lanes, n: int): Lanes = {
    ...q,
    info: q.info.put(q.nextId, { name: n, busy: false }),
    resets: q.resets.put(q.nextId, 0),
    made: q.made.append(n),
    nextId: q.nextId + 1,
  }

  /// `drop(lane)`: reset its session, then shed it.
  pure def dropLane(q: Lanes, id: LaneId): Lanes =
    { ...q, resets: q.resets.setBy(id, x => x + 1), shed: q.shed.append(id) }

  pure def setBusy(q: Lanes, id: LaneId, b: bool): Lanes =
    { ...q, info: q.info.setBy(id, r => { ...r, busy: b }) }

  /// `take()` needs a new lane: the current lane is busy.
  pure def needsExtra(q: Lanes): bool = q.info.get(q.current).busy

  pure def atCap(q: Lanes, max: int): bool = busyCount(q) >= max

  /// `take()` with an extra lane that `make` returned.
  pure def applyTakeExtra(q: Lanes): Lanes = {
    val n = freeName(q, allIds(q))
    val id = q.nextId
    setBusy({ ...makeLane(q, n), transient: q.transient.append(id) }, id, true)
  }

  /// The abstract rule of `take()`, from the queries in flight.
  pure def takeRule(currentClaimed: bool, inFlight: int, max: int, makeOk: bool, r: TakeResult): bool =
    if (not(currentClaimed)) r != Refused and r != Threw
    else if (inFlight >= max) r == Refused
    else if (makeOk) match r { | Granted(_) => true | _ => false }
    else r == Threw

  /// The guard of `release`: a lane that a query holds.
  pure def canRelease(q: Lanes, id: LaneId): bool =
    listHas(allIds(q), id) and q.info.get(id).busy

  pure def applyRelease(q: Lanes, id: LaneId): Lanes = {
    val q1 = setBusy(q, id, false)
    if (not(listHas(q1.transient, id)) or not(USE_RELEASE_DROP)) q1
    else dropLane({ ...q1, transient: q1.transient.select(x => x != id) }, id)
  }

  /// `reset()` with a fresh lane that `make` returned.
  pure def applyReset(q: Lanes): Lanes = {
    val old = q.current
    val oldBusy = q.info.get(old).busy
    val n = freeName(q, q.transient.concat(if (oldBusy) List(old) else List()))
    val fresh = q.nextId
    val q1 = makeLane(q, n)
    val q2 = if (oldBusy) { ...q1, transient: q1.transient.append(old) } else dropLane(q1, old)
    { ...q2, current: fresh }
  }

  pure val initialLanes: Lanes = {
    current: 0,
    transient: List(),
    info: Map(0 -> { name: 0, busy: false }),
    shed: List(),
    resets: Map(0 -> 0),
    made: List(0),
    nextId: 1,
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    lanes' = initialLanes,
    claimed' = Set(),
    lastTake' = NoTake,
    lastTakeValid' = true,
    quiet' = { on: false, steps: 0, backlog: 0, hadExtra: false },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  /// A reaction can run after the quiet point: a card that holds a lane ends.
  def anyTaskCanRun: bool = lanes.info.keys().exists(id => canRelease(lanes, id))

  /// `take()`. `makeOk` is false when `make` throws.
  action take(makeOk: bool): bool = {
    val currentClaimed = claimed.contains(lanes.current)
    val result =
      if (not(needsExtra(lanes))) Granted(lanes.current)
      else if (atCap(lanes, MAX)) Refused
      else if (makeOk) Granted(lanes.nextId)
      else Threw
    val after =
      if (not(needsExtra(lanes))) setBusy(lanes, lanes.current, true)
      else if (atCap(lanes, MAX) or not(makeOk)) lanes
      else applyTakeExtra(lanes)
    all {
      outside,
      lanes' = after,
      claimed' = match result { | Granted(id) => claimed.union(Set(id)) | _ => claimed },
      lastTake' = result,
      lastTakeValid' = takeRule(currentClaimed, claimed.size(), MAX, makeOk, result),
    }
  }

  action release(id: LaneId): bool = all {
    canRelease(lanes, id),
    countStep,
    lanes' = applyRelease(lanes, id),
    claimed' = claimed.exclude(Set(id)),
    lastTake' = lastTake,
    lastTakeValid' = lastTakeValid,
  }

  /// A session start (or end). `makeOk` is false when `make` throws: then
  /// nothing changes.
  action reset(makeOk: bool): bool = all {
    outside,
    lanes' = if (makeOk) applyReset(lanes) else lanes,
    claimed' = claimed,
    lastTake' = lastTake,
    lastTakeValid' = lastTakeValid,
  }

  action sameLanes: bool = all {
    lanes' = lanes,
    claimed' = claimed,
    lastTake' = lastTake,
    lastTakeValid' = lastTakeValid,
  }

  /// The quiet point: from here on no query and no session start comes.
  action goQuiet: bool = all {
    not(quiet.on),
    sameLanes,
    quiet' = { on: true, steps: 0, backlog: claimed.size(), hadExtra: lanes.transient != List() },
  }

  /// Time passes, after the quiet point, when no reaction can run.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    sameLanes,
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet makeOk = Set(true, false).oneOf()
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet id = 0.to(lanes.nextId).oneOf()
    any {
      take(makeOk),
      release(id),
      reset(makeOk),
      all { quietPick == 1, goQuiet },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  val listed: List[LaneId] = allIds(lanes)

  /// No lane is listed twice.
  invariant listedOnce: bool =
    listed.indices().forall(i => listed.indices().forall(j => i != j implies listed[i] != listed[j]))

  /// Lane names are unique across all lanes: a name keys a transcript cursor.
  invariant namesUnique: bool =
    listed.indices().forall(i => listed.indices().forall(j =>
      i != j implies lanes.info.get(listed[i]).name != lanes.info.get(listed[j]).name))

  /// The abstraction function: a lane is busy exactly when a query holds it,
  /// and a held lane stays listed until its release.
  invariant busyIsClaimed: bool = and {
    lanes.info.keys().forall(id => lanes.info.get(id).busy iff claimed.contains(id)),
    claimed.forall(id => listHas(listed, id)),
  }

  /// A retired or extra lane is one that still answers.
  invariant transientAreBusy: bool =
    lanes.transient.foldl(true, (ok, id) => ok and lanes.info.get(id).busy)

  /// Each lane that leaves is reset and shed exactly once; a listed lane is not shed.
  invariant shedOnce: bool = and {
    lanes.shed.indices().forall(i => lanes.shed.indices().forall(j => i != j implies lanes.shed[i] != lanes.shed[j])),
    lanes.info.keys().forall(id => lanes.resets.get(id) == (if (listHas(lanes.shed, id)) 1 else 0)),
    listed.foldl(true, (ok, id) => ok and not(listHas(lanes.shed, id))),
    lanes.info.keys().forall(id => listHas(listed, id) or listHas(lanes.shed, id)),
  }

  /// `take()` followed its rule.
  invariant takeAgrees: bool = lastTakeValid

  /// The names that `make` minted are the names of the lanes, in creation order.
  invariant madeAgrees: bool =
    lanes.made.length() == lanes.nextId
      and lanes.info.keys().forall(id => lanes.made[id] == lanes.info.get(id).name)

  /// The liveness invariant holds from SETTLE_STEPS steps after the
  /// quiet point, plus the backlog.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS + quiet.backlog

  /// Only the current lane is left, and it is idle: each extra and retired
  /// lane left, with its CLI, and the next `take()` is granted.
  invariant lanesSettleInTime: bool = settleDue implies and {
    claimed == Set(),
    listed == List(lanes.current),
    not(needsExtra(lanes)),
  }

  // ---------------------------------------------------------------- observations

  /// `take()` gave out an extra lane.
  observation extraLaneGranted: bool = match lastTake { | Granted(id) => listHas(lanes.transient, id) | _ => false }
  observation takeRefused: bool = lastTake == Refused
  observation makeThrew: bool = lastTake == Threw
  /// A lane older than the current one still answers: a session start retired it.
  observation busyLaneRetired: bool = lanes.transient.foldl(false, (f, id) => f or id < lanes.current)
  observation idleLaneDropped: bool = lanes.shed.length() > 0
  observation busyPastCap: bool = claimed.size() > MAX
  observation nameReused: bool = lanes.made.indices().exists(i => lanes.made.indices().exists(j => i < j and lanes.made[i] == lanes.made[j]))
}

/// The instance that `quint run` uses.
module QueryLanesSmall {
  import QueryLanes(MAX = 2, USE_RELEASE_DROP = true, QUIET_ODDS = 0, SETTLE_STEPS = 1).*
}

/// The instance of the liveness invariant: runs go quiet, and most of them
/// reach the bound.
module QueryLanesLive {
  import QueryLanes(MAX = 2, USE_RELEASE_DROP = true, QUIET_ODDS = 10, SETTLE_STEPS = 1).*

  /// Queries were in flight at the quiet point, and an extra or retired lane left.
  observation quietExtraLeft: bool = quiet.hadExtra and settleDue
  /// Two queries were in flight at the quiet point, and both lanes came back.
  observation quietTwoReleased: bool = quiet.backlog >= 2 and settleDue
}

/// Counterexample demo: `release` keeps an extra or retired lane.
module QueryLanesNoReleaseDrop {
  import QueryLanes(MAX = 2, USE_RELEASE_DROP = false, QUIET_ODDS = 10, SETTLE_STEPS = 1).*
}

// -*- mode: Bluespec; -*-
/**
 * The one-shot lanes of the sidecar: a follow-up reply to a card, a task on a
 * saved transcript (ask, research, reply or summarise in the Sessions
 * browser), and the live summary. Each request runs on a new agent session,
 * outside the research pool. Replies and document tasks have a cap; a request
 * over the cap fails at once. A cancel finds the lane by its id, and a lane
 * clears its id from `cancelledCards` when it ends.
 *
 * Source: sidecar/src/oneShot.ts (`OneShotLanes`: `reply`, `documentTask`,
 * `summariseLive`, `cancel`, `dispose`, `MAX_CONCURRENT_REPLIES`,
 * `MAX_CONCURRENT_DOC_QUESTIONS`, `replyLanes`, `documentLanes`,
 * `summaryLanes`),
 * sidecar/src/cancel.ts (`handleCancel`), sidecar/src/guardedRun.ts,
 * sidecar/src/lanes.ts (`OneShotSlots`), the task timeout of `run` in
 * sidecar/src/agent.ts and sidecar/src/codex.ts, and `cardOutcome` in
 * sidecar/src/cards.ts.
 *
 * The code state mirrors the slots in use of `replySlots` and
 * `documentSlots` (`active`), the lane lists (`lanes`, by kind: the runs
 * whose lane is in the list, with `currentCardId` set), and `cancelledCards`.
 * The environment is the runs (`runs`): the request's kind and id, whether
 * the run goes on, whether a cancel reached it, and its frames to the app.
 *
 * Replies, repeated summaries and document tasks have fresh run ids.
 * The `#card-run` tests of AwaitedCardsTests.swift check reply routing across
 * Skip and close in the app, and both forms of card update. This model
 * assumes no simultaneous runs of one id but permits sequential reuse for
 * every kind to stress cleanup, including a re-summarise with a reused id.
 * The ids of each kind are their own set.
 *
 * Granularity: `guardedRun` sends a frame for each text event (the throttle
 * is left out: CardFrames.qnt specifies it), and its end and the `finally`
 * run in one macrotask, so they are one action.
 *
 * `makeLane` can throw (`made` is false). The constructors of both agents
 * only keep their options today, but the code treats a lane as fallible,
 * as `claimQueryLane` does. A request that gets no lane fails at once, as
 * one over the cap does.
 *
 * The abstract model is the design rules: a cancel stops every frame of the
 * run that it cancels; a run that no cancel reached ends with exactly one
 * last frame (done or failed); a request that gets no lane (over the cap, or
 * with no agent) gets one failed frame and takes no slot; and
 * `cancelledCards` holds only the ids of runs that go on (issue #55).
 *
 * The agent's turn can hang: a CLI can stop and send nothing more. The
 * `run` of each agent then ends at its task timeout (180 s, DESIGN.md):
 * it returns what the agent wrote, with the error "timed out", and
 * `guardedRun` sends it as the last frame. Time is not modelled, so the
 * timeout can fire at any time while the run goes on (`timeOut`).
 *
 * Bounded liveness (issue #169). `quint run` has no fairness, so the check
 * assumes a quiet environment: at a point in a run (`goQuiet`), the app and
 * the agents stop. After it there is no new request, no new cancel, and no
 * agent sends text. With `hung`, no agent turn ends by itself, so only the
 * timeout ends a run. The sidecar's reactions run (the end of a turn and the
 * timeout), and `tick` (time passes) fires only when none of them can run.
 * The liveness invariant says that within SETTLE_STEPS steps after the quiet
 * point every run ended, each request has its last frame (done, failed, or
 * the cancelled frame of its cancel), every slot is free, the lane lists are
 * empty and `cancelledCards` is empty. A hang makes `tick` fire until the
 * count passes the bound. Only the instances with QUIET_ODDS > 0 go quiet.
 *
 * Six constants take out a guard; each instance without one is a
 * counterexample demo:
 * - USE_LANE_GUARD = false is the code before 2026-12-04: the reply and
 *   document paths took the slot, then made the lane, outside the
 *   `try`. A lane that could not be made kept the slot for good, and the
 *   request got no frame.
 * - USE_REGISTRY = false leaves the reply and summary lanes out of the lists
 *   that a cancel searches. A cancel then finds no lane, and the run sends
 *   its frames after the cancelled one.
 * - USE_CLEANUP = false removes `cancelledCards.delete(id)` from the
 *   `finally`. The set then grows. Reusing a cancelled id in the model
 *   also suppresses the next run's frames.
 * - USE_TIMEOUT = false removes the task timeout of `run`. A hung agent then
 *   holds its slot, its lane and the id of its cancel for ever.
 * - USE_SLOT_RELEASE = false removes `release()` from the `finally` of
 *   `reply` and `documentTask`. A run that ended then keeps its
 *   slot, and when every slot is taken, each later request of its kind
 *   fails at once.
 * - USE_CAP = false removes the check of the cap. Each request then starts an
 *   agent, however many run.
 *
 * Left out: the bodies, the throttle, the interrupt itself (a cancelled run
 * still ends with `finish`, or with `timeOut` when its agent hangs), the
 * pooled lanes (LanePool.qnt, QueryLanes.qnt, CardFrames.qnt), and a crash
 * of the sidecar. `guardedRun` catches each error of `run`, so its body does
 * not throw, and a throw that skips the `finally` is not modelled.
 */
module OneShotLanes {
  /// false: the reply and summary lanes are not in the cancel's lists.
  const USE_REGISTRY: bool
  /// true: a reply or a document task that gets no lane fails at once, and
  /// takes no slot (`OneShotSlots.take`).
  const USE_LANE_GUARD: bool
  /// true models `cancelledCards.delete(id)` in each `finally`.
  const USE_CLEANUP: bool
  /// true models the task timeout of `run` (agent.ts, codex.ts).
  const USE_TIMEOUT: bool
  /// true models `release()` of the slot in each `finally`.
  const USE_SLOT_RELEASE: bool
  /// true models the check of the cap in `OneShotSlots.take`.
  const USE_CAP: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariant: the steps after the quiet point.
  const SETTLE_STEPS: int
  /// MAX_CONCURRENT_REPLIES.
  const REPLY_CAP: int
  /// MAX_CONCURRENT_DOC_QUESTIONS.
  const DOCUMENT_CAP: int
  /// The ids that each kind uses.
  const REPLY_IDS: Set[int]
  const DOCUMENT_IDS: Set[int]
  const SUMMARY_IDS: Set[int]
  /// The most requests in one run.
  const MAX_REQUESTS: int

  type Kind = Reply | Document | Summary

  type Frame = Pending | Stream | Done | Failed | Refused | Cancelled

  type Run = {
    kind: Kind,
    id: int,
    // The run goes on: its lane exists, and its `finally` has not run.
    going: bool,
    // A cancel for its id arrived while it went on.
    reached: bool,
    // The frames that the run sent, in order.
    frames: List[Frame],
    // The frames that the run sent after a cancel reached it.
    afterCancel: int,
  }

  type Event =
    | Requested | RefusedOverCap | RefusedNoAgent | Streamed | Finished | CancelledRun | LateCancel
    | IdReused | SummaryResent | FailedRun | TimedOut
    // The quiet part of a run: what went on at the quiet point, the runs
    // that ended after it, and a tick.
    | QuietRun | QuietCancelled | QuietFinished | QuietTimedOut | Ticked

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    // The app and the agents stopped.
    on: bool,
    // After the quiet point, no agent turn ends by itself.
    hung: bool,
    // The steps after the quiet point.
    steps: int,
  }

  var active: Kind -> int
  var lanes: Kind -> Set[int]
  var cancelledCards: Set[int]
  var runs: int -> Run
  /// The requests that got no lane so far: each one got one failed frame.
  var refusals: int
  /// The requests that got no frame at all (abstract).
  var silent: int
  var nextRun: int
  var seen: Set[Event]
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure val kinds: Set[Kind] = Set(Reply, Document, Summary)

  pure def cap(k: Kind): int = match k { | Reply => REPLY_CAP | Document => DOCUMENT_CAP | Summary => -1 }

  pure def idsOf(k: Kind): Set[int] = match k { | Reply => REPLY_IDS | Document => DOCUMENT_IDS | Summary => SUMMARY_IDS }

  /// Whether a lane of kind `k` is in the lists that a cancel searches.
  pure def registered(k: Kind): bool = k == Document or USE_REGISTRY

  pure def isTerminal(f: Frame): bool = f == Done or f == Failed

  def going(k: Kind): Set[int] = runs.keys().filter(r => runs.get(r).going and runs.get(r).kind == k)

  def goingIds: Set[int] = runs.keys().filter(r => runs.get(r).going).map(r => runs.get(r).id)

  /// The run sends `f`, unless its id is in `cancelledCards`.
  def send(r: int, f: Frame): Run = {
    val one = runs.get(r)
    if (cancelledCards.contains(one.id)) one
    else { ...one, frames: one.frames.append(f), afterCancel: one.afterCancel + (if (one.reached) 1 else 0) }
  }

  /// The last frame of a timed-out run (`cardOutcome`): done when the agent
  /// wrote text, failed when it did not.
  pure def timeoutFrame(one: Run): Frame =
    if (one.frames.select(f => f == Stream).length() > 0) Done else Failed

  // The guards of the reactions that can run after the quiet point. `tick`
  // fires only when none of them holds.

  /// The agent's turn of run `r` can end by itself: its result, an error, or
  /// the end that an interrupt gives. After the quiet point a hung agent
  /// never ends by itself.
  def canFinish(r: int): bool = and {
    runs.keys().contains(r),
    runs.get(r).going,
    not(quiet.on and quiet.hung),
  }

  /// The task timeout of run `r` can fire: the run goes on.
  def canTimeOut(r: int): bool = and {
    USE_TIMEOUT,
    runs.keys().contains(r),
    runs.get(r).going,
  }

  /// A reaction of the sidecar can run.
  def anyTaskCanRun: bool = runs.keys().exists(r => canFinish(r) or canTimeOut(r))

  /// Every run ended, and each request has its last frame: done or failed,
  /// or the cancelled frame of the cancel that reached it. Every slot is
  /// free, the lane lists are empty, and `cancelledCards` is empty.
  def settled: bool = and {
    silent == 0,
    runs.keys().forall(r => {
      val one = runs.get(r)
      not(one.going) and (one.reached or isTerminal(one.frames[one.frames.length() - 1]))
    }),
    kinds.forall(k => active.get(k) == 0),
    kinds.forall(k => lanes.get(k) == Set()),
    cancelledCards == Set(),
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    active' = kinds.mapBy(_ => 0),
    lanes' = kinds.mapBy(_ => Set()),
    cancelledCards' = Set(),
    runs' = Map(),
    refusals' = 0,
    silent' = 0,
    nextRun' = 1,
    seen' = Set(),
    quiet' = { on: false, hung: false, steps: 0 },
  }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  /// A request of kind `k` for `id`. Over the cap, or when `makeLane`
  /// throws (`made` is false), one failed frame and no lane; else a new
  /// lane, in its list, and a pending frame.
  action request(k: Kind, id: int, made: bool): bool = {
    val r = nextRun
    val reused = runs.keys().exists(o => runs.get(o).id == id and runs.get(o).kind == k)
    // With no lane, `openSummary` fails the summary card; the old reply and
    // document paths took the slot and threw before any frame.
    val guarded = USE_LANE_GUARD or k == Summary
    all {
      not(quiet.on),
      idsOf(k).contains(id),
      not(goingIds.contains(id)),
      nextRun <= MAX_REQUESTS,
      nextRun' = nextRun + 1,
      quiet' = quiet,
      if (USE_CAP and k != Summary and active.get(k) >= cap(k)) all {
        refusals' = refusals + 1,
        silent' = silent,
        active' = active,
        lanes' = lanes,
        cancelledCards' = cancelledCards,
        runs' = runs,
        seen' = seen.union(Set(RefusedOverCap)),
      } else if (not(made)) all {
        refusals' = if (guarded) refusals + 1 else refusals,
        silent' = if (guarded) silent else silent + 1,
        active' = if (guarded) active else active.setBy(k, n => n + 1),
        lanes' = lanes,
        cancelledCards' = cancelledCards,
        runs' = runs,
        seen' = seen.union(Set(RefusedNoAgent)),
      } else all {
        silent' = silent,
        refusals' = refusals,
        active' = if (k == Summary) active else active.setBy(k, n => n + 1),
        lanes' = if (registered(k)) lanes.setBy(k, s => s.union(Set(r))) else lanes,
        cancelledCards' = cancelledCards,
        // The pending frame goes out with `send`, not through `guardedRun`.
        runs' = runs.put(r, { kind: k, id: id, going: true, reached: false, frames: [Pending], afterCancel: 0 }),
        seen' = seen.union(Set(Requested))
          .union(if (reused) Set(IdReused) else Set())
          .union(if (reused and k == Summary) Set(SummaryResent) else Set()),
      },
    }
  }

  /// The agent writes: `guardedRun` sends a streaming frame. After the quiet
  /// point no agent sends text.
  action stream(r: int): bool = all {
    not(quiet.on),
    runs.keys().contains(r),
    runs.get(r).going,
    runs' = runs.set(r, send(r, Stream)),
    active' = active,
    lanes' = lanes,
    cancelledCards' = cancelledCards,
    refusals' = refusals,
    silent' = silent,
    nextRun' = nextRun,
    seen' = seen.union(Set(Streamed)),
    quiet' = quiet,
  }

  /// The run ends with the last frame `f`: `guardedRun` sends it, and the
  /// `finally` disposes the lane, takes it from its list, clears the id from
  /// `cancelledCards` and frees the slot.
  action endRun(r: int, f: Frame, events: Set[Event]): bool = {
    val one = send(r, f)
    val freed = one.kind != Summary and USE_SLOT_RELEASE
    all {
      runs' = runs.set(r, { ...one, going: false }),
      active' = if (freed) active.setBy(one.kind, n => n - 1) else active,
      lanes' = lanes.setBy(one.kind, s => s.exclude(Set(r))),
      cancelledCards' = if (USE_CLEANUP) cancelledCards.exclude(Set(one.id)) else cancelledCards,
      refusals' = refusals,
      silent' = silent,
      nextRun' = nextRun,
      seen' = seen.union(events),
      countStep,
    }
  }

  /// The agent's turn ends: `run` returns its result, or an error.
  action finish(r: int, ok: bool): bool = all {
    canFinish(r),
    endRun(r, if (ok) Done else Failed,
      Set(Finished)
        .union(if (ok) Set() else Set(FailedRun))
        .union(if (quiet.on) Set(QuietFinished) else Set())),
  }

  /// The task timeout fires: `run` interrupts the turn and returns what the
  /// agent wrote, with the error "timed out".
  action timeOut(r: int): bool = all {
    canTimeOut(r),
    endRun(r, timeoutFrame(runs.get(r)),
      Set(TimedOut).union(if (quiet.on) Set(QuietTimedOut) else Set())),
  }

  /// `handleCancel`: a lane in the lists that runs `id` makes the id
  /// cancelled. The cancelled frame goes out in any case. The design: the
  /// cancel reaches the run of `id` that goes on. After the quiet point the
  /// app sends no cancel.
  action cancel(id: int): bool = {
    val found = kinds.exists(k => lanes.get(k).exists(r => runs.get(r).id == id))
    val target = runs.keys().filter(r => runs.get(r).going and runs.get(r).id == id)
    all {
      not(quiet.on),
      REPLY_IDS.union(DOCUMENT_IDS).union(SUMMARY_IDS).contains(id),
      cancelledCards' = if (found) cancelledCards.union(Set(id)) else cancelledCards,
      runs' = runs.keys().mapBy(r => if (target.contains(r)) { ...runs.get(r), reached: true } else runs.get(r)),
      active' = active,
      lanes' = lanes,
      refusals' = refusals,
      silent' = silent,
      nextRun' = nextRun,
      seen' = seen.union(Set(if (target != Set()) CancelledRun else LateCancel)),
      quiet' = quiet,
    }
  }

  /// The quiet point: from here on the app sends no request and no cancel,
  /// and no agent sends text. With `hung`, no agent turn ends by itself. The
  /// events record what went on, for the observations.
  action goQuiet(hung: bool): bool = {
    val left = runs.keys().filter(r => runs.get(r).going)
    all {
      not(quiet.on),
      quiet' = { on: true, hung: hung, steps: 0 },
      active' = active,
      lanes' = lanes,
      cancelledCards' = cancelledCards,
      runs' = runs,
      refusals' = refusals,
      silent' = silent,
      nextRun' = nextRun,
      seen' = seen
        .union(if (left != Set()) Set(QuietRun) else Set())
        .union(if (left.exists(r => runs.get(r).reached)) Set(QuietCancelled) else Set()),
    }
  }

  /// Time passes, after the quiet point, when no reaction of the sidecar can
  /// run. A hang makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    active' = active,
    lanes' = lanes,
    cancelledCards' = cancelledCards,
    runs' = runs,
    refusals' = refusals,
    silent' = silent,
    nextRun' = nextRun,
    seen' = seen.union(Set(Ticked)),
    countStep,
  }

  action step = {
    nondet k = kinds.oneOf()
    nondet id = idsOf(k).oneOf()
    nondet r = runs.keys().union(Set(0)).oneOf()
    nondet okRoll = 1.to(3).oneOf()
    val ok = okRoll > 1
    nondet anyId = REPLY_IDS.union(DOCUMENT_IDS).union(SUMMARY_IDS).oneOf()
    nondet madeRoll = 1.to(4).oneOf()
    val made = madeRoll > 1
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet hung = Set(true, false).oneOf()
    any {
      request(k, id, made),
      stream(r),
      finish(r, ok),
      timeOut(r),
      cancel(anyId),
      all { quietPick == 1, goQuiet(hung) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// The caps hold.
  invariant capHolds: bool = going(Reply).size() <= REPLY_CAP and going(Document).size() <= DOCUMENT_CAP

  /// Representation: each counter counts the runs of its kind, and each list
  /// holds the runs that go on, when its kind is in the lists.
  invariant fieldsAgree: bool = and {
    active.get(Reply) == going(Reply).size(),
    active.get(Document) == going(Document).size(),
    kinds.forall(k => lanes.get(k) == (if (registered(k)) going(k) else Set())),
  }

  /// Every request got a frame: a pending one, or a failed one.
  invariant everyRequestAnswered: bool = silent == 0

  /// `cancelledCards` holds only the ids of runs that go on (issue #55).
  invariant cancelledBounded: bool = cancelledCards.subseteq(goingIds)

  /// A run that a cancel reached sends no frame after the cancel.
  invariant noFrameAfterCancel: bool = runs.keys().forall(r => runs.get(r).afterCancel == 0)

  /// A run that ended, and that no cancel reached, sent exactly one last
  /// frame, and it was its last frame.
  invariant endedRunAnswered: bool = runs.keys().forall(r => {
    val one = runs.get(r)
    (not(one.going) and not(one.reached)) implies and {
      one.frames.select(isTerminal).length() == 1,
      isTerminal(one.frames[one.frames.length() - 1]),
    }
  })

  /// The liveness invariant holds from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// F14d, F14e, F16a: each reply, document task and summary ends, also when
  /// its agent hangs. Every request has its last frame, every slot is free
  /// for the next request, and no id stays in `cancelledCards` (issue #55).
  invariant requestsSettleInTime: bool = settleDue implies settled

  // ---------------------------------------------------------------- observations

  observation refusedOverCap: bool = seen.contains(RefusedOverCap)
  observation refusedNoAgent: bool = seen.contains(RefusedNoAgent)
  observation streamed: bool = seen.contains(Streamed)
  observation failedRun: bool = seen.contains(FailedRun)
  observation cancelledRun: bool = seen.contains(CancelledRun)
  observation lateCancel: bool = seen.contains(LateCancel)
  observation idReused: bool = seen.contains(IdReused)
  observation summaryResent: bool = seen.contains(SummaryResent)
  /// Every reply slot is taken.
  observation repliesFull: bool = going(Reply).size() == REPLY_CAP
  /// A run that a cancel reached ended.
  observation cancelledRunEnded: bool = runs.keys().exists(r => runs.get(r).reached and not(runs.get(r).going))
  observation timedOut: bool = seen.contains(TimedOut)
}

/// The instance that `quint run` uses for the safety invariants: the code's
/// caps. It never goes quiet.
module OneShotLanesSmall {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// The instance of the liveness invariant: runs go quiet, often early, so
/// that most of them reach the bound.
module OneShotLanesLive {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 2, SETTLE_STEPS = 6).*

  /// Runs went on at the quiet point, every agent hung, and the timeouts
  /// settled the requests within the bound.
  observation hungRunsSettled: bool =
    quiet.hung and seen.contains(QuietRun) and quiet.steps >= SETTLE_STEPS and settled
  /// A run that a cancel reached went on at the quiet point, its agent hung,
  /// and its timeout cleared its id.
  observation hungCancelledRunSettled: bool =
    quiet.hung and seen.contains(QuietCancelled) and seen.contains(QuietTimedOut) and cancelledCards == Set()
  /// An agent turn ended by itself after the quiet point.
  observation quietRunFinished: bool = seen.contains(QuietFinished)
  /// A timeout ended a run after the quiet point.
  observation quietRunTimedOut: bool = seen.contains(QuietTimedOut)
  /// Time passed after the quiet point: nothing could run.
  observation ticked: bool = seen.contains(Ticked)
}

/// Counterexample demo: a cancel does not search the reply and summary lanes.
module OneShotLanesUnregistered {
  import OneShotLanes(
    USE_REGISTRY = false, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// Counterexample demo: no `cancelledCards.delete(id)` in the `finally`.
module OneShotLanesNoCleanup {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = false,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// Counterexample demo: the reply and document paths take the slot before
/// they make the lane (the code before 2026-12-04).
module OneShotLanesUnguardedLane {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = false, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// Counterexample demo: `run` has no task timeout. A hung agent holds its
/// slot, its lane and the id of its cancel.
module OneShotLanesNoTimeout {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = false, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 2, SETTLE_STEPS = 6).*
}

/// Counterexample demo: the `finally` does not free the slot. A reply or a
/// document task that ended keeps its slot.
module OneShotLanesNoSlotRelease {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = false, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 2, SETTLE_STEPS = 6).*
}

/// Counterexample demo: no check of the cap. More replies or document tasks
/// run at the same time than the cap allows.
module OneShotLanesNoCap {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = false, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

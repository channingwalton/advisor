// -*- mode: Bluespec; -*-
/**
 * The one-shot lanes of the sidecar: a follow-up reply to a card, a task on a
 * saved transcript (ask, research, reply or summarise in the Sessions
 * browser), and the live summary. Each request runs on a new agent session,
 * outside the research pool. Replies and document tasks have a cap; a request
 * over the cap fails at once. A cancel finds the lane by its id, and a lane
 * clears its id from `cancelledCards` when it ends.
 *
 * Source: sidecar/src/main.ts (`runCardReply`, `runDocumentTask`,
 * `runSummariseLive`, `MAX_CONCURRENT_REPLIES`, `MAX_CONCURRENT_DOC_QUESTIONS`,
 * `replyLanes`, `documentLanes`, `summaryLanes`, the `cancel` case),
 * sidecar/src/cancel.ts (`handleCancel`) and sidecar/src/guardedRun.ts.
 *
 * The code state mirrors the counters `activeReplies` and
 * `activeDocQuestions` (`active`), the lane lists (`lanes`, by kind: the runs
 * whose lane is in the list, with `currentCardId` set), and `cancelledCards`.
 * The environment is the runs (`runs`): the request's kind and id, whether
 * the run goes on, whether a cancel reached it, and its frames to the app.
 *
 * Ids: a reply carries its card's id, a live summary the summary card's id
 * (a re-summarise reuses it), and a document task a new request id. The app
 * sends a request for an id only when no run of that id goes on: it shows a
 * card's reply field only for a done card that does not reply, and it keeps
 * Summarise off while a summary runs (`summaryInFlight`). The ids of each
 * kind are their own set.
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
 * Three constants take out a guard; each instance without one is a
 * counterexample demo:
 * - USE_LANE_GUARD = true is the code before 2026-12-04: `runCardReply`
 *   and `runDocumentTask` took the slot, then made the lane, outside the
 *   `try`. A lane that could not be made kept the slot for good, and the
 *   request got no frame.
 * - USE_REGISTRY = false leaves the reply and summary lanes out of the lists
 *   that a cancel searches. A cancel then finds no lane, and the run sends
 *   its frames after the cancelled one.
 * - USE_CLEANUP = false removes `cancelledCards.delete(id)` from the
 *   `finally`. The set then grows, and a re-summarise after a cancelled
 *   summary sends no frame at all.
 *
 * Left out: the bodies, the throttle, the interrupt itself (a cancelled run
 * still ends with `finish`), the pooled lanes (LanePool.qnt, QueryLanes.qnt,
 * CardFrames.qnt), and a crash of the sidecar.
 */
module OneShotLanes {
  /// false: the reply and summary lanes are not in the cancel's lists.
  const USE_REGISTRY: bool
  /// true: a reply or a document task that gets no lane fails at once, and
  /// takes no slot (`OneShotSlots.take`).
  const USE_LANE_GUARD: bool
  /// true models `cancelledCards.delete(id)` in each `finally`.
  const USE_CLEANUP: bool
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
    | IdReused | SummaryResent | FailedRun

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
  }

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
      idsOf(k).contains(id),
      not(goingIds.contains(id)),
      nextRun <= MAX_REQUESTS,
      nextRun' = nextRun + 1,
      if (k != Summary and active.get(k) >= cap(k)) all {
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

  /// The agent writes: `guardedRun` sends a streaming frame.
  action stream(r: int): bool = all {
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
  }

  /// The run ends: `guardedRun` sends its last frame, and the `finally`
  /// disposes the lane, takes it from its list, clears the id from
  /// `cancelledCards` and frees the slot.
  action finish(r: int, ok: bool): bool = {
    val one = send(r, if (ok) Done else Failed)
    all {
      runs.keys().contains(r),
      runs.get(r).going,
      runs' = runs.set(r, { ...one, going: false }),
      active' = if (one.kind == Summary) active else active.setBy(one.kind, n => n - 1),
      lanes' = lanes.setBy(one.kind, s => s.exclude(Set(r))),
      cancelledCards' = if (USE_CLEANUP) cancelledCards.exclude(Set(one.id)) else cancelledCards,
      refusals' = refusals,
      silent' = silent,
      nextRun' = nextRun,
      seen' = seen.union(Set(Finished)).union(if (ok) Set() else Set(FailedRun)),
    }
  }

  /// `handleCancel`: a lane in the lists that runs `id` makes the id
  /// cancelled. The cancelled frame goes out in any case. The design: the
  /// cancel reaches the run of `id` that goes on.
  action cancel(id: int): bool = {
    val found = kinds.exists(k => lanes.get(k).exists(r => runs.get(r).id == id))
    val target = runs.keys().filter(r => runs.get(r).going and runs.get(r).id == id)
    all {
      REPLY_IDS.union(DOCUMENT_IDS).union(SUMMARY_IDS).contains(id),
      cancelledCards' = if (found) cancelledCards.union(Set(id)) else cancelledCards,
      runs' = runs.keys().mapBy(r => if (target.contains(r)) { ...runs.get(r), reached: true } else runs.get(r)),
      active' = active,
      lanes' = lanes,
      refusals' = refusals,
      silent' = silent,
      nextRun' = nextRun,
      seen' = seen.union(Set(if (target != Set()) CancelledRun else LateCancel)),
    }
  }

  action step = {
    nondet k = kinds.oneOf()
    nondet id = idsOf(k).oneOf()
    nondet r = runs.keys().union(Set(0)).oneOf()
    nondet ok = Set(true, true, false).oneOf()
    nondet anyId = REPLY_IDS.union(DOCUMENT_IDS).union(SUMMARY_IDS).oneOf()
    nondet made = Set(true, true, true, false).oneOf()
    any {
      request(k, id, made),
      stream(r),
      finish(r, ok),
      cancel(anyId),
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
}

/// The instance that `quint run` uses: the code's caps.
module OneShotLanesSmall {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).*
}

/// Counterexample demo: a cancel does not search the reply and summary lanes.
module OneShotLanesUnregistered {
  import OneShotLanes(
    USE_REGISTRY = false, USE_LANE_GUARD = true, USE_CLEANUP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).*
}

/// Counterexample demo: no `cancelledCards.delete(id)` in the `finally`.
module OneShotLanesNoCleanup {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = false, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).*
}

/// Counterexample demo: the reply and document paths take the slot before
/// they make the lane (the code before 2026-12-04).
module OneShotLanesUnguardedLane {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = false, USE_CLEANUP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).*
}

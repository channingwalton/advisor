// -*- mode: Bluespec; -*-
/**
 * A bound on how often a lost capture source is started again (issue #135).
 *
 * Source: App/Sources/Advisor/CaptureRecovery.swift (`RestartBudget`)
 *
 * The code state is the private field `attempts`: the times of the granted
 * attempts that were in the window at the last `take`. `limit` and `window`
 * are the constants LIMIT and WINDOW. Times are whole seconds on a clock
 * `now` that the `tick` action advances.
 *
 * The abstract model is the history of `take` calls, each with its time and
 * its result. The design rule: `take` grants an attempt when fewer than LIMIT
 * granted attempts are less than WINDOW seconds old, and a refusal does not
 * use an attempt.
 *
 * A refusal is the purpose of `take`, so it is not a disabled action: `take`
 * is always enabled, and `lastGranted` records its result.
 *
 * Left out: the clock that goes back. The code reads `Date()`, which can go
 * back; the spec assumes that it does not. An attempt "in the future" then
 * stays in `attempts`, which only makes the bound stricter.
 */
module RestartBudget {
  /// `limit`. The code default is 3.
  const LIMIT: int
  /// `window`, in seconds. The code default is 60.
  const WINDOW: int
  /// The largest step of the clock between two calls.
  const MAX_TICK: int
  /// `take` refuses when the window is full. False is the code without the limit.
  const CHECKS_LIMIT: bool
  /// A refusal does not use an attempt. False records the time of each call.
  const REFUSAL_IS_FREE: bool

  type Take = { at: int, granted: bool }

  /// `attempts`, oldest first.
  var attempts: List[int]
  /// The clock.
  var now: int
  /// Every `take` call, in call order (abstract model).
  var history: List[Take]
  /// The value that the last `take(at:)` returned; false before the first call.
  var lastGranted: bool

  // ---------------------------------------------------------------- functional layer

  /// `attempts.removeAll { now.timeIntervalSince($0) >= window }`
  pure def pruned(as: List[int], at: int, window: int): List[int] =
    as.select(t => at - t < window)

  /// `take(at:)` grants when the pruned list has room.
  pure def canGrant(as: List[int], at: int, window: int, limit: int): bool =
    pruned(as, at, window).length() < limit

  /// The field after `take(at:)`. The prune happens also on a refusal.
  pure def applyTake(as: List[int], at: int, window: int, limit: int): List[int] = {
    val kept = pruned(as, at, window)
    if (kept.length() < limit) kept.append(at) else kept
  }

  /// The granted attempts of a history, in call order.
  pure def grants(h: List[Take]): List[int] =
    h.foldl(List(), (acc, c) => if (c.granted) acc.append(c.at) else acc)

  /// The granted attempts of `h` that are less than `window` seconds old at `at`.
  pure def grantsInWindow(h: List[Take], at: int, window: int): List[int] =
    grants(h).select(t => at - t < window)

  // ---------------------------------------------------------------- state machine

  action init = all {
    attempts' = List(),
    now' = 0,
    history' = List(),
    lastGranted' = false,
  }

  /// The clock moves on by `dt` seconds.
  action tick(dt: int): bool = all {
    dt > 0,
    attempts' = attempts,
    now' = now + dt,
    history' = history,
    lastGranted' = lastGranted,
  }

  /// `take(at: now)`.
  action take: bool = {
    val granted = not(CHECKS_LIMIT) or canGrant(attempts, now, WINDOW, LIMIT)
    val uses = granted or not(REFUSAL_IS_FREE)
    all {
      attempts' =
        if (uses) pruned(attempts, now, WINDOW).append(now)
        else applyTake(attempts, now, WINDOW, LIMIT),
      now' = now,
      history' = history.append({ at: now, granted: granted }),
      lastGranted' = granted,
    }
  }

  action step = {
    nondet dt = 1.to(MAX_TICK).oneOf()
    any {
      tick(dt),
      take,
    }
  }

  // ---------------------------------------------------------------- invariants

  def lastCall: Take = history[history.length() - 1]

  /// Representation: the attempts are in time order, in the past, and at most LIMIT.
  invariant attemptsWellFormed: bool = and {
    attempts.length() <= LIMIT,
    attempts.indices().forall(i => attempts[i] <= now),
    attempts.indices().forall(i => i == 0 or attempts[i - 1] <= attempts[i]),
  }

  /// Refinement: `attempts` holds the granted attempts that were in the
  /// window at the last call.
  invariant attemptsAreRecentGrants: bool =
    if (history.length() == 0) attempts == List()
    else attempts == grantsInWindow(history, lastCall.at, WINDOW)

  /// Refinement of the result: the last call was granted if and only if the
  /// window held fewer than LIMIT granted attempts before it.
  invariant resultAgrees: bool =
    history.length() > 0 implies {
      val before = history.slice(0, history.length() - 1)
      lastGranted == (grantsInWindow(before, lastCall.at, WINDOW).length() < LIMIT)
    }

  /// The bound: no window of WINDOW seconds holds more than LIMIT granted attempts.
  invariant windowBound: bool = {
    val gs = grants(history)
    gs.indices().forall(i =>
      gs.select(t => gs[i] - WINDOW < t and t <= gs[i]).length() <= LIMIT)
  }

  // ---------------------------------------------------------------- observations

  observation takeCalled: bool = history.length() > 0
  observation clockMoved: bool = now > 0
  /// A take was refused.
  observation refused: bool = history.length() > 0 and not(lastGranted)
  /// The budget refilled: a grant after a refusal.
  observation refilled: bool =
    history.indices().exists(i => not(history[i].granted)
      and history.indices().exists(j => j > i and history[j].granted))
  /// An attempt left the window at exactly WINDOW seconds, and the call was granted.
  observation leftAtBoundary: bool =
    history.length() > 0 and lastGranted
      and history.slice(0, history.length() - 1).indices().exists(i =>
        history[i].granted and lastCall.at - history[i].at == WINDOW)
  /// The window holds LIMIT attempts.
  observation reachedLimit: bool = attempts.length() == LIMIT
}

/// The instance that `quint run` uses.
module RestartBudgetSmall {
  import RestartBudget(LIMIT = 2, WINDOW = 6, MAX_TICK = 4, CHECKS_LIMIT = true, REFUSAL_IS_FREE = true).*
}

/// A counterexample instance: `take` grants every attempt, so a source that
/// fails at once starts again without end. `quint run` must find a violation
/// of `windowBound`.
module RestartBudgetNoLimit {
  import RestartBudget(LIMIT = 2, WINDOW = 6, MAX_TICK = 4, CHECKS_LIMIT = false, REFUSAL_IS_FREE = true).*
}

/// A counterexample instance: a refusal uses an attempt, so calls that come
/// often keep the window full. `quint run` must find a violation of
/// `attemptsAreRecentGrants` and of `resultAgrees`.
module RestartBudgetCountsRefusals {
  import RestartBudget(LIMIT = 2, WINDOW = 6, MAX_TICK = 4, CHECKS_LIMIT = true, REFUSAL_IS_FREE = false).*
}

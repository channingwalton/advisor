// -*- mode: Bluespec; -*-
/**
 * When to write the session note after a change (#141).
 *
 * Source: App/Sources/Advisor/WriteDebounce.swift
 *
 * The code state is the one private field, `firstChange`: the time of the
 * first change since the last write, as `OptInt` (`None` is Swift's nil). The
 * `quiet` and `maximum` settings are the constants QUIET and MAXIMUM. Times
 * are whole seconds on a clock `now` that the `tick` action advances; the
 * code reads a monotonic clock (`SuspendingClock`), so the clock never goes
 * back.
 *
 * The abstract model is the history of changes since the last write
 * (`changes`). The design rule: the note is written QUIET seconds after the
 * last change, but no later than MAXIMUM seconds after the first change that
 * is not yet written, and never before the change that asked for it.
 *
 * Left out: the `DispatchWorkItem` that `SessionWriter` schedules with the
 * delay, and the write itself.
 */
module WriteDebounce {
  /// `quiet`, in seconds.
  const QUIET: int
  /// `maximum`, in seconds. The code expects MAXIMUM >= QUIET.
  const MAXIMUM: int
  /// The largest step of the clock between two calls.
  const MAX_TICK: int
  /// The wait ends at MAXIMUM after the first change. False is a plain
  /// debounce, which each change starts again.
  const CAPS_WAIT: bool
  /// `written()` clears `firstChange`.
  const WRITE_CLEARS: bool

  /// Swift's `Optional<Instant>`.
  type OptInt = None | Some(int)

  /// `firstChange`.
  var firstChange: OptInt
  /// The clock.
  var now: int
  /// The changes since the last write, oldest first (abstract model).
  var changes: List[int]
  /// The value that the last `delay(forChangeAt:)` returned; -1 before the first call.
  var lastDelay: int
  /// The number of `written()` calls (for the observations).
  var writes: int

  // ---------------------------------------------------------------- functional layer

  /// `delay(forChangeAt:)`: the wait before the write, for a change at `at`.
  pure def delayFor(first: OptInt, at: int, maximum: int, quiet: int): int = {
    val start = match first {
      | Some(t) => t
      | None => at
    }
    val left = maximum - (at - start)
    if (left < 0) 0 else if (left < quiet) left else quiet
  }

  /// The field after `delay(forChangeAt:)`: the first change stays.
  pure def applyDelay(first: OptInt, at: int): OptInt =
    match first {
      | Some(t) => Some(t)
      | None => Some(at)
    }

  /// The field after `written()`.
  pure val applyWritten: OptInt = None

  /// The abstraction function: the first change, from the history.
  pure def firstOf(cs: List[int]): OptInt =
    if (cs.length() == 0) None else Some(cs[0])

  /// The design rule, in the terms of the history: the time of the write for
  /// the last change in `cs`.
  pure def writeTime(cs: List[int], quiet: int, maximum: int): int = {
    val first = cs[0]
    val last = cs[cs.length() - 1]
    val byQuiet = last + quiet
    val byMaximum = first + maximum
    val earlier = if (byQuiet < byMaximum) byQuiet else byMaximum
    if (earlier < last) last else earlier
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    firstChange' = None,
    now' = 0,
    changes' = List(),
    lastDelay' = -1,
    writes' = 0,
  }

  /// The clock moves on by `dt` seconds.
  action tick(dt: int): bool = all {
    dt > 0,
    firstChange' = firstChange,
    now' = now + dt,
    changes' = changes,
    lastDelay' = lastDelay,
    writes' = writes,
  }

  /// `delay(forChangeAt: now)`.
  action delay: bool = all {
    firstChange' = applyDelay(firstChange, now),
    now' = now,
    changes' = changes.append(now),
    lastDelay' = if (CAPS_WAIT) delayFor(firstChange, now, MAXIMUM, QUIET) else QUIET,
    writes' = writes,
  }

  /// `written()`.
  action written: bool = all {
    firstChange' = if (WRITE_CLEARS) applyWritten else firstChange,
    now' = now,
    changes' = List(),
    lastDelay' = lastDelay,
    writes' = writes + 1,
  }

  action step = {
    nondet dt = 1.to(MAX_TICK).oneOf()
    any {
      tick(dt),
      delay,
      written,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Representation: a pending first change is not in the future.
  invariant firstChangeInPast: bool =
    match firstChange {
      | Some(t) => 0 <= t and t <= now
      | None => true
    }

  /// Refinement: `firstChange` is the oldest change since the last write.
  invariant firstChangeIsOldestPending: bool = firstChange == firstOf(changes)

  /// Refinement: the last delay puts the write where the design rule says.
  invariant delayAgrees: bool =
    changes.length() > 0 implies
      changes[changes.length() - 1] + lastDelay == writeTime(changes, QUIET, MAXIMUM)

  /// The wait is never negative and never longer than the quiet period.
  invariant delayInRange: bool =
    changes.length() > 0 implies (0 <= lastDelay and lastDelay <= QUIET)

  /// No change waits past the maximum from the first change, unless it came later.
  invariant writeByDeadline: bool =
    changes.length() > 0 implies {
      val last = changes[changes.length() - 1]
      last + lastDelay <= (if (changes[0] + MAXIMUM > last) changes[0] + MAXIMUM else last)
    }

  // ---------------------------------------------------------------- observations

  observation delayCalled: bool = changes.length() > 0
  observation writtenCalled: bool = writes > 0
  observation clockMoved: bool = now > 0
  /// The wait shrank below the quiet period, towards the maximum.
  observation delayShrank: bool = changes.length() > 0 and 0 < lastDelay and lastDelay < QUIET
  /// A change past the maximum writes at once.
  observation delayZero: bool = changes.length() > 1 and lastDelay == 0
  /// A write started the maximum again: a full quiet period after a write.
  observation maximumRestarted: bool = writes > 0 and changes.length() > 0 and lastDelay == QUIET
}

/// The instance that `quint run` uses: the Swift defaults (2 s and 10 s).
module WriteDebounceSmall {
  import WriteDebounce(QUIET = 2, MAXIMUM = 10, MAX_TICK = 3, CAPS_WAIT = true, WRITE_CLEARS = true).*
}

/// A counterexample instance: changes that keep coming put the write off
/// without end. `quint run` must find a violation of `writeByDeadline`.
module WriteDebounceNoMaximum {
  import WriteDebounce(QUIET = 2, MAXIMUM = 10, MAX_TICK = 3, CAPS_WAIT = false, WRITE_CLEARS = true).*
}

/// A counterexample instance: the maximum counts from a change that is
/// already written. `quint run` must find a violation of
/// `firstChangeIsOldestPending` and of `delayAgrees`.
module WriteDebounceNoClear {
  import WriteDebounce(QUIET = 2, MAXIMUM = 10, MAX_TICK = 3, CAPS_WAIT = true, WRITE_CLEARS = false).*
}

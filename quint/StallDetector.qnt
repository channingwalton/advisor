// -*- mode: Bluespec; -*-
/**
 * Decides when the main thread counts as stalled: a ping unanswered for
 * THRESHOLD. Each stall is reported once, however long it lasts.
 *
 * Source: App/Sources/Advisor/MainThreadWatchdog.swift (`StallDetector`)
 *
 * The code state is the two private fields: `pending` (the time of the
 * unanswered ping, as `OptInt`, where `None` is Swift's nil) and `reported`.
 * `threshold` is the constant THRESHOLD. Times are whole units on a clock
 * `now` that the `tick` action advances; the code reads a monotonic clock.
 *
 * The abstract model is the history of events: each ping that was sent, each
 * report of a stall (with its length), and each answer. The design rules: a
 * ping goes out only when none is unanswered; a stall is reported once, for
 * the unanswered ping, when it is THRESHOLD or more old; the answer to a
 * reported stall gives how long it lasted.
 *
 * The struct is pure, so any call order is allowed here, also `replied`
 * without a ping. MainThreadWatchdog.qnt models the class that calls it from
 * two threads.
 *
 * The struct starts nothing: it answers calls, so it has no liveness of its
 * own (issue #170). What it must do is report on the first check that finds
 * the ping THRESHOLD or more old (`stallReportedAtCheck`, with the time of
 * the last check in `lastCheck`). MainThreadWatchdog.qnt says that the checks
 * come, so a stall is reported in time (`stallReportedInTime` there).
 *
 * Left out: `HangSamples` and the stack sample, which are file I/O.
 */
module StallDetector {
  /// `threshold`. The watchdog uses 5 s.
  const THRESHOLD: int
  /// The largest step of the clock between two calls.
  const MAX_TICK: int
  /// `check` reports a stall only when `reported` is false.
  const REPORTS_ONCE: bool
  /// `replied` sets `reported` to false.
  const REPLY_RESETS: bool

  /// Swift's `Optional`.
  type OptInt = None | Some(int)

  type Event =
    | Pinged(int)    // ping(at:) returned true
    | Reported(int)  // check(at:) returned the stall length
    | Answered(int)  // replied(at:) was called

  /// `pending`.
  var pending: OptInt
  /// `reported`.
  var reported: bool
  /// The clock.
  var now: int
  /// The events, in call order (abstract model).
  var history: List[Event]
  /// The last results of `ping`, `check` and `replied`.
  var lastPinged: bool
  var lastStall: OptInt
  var lastReplied: OptInt
  /// The time of the last `check` call (abstract model).
  var lastCheck: OptInt

  // ---------------------------------------------------------------- functional layer

  /// `ping(at:)` sends a ping when none is unanswered.
  pure def canPing(p: OptInt): bool = p == None

  /// `check(at:)`: the stall so far, on the first check that finds the ping
  /// unanswered for THRESHOLD or more.
  pure def checkResult(p: OptInt, r: bool, at: int, threshold: int): OptInt =
    match p {
      | Some(t) => if (not(r) and at - t >= threshold) Some(at - t) else None
      | None => None
    }

  /// `replied(at:)`: how long a reported stall lasted.
  pure def repliedResult(p: OptInt, r: bool, at: int): OptInt =
    match p {
      | Some(t) => if (r) Some(at - t) else None
      | None => None
    }

  /// The abstraction function for `pending`: the last ping with no answer after it.
  pure def openPing(h: List[Event]): OptInt =
    h.foldl(None, (acc, e) => match e {
      | Pinged(t) => Some(t)
      | Reported(_) => acc
      | Answered(_) => None
    })

  /// The abstraction function for `reported`: a report since the last answer.
  pure def reportedSinceAnswer(h: List[Event]): bool =
    h.foldl(false, (acc, e) => match e {
      | Pinged(_) => acc
      | Reported(_) => true
      | Answered(_) => false
    })

  /// The lengths of the stall reports in `h`.
  pure def reportsOf(h: List[Event]): List[int] =
    h.foldl(List(), (acc, e) => match e {
      | Reported(len) => acc.append(len)
      | _ => acc
    })

  pure def isReport(e: Event): bool = match e {
    | Reported(_) => true
    | _ => false
  }

  pure def isAnswer(e: Event): bool = match e {
    | Answered(_) => true
    | _ => false
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    pending' = None,
    reported' = false,
    now' = 0,
    history' = List(),
    lastPinged' = false,
    lastStall' = None,
    lastReplied' = None,
    lastCheck' = None,
  }

  /// The clock moves on by `dt` units.
  action tick(dt: int): bool = all {
    dt > 0,
    pending' = pending,
    reported' = reported,
    now' = now + dt,
    history' = history,
    lastPinged' = lastPinged,
    lastStall' = lastStall,
    lastReplied' = lastReplied,
    lastCheck' = lastCheck,
  }

  /// `ping(at: now)`.
  action ping: bool = {
    val sent = canPing(pending)
    all {
      pending' = if (sent) Some(now) else pending,
      reported' = reported,
      now' = now,
      history' = if (sent) history.append(Pinged(now)) else history,
      lastPinged' = sent,
      lastCheck' = lastCheck,
      lastStall' = lastStall,
      lastReplied' = lastReplied,
    }
  }

  /// `check(at: now)`.
  action check: bool = {
    val stall = checkResult(pending, REPORTS_ONCE and reported, now, THRESHOLD)
    all {
      pending' = pending,
      reported' = (reported or stall != None),
      now' = now,
      history' = match stall {
        | Some(len) => history.append(Reported(len))
        | None => history
      },
      lastPinged' = lastPinged,
      lastStall' = stall,
      lastCheck' = Some(now),
      lastReplied' = lastReplied,
    }
  }

  /// `replied(at: now)`.
  action replied: bool = all {
    pending' = None,
    reported' = (reported and not(REPLY_RESETS)),
    now' = now,
    history' = history.append(Answered(now)),
    lastPinged' = lastPinged,
    lastStall' = lastStall,
    lastReplied' = repliedResult(pending, reported, now),
    lastCheck' = lastCheck,
  }

  action step = {
    nondet dt = 1.to(MAX_TICK).oneOf()
    any {
      tick(dt),
      ping,
      check,
      replied,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Representation: a report needs an unanswered ping, which is in the past.
  invariant reportedNeedsPending: bool = and {
    reported implies pending != None,
    match pending {
      | Some(t) => 0 <= t and t <= now
      | None => true
    },
  }

  /// Refinement: the fields are what the history says.
  invariant fieldsAgree: bool = and {
    pending == openPing(history),
    reported == reportedSinceAnswer(history),
  }

  /// Each stall is reported once: no two reports without an answer between them.
  invariant oneReportPerStall: bool =
    history.indices().forall(i => history.indices().forall(j =>
      (i < j and isReport(history[i]) and isReport(history[j])) implies
        history.indices().exists(k => i < k and k < j and isAnswer(history[k]))))

  /// A report is at least THRESHOLD long.
  invariant reportsPassThreshold: bool = reportsOf(history).foldl(true, (ok, len) => ok and len >= THRESHOLD)

  /// A stall is reported at the first check that finds the ping THRESHOLD or
  /// more old: once such a check came, `reported` is true until the answer.
  invariant stallReportedAtCheck: bool =
    match pending {
      | Some(t) => match lastCheck {
        | Some(at) => at - t >= THRESHOLD implies reported
        | None => true
      }
      | None => true
    }

  /// The result of the last `replied` call, while it is the last event: the
  /// length of the stall from its ping if one was reported, else nothing.
  invariant repliedAgrees: bool =
    history.length() > 0 implies match history[history.length() - 1] {
      | Answered(at) => {
          val before = history.slice(0, history.length() - 1)
          lastReplied == (match openPing(before) {
            | Some(p) => if (reportedSinceAnswer(before)) Some(at - p) else None
            | None => None
          })
        }
      | _ => true
    }

  // ---------------------------------------------------------------- observations

  observation pingSent: bool = history.length() > 0 and lastPinged
  /// A ping was refused while another was unanswered.
  observation pingRefused: bool = pending != None and not(lastPinged)
  observation stallReported: bool = lastStall != None
  /// The answer to a reported stall gave its length.
  observation recoveryMeasured: bool = lastReplied != None
  /// A ping answered before the threshold: no stall.
  observation answeredInTime: bool =
    history.length() >= 2 and isAnswer(history[history.length() - 1])
      and lastReplied == None
      and openPing(history.slice(0, history.length() - 1)) != None

  /// Two stalls were reported, with an answer between them.
  observation secondStall: bool = reportsOf(history).length() >= 2
  observation clockMoved: bool = now > 0
}

/// The instance that `quint run` uses.
module StallDetectorSmall {
  import StallDetector(THRESHOLD = 5, MAX_TICK = 3, REPORTS_ONCE = true, REPLY_RESETS = true).*
}

/// The instance that the trace replay uses (App/Tests/AdvisorTests/
/// StallDetectorTraceTests.swift). The threshold is smaller than in
/// StallDetectorSmall, so that more random runs report a stall and check
/// again after the report.
module StallDetectorReplay {
  import StallDetector(THRESHOLD = 3, MAX_TICK = 3, REPORTS_ONCE = true, REPLY_RESETS = true).*
}

/// A counterexample instance: each check reports the same stall again.
/// `quint run` must find a violation of `oneReportPerStall`.
module StallDetectorRepeats {
  import StallDetector(THRESHOLD = 3, MAX_TICK = 3, REPORTS_ONCE = false, REPLY_RESETS = true).*
}

/// A counterexample instance: the detector reports the first stall only.
/// `quint run` must find a violation of `reportedNeedsPending` and of
/// `fieldsAgree`.
module StallDetectorNoReset {
  import StallDetector(THRESHOLD = 3, MAX_TICK = 3, REPORTS_ONCE = true, REPLY_RESETS = false).*
}

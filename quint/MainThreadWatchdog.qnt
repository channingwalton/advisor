// -*- mode: Bluespec; -*-
/**
 * The main-thread watchdog: a timer on its own queue checks the
 * `StallDetector`, then pings the main thread, whose answer resets it.
 *
 * Source: App/Sources/Advisor/MainThreadWatchdog.swift (`MainThreadWatchdog`)
 *
 * Two threads share the `detector` struct: the watchdog queue (`tick`) and
 * the main thread (`answer`, the block that `tick` queues on the main
 * queue). The `NSLock` guards the struct. StallDetector.qnt specifies the
 * struct; this spec reuses its rules and checks the sharing.
 *
 * Granularity: each `lock.withLock { ... }` body is a read of the struct and
 * a write of the changed copy, two steps, so the steps of the two threads can
 * interleave. With the lock, a thread takes it in the read step and releases
 * it in the write step. The effects after the lock (the sample, the queued
 * main block, the log line) are part of the write step: they do not touch
 * the struct.
 *
 * USE_LOCK = false removes the lock. That instance is a counterexample demo:
 * a `tick` writes back the `pending` ping that the main thread's answer
 * cleared, so no new ping goes out, and a stall is reported while the main
 * thread runs freely.
 *
 * The abstract model is the main queue: whether a ping block waits in it,
 * and since when. A report is false when no ping block waits.
 *
 * Left out: the 1 s timer period (a tick can come at any time), the sample
 * file and its pruning, `start()`.
 */
module MainThreadWatchdog {
  /// `threshold` of the detector.
  const THRESHOLD: int
  /// The largest step of the clock.
  const MAX_TICK: int
  /// true models the `NSLock`. false removes it.
  const USE_LOCK: bool

  type OptInt = None | Some(int)

  /// The fields of `StallDetector`.
  type Detector = { pending: OptInt, reported: bool }

  type Thread = Watchdog | Main

  type Lock = Free | HeldBy(Thread)

  /// The watchdog thread. `inBody` is true between its read and its write
  /// step; then `copy` is the changed copy of the struct, and `stall` and
  /// `send` are the results of `check` and `ping`.
  type WatchdogPc = { inBody: bool, copy: Detector, stall: OptInt, send: bool }

  /// The main thread. `inBody` is true between its read and its write step;
  /// then `copy` is the changed copy of the struct, and `recovered` is the
  /// result of `replied`.
  type MainPc = { inBody: bool, copy: Detector, recovered: OptInt }

  var detector: Detector
  var lock: Lock
  var watchdog: WatchdogPc
  var main: MainPc
  /// The ping blocks that wait in the main queue.
  var mainQueue: int
  /// The clock.
  var now: int
  /// The time of the ping whose block waits in the main queue (abstract model).
  var blockSince: OptInt
  /// The lengths of the reported stalls, and how many of them were false.
  var reports: List[int]
  var falseReports: int
  /// Whether the waiting ping block was reported, and how many reports came
  /// for a block that was already reported (abstract model).
  var blockReported: bool
  var doubleReports: int
  /// The number of answers that logged a recovery.
  var recoveries: int

  // ---------------------------------------------------------------- functional layer (StallDetector)

  pure val freshDetector: Detector = { pending: None, reported: false }

  pure val watchdogIdle: WatchdogPc = { inBody: false, copy: freshDetector, stall: None, send: false }

  pure val mainIdle: MainPc = { inBody: false, copy: freshDetector, recovered: None }

  pure def checkResult(d: Detector, at: int, threshold: int): OptInt =
    match d.pending {
      | Some(t) => if (not(d.reported) and at - t >= threshold) Some(at - t) else None
      | None => None
    }

  pure def applyCheck(d: Detector, stall: OptInt): Detector =
    { ...d, reported: d.reported or stall != None }

  pure def pingSent(d: Detector): bool = d.pending == None

  pure def applyPing(d: Detector, at: int): Detector =
    if (pingSent(d)) { ...d, pending: Some(at) } else d

  pure def repliedResult(d: Detector, at: int): OptInt =
    match d.pending {
      | Some(t) => if (d.reported) Some(at - t) else None
      | None => None
    }

  pure val applyReplied: Detector = freshDetector

  pure def canAcquire(useLock: bool, l: Lock): bool = not(useLock) or l == Free

  pure def acquire(useLock: bool, t: Thread): Lock = if (useLock) HeldBy(t) else Free

  // ---------------------------------------------------------------- state machine

  action init = all {
    detector' = freshDetector,
    lock' = Free,
    watchdog' = watchdogIdle,
    main' = mainIdle,
    mainQueue' = 0,
    now' = 0,
    blockSince' = None,
    reports' = List(),
    falseReports' = 0,
    blockReported' = false,
    doubleReports' = 0,
    recoveries' = 0,
  }

  /// The clock moves on by `dt` units.
  action advance(dt: int): bool = all {
    dt > 0,
    detector' = detector,
    lock' = lock,
    watchdog' = watchdog,
    main' = main,
    mainQueue' = mainQueue,
    now' = now + dt,
    blockSince' = blockSince,
    reports' = reports,
    falseReports' = falseReports,
    blockReported' = blockReported,
    doubleReports' = doubleReports,
    recoveries' = recoveries,
  }

  /// `tick()`, first step: take the lock, read the struct, run `check` then `ping` on the copy.
  action tickRead: bool = {
    val stall = checkResult(detector, now, THRESHOLD)
    val checked = applyCheck(detector, stall)
    val send = pingSent(checked)
    all {
      not(watchdog.inBody),
      canAcquire(USE_LOCK, lock),
      detector' = detector,
      lock' = acquire(USE_LOCK, Watchdog),
      watchdog' = { inBody: true, copy: applyPing(checked, now), stall: stall, send: send },
      main' = main,
      mainQueue' = mainQueue,
      now' = now,
      blockSince' = blockSince,
      reports' = reports,
      falseReports' = falseReports,
      blockReported' = blockReported,
      doubleReports' = doubleReports,
      recoveries' = recoveries,
    }
  }

  /// `tick()`, second step: write the copy back and release the lock; then
  /// sample on a stall, and queue the ping block on the main queue.
  action tickWrite: bool = {
    val w = watchdog
    all {
      w.inBody,
      detector' = w.copy,
      lock' = Free,
      watchdog' = watchdogIdle,
      main' = main,
      mainQueue' = if (w.send) mainQueue + 1 else mainQueue,
      now' = now,
      // The block carries the time of its ping, which `tickRead` stamped.
      blockSince' = if (w.send and mainQueue == 0) w.copy.pending else blockSince,
      reports' = match w.stall {
        | Some(len) => reports.append(len)
        | None => reports
      },
      falseReports' = if (w.stall != None and mainQueue == 0) falseReports + 1 else falseReports,
      blockReported' = (blockReported or (w.stall != None and mainQueue > 0)),
      doubleReports' = if (w.stall != None and blockReported) doubleReports + 1 else doubleReports,
      recoveries' = recoveries,
    }
  }

  /// `answer()`, first step: the main thread runs the ping block, takes the
  /// lock, reads the struct, and runs `replied` on the copy.
  action answerRead: bool = all {
    not(main.inBody),
    mainQueue > 0,
    canAcquire(USE_LOCK, lock),
    detector' = detector,
    lock' = acquire(USE_LOCK, Main),
    watchdog' = watchdog,
    main' = { inBody: true, copy: applyReplied, recovered: repliedResult(detector, now) },
    mainQueue' = mainQueue - 1,
    now' = now,
    blockSince' = if (mainQueue > 1) blockSince else None,
    reports' = reports,
    falseReports' = falseReports,
    blockReported' = false,
    doubleReports' = doubleReports,
    recoveries' = recoveries,
  }

  /// `answer()`, second step: write the copy back, release the lock, log a recovery.
  action answerWrite: bool = {
    val m = main
    all {
      m.inBody,
      detector' = m.copy,
      lock' = Free,
      watchdog' = watchdog,
      main' = mainIdle,
      mainQueue' = mainQueue,
      now' = now,
      blockSince' = blockSince,
      reports' = reports,
      falseReports' = falseReports,
      blockReported' = blockReported,
      doubleReports' = doubleReports,
      recoveries' = if (m.recovered != None) recoveries + 1 else recoveries,
    }
  }

  action step = {
    nondet dt = 1.to(MAX_TICK).oneOf()
    any {
      advance(dt),
      tickRead,
      tickWrite,
      answerRead,
      answerWrite,
    }
  }

  // ---------------------------------------------------------------- invariants

  val quiescent: bool = not(watchdog.inBody) and not(main.inBody)

  /// With the lock, a thread in a `withLock` body holds the lock.
  invariant mutualExclusion: bool =
    USE_LOCK implies and {
      watchdog.inBody iff lock == HeldBy(Watchdog),
      main.inBody iff lock == HeldBy(Main),
    }

  /// Representation: a report needs an unanswered ping.
  invariant detectorConsistent: bool = detector.reported implies detector.pending != None

  /// Refinement: when no thread is in a step, the detector's ping is the
  /// block that waits in the main queue.
  invariant pendingIsTheWaitingBlock: bool =
    quiescent implies detector.pending == blockSince

  /// At most one ping block waits: a long stall queues no more.
  invariant oneBlockQueued: bool = mainQueue <= 1

  /// Every reported stall had a ping block waiting in the main queue.
  invariant noFalseStall: bool = falseReports == 0

  /// Refinement: when no thread is in a step, `reported` says whether the
  /// waiting block was reported.
  invariant reportedIsTheBlockReport: bool = quiescent implies detector.reported == blockReported

  /// Each stall is reported once, however long it lasts.
  invariant oneReportPerStall: bool = doubleReports == 0

  // ---------------------------------------------------------------- observations

  observation pinged: bool = mainQueue > 0
  observation tickInStep: bool = watchdog.inBody
  observation answered: bool = main.inBody
  observation stallReported: bool = reports.length() > 0
  observation recoveryLogged: bool = recoveries > 0
  observation clockMoved: bool = now > 0
  /// Both threads are in a step at once. Reachable only without the lock.
  val stepsOverlap: bool = watchdog.inBody and main.inBody
}

/// The real code: the struct is guarded by an `NSLock`.
module MainThreadWatchdogLocked {
  import MainThreadWatchdog(THRESHOLD = 3, MAX_TICK = 2, USE_LOCK = true).*
}

/// Counterexample demo: the same code without the lock.
module MainThreadWatchdogUnlocked {
  import MainThreadWatchdog(THRESHOLD = 3, MAX_TICK = 2, USE_LOCK = false).*
}

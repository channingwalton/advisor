// -*- mode: Bluespec; -*-
/**
 * The recording control: Listen, Stop and Resume, the start that runs in the
 * background, and the elapsed timer that counts only the time spent
 * recording (issue #6).
 *
 * Source: App/Sources/Advisor/RecordControl.swift (`RecordingControl`:
 * `start`, `stop`, `resume`, `cancelStart`, `end`, `startAudio`, the
 * `listening` subscription; `RecordControl.state`, `resumedStart`), the
 * timer text of ListeningToolbar.swift (`elapsed`), and the calls of
 * TranscriptView.swift (`startSession`, `stopRecording`, `resumeRecording`,
 * `endSession`). The idle branch of `onDisappear` is left out: it cancels
 * no start, because a start always has a session.
 *
 * The code state (`rc`) mirrors the fields `sessionStart`, `stoppedAt`,
 * `isStarting` and `startID` (an id, 0 for nil). Times are whole seconds on
 * a clock `now` that the `tick` action moves (the control's `now`).
 *
 * The environment (`env`) is the recorder, as the control sees it:
 * `store.listening`; the start operations that run (`running`); the one that
 * is still current, which a stop or a newer start supersedes (`current`); and
 * the operations that `cancelStart` cancelled. RecorderLifecycle.qnt
 * specifies the recorder itself. `Recorder.start` and `Recorder.stop` set
 * `listening` to false at once; a current operation that ends sets it to its
 * result; an automatic stop (a failed recovery) sets it to false at any time.
 *
 * Granularity: each method is atomic on the main actor. The `listening`
 * subscription runs inside the assignment that changes `listening` (Combine
 * delivers `@Published` changes at once), so it is part of that action. When
 * a Resume's capture starts, the subscription shifts `sessionStart` by the
 * stopped span and clears `stoppedAt`.
 * `startAudio`'s task resumes in its own action (`completes`), after its
 * operation ended, with other work of the main actor in between. That work
 * takes no time: the task resumes in the next turn of the main actor, much
 * less than the one-second resolution of the timer, so the clock does not
 * move while a task waits to resume.
 *
 * The abstract model is the time that the design counts (`counted`): from
 * Listen, and again from the end of a Resume that started the capture, until
 * the capture stops. The design rules: the timer shows that time, so it never
 * jumps and it stands still while stopped; the control shows "starting"
 * exactly while its newest start runs; a stale start's end changes nothing.
 *
 * Two constants take out a guard; each instance without one is a
 * counterexample demo:
 * - USE_START_ID = false removes the check `startID == id` from the end of
 *   `startAudio`'s task. The end of a cancelled start then clears
 *   `isStarting` while a newer start runs.
 * - USE_SHIFT_AT_CAPTURE = false is the code before 2026-12-04: `startAudio`'s
 *   task shifted the timer, one turn of the main actor after the capture
 *   started. In that turn the timer counts the stopped span, and a Stop
 *   (the button, Space or Esc) writes a new `stoppedAt` over the old one,
 *   which the task then keeps: the timer jumps on by the whole stopped span.
 *
 * Bounded liveness (issue #170; see README.md). At the quiet point
 * (`goQuiet`), the user does nothing more, and the recorder does not stop by
 * itself. Each start operation that runs still ends (RecorderLifecycle.qnt,
 * `lifecycleSettlesInTime`). After it only those ends and the tasks of
 * `startAudio` run, and the clock moves only when none of them can. Then,
 * within SETTLE_STEPS steps, no start runs, and a session records or is
 * stopped (`startsEndInTime`): the user can press Stop or Resume.
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 8 steps, and SETTLE_STEPS = 10 adds a margin.
 * Each instance without one of these is a counterexample demo:
 * - USE_STOP_MARK = false removes the write of `stoppedAt` at the end of a
 *   start that did not capture. The session then shows as idle, and neither
 *   Listen nor Resume does anything.
 * - RECORDER_ANSWERS = false takes out the assumption that a start operation
 *   ends. A wedged speech engine then shows "starting" for ever.
 *
 * Left out: the device and the system-audio setting, the status texts, the
 * second resolution of `Date`, and the `max(0, …)` of the timer text (the
 * timer here is never negative).
 */
module RecordingControl {
  /// true models the check `startID == id` in `startAudio`'s task.
  const USE_START_ID: bool
  /// true: the `listening` subscription shifts the timer when the capture
  /// starts; false: `startAudio`'s task shifts it when it resumes.
  const USE_SHIFT_AT_CAPTURE: bool
  /// true: `startAudio`'s task writes `stoppedAt` when its start captured nothing.
  const USE_STOP_MARK: bool
  /// The assumption that each start operation of the recorder ends.
  const RECORDER_ANSWERS: bool
  /// The largest step of the clock.
  const MAX_TICK: int
  /// The most start operations in one run.
  const MAX_STARTS: int
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariant: the steps after the quiet point.
  const SETTLE_STEPS: int

  type OptInt = None | Some(int)

  /// `RecordingControl`'s fields. `startID` is 0 for nil.
  type Control = { sessionStart: OptInt, stoppedAt: OptInt, isStarting: bool, startID: int }

  /// The recorder, as the control sees it.
  type Recorder = { listening: bool, current: int, running: Set[int], cancelled: Set[int] }

  type Env = {
    rec: Recorder,
    // `startAudio` tasks that await their operation.
    waiting: Set[int],
    now: int,
    nextId: int,
  }

  type Event =
    | Listened | StoppedByUser | Resumed | AutoStopped | CaptureStarted | StartFailed
    | Superseded | CompletedLive | CompletedStopped | StaleCompletion | Ended
    | TimerShifted | StopInTransient

  type Abstract = {
    // The time that the design counts, and whether it counts now.
    counted: int,
    counting: bool,
    // The newest `startAudio` that `cancelStart` did not cancel (0: none).
    newest: int,
    seen: Set[Event],
  }

  type World = { rc: Control, env: Env, a: Abstract }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // The steps after the quiet point.
    steps: int,
    // What ran at the quiet point (for the observations): the newest start,
    // and how many start operations.
    starting: bool,
    running: int,
  }

  var rc: Control
  var env: Env
  var a: Abstract
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def saw(x: World, ev: Event): World = { ...x, a: { ...x.a, seen: x.a.seen.union(Set(ev)) } }

  pure def orElse(o: OptInt, v: int): int = match o { | Some(t) => t | None => v }

  /// `RecordControl.state`: 0 idle, 1 recording, 2 stopped.
  pure def state(c: Control, listening: bool): int =
    if (listening) 1 else if (c.stoppedAt != None) 2 else 0

  /// `resumedStart`: the start moves on by the stopped span.
  pure def resumedStart(start: int, stoppedAt: int, now: int): int = start + (now - stoppedAt)

  /// The toolbar's `elapsed`, in seconds.
  pure def shown(c: Control, listening: bool, now: int): int =
    match c.sessionStart {
      | None => 0
      | Some(s) => (if (listening) now else orElse(c.stoppedAt, now)) - s
    }

  /// `listening` becomes false: the subscription marks the stop of a
  /// session that does not start.
  pure def listeningOff(x: World): World = {
    val was = x.env.rec.listening
    val y = { ...x, env: { ...x.env, rec: { ...x.env.rec, listening: false } } }
    if (was and x.rc.sessionStart != None and not(x.rc.isStarting))
      { ...y, rc: { ...y.rc, stoppedAt: Some(orElse(y.rc.stoppedAt, y.env.now)) } }
    else y
  }

  /// `listening` becomes true: the capture started. The subscription
  /// shifts the start of a Resume by the stopped span.
  pure def listeningOn(x: World): World = {
    val y = { ...x, env: { ...x.env, rec: { ...x.env.rec, listening: true } } }
    val shift = USE_SHIFT_AT_CAPTURE and not(x.env.rec.listening)
    match x.rc.sessionStart {
      | Some(s) => match x.rc.stoppedAt {
        | Some(t) =>
          if (shift) saw({ ...y, rc: { ...y.rc, sessionStart: Some(resumedStart(s, t, x.env.now)), stoppedAt: None } }, TimerShifted)
          else y
        | None => y
      }
      | None => y
    }
  }

  /// `Recorder.stop()`: `listening` false at once, and the current start
  /// superseded.
  pure def recorderStop(x: World): World = {
    val y = listeningOff(x)
    { ...y, env: { ...y.env, rec: { ...y.env.rec, current: 0 } } }
  }

  /// `startAudio`: mark the start, and start the recorder.
  pure def startAudio(x: World): World = {
    val id = x.env.nextId
    val y = { ...x, rc: { ...x.rc, isStarting: true, startID: id } }
    // `Recorder.start` sets `listening` to false; `isStarting` is set first.
    val z = listeningOff(y)
    { ...z,
      env: { ...z.env,
        rec: { ...z.env.rec, current: id, running: z.env.rec.running.union(Set(id)) },
        waiting: z.env.waiting.union(Set(id)),
        nextId: id + 1 },
      a: { ...z.a, newest: id } }
  }

  /// `cancelStart()`.
  pure def cancelStart(x: World): World = {
    val id = x.rc.startID
    { ...x,
      rc: { ...x.rc, isStarting: false, startID: 0 },
      env: { ...x.env, rec: { ...x.env.rec,
        cancelled: if (id == 0) x.env.rec.cancelled else x.env.rec.cancelled.union(Set(id)) } },
      a: { ...x.a, newest: 0 } }
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    rc' = { sessionStart: None, stoppedAt: None, isStarting: false, startID: 0 },
    env' = { rec: { listening: false, current: 0, running: Set(), cancelled: Set() }, waiting: Set(), now: 0, nextId: 1 },
    a' = { counted: 0, counting: false, newest: 0, seen: Set() },
    quiet' = { on: false, steps: 0, starting: false, running: 0 },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  def world: World = { rc: rc, env: env, a: a }

  action become(x: World): bool = all {
    rc' = x.rc,
    env' = x.env,
    a' = x.a,
  }

  // The guards of the reactions that can run after the quiet point. The clock
  // then moves only when none of them holds.

  def canOpEnd(id: int): bool =
    env.rec.running.contains(id) and (quiet.on implies RECORDER_ANSWERS)

  def canComplete(id: int): bool = env.waiting.contains(id) and not(env.rec.running.contains(id))

  def anyTaskCanRun: bool =
    env.rec.running.exists(id => canOpEnd(id)) or env.waiting.exists(id => canComplete(id))

  /// The clock moves on by `dt` seconds. Assumption: a `startAudio` task
  /// resumes in the next turn of the main actor after its operation ends, so
  /// the clock does not move while one waits to resume (see the header).
  action tick(dt: int): bool = all {
    dt > 0,
    env.waiting.forall(id => env.rec.running.contains(id)),
    not(quiet.on and anyTaskCanRun),
    countStep,
    become({ ...world,
      env: { ...env, now: env.now + dt },
      a: { ...a, counted: if (a.counting) a.counted + dt else a.counted } }),
  }

  /// `start(recorder:…)`, Listen from idle (`startSession`).
  action listen: bool = all {
    outside,
    rc.sessionStart == None,
    env.nextId <= MAX_STARTS,
    become(saw(startAudio({ ...world,
      rc: { ...rc, sessionStart: Some(env.now), stoppedAt: None },
      a: { ...a, counted: 0, counting: true } }), Listened)),
  }

  /// `stop(recorder:)`: Stop, Esc or Space while recording.
  action stop: bool = all {
    outside,
    env.rec.listening,
    become(saw(recorderStop({ ...world,
      rc: { ...rc, stoppedAt: Some(env.now) },
      a: { ...a, counting: false } }), if (rc.isStarting) StopInTransient else StoppedByUser)),
  }

  /// `resume(recorder:…)`: Resume, or Space while stopped.
  action resume: bool = all {
    outside,
    rc.sessionStart != None,
    rc.stoppedAt != None,
    not(env.rec.listening),
    not(rc.isStarting),
    env.nextId <= MAX_STARTS,
    become(saw(startAudio(world), Resumed)),
  }

  /// A start operation of the recorder ends. The current one sets
  /// `listening` to its result `ok`; a superseded or cancelled one changes
  /// nothing.
  action opEnds(id: int, ok: bool): bool = {
    val r = { ...env.rec, running: env.rec.running.exclude(Set(id)) }
    val live = id == env.rec.current and not(env.rec.cancelled.contains(id))
    all {
      canOpEnd(id),
      countStep,
      become(
        if (not(live)) saw({ ...world, env: { ...env, rec: r } }, Superseded)
        else if (ok) saw(listeningOn({ ...world,
          env: { ...env, rec: { ...r, current: 0 } },
          a: { ...a, counting: rc.sessionStart != None } }), CaptureStarted)
        else saw({ ...world, env: { ...env, rec: { ...r, current: 0 } } }, StartFailed)),
    }
  }

  /// The recorder stops by itself: a recovery that failed, or a speech
  /// engine that ended during a start. A start that runs is superseded.
  action autoStop: bool = all {
    outside,
    env.rec.listening or env.rec.current != 0,
    become(saw(recorderStop({ ...world,
      a: { ...a, counting: if (env.rec.listening) false else a.counting } }), AutoStopped)),
  }

  /// `startAudio`'s task resumes after its operation ended.
  action completes(id: int): bool = {
    val x = { ...world, env: { ...env, waiting: env.waiting.exclude(Set(id)) } }
    val stale = USE_START_ID and rc.startID != id
    val base = { ...x, rc: { ...x.rc, startID: 0, isStarting: false } }
    all {
      canComplete(id),
      countStep,
      become(
        if (stale) saw(x, StaleCompletion)
        else if (not(USE_SHIFT_AT_CAPTURE) and env.rec.listening and rc.sessionStart != None and rc.stoppedAt != None)
          saw(saw({ ...base,
            rc: { ...base.rc,
              sessionStart: Some(resumedStart(orElse(rc.sessionStart, 0), orElse(rc.stoppedAt, 0), env.now)),
              stoppedAt: None } }, TimerShifted), CompletedLive)
        else if (USE_STOP_MARK and not(env.rec.listening) and rc.sessionStart != None)
          saw({ ...base,
            rc: { ...base.rc, stoppedAt: Some(orElse(rc.stoppedAt, env.now)) },
            a: { ...base.a, counting: false } }, CompletedStopped)
        else saw(base, CompletedLive)),
    }
  }

  /// The window closes in a session (`endSession`): cancel the start, stop
  /// the recorder (`AppServices.endRecording`), then `end()`.
  action endSession: bool = {
    val x = recorderStop(cancelStart(world))
    val y = cancelStart(x)
    all {
      outside,
      rc.sessionStart != None,
      become(saw({ ...y,
        rc: { ...y.rc, sessionStart: None, stoppedAt: None },
        a: { ...y.a, counting: false, counted: 0 } }, Ended)),
    }
  }

  /// The quiet point: from here on the user does nothing new, and the
  /// recorder does not stop by itself.
  action goQuiet: bool = all {
    not(quiet.on),
    quiet' = { on: true, steps: 0, starting: rc.isStarting, running: env.rec.running.size() },
    become(world),
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet dt = 1.to(MAX_TICK).oneOf()
    nondet okRoll = 1.to(3).oneOf()
    val ok = okRoll > 1
    // An automatic stop and a window close fire on one pick in six, so that
    // the runs reach Stop and Resume more often.
    nondet rarePick = 1.to(6).oneOf()
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet op = env.rec.running.union(Set(0)).oneOf()
    nondet task = env.waiting.union(Set(0)).oneOf()
    any {
      tick(dt),
      listen,
      stop,
      resume,
      opEnds(op, ok),
      all { rarePick == 1, autoStop },
      completes(task),
      all { rarePick == 1, endSession },
      all { quietPick == 1, goQuiet },
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Representation: a start id means a start; a stop time needs a session.
  invariant fieldsAgree: bool = and {
    rc.isStarting == (rc.startID != 0),
    rc.stoppedAt != None implies rc.sessionStart != None,
    rc.startID != 0 implies env.waiting.contains(rc.startID),
  }

  /// The control shows "starting" exactly while its newest start has not
  /// ended.
  invariant startingAgrees: bool = rc.isStarting == (a.newest != 0 and env.waiting.contains(a.newest))

  /// The timer shows the time that the design counts.
  invariant timerAgrees: bool = shown(rc, env.rec.listening, env.now) == a.counted

  /// The timer stands still while the session is stopped.
  invariant stoppedTimerStandsStill: bool =
    state(rc, env.rec.listening) == 2 implies not(a.counting)

  /// A session time is never in the future.
  invariant startNotInFuture: bool = orElse(rc.sessionStart, 0) <= env.now

  /// The liveness invariant holds from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// Each start ends: no operation and no task of a start is left, the
  /// control does not show "starting", and a session records or is stopped.
  invariant startsEndInTime: bool = settleDue implies and {
    not(rc.isStarting),
    env.rec.running == Set(),
    env.waiting == Set(),
    rc.sessionStart != None implies state(rc, env.rec.listening) != 0,
  }

  // ---------------------------------------------------------------- observations

  observation listened: bool = a.seen.contains(Listened)
  observation stoppedByUser: bool = a.seen.contains(StoppedByUser)
  observation resumed: bool = a.seen.contains(Resumed)
  observation autoStopped: bool = a.seen.contains(AutoStopped)
  observation captureStarted: bool = a.seen.contains(CaptureStarted)
  observation startFailed: bool = a.seen.contains(StartFailed)
  observation superseded: bool = a.seen.contains(Superseded)
  observation completedLive: bool = a.seen.contains(CompletedLive)
  observation completedStopped: bool = a.seen.contains(CompletedStopped)
  observation staleCompletion: bool = a.seen.contains(StaleCompletion)
  observation ended: bool = a.seen.contains(Ended)
  observation timerShifted: bool = a.seen.contains(TimerShifted)
  /// The timer counts on after a stopped span.
  observation resumedAfterAGap: bool = a.seen.contains(TimerShifted) and a.counted > 0 and rc.sessionStart != Some(0)
  /// The user stopped in the moment between the capture's start and the end
  /// of the start's task.
  observation stopInTransient: bool = a.seen.contains(StopInTransient)
}

/// The instance that `quint run` uses.
module RecordingControlGuarded {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 10).*
}

/// Counterexample demo: no `startID == id` check.
module RecordingControlNoStartId {
  import RecordingControl(
    USE_START_ID = false, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 10).*
}

/// Counterexample demo: the timer shifts in `startAudio`'s task (the code
/// before 2026-12-04).
module RecordingControlLateShift {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = false, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 10).*
}

/// The instance of the liveness invariant: runs go quiet, and most of them
/// reach the bound.
module RecordingControlLive {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 15, SETTLE_STEPS = 10).*

  /// A start ran at the quiet point, and the session records.
  observation quietStartRecords: bool = quiet.starting and settleDue and env.rec.listening
  /// A start ran at the quiet point and failed, and the session is stopped.
  observation quietStartFailed: bool = quiet.starting and settleDue and rc.stoppedAt != None
  /// A superseded start still ran behind another one at the quiet point.
  observation quietTwoStarts: bool = quiet.running >= 2 and settleDue
}

/// Counterexample demo: a start that captures nothing leaves no `stoppedAt`.
module RecordingControlNoStopMark {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = false, RECORDER_ANSWERS = true, QUIET_ODDS = 15, SETTLE_STEPS = 10).*
}

/// Counterexample demo: a start operation of the recorder never ends.
module RecordingControlWedged {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = false, QUIET_ODDS = 15, SETTLE_STEPS = 10).*
}

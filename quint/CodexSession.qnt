// -*- mode: Bluespec; -*-
/**
 * The turn queue of a Codex agent session: one turn at a time on one thread,
 * and each task resolved once.
 *
 * Source: sidecar/src/codex.ts (`CodexAgentSession`: `run`, `drain`, `reset`,
 * `interrupt`, `newThread`).
 *
 * `run` queues a task and calls `drain`. `drain` starts the next task when no
 * turn is active (`if (this.active) return` is the lock), and sets its timeout.
 * The async body of `drain` splits at its awaits:
 *   1. `drain` itself (synchronous): with a thread, the turn installs at once;
 *      without one, `newThread` starts to set up the client and the thread.
 *   2. `setupEnds`: the thread is ready (or the setup failed). A task that was
 *      stopped meanwhile returns without installing the thread.
 *   3. `turnEnds`: the streamed turn completes, or fails.
 * `finish` settles a task once, clears `active` and calls `drain` again.
 * `active.stop` (a timeout, `interrupt`, `reset`) drops the thread and
 * finishes the active task. `interrupt` (a cancel) and `reset` also take every
 * queued task out and resolve it.
 *
 * USE_LOCK = false removes the `if (this.active) return` check of `drain`. That
 * instance is a counterexample demo: two turns run at once on one thread.
 *
 * The abstract model is the list of queued tasks in run order, and the history
 * of the turns on each thread: the first turn of each thread carries the system
 * prompt and the recap.
 *
 * Bounded liveness (issue #170; see README.md). At the quiet point
 * (`goQuiet`), the callers stop: no task, no cancel and no reset. With `hung`,
 * no setup and no turn ends again. After it only the ends of the setups and
 * the turns, and the timeouts, come, and `tick` (time passes) fires only when
 * none of them can. Then within SETTLE_STEPS steps each task resolves
 * (`tasksResolveInTime`). No step after the quiet point takes a task out of
 * the queue, so each queued task also started (`queuedTasksStartInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 8 steps, and SETTLE_STEPS = 10 adds a margin.
 * Two constants take out a guard that these invariants depend on:
 * - USE_TIMEOUT = false removes the timeout that `drain` sets.
 * - USE_FINISH_DRAIN = false removes the `drain()` of `finish`: the tasks
 *   behind the one that ended never start.
 *
 * Left out: the message text and `onText` (each drain closure owns its task, so
 * text cannot reach another task), the abort signal, the readable-folders note,
 * the profile write (`prepareTurn`, whose failure takes the same `catch` path as
 * a failed turn), and the MCP server listing. A failed client setup is a nondet
 * outcome of `setupEnds` for each task, although tasks that wait on one client
 * share its outcome: the spec allows more than the code does.
 */
module CodexSession {
  /// The most runs in one trace.
  const MAX_TASKS: int
  /// true models the `if (this.active) return` check of `drain`. false removes it.
  const USE_LOCK: bool
  /// true models the timeout that `drain` sets for its task.
  const USE_TIMEOUT: bool
  /// true models `drain()` at the end of `finish`.
  const USE_FINISH_DRAIN: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point.
  const SETTLE_STEPS: int

  type Phase =
    | Queued     // in `pending`
    | SettingUp  // `drain` started it; it waits on `newThread`
    | Streaming  // it installed its thread and runs its turn
    | Finished   // its body returned

  type Outcome =
    | Unresolved
    | Done        // finish()
    | Failed      // a failed setup or turn
    | TimedOut    // stop("timed out")
    | ResetErr    // "agent session reset"
    | Cancelled   // interrupt(): contextLost

  type Turn = {
    phase: Phase,
    settled: bool,       // the closure flag of its drain; true for a queued task taken out
    outcome: Outcome,
    resolves: int,       // how many times `task.resolve` was called
    timerLive: bool,     // its timeout is set and not cleared
    clientId: int,       // the client its setup waits on
    onThread: int,       // the thread it installed, 0 when none
    carriedPrompt: bool, // its input started with the system prompt and the recap
  }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // After the quiet point, no setup and no turn ends.
    hung: bool,
    // The steps after the quiet point.
    steps: int,
    // The tasks in the queue at the quiet point.
    queued: Set[int],
  }

  var pending: List[int]
  /// The task of `this.active`, 0 when undefined.
  var active: int
  /// `this.thread`, 0 when undefined.
  var thread: int
  var firstTurn: bool
  /// `this.client`, 0 when undefined.
  var client: int
  var turns: int -> Turn
  var nextThread: int
  var nextClient: int
  /// The abstract model: every task in run order.
  var runOrder: List[int]
  /// The abstract model: the tasks that drain started, in start order.
  var started: List[int]
  /// The abstract model: the turns that each thread ran, in order.
  var threadTurns: int -> List[int]
  /// Observation counters.
  var staleSetups: int
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  type State = {
    pending: List[int], active: int, thread: int, firstTurn: bool, client: int,
    turns: int -> Turn, nextThread: int, nextClient: int,
    started: List[int], threadTurns: int -> List[int],
  }

  pure val queuedTurn: Turn = {
    phase: Queued, settled: false, outcome: Unresolved, resolves: 0,
    timerLive: false, clientId: 0, onThread: 0, carriedPrompt: false,
  }

  pure def resolveWith(t: Turn, o: Outcome): Turn =
    { ...t, settled: true, outcome: o, resolves: t.resolves + 1, timerLive: false }

  /// Install thread `th` for task `id`: `this.thread = thread`, the input, and
  /// `this.firstTurn = false`.
  pure def install(s: State, id: int, th: int): State = {
    ...s,
    thread: th,
    firstTurn: false,
    turns: s.turns.set(id, { ...s.turns.get(id), phase: Streaming, onThread: th, carriedPrompt: s.firstTurn }),
    threadTurns: s.threadTurns.put(th,
      (if (s.threadTurns.keys().contains(th)) s.threadTurns.get(th) else List()).append(id)),
  }

  /// `drain()`.
  pure def drain(s: State, useLock: bool): State =
    if (useLock and s.active != 0) s
    else if (s.pending.length() == 0) s
    else {
      val id = s.pending[0]
      val s1 = {
        ...s,
        pending: s.pending.slice(1, s.pending.length()),
        active: id,
        started: s.started.append(id),
        turns: s.turns.set(id, { ...s.turns.get(id), phase: SettingUp, timerLive: true }),
      }
      if (s1.thread != 0) install(s1, id, s1.thread)
      else if (s1.client != 0) { ...s1, turns: s1.turns.set(id, { ...s1.turns.get(id), clientId: s1.client }) }
      else {
        ...s1,
        client: s1.nextClient,
        nextClient: s1.nextClient + 1,
        turns: s1.turns.set(id, { ...s1.turns.get(id), clientId: s1.nextClient }),
      }
    }

  /// `finish(error)` for task `id`: once, then `drain()`.
  pure def finish(s: State, id: int, o: Outcome, useLock: bool): State =
    if (s.turns.get(id).settled) s
    else {
      val s1 = { ...s, active: 0, turns: s.turns.set(id, resolveWith(s.turns.get(id), o)) }
      if (USE_FINISH_DRAIN) drain(s1, useLock) else s1
    }

  pure def dropThread(s: State): State = { ...s, thread: 0, firstTurn: true }

  /// `this.active?.stop(error)`: the stopped body never runs its turn on.
  pure def stopActive(s: State, o: Outcome, useLock: bool): State =
    if (s.active == 0) s
    else {
      val id = s.active
      val t = s.turns.get(id)
      // A streaming body sees `settled` and returns; a body in setup resumes later.
      val s1 = dropThread({ ...s, turns: s.turns.set(id, { ...t, phase: if (t.phase == Streaming) Finished else t.phase }) })
      finish(s1, id, o, useLock)
    }

  /// Take every queued task out and resolve it with `o`.
  pure def spliceQueued(s: State, o: Outcome): State = {
    ...s,
    pending: List(),
    turns: s.pending.foldl(s.turns, (acc, id) => acc.set(id, { ...resolveWith(acc.get(id), o), phase: Finished })),
  }

  pure def applyRun(s: State, id: int, useLock: bool): State =
    drain({ ...s, pending: s.pending.append(id), turns: s.turns.put(id, queuedTurn) }, useLock)

  /// The setup of task `id` ends. `ok`: `startThread` gave a thread.
  pure def canSetupEnd(s: State, id: int): bool =
    s.turns.keys().contains(id) and s.turns.get(id).phase == SettingUp

  pure def applySetupEnd(s: State, id: int, ok: bool, useLock: bool): State = {
    val t = s.turns.get(id)
    if (ok) {
      if (t.settled)
        // Stopped during setup: return without installing the thread.
        { ...s, nextThread: s.nextThread + 1, turns: s.turns.set(id, { ...t, phase: Finished }) }
      else install({ ...s, nextThread: s.nextThread + 1 }, id, s.nextThread)
    } else {
      // `client.catch` clears `this.client` if it is still the failed one.
      val s1 = { ...s, client: if (s.client == t.clientId) 0 else s.client,
                       turns: s.turns.set(id, { ...t, phase: Finished }) }
      if (t.settled) s1
      else finish({ ...dropThread(s1), client: 0 }, id, Failed, useLock)
    }
  }

  /// The streamed turn of task `id` ends.
  pure def canTurnEnd(s: State, id: int): bool =
    s.turns.keys().contains(id) and s.turns.get(id).phase == Streaming and not(s.turns.get(id).settled)

  pure def applyTurnEnd(s: State, id: int, ok: bool, useLock: bool): State = {
    val s1 = { ...s, turns: s.turns.set(id, { ...s.turns.get(id), phase: Finished }) }
    if (ok) finish(s1, id, Done, useLock)
    else finish({ ...dropThread(s1), client: 0 }, id, Failed, useLock)
  }

  /// The timeout of task `id` fires: `this.active?.stop("timed out")`.
  pure def canTimeout(s: State, id: int): bool =
    s.turns.keys().contains(id) and s.turns.get(id).timerLive

  pure def applyReset(s: State, useLock: bool): State = {
    val queued = s.pending
    val s1 = { ...s, pending: List(), thread: 0, client: 0, firstTurn: true }
    val s2 = stopActive(s1, ResetErr, useLock)
    { ...s2, turns: queued.foldl(s2.turns, (acc, id) => acc.set(id, { ...resolveWith(acc.get(id), ResetErr), phase: Finished })) }
  }

  pure def applyInterrupt(s: State, useLock: bool): State = {
    val queued = s.pending
    val s2 = stopActive({ ...s, pending: List() }, Cancelled, useLock)
    { ...s2, turns: queued.foldl(s2.turns, (acc, id) => acc.set(id, { ...resolveWith(acc.get(id), Cancelled), phase: Finished })) }
  }

  // ---------------------------------------------------------------- state machine

  val state: State = {
    pending: pending, active: active, thread: thread, firstTurn: firstTurn, client: client,
    turns: turns, nextThread: nextThread, nextClient: nextClient,
    started: started, threadTurns: threadTurns,
  }

  action update(s: State, ro: List[int], stale: int): bool = all {
    pending' = s.pending,
    active' = s.active,
    thread' = s.thread,
    firstTurn' = s.firstTurn,
    client' = s.client,
    turns' = s.turns,
    nextThread' = s.nextThread,
    nextClient' = s.nextClient,
    runOrder' = ro,
    started' = s.started,
    threadTurns' = s.threadTurns,
    staleSetups' = stale,
  }

  action init = all {
    pending' = List(),
    active' = 0,
    thread' = 0,
    firstTurn' = true,
    client' = 0,
    turns' = Map(),
    nextThread' = 1,
    nextClient' = 1,
    runOrder' = List(),
    started' = List(),
    threadTurns' = Map(),
    staleSetups' = 0,
    quiet' = { on: false, hung: false, steps: 0, queued: Set() },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point. `tick`
  // fires only when none of them holds.

  /// The CLI can still end a setup or a turn.
  def cliAnswers: bool = not(quiet.on and quiet.hung)

  def setupCanEnd(id: int): bool = cliAnswers and canSetupEnd(state, id)

  def turnCanEnd(id: int): bool = cliAnswers and canTurnEnd(state, id)

  def timeoutCanFire(id: int): bool = USE_TIMEOUT and canTimeout(state, id)

  def anyTaskCanRun: bool = {
    val s = state
    turns.keys().exists(id =>
      (cliAnswers and (canSetupEnd(s, id) or canTurnEnd(s, id))) or (USE_TIMEOUT and canTimeout(s, id)))
  }

  action runTask: bool = {
    val id = runOrder.length() + 1
    all {
      outside,
      runOrder.length() < MAX_TASKS,
      update(applyRun(state, id, USE_LOCK), runOrder.append(id), staleSetups),
    }
  }

  action setupEnds(id: int, ok: bool): bool = all {
    setupCanEnd(id),
    countStep,
    update(applySetupEnd(state, id, ok, USE_LOCK), runOrder,
           staleSetups + (if (turns.get(id).settled) 1 else 0)),
  }

  action turnEnds(id: int, ok: bool): bool = all {
    turnCanEnd(id),
    countStep,
    update(applyTurnEnd(state, id, ok, USE_LOCK), runOrder, staleSetups),
  }

  action timeout(id: int): bool = all {
    timeoutCanFire(id),
    countStep,
    update(stopActive(state, TimedOut, USE_LOCK), runOrder, staleSetups),
  }

  /// `interrupt()`, as `handleCancel` calls it.
  action interruptTurn: bool = all {
    outside,
    active != 0 or pending.length() > 0,
    update(applyInterrupt(state, USE_LOCK), runOrder, staleSetups),
  }

  action resetSession: bool = all {
    outside,
    update(applyReset(state, USE_LOCK), runOrder, staleSetups),
  }

  /// The quiet point: from here on the callers do nothing new. With `hung`,
  /// no setup and no turn ends again.
  action goQuiet(hung: bool): bool = all {
    not(quiet.on),
    quiet' = { on: true, hung: hung, steps: 0, queued: pending.foldl(Set(), (s, id) => s.union(Set(id))) },
    update(state, runOrder, staleSetups),
  }

  /// Time passes, after the quiet point, when no reaction can run. A hang
  /// makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    update(state, runOrder, staleSetups),
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet hung = Set(true, false).oneOf()
    nondet okPick = 0.to(3).oneOf()
    // Failures, timeouts, cancels and resets are rarer than progress: one pick in four.
    nondet rarePick = 0.to(3).oneOf()
    val ok = okPick != 0
    val rare = rarePick == 0
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet id = 1.to(MAX_TASKS).oneOf()
    any {
      runTask,
      setupEnds(id, ok),
      turnEnds(id, ok),
      all { rare or quiet.on, timeout(id) },
      all { rare, interruptTurn },
      all { rare, resetSession },
      all { quietPick == 1, goQuiet(hung) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def turn(id: int): Turn = turns.get(id)

  /// The turns whose body still runs for its own task.
  val running: Set[int] =
    turns.keys().filter(id => not(turn(id).settled) and (turn(id).phase == SettingUp or turn(id).phase == Streaming))

  /// At most one turn runs at a time.
  invariant atMostOneRunning: bool = running.size() <= 1

  /// `this.active` is the running turn, or undefined when none runs.
  invariant activeConsistent: bool =
    if (active == 0) running.size() == 0 else running == Set(active)

  /// The session has a thread exactly when its next turn is not the first one.
  invariant threadIffNotFirstTurn: bool = (thread == 0) iff firstTurn

  /// Each task resolves exactly once.
  invariant resolvesOnce: bool =
    turns.keys().forall(id => turn(id).resolves == (if (turn(id).settled) 1 else 0))

  invariant settledMatchesOutcome: bool =
    turns.keys().forall(id => turn(id).settled iff turn(id).outcome != Unresolved)

  /// The queue is the abstract list of tasks that are neither started nor
  /// resolved, in run order (FIFO).
  invariant pendingIsQueue: bool =
    pending == runOrder.select(id => turn(id).phase == Queued)

  /// Tasks start in run order.
  invariant startsInRunOrder: bool =
    started.indices().forall(i => i == 0 or started[i - 1] < started[i])

  /// The first turn of each thread, and only that turn, carries the system
  /// prompt and the recap.
  invariant firstTurnCarriesPrompt: bool =
    turns.keys().forall(id => turn(id).onThread != 0 implies
      (turn(id).carriedPrompt iff threadTurns.get(turn(id).onThread)[0] == id))

  /// The session's thread ran only answered turns and the running one: a
  /// stopped or failed turn drops the thread, and a stale task never installs one.
  invariant threadIsLive: bool =
    thread != 0 implies threadTurns.get(thread).foldl(true, (ok, id) =>
      ok and (turn(id).outcome == Done or (id == active and not(turn(id).settled))))

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// Each task resolves, also when the CLI hangs, and the session is idle.
  invariant tasksResolveInTime: bool =
    settleDue implies (turns.keys().forall(id => turn(id).settled) and active == 0)

  /// Each task that waited in the queue at the quiet point started.
  invariant queuedTasksStartInTime: bool =
    settleDue implies (pending == List() and
      quiet.queued.forall(id => started.indices().exists(i => started[i] == id)))

  // ---------------------------------------------------------------- observations

  def outcomeSeen(o: Outcome): bool = turns.keys().exists(id => turn(id).outcome == o)

  observation answered: bool = outcomeSeen(Done)
  observation failedTurn: bool = outcomeSeen(Failed)
  observation timedOut: bool = outcomeSeen(TimedOut)
  observation resetDone: bool = outcomeSeen(ResetErr)
  observation cancelled: bool = outcomeSeen(Cancelled)
  /// A queued task was taken out before it started.
  observation queuedTaskTakenOut: bool =
    turns.keys().exists(id => turn(id).settled and not(started.indices().exists(i => started[i] == id)))
  /// A task that was stopped during setup returned without its thread.
  observation staleSetupDropped: bool = staleSetups > 0
  /// A thread ran a second turn (a warm thread).
  observation warmThreadReused: bool = threadTurns.keys().exists(th => threadTurns.get(th).length() >= 2)
  /// A new thread after the first one was dropped.
  observation secondThread: bool = nextThread >= 3
  observation twoQueued: bool = pending.length() >= 2
  /// Two turns ran at once (only without the lock).
  val twoRunning: bool = running.size() >= 2
}

/// The real code.
module CodexSessionLocked {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = true, USE_TIMEOUT = true, USE_FINISH_DRAIN = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 10).*
}

/// Counterexample demo: `drain` without the `if (this.active) return` check.
module CodexSessionUnlocked {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = false, USE_TIMEOUT = true, USE_FINISH_DRAIN = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 10).*
}

/// The instance of the liveness invariants: runs go quiet, and most of them
/// reach the bound.
module CodexSessionLive {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = true, USE_TIMEOUT = true, USE_FINISH_DRAIN = true,
    QUIET_ODDS = 10, SETTLE_STEPS = 10).*

  /// Tasks waited in the queue while the CLI hung, and each one started and timed out.
  observation hungQueueDrained: bool = quiet.hung and quiet.queued != Set() and settleDue
  /// Two tasks waited in the queue at the quiet point, and both started.
  observation twoQueuedStarted: bool = quiet.queued.size() >= 2 and settleDue
  /// The CLI still answered after the quiet point.
  observation answeredQueueDrained: bool = not(quiet.hung) and quiet.queued != Set() and settleDue
}

/// Counterexample demo: no task timeout. A hung turn holds the session and
/// the queue behind it.
module CodexSessionNoTimeout {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = true, USE_TIMEOUT = false, USE_FINISH_DRAIN = true,
    QUIET_ODDS = 10, SETTLE_STEPS = 10).*
}

/// Counterexample demo: the end of a task does not start the next one.
module CodexSessionNoFinishDrain {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = true, USE_TIMEOUT = true, USE_FINISH_DRAIN = false,
    QUIET_ODDS = 10, SETTLE_STEPS = 10).*
}

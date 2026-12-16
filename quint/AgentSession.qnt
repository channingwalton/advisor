// -*- mode: Bluespec; -*-
/**
 * The task queue of a Claude agent session: how each `run` gets the result of
 * its own CLI turn.
 *
 * Source: sidecar/src/agent.ts (`AgentSession`: `run`, `reset`, `interrupt`,
 * `ensure` and its stream loop).
 *
 * The CLI is a FIFO of turns. Each `run` pushes a task onto the pending array
 * of the current spawn, and sends one turn to that spawn's CLI. The stream loop
 * of a spawn gives text to the task at the head of its own pending array, and a
 * `result` shifts that head and resolves it if it is not settled. A timeout
 * settles the task and interrupts the CLI's current turn. An interrupted turn
 * can end without a `result` (`cliDrop`), unless INTERRUPT_ENDS_WITH_RESULT.
 * The bundled Claude CLI ends it with a `result` (`error_during_execution`):
 * sidecar/src/agent.interrupt.sdk.test.ts checks this. `reset` and a loop that ends settle
 * the tasks that remain. Each spawn has its own pending array (a generation):
 * the loop of an old spawn keeps its own array after a reset (issue #46, #57).
 *
 * The abstract model is the history of turns: task `t` sends turn `t`. A task
 * must resolve exactly once, never with the result or the text of another
 * task's turn, and never lose the result of its own turn while it waits.
 *
 * Caller assumption (const WARM_UP_OVERLAP). The callers in main.ts run one task
 * at a time on a session (the AutoPipeline `classifying` flag, a lane's `busy`
 * flag), except that the classifier's warm-up, the first task of a new session,
 * can still run when the first classify pass comes. A research lane's warm-up
 * holds the lane's `busy` flag, so no card waits behind it (#168, see
 * AutoPipeline.qnt). With WARM_UP_OVERLAP = false a task runs only
 * when every earlier task is settled. With true, one more task can run while
 * the only unsettled task is the first task of the current spawn. Timeouts fire
 * in the order of the runs, because each caller of one session uses a timeout no
 * shorter than the one before it (warm-up 15 s, classify 30 s, card 180 s).
 *
 * Bounded liveness (issue #170; see README.md). At the quiet point
 * (`goQuiet`), the callers and the outside world stop: no task, no cancel, no
 * reset, no CLI dies by itself, and no CLI sends text. With `hung`, no CLI
 * ends a turn again. After it only the results of the CLIs and the timeouts
 * come, and `tick` (time passes) fires only when none of them can. Then each
 * task resolves within SETTLE_STEPS steps (`tasksResolveInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 5 steps, and SETTLE_STEPS = 6 adds a margin.
 * USE_TIMEOUT = false removes the timeout of `run`: a hung CLI then holds its
 * task for ever.
 *
 * Left out: the message text (a task's buffer holds the turn ids of its text
 * chunks), the message replace and retry rules of `onStreamEvent`, the flagged
 * `assistant` and `result` errors (they only choose the text of the outcome),
 * the Seatbelt spawn, the logs, and the readable-folders note. The change of
 * the readable folders is a nondet flag of `run`.
 */
module AgentSession {
  /// The most runs in one trace.
  const MAX_TASKS: int
  /// See the header: may a warm-up overlap the next task?
  const WARM_UP_OVERLAP: bool
  /// See the header: does every interrupted turn end with a `result`?
  const INTERRUPT_ENDS_WITH_RESULT: bool
  /// true models the timeout of `run`.
  const USE_TIMEOUT: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariant: the steps after the quiet point.
  const SETTLE_STEPS: int

  /// How a task was resolved.
  type Outcome =
    | Unresolved
    | Answer(int)   // the `result` of the CLI turn of this task id
    | TimedOut      // "timed out"
    | ResetOut      // "agent session reset"
    | Ended         // "agent session ended"
    | StartFailed   // "could not start the agent"

  /// One `PendingTask`, with what the spec needs to judge it.
  type Task = {
    spawn: int,         // the spawn whose pending array took it; 0 when the start failed
    settled: bool,
    outcome: Outcome,
    buffer: List[int],  // the turn id of each text chunk that went into its buffer
    cold: bool,         // the first task after a spawn: it carries the recap
    resolves: int,      // how many times `resolve` was called for it
  }

  /// The fields of `AgentSession`, and the state of each spawn's CLI and loop.
  type Session = {
    current: int,                 // the spawn of `input` and `stream`; 0 = undefined
    pendingRef: int,              // the spawn whose array `this.pending` is; 0 = the new array of reset()
    pendingOf: int -> List[int],  // the pending array of each spawn (key 0: the array of reset())
    firstRunAfterSpawn: bool,
    tasks: int -> Task,
    cli: int -> List[int],        // the turns that each spawn's CLI has and has not ended
    interrupted: Set[int],        // turns that got an interrupt
    alive: Set[int],              // spawns whose stream loop runs
    nextSpawn: int,
  }

  /// Counters for the observations.
  type Stats = {
    recycles: int,         // run() reset a session with a settled task in its array
    folderRecycles: int,   // run() reset an idle session after a change of the readable folders
    drops: int,            // an interrupted turn ended without a result
    ignoredResults: int,   // a result shifted a settled task
    cancels: int,          // interrupt() from a cancel
    deaths: int,           // a stream loop ended
  }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // After the quiet point, no CLI ends a turn.
    hung: bool,
    // The steps after the quiet point.
    steps: int,
    // How many tasks waited at the quiet point.
    waited: int,
  }

  var session: Session
  /// The abstract model: the tasks of each spawn, in run order.
  var spawnTasks: int -> List[int]
  /// The abstract model: tasks whose own result came while they were not settled,
  /// but did not resolve them.
  var lost: Set[int]
  var stats: Stats
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure val emptySession: Session = {
    current: 0,
    pendingRef: 0,
    pendingOf: Map(0 -> List()),
    firstRunAfterSpawn: false,
    tasks: Map(),
    cli: Map(0 -> List()),
    interrupted: Set(),
    alive: Set(),
    nextSpawn: 1,
  }

  pure val noStats: Stats =
    { recycles: 0, folderRecycles: 0, drops: 0, ignoredResults: 0, cancels: 0, deaths: 0 }

  pure def settleWith(t: Task, o: Outcome): Task =
    { ...t, settled: true, outcome: o, resolves: t.resolves + 1 }

  /// Settle each task of `ids` that is not settled, with `o`.
  pure def settleUnsettled(tasks: int -> Task, ids: List[int], o: Outcome): int -> Task =
    ids.foldl(tasks, (acc, id) =>
      if (acc.get(id).settled) acc else acc.set(id, settleWith(acc.get(id), o)))

  pure def anySettled(s: Session, ids: List[int]): bool =
    ids.foldl(false, (found, id) => found or s.tasks.get(id).settled)

  pure def unsettledIds(s: Session): Set[int] =
    s.tasks.keys().filter(id => not(s.tasks.get(id).settled))

  /// `reset()`: end the input, close the stream, and settle the tasks of the
  /// array that `this.pending` is. The old loop keeps that array.
  pure def applyReset(s: Session): Session = {
    ...s,
    current: 0,
    pendingRef: 0,
    tasks: settleUnsettled(s.tasks, s.pendingOf.get(s.pendingRef), ResetOut),
  }

  /// `ensure()` when there is no input: a new spawn with its own pending array.
  pure def applySpawn(s: Session): Session = {
    val g = s.nextSpawn
    {
      ...s,
      current: g,
      pendingRef: g,
      pendingOf: s.pendingOf.put(g, List()),
      cli: s.cli.put(g, List()),
      alive: s.alive.union(Set(g)),
      firstRunAfterSpawn: true,
      nextSpawn: g + 1,
    }
  }

  /// The recycle at the start of `run()`: a settled task in the array.
  pure def recyclesOnSettled(s: Session): bool =
    anySettled(s, s.pendingOf.get(s.pendingRef))

  /// The recycle after a change of the readable folders: only an idle, live session.
  pure def recyclesOnFolders(s: Session, foldersChanged: bool): bool =
    foldersChanged and s.current != 0 and s.pendingOf.get(s.pendingRef).length() == 0

  /// The caller assumption of the header.
  pure def canRun(s: Session, spawnTasks: int -> List[int], warmUpOverlap: bool): bool = {
    val unsettled = unsettledIds(s)
    or {
      unsettled.size() == 0,
      and {
        warmUpOverlap,
        unsettled.size() == 1,
        s.current != 0,
        spawnTasks.get(s.current).length() == 1,
        unsettled.contains(spawnTasks.get(s.current)[0]),
      },
    }
  }

  /// `run(task)`, from its first line to the push of the task and its turn.
  /// `id` is the new task. Returns the new session; the caller reads the flags.
  pure def applyRun(s: Session, id: int, foldersChanged: bool, startFails: bool): Session = {
    val s1 = if (recyclesOnSettled(s)) applyReset(s) else s
    val s2 = if (recyclesOnFolders(s1, foldersChanged)) applyReset(s1) else s1
    if (s2.current == 0 and startFails)
      // ensure() throws before it changes anything: a failed turn
      { ...s2, tasks: s2.tasks.put(id, { spawn: 0, settled: true, outcome: StartFailed,
                                          buffer: List(), cold: false, resolves: 1 }) }
    else {
      val s3 = if (s2.current == 0) applySpawn(s2) else s2
      {
        ...s3,
        firstRunAfterSpawn: false,
        tasks: s3.tasks.put(id, { spawn: s3.current, settled: false, outcome: Unresolved,
                                  buffer: List(), cold: s3.firstRunAfterSpawn, resolves: 0 }),
        pendingOf: s3.pendingOf.set(s3.pendingRef, s3.pendingOf.get(s3.pendingRef).append(id)),
        cli: s3.cli.set(s3.current, s3.cli.get(s3.current).append(id)),
      }
    }
  }

  /// A text event of the CLI of spawn `g`: it goes to the head of `g`'s array
  /// if that task is not settled.
  pure def canCliEvent(s: Session, g: int): bool =
    s.alive.contains(g) and s.cli.get(g).length() > 0 and s.pendingOf.get(g).length() > 0

  pure def applyCliText(s: Session, g: int): Session = {
    val turn = s.cli.get(g)[0]
    val first = s.pendingOf.get(g)[0]
    val t = s.tasks.get(first)
    if (t.settled) s
    else { ...s, tasks: s.tasks.set(first, { ...t, buffer: t.buffer.append(turn) }) }
  }

  /// A `result` of the CLI of spawn `g`: it ends the CLI's turn and shifts `g`'s array.
  pure def applyCliResult(s: Session, g: int): Session = {
    val turn = s.cli.get(g)[0]
    val first = s.pendingOf.get(g)[0]
    val t = s.tasks.get(first)
    {
      ...s,
      cli: s.cli.set(g, s.cli.get(g).slice(1, s.cli.get(g).length())),
      pendingOf: s.pendingOf.set(g, s.pendingOf.get(g).slice(1, s.pendingOf.get(g).length())),
      tasks: if (t.settled) s.tasks else s.tasks.set(first, settleWith(t, Answer(turn))),
    }
  }

  /// An interrupted turn of the CLI of spawn `g` ends without a result.
  pure def canCliDrop(s: Session, g: int): bool =
    s.alive.contains(g) and s.cli.get(g).length() > 0 and s.interrupted.contains(s.cli.get(g)[0])

  pure def applyCliDrop(s: Session, g: int): Session =
    { ...s, cli: s.cli.set(g, s.cli.get(g).slice(1, s.cli.get(g).length())) }

  /// `this.stream?.interrupt()`: the CLI's current turn gets an interrupt.
  pure def applyInterrupt(s: Session): Session =
    if (s.current != 0 and s.cli.get(s.current).length() > 0)
      { ...s, interrupted: s.interrupted.union(Set(s.cli.get(s.current)[0])) }
    else s

  /// The first task in `this.pending` that is not settled, or 0.
  pure def firstUnsettled(s: Session): int =
    s.pendingOf.get(s.pendingRef).foldl(0, (found, id) =>
      if (found != 0 or s.tasks.get(id).settled) found else id)

  /// The timeout of the oldest unsettled task (timeouts fire in run order).
  pure def canTimeout(s: Session): bool = firstUnsettled(s) != 0

  pure def applyTimeout(s: Session): Session = {
    val id = firstUnsettled(s)
    applyInterrupt({ ...s, tasks: s.tasks.set(id, settleWith(s.tasks.get(id), TimedOut)) })
  }

  /// The stream loop of spawn `g` ends (the CLI died, or reset() closed it):
  /// its `finally` settles its own array.
  pure def applyLoopEnds(s: Session, g: int): Session = {
    ...s,
    alive: s.alive.exclude(Set(g)),
    current: if (s.current == g) 0 else s.current,
    tasks: settleUnsettled(s.tasks, s.pendingOf.get(g), Ended),
    pendingOf: s.pendingOf.set(g, List()),
    cli: s.cli.set(g, List()),
  }

  pure def isSuffix(a: List[int], b: List[int]): bool =
    a.length() <= b.length() and b.slice(b.length() - a.length(), b.length()) == a

  // ---------------------------------------------------------------- state machine

  action init = all {
    session' = emptySession,
    spawnTasks' = Map(0 -> List()),
    lost' = Set(),
    stats' = noStats,
    quiet' = { on: false, hung: false, steps: 0, waited: 0 },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point. `tick`
  // fires only when none of them holds.

  def canResult(g: int): bool = canCliEvent(session, g) and not(quiet.on and quiet.hung)

  def canDrop(g: int): bool = and {
    not(INTERRUPT_ENDS_WITH_RESULT),
    canCliDrop(session, g),
    not(quiet.on and quiet.hung),
  }

  def timeoutCanFire: bool = USE_TIMEOUT and canTimeout(session)

  def anyTaskCanRun: bool =
    timeoutCanFire or session.alive.exists(g => canResult(g) or canDrop(g))

  action runTask(foldersChanged: bool, startFails: bool): bool = {
    val id = session.tasks.keys().size() + 1
    val after = applyRun(session, id, foldersChanged, startFails)
    val s1 = if (recyclesOnSettled(session)) applyReset(session) else session
    all {
      outside,
      session.tasks.keys().size() < MAX_TASKS,
      canRun(session, spawnTasks, WARM_UP_OVERLAP),
      session' = after,
      spawnTasks' =
        if (after.tasks.get(id).spawn == 0) spawnTasks
        else {
          val g = after.tasks.get(id).spawn
          spawnTasks.put(g, (if (spawnTasks.keys().contains(g)) spawnTasks.get(g) else List()).append(id))
        },
      lost' = lost,
      stats' = {
        ...stats,
        recycles: stats.recycles + (if (recyclesOnSettled(session)) 1 else 0),
        folderRecycles: stats.folderRecycles + (if (recyclesOnFolders(s1, foldersChanged)) 1 else 0),
      },
    }
  }

  action cliText(g: int): bool = all {
    outside,
    canCliEvent(session, g),
    session' = applyCliText(session, g),
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = stats,
  }

  action cliResult(g: int): bool = {
    val turn = session.cli.get(g)[0]
    val first = session.pendingOf.get(g)[0]
    all {
      canResult(g),
      countStep,
      session' = applyCliResult(session, g),
      spawnTasks' = spawnTasks,
      // The turn's own task waits, but the result went to another task.
      lost' = if (turn != first and not(session.tasks.get(turn).settled)) lost.union(Set(turn)) else lost,
      stats' = { ...stats, ignoredResults: stats.ignoredResults + (if (session.tasks.get(first).settled) 1 else 0) },
    }
  }

  action cliDrop(g: int): bool = all {
    canDrop(g),
    countStep,
    session' = applyCliDrop(session, g),
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = { ...stats, drops: stats.drops + 1 },
  }

  action timeout: bool = all {
    timeoutCanFire,
    countStep,
    session' = applyTimeout(session),
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = stats,
  }

  /// `interrupt()`, as `handleCancel` calls it.
  action interruptTurn: bool = all {
    outside,
    session.current != 0,
    session.cli.get(session.current).length() > 0,
    session' = applyInterrupt(session),
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = { ...stats, cancels: stats.cancels + 1 },
  }

  action resetSession: bool = all {
    outside,
    session' = applyReset(session),
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = stats,
  }

  action loopEnds(g: int): bool = all {
    outside,
    session.alive.contains(g),
    session' = applyLoopEnds(session, g),
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = { ...stats, deaths: stats.deaths + 1 },
  }

  /// The quiet point: from here on the callers and the outside world do
  /// nothing new. With `hung`, no CLI ends a turn again.
  action goQuiet(hung: bool): bool = all {
    not(quiet.on),
    quiet' = { on: true, hung: hung, steps: 0, waited: unsettledIds(session).size() },
    session' = session,
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = stats,
  }

  /// Time passes, after the quiet point, when no reaction can run. A hang
  /// makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    session' = session,
    spawnTasks' = spawnTasks,
    lost' = lost,
    stats' = stats,
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet hung = Set(true, false).oneOf()
    // A change of the folders and a failed start are rare: one pick in four.
    nondet folderPick = 0.to(3).oneOf()
    nondet startPick = 0.to(3).oneOf()
    val foldersChanged = folderPick == 0
    val startFails = startPick == 0
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet g = 1.to(MAX_TASKS + 1).oneOf()
    any {
      runTask(foldersChanged, startFails),
      cliText(g),
      cliResult(g),
      cliDrop(g),
      timeout,
      interruptTurn,
      resetSession,
      loopEnds(g),
      all { quietPick == 1, goQuiet(hung) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def task(id: int): Task = session.tasks.get(id)

  /// `input`, `stream` and `this.pending` belong to one live spawn, or there is no input.
  invariant currentConsistent: bool =
    session.current != 0 implies and {
      session.pendingRef == session.current,
      session.alive.contains(session.current),
    }

  /// The CLI's open turns are the end of its spawn's array: a turn that ended
  /// without a result leaves its task before them.
  invariant cliIsSuffixOfPending: bool =
    session.pendingOf.keys().forall(g => isSuffix(session.cli.get(g), session.pendingOf.get(g)))

  /// A loop that ended keeps no task and no turn.
  invariant endedSpawnsEmpty: bool =
    session.pendingOf.keys().forall(g =>
      (g != 0 and not(session.alive.contains(g))) implies
        (session.pendingOf.get(g).length() == 0 and session.cli.get(g).length() == 0))

  invariant settledMatchesOutcome: bool =
    session.tasks.keys().forall(id => task(id).settled iff task(id).outcome != Unresolved)

  /// Each task resolves exactly once: `resolve` is called once, when it settles.
  invariant resolvesOnce: bool =
    session.tasks.keys().forall(id => task(id).resolves == (if (task(id).settled) 1 else 0))

  /// A task that is not settled waits in the array of the live spawn, where
  /// its result, its timeout, a reset or the end of the loop will settle it.
  invariant unsettledTracked: bool =
    session.tasks.keys().forall(id => not(task(id).settled) implies and {
      session.current != 0,
      session.pendingOf.get(session.current).indices().exists(i => session.pendingOf.get(session.current)[i] == id),
    })

  /// A task never resolves with the result of another task's turn.
  invariant ownResult: bool =
    session.tasks.keys().forall(id =>
      match task(id).outcome {
        | Answer(turn) => turn == id
        | _ => true
      })

  /// A task's buffer holds only the text of its own turn.
  invariant ownText: bool =
    session.tasks.keys().forall(id => task(id).buffer.foldl(true, (ok, turn) => ok and turn == id))

  /// The first task after each spawn, and only that task, carries the recap.
  invariant coldIsFirst: bool =
    session.tasks.keys().forall(id => task(id).spawn != 0 implies
      (task(id).cold iff spawnTasks.get(task(id).spawn)[0] == id))

  /// No task loses the result of its own turn while it waits for it (issue #46).
  invariant noLostResult: bool = lost == Set()

  /// The liveness invariant holds from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// Each task resolves, also when its CLI hangs.
  invariant tasksResolveInTime: bool = settleDue implies unsettledIds(session) == Set()

  // ---------------------------------------------------------------- observations

  def outcomeIs(p: Outcome => bool): bool = session.tasks.keys().exists(id => p(task(id).outcome))

  observation answered: bool = outcomeIs(o => match o { | Answer(_) => true | _ => false })
  observation timedOutTask: bool = outcomeIs(o => o == TimedOut)
  observation resetTask: bool = outcomeIs(o => o == ResetOut)
  observation endedTask: bool = outcomeIs(o => o == Ended)
  observation startFailedTask: bool = outcomeIs(o => o == StartFailed)
  observation recycledOnSettled: bool = stats.recycles > 0
  observation recycledOnFolders: bool = stats.folderRecycles > 0
  observation staleResultIgnored: bool = stats.ignoredResults > 0
  observation cancelInterrupted: bool = stats.cancels > 0
  observation loopEnded: bool = stats.deaths > 0
  observation textReceived: bool = session.tasks.keys().exists(id => task(id).buffer.length() > 0)
  /// A cold task on a later spawn: the recap after a recycle.
  observation coldAfterRecycle: bool = session.tasks.keys().exists(id => task(id).cold and task(id).spawn >= 2)
}

/// Callers run one task at a time, as the classifier and the card lanes do after their warm-up.
/// An interrupted turn may end without a result: the code is safe without that CLI behaviour.
module AgentSessionSmall {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = false, INTERRUPT_ENDS_WITH_RESULT = false,
    USE_TIMEOUT = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).*

  /// An interrupted turn ended without a result (only without INTERRUPT_ENDS_WITH_RESULT).
  observation droppedResult: bool = stats.drops > 0
}

/// A warm-up can overlap the first real task, as at a session start.
/// Counterexample demo: if the SDK ends an interrupted turn without a result,
/// the next task's result goes to the warm-up's place (see the test file).
/// `noLostResult` fails after a warm-up timeout; `ownResult` and `ownText` fail
/// after a cancel of the real task while the warm-up's turn runs. The other
/// invariants hold.
module AgentSessionWarmUp {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = true, INTERRUPT_ENDS_WITH_RESULT = false,
    USE_TIMEOUT = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// A warm-up can overlap the first real task, and every interrupted turn ends
/// with a result, as the bundled Claude CLI does (agent.interrupt.sdk.test.ts).
/// Each task then gets its own result. A cancel of the real task while the
/// warm-up's turn runs interrupts the warm-up's turn, and the real task runs
/// to its end. No caller does this now: a classify pass has no cancel, and a
/// card never waits behind a warm-up (#168).
module AgentSessionWarmUpCli {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = true, INTERRUPT_ENDS_WITH_RESULT = true,
    USE_TIMEOUT = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).*

  /// Two tasks wait at once (only with WARM_UP_OVERLAP).
  observation twoWaiting: bool = unsettledIds(session).size() >= 2
}

/// The instance of the liveness invariant: runs go quiet, and most of them
/// reach the bound. A warm-up can overlap the first real task, as in
/// AgentSessionWarmUpCli, so two tasks can wait at once.
module AgentSessionLive {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = true, INTERRUPT_ENDS_WITH_RESULT = true,
    USE_TIMEOUT = true, QUIET_ODDS = 10, SETTLE_STEPS = 6).*

  /// A CLI hung with a task, and the timeout resolved it.
  observation hungTaskResolved: bool = quiet.hung and quiet.waited > 0 and settleDue
  /// Two tasks waited at the quiet point, and both resolved.
  observation twoTasksResolved: bool = quiet.waited >= 2 and settleDue
  /// A task waited for a CLI that still answers.
  observation answeredAfterQuiet: bool = quiet.on and not(quiet.hung) and quiet.waited > 0 and settleDue
}

/// Counterexample demo: `run` has no timeout. A hung CLI holds its task.
module AgentSessionNoTimeout {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = true, INTERRUPT_ENDS_WITH_RESULT = true,
    USE_TIMEOUT = false, QUIET_ODDS = 10, SETTLE_STEPS = 6).*
}

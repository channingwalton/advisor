// -*- mode: Bluespec; -*-
/**
 * How the app supervises the Node sidecar: spawn, crash, backoff restart,
 * the session that a restart replays, the requests that await a card, the
 * cards that research, the status line, and how a discarded sidecar leaves.
 *
 * Source: App/Sources/Advisor/SidecarManager.swift (`SidecarManager`), and
 * the calls from AppServices.swift (`stopAgents`, `releaseRecording`) and
 * TranscriptView.swift.
 *
 * The code state (`m`) mirrors these fields: `process` (as the generation of
 * the process, or None), `generation`, `restartAttempts`, `downAfterFailure`,
 * `lastSessionId` (whether it is set), `awaitedCards` (the request ids in
 * send order; the send order is the `sequence`), `acceptsAutomaticCards`,
 * `spawnedAuth` (an int for the authentication setting), the cards of the
 * store that research (`researching`, by card id), and the status line
 * (`status`: a crash, a dropped message, a failed write, or none).
 *
 * The environment (`e`) holds what the code reacts to: the OS processes that
 * run, the processes whose stdin is closed and the ones that ignore the
 * close, the callbacks that wait on the main queue (termination handlers,
 * spawn-failure tasks, backoff timers, write-failure tasks, each with the
 * generation that it captured), the exit timers of `discardProcess`, the
 * authentication setting, the requests that each sidecar got and has not
 * answered, and the cards that each sidecar runs. Each callback is its own
 * action, because it runs later on the main actor; all other methods are
 * atomic on the main actor.
 *
 * The abstract model (`a`) is the history of each request (a query, an
 * action, a new summary): waiting, answered with a card, failed with a card,
 * or given up by Stop or Close; the generation that runs each card; the live
 * session; and the facts that the design rules need. The design rules: each
 * request gets at most one card, and a waiting one gets one unless the user
 * gives it up; no request waits while no sidecar runs; lost requests fail in
 * send order; a running sidecar knows the live session, and no session after
 * its end; a live sidecar runs with the authentication of its session start
 * or of its latest restart; a callback of an old generation changes nothing;
 * no sidecar runs after a stop; no card researches on a sidecar that is gone;
 * the restart budget resets only for a reason (a launch, a healthy run, a
 * Resume, or a session start that replaces the sidecar); from a crash or a
 * failed spawn until the next spawn or a stop, the status line keeps the
 * crash; the restarts stop after MAX_RESTARTS in a crash loop.
 *
 * Assumptions, from the callers: `start()` runs once, at launch, before any
 * session (`AppServices.start`). Only the quit calls `stop()`
 * (`stopForExit`); the spec lets it come at any time. The app exits after
 * the stop, so the cards that research at a stop stay as they are
 * (`leftAtStop`): `stop()` does not fail them, and no rule applies to them.
 * Request ids are fresh (UUIDs).
 *
 * The stop contract: `discardProcess` closes the stdin of the process, and
 * the sidecar leaves at once (its `close` handler). A process can ignore the
 * close (`processIgnoresClose`, for example a hung event loop), so
 * `discardProcess` also starts an exit timer (`exitGrace`, 2 s) that
 * terminates the process if it still runs.
 *
 * Bounded liveness (issue #169). `quint run` has no fairness, so the checks
 * assume a quiet environment: at a point in a run (`goQuiet`), the user and
 * the outside world stop. After it there is no new request, no message, no
 * Stop or Close, no session start or end, no Resume, no change of the
 * authentication setting, and no new automatic card. The current sidecar does
 * not crash, and no process starts to ignore the close of its stdin. The
 * reactions still run: the callbacks that wait on the main queue (of any
 * generation), the exit timers, the exit of a discarded process whose stdin
 * is closed, and the restarts that the callbacks start. With `broken`, no
 * spawn succeeds after the quiet point (for example, Node is missing);
 * otherwise each spawn succeeds. `tick` (time passes) fires only when no
 * reaction and no card frame can come.
 *
 * Assumption (SIDECAR_ANSWERS): a running sidecar answers each request that
 * it got with a card, and ends each card that it runs with a terminal frame.
 * OneShotLanes.qnt and CardFrames.qnt model that side, and the sidecar's task
 * timeout. The app has no timeout of its own for a request or a card whose
 * sidecar runs but sends nothing.
 *
 * Each liveness invariant says that a state is reached within the bound
 * after the quiet point:
 * - each request that waited at the quiet point is settled: answered with a
 *   card, or failed with a card (`#lost-requests-fail`). Stop and Close and
 *   the close (`#close-awaited-cards`) cannot come after the quiet point.
 * - the supervisor settles: no callback and no exit timer waits, and a
 *   sidecar runs, or its restart budget is spent and the status says to
 *   press Stop, then Resume (`#sidecar-crash`), or the app wants no sidecar
 *   (before the launch, or after the stop).
 * - no discarded process runs: each one left after the close of its stdin,
 *   or the exit timer terminated it.
 * - no card researches, other than the cards that a stop left: the running
 *   sidecar ended each card, or a crash failed it (`#sidecar-crash`).
 * The bound is SETTLE_STEPS steps plus the backlog at the quiet point: one
 * step for each callback and each exit timer that waits, two for each
 * discarded process that runs (it leaves, then its termination handler
 * runs), two for each request that waits (its card, then the end of the
 * card), and one for each card that the current sidecar runs. Without
 * fairness, the runs let this work pile up before the quiet point, so a
 * fixed bound would hold only for the run lengths that were measured.
 * SETTLE_STEPS bounds the work that the backlog does not count: the restarts
 * after a crash or a failed spawn (at most 2 * MAX_RESTARTS: a backoff and a
 * failed spawn for each attempt). The bound is measured: in 50,000 runs of
 * 60 steps (seeds 1, 7, 11, 23 and 42) of `SidecarSupervisorLive`, the
 * longest settle beyond the backlog took 4 steps, and SETTLE_STEPS = 3
 * fails. SETTLE_STEPS = 5 keeps one step of margin. A hang makes `tick` fire
 * until the count passes the bound. Only the instances with QUIET_ODDS > 0 go
 * quiet.
 *
 * Each guard that an invariant depends on is a constant; each instance
 * without one is a counterexample demo:
 * - USE_FAIL_ON_EXIT = false removes `failAwaitedCards` from
 *   `handleTermination`. A request to a sidecar that crashed never settles:
 *   the restarted sidecar never got it.
 * - USE_FAIL_ON_DISCARD = false removes `failAwaitedCards` from `stop()` and
 *   from the replacement in `sendSessionStart`. A request to the discarded
 *   sidecar never settles.
 * - USE_FAIL_UNSENT = false removes the failed card of `awaitCard` when
 *   `send` fails (the code before #161). A request sent while no sidecar
 *   runs gets no card.
 * - USE_SPAWN_RETRY = false removes the spawn-failure task (the code before
 *   #63). After a failed spawn, nothing starts the sidecar again.
 * - USE_BACKOFF = false removes the backoff timer of `scheduleRestart`.
 *   After a crash, nothing starts the sidecar again.
 * - USE_BUDGET = false removes `guard restartAttempts < maxRestarts`. A
 *   sidecar that cannot start is restarted with no end.
 * - USE_GENERATION = false removes the generation checks of the callbacks:
 *   the termination handler, the spawn-failure task, the backoff timer, the
 *   write-failure task and the output handler. A termination handler of a
 *   replaced sidecar then clears the new one, and a backoff timer that a
 *   stop made stale starts a sidecar after the stop.
 * - USE_EXIT_BACKSTOP = false removes the exit timer of `discardProcess`. A
 *   discarded sidecar that ignores the close of its stdin then runs for ever.
 * - USE_FAIL_RESEARCHING = false removes `failResearchingCards` from
 *   `handleTermination` and from the replacement in `sendSessionStart`. A
 *   card of a crashed or replaced sidecar then researches for ever (#49).
 * - USE_PROCESS_CHECK = false removes `process != nil` from the output
 *   handler. A crash leaves the generation as it is until the restart, so
 *   output that comes after the termination handler still passes the
 *   generation check, and opens a card that researches for ever.
 * - SIDECAR_ANSWERS = false: after the quiet point the running sidecar
 *   sends no card, and its request never settles.
 *
 * Left out: the NDJSON framing and the write queue, the status texts (only
 * their kind), the replay of lanes, the Auto setting and the notes (only
 * `session_start` is modelled), the bodies of the card frames and the frames
 * that do not end a card (CardFrames.qnt), the local cancel of a card and the
 * cancel frames (only that Stop and Close ends the research in the store),
 * document requests (DocumentRequestHandlers.qnt), re-summarise of an
 * existing card, the synchronous wait of `stopForExit` (the app exits after
 * it), a write that fails to a process that still runs, and the healthy-run
 * time window: a termination callback says nondeterministically whether the
 * run was longer than the window.
 */
module SidecarSupervisor {
  /// `maxRestarts`.
  const MAX_RESTARTS: int
  /// The highest request id (keeps the runs small).
  const MAX_REQUEST: int
  /// The highest generation (keeps the runs small). After the quiet point,
  /// the restart budget bounds the spawns, so this limit does not apply.
  const MAX_GENERATION: int
  /// `failAwaitedCards` in `handleTermination`.
  const USE_FAIL_ON_EXIT: bool
  /// `failAwaitedCards` in `stop()` and in the replacement of `sendSessionStart`.
  const USE_FAIL_ON_DISCARD: bool
  /// The failed card of `awaitCard` when `send` fails (#161).
  const USE_FAIL_UNSENT: bool
  /// The spawn-failure task of `spawn` (#63).
  const USE_SPAWN_RETRY: bool
  /// The backoff timer of `scheduleRestart`.
  const USE_BACKOFF: bool
  /// `guard restartAttempts < maxRestarts` in `scheduleRestart`.
  const USE_BUDGET: bool
  /// The generation checks of the callbacks (`self.generation == generation`).
  const USE_GENERATION: bool
  /// The exit timer of `discardProcess`, which terminates a process that
  /// still runs after `exitGrace`.
  const USE_EXIT_BACKSTOP: bool
  /// `failResearchingCards` in `handleTermination` and in the replacement of
  /// `sendSessionStart`.
  const USE_FAIL_RESEARCHING: bool
  /// The output handler drops output when no process is there.
  const USE_PROCESS_CHECK: bool
  /// The assumption: a running sidecar answers each request that it got, and
  /// ends each card that it runs.
  const SIDECAR_ANSWERS: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point,
  /// on top of the backlog at the quiet point.
  const SETTLE_STEPS: int

  type OptInt = None | Some(int)

  /// The kind of text on the status line.
  type Status =
    | NoStatus
    | CrashStatus        // a crash or a failed spawn: "restarting (n/5)…" or "press Stop, then Resume"
    | DroppedStatus      // "sidecar not running — message dropped"
    | WriteFailedStatus  // "sidecar write failed: …"

  /// Why the restart budget was reset.
  type ResetCause = NoReason | Launch | HealthyRun | Resume | Replacement

  type Manager = {
    process: OptInt,
    generation: int,
    restartAttempts: int,
    downAfterFailure: bool,
    lastSessionId: bool,
    awaitedCards: List[int],
    acceptsAutomaticCards: bool,
    spawnedAuth: int,
    started: bool,
    // The cards in the store that research (pending or streaming), by id.
    researching: Set[int],
    status: Status,
  }

  type Request = { gen: int, id: int }

  type Environment = {
    // The generations of the sidecar processes that run.
    alive: Set[int],
    // The processes that started. Output that the app read before a process
    // ended can reach the main queue after its termination handler.
    launched: Set[int],
    // The processes whose stdin `discardProcess` closed.
    stdinClosed: Set[int],
    // The processes that ignore the close of their stdin.
    ignoresClose: Set[int],
    // Termination handlers that wait to run, by generation.
    terminations: Set[int],
    // Spawn-failure tasks that wait to run, by generation.
    spawnFailures: Set[int],
    // Backoff timers that wait to fire, by the generation that they captured.
    backoffs: Set[int],
    // The exit timers of `discardProcess`, by the generation of the process.
    exitTimers: Set[int],
    // Write-failure tasks that wait to run, each with the generation that it
    // captured. The id is the number of the write: each failed write has a task.
    writeFailures: Set[Request],
    // The authentication setting that `apiKeyEnv()` reads.
    auth: int,
    // The requests that each sidecar got, and has not answered yet.
    sidecarRequests: Set[Request],
    // The cards that each sidecar runs, and has not ended yet.
    sidecarCards: Set[Request],
  }

  type RequestStatus = Waiting | Answered | FailedCard | GivenUp

  /// Things that happened, for the observations.
  type Note =
    | Launched | SpawnFailed | Crashed | Restarted | Exhausted | Resumed | HealthyReset
    | StaleCallback | StaleFrame | LateFrame | AuthReplaced | CardShown | LostFailed | NotSentFailed | GaveUp
    | CardRefused | AutoAccepted | AutoRefused | SessionEnded | Stopped
    // The session end reached a running sidecar.
    | SessionEndSent
    // A restart in a live session took a new authentication setting.
    | AuthAtRestart
    // The stop contract.
    | DiscardedLeft | IgnoredClose | Terminated | QuietTerminated
    // The status line.
    | Dropped | DropKeptCrash | WriteFailed | WriteFailureKept
    // The cards that research.
    | CardEnded | ResearchFailedAtCrash | ResearchFailedAtReplacement | CardsCancelled | CardLeftAtStop
    // The quiet part of a run: a wanted sidecar was down at the quiet point, and a tick.
    | QuietDown | Ticked

  type Abstract = {
    status: int -> RequestStatus,
    cardsShown: int -> int,
    nextRequest: int,
    // The live session, by the calls: from a session start to its end or a stop.
    sessionLive: bool,
    // Whether the current process got the `session_start` of the live
    // session, and no `session_end` since.
    knowsSession: bool,
    // The request ids of each `failAwaitedCards` call, in the order of their cards.
    failBatches: List[List[int]],
    // Automatic cards accepted while no recording had a session.
    autoOutside: int,
    // Whether a session started since the last close of the recording.
    recordingHasSession: bool,
    // The app wants a sidecar: from the launch or a session start, until a stop.
    wanted: bool,
    // A spawn came while the app wanted no sidecar.
    unwantedSpawn: bool,
    // The last failure found the restart budget spent, and no spawn came
    // since: the status says to press Stop, then Resume.
    restartsSpent: bool,
    // The authentication setting at the last session start, or at the
    // latest restart, whichever came later.
    expectedAuth: int,
    // From a crash or a failed spawn of the current sidecar until the next
    // spawn or a stop: the status line must keep the crash.
    crashHeld: bool,
    // The causes of the resets of the restart budget.
    resets: Set[ResetCause],
    // A step reset the restart budget, and its action had no reason to.
    unexplainedReset: bool,
    // The last step was a callback of an old generation, and `before` is
    // the manager before it.
    staleCall: bool,
    before: Manager,
    // The generation that runs each card that opened.
    cardGen: int -> int,
    // The number of the next write that fails.
    nextWrite: int,
    // The id of the next automatic card.
    nextAuto: int,
    // The cards that researched at a stop: the app exits after it.
    leftAtStop: Set[int],
    // The user and the outside world stopped (`goQuiet`).
    quiet: bool,
    // After the quiet point, no spawn succeeds.
    broken: bool,
    // The steps after the quiet point.
    quietSteps: int,
    // The requests that waited at the quiet point.
    waitingAtQuiet: Set[int],
    // The cards that researched at the quiet point (not the ones a stop left).
    researchingAtQuiet: Set[int],
    // The discarded processes that ran at the quiet point.
    discardedAtQuiet: Set[int],
    // The work that waited at the quiet point, in steps (see the header).
    backlog: int,
    seen: Set[Note],
  }

  type World = { m: Manager, e: Environment, a: Abstract }

  var m: Manager
  var e: Environment
  var a: Abstract

  pure val INITIAL_MANAGER: Manager = {
    process: None, generation: 0, restartAttempts: 0, downAfterFailure: false,
    lastSessionId: false, awaitedCards: List(), acceptsAutomaticCards: false,
    spawnedAuth: -1, started: false, researching: Set(), status: NoStatus,
  }

  // ---------------------------------------------------------------- functional layer

  pure def note(w: World, n: Note): World = { ...w, a: { ...w.a, seen: w.a.seen.union(Set(n)) } }

  /// `spawn(auth:)`. `ok` is whether `launchProcess` succeeds.
  pure def spawn(w: World, ok: bool): World = {
    val gen = w.m.generation + 1
    val w1 = { ...w, a: { ...w.a,
      restartsSpent: false,
      crashHeld: false,
      unwantedSpawn: w.a.unwantedSpawn or not(w.a.wanted) } }
    if (ok)
      { ...w1,
        m: { ...w1.m, generation: gen, process: Some(gen), downAfterFailure: false, spawnedAuth: w1.e.auth },
        e: { ...w1.e, alive: w1.e.alive.union(Set(gen)), launched: w1.e.launched.union(Set(gen)) },
        a: { ...w1.a, knowsSession: false } }
    else
      note({ ...w1,
        m: { ...w1.m, generation: gen },
        e: if (USE_SPAWN_RETRY) { ...w1.e, spawnFailures: w1.e.spawnFailures.union(Set(gen)) } else w1.e },
        SpawnFailed)
  }

  /// `discardProcess()`: a new generation, the close of the old process's
  /// stdin, and, while it runs, the exit timer that terminates it if it
  /// does not leave.
  pure def discardProcess(w: World): World = {
    val e1 = match w.m.process {
      | Some(g) => { ...w.e,
          stdinClosed: w.e.stdinClosed.union(Set(g)),
          exitTimers: if (USE_EXIT_BACKSTOP and w.e.alive.contains(g)) w.e.exitTimers.union(Set(g)) else w.e.exitTimers }
      | None => w.e
    }
    { ...w, m: { ...w.m, generation: w.m.generation + 1, process: None, downAfterFailure: false }, e: e1 }
  }

  /// `send(_:)` returns whether a process is there.
  pure def canSend(m: Manager): bool = m.process != None

  /// `send(_:)`. With no process the message is dropped, and the status says
  /// so, unless the sidecar is down after a failure (#150). A write to a
  /// process that has ended fails, and its task waits on the main queue with
  /// the generation.
  pure def sendFrame(w: World): World =
    match w.m.process {
      | Some(g) =>
          if (w.e.alive.contains(g)) w
          else { ...w,
            e: { ...w.e, writeFailures: w.e.writeFailures.union(Set({ gen: g, id: w.a.nextWrite })) },
            a: { ...w.a, nextWrite: w.a.nextWrite + 1 } }
      | None =>
          if (w.m.downAfterFailure) note(w, DropKeptCrash)
          else note({ ...w, m: { ...w.m, status: DroppedStatus } }, Dropped)
    }

  /// End the research of each card in the store, with a `cancel` frame for each.
  pure def cancelResearching(w: World): World =
    w.m.researching.fold({ ...w, m: { ...w.m, researching: Set() } }, (x, _) => sendFrame(x))

  /// `send` of a `session_start` frame.
  pure def sendSessionStartFrame(w: World): World =
    if (canSend(w.m)) sendFrame({ ...w, a: { ...w.a, knowsSession: true } }) else w

  /// `failAwaitedCards(reason:)`: a failed card for each request, in send order.
  pure def failAwaitedCards(w: World): World = {
    val lost = w.m.awaitedCards
    if (lost.length() == 0) w
    else note({ ...w,
      m: { ...w.m, awaitedCards: List() },
      a: { ...w.a,
        status: lost.foldl(w.a.status, (st, id) => st.set(id, FailedCard)),
        cardsShown: lost.foldl(w.a.cardsShown, (cs, id) => cs.set(id, cs.get(id) + 1)),
        failBatches: w.a.failBatches.append(lost) } }, LostFailed)
  }

  /// `failAwaitedCards` at a call site that the guard `use` keeps.
  pure def failAwaitedIf(w: World, use: bool): World = if (use) failAwaitedCards(w) else w

  /// `failResearchingCards()`: each card that researches fails.
  pure def failResearching(w: World, n: Note): World =
    if (not(USE_FAIL_RESEARCHING) or w.m.researching == Set()) w
    else note({ ...w, m: { ...w.m, researching: Set() } }, n)

  /// Give up every awaited request (`abandonAwaitedCards`, `closeRecording`).
  pure def giveUpAwaited(w: World): World = {
    val gone = w.m.awaitedCards
    if (gone.length() == 0) w
    else note({ ...w,
      m: { ...w.m, awaitedCards: List() },
      a: { ...w.a, status: gone.foldl(w.a.status, (st, id) => st.set(id, GivenUp)) } }, GaveUp)
  }

  /// `scheduleRestart(reason:)`. Both branches set the crash status.
  pure def scheduleRestart(w: World): World = {
    val down = { ...w, m: { ...w.m, downAfterFailure: true, status: CrashStatus } }
    if (not(USE_BUDGET) or w.m.restartAttempts < MAX_RESTARTS)
      { ...down,
        m: { ...down.m, restartAttempts: w.m.restartAttempts + 1 },
        e: if (USE_BACKOFF) { ...w.e, backoffs: w.e.backoffs.union(Set(w.m.generation)) } else w.e }
    else note({ ...down, a: { ...down.a, restartsSpent: true } }, Exhausted)
  }

  /// `restart()`: spawn, then replay the live session. The spawn reads the
  /// authentication setting again, so the abstract model records it.
  pure def restart(w: World, ok: bool): World = {
    val authNote = if (w.a.sessionLive and w.e.auth != w.a.expectedAuth) note(w, AuthAtRestart) else w
    val spawned = spawn({ ...authNote, a: { ...authNote.a, expectedAuth: w.e.auth } }, ok)
    if (spawned.m.process == None) spawned
    else if (spawned.m.lastSessionId) sendSessionStartFrame(spawned)
    else spawned
  }

  pure def allIds(maxRequest: int): Set[int] = 0.to(maxRequest)

  /// `gs`, or the set that holds only -1 when `gs` is empty.
  pure def orNone(gs: Set[int]): Set[int] = if (gs == Set()) Set(-1) else gs

  /// The requests that were sent and wait for their card.
  pure def waiting(x: World): Set[int] =
    allIds(MAX_REQUEST).filter(id => id < x.a.nextRequest and x.a.status.get(id) == Waiting)

  /// The current sidecar runs.
  pure def running(x: World): bool = x.m.process != None and x.e.alive.contains(x.m.generation)

  /// The processes that run, other than the current one: each was discarded.
  pure def discarded(x: World): Set[int] = x.e.alive.filter(g => x.m.process != Some(g))

  /// A callback of generation `g` passes its generation check.
  pure def current(x: World, g: int): bool = g == x.m.generation or not(USE_GENERATION)

  // The guards of the reactions and of the sidecar's frames: they still run
  // after the quiet point. `tick` fires only when none of them holds.

  /// The termination handler of generation `g` waits to run.
  pure def canTerminate(x: World, g: int): bool = x.e.terminations.contains(g)

  /// The spawn-failure task of generation `g` waits to run.
  pure def canSpawnFail(x: World, g: int): bool = x.e.spawnFailures.contains(g)

  /// The backoff timer of generation `g` can fire.
  pure def canBackoff(x: World, g: int): bool =
    x.e.backoffs.contains(g) and (x.a.quiet or x.m.generation < MAX_GENERATION)

  /// The exit timer of the process of generation `g` can fire.
  pure def canExitTimer(x: World, g: int): bool = x.e.exitTimers.contains(g)

  /// The write-failure task `f` waits to run.
  pure def canWriteFail(x: World, f: Request): bool = x.e.writeFailures.contains(f)

  /// The process of generation `g` leaves after the close of its stdin.
  pure def canLeave(x: World, g: int): bool = and {
    x.e.alive.contains(g),
    x.e.stdinClosed.contains(g),
    not(x.e.ignoresClose.contains(g)),
  }

  /// The output handler drops a frame: the current sidecar crashed, and no
  /// other one runs yet.
  pure def droppedAfterCrash(x: World): bool = USE_PROCESS_CHECK and x.m.process == None

  /// A frame of the sidecar of `r.gen` can come. The output handler drops a
  /// frame of an old generation. After the quiet point, only the current
  /// sidecar sends, while it runs, and only if SIDECAR_ANSWERS.
  pure def canFrame(x: World, r: Request): bool =
    x.a.quiet implies and { SIDECAR_ANSWERS, current(x, r.gen), x.e.alive.contains(r.gen) }

  /// The card frame that answers `r` can come.
  pure def canCardFrame(x: World, r: Request): bool =
    x.e.sidecarRequests.contains(r) and canFrame(x, r)

  /// The terminal frame of the card `r` can come.
  pure def canCardEnd(x: World, r: Request): bool =
    x.e.sidecarCards.contains(r) and canFrame(x, r)

  /// A reaction or a frame can come.
  pure def anyTaskCanRun(x: World): bool = or {
    x.e.terminations.exists(g => canTerminate(x, g)),
    x.e.spawnFailures.exists(g => canSpawnFail(x, g)),
    x.e.backoffs.exists(g => canBackoff(x, g)),
    x.e.exitTimers.exists(g => canExitTimer(x, g)),
    x.e.writeFailures.exists(f => canWriteFail(x, f)),
    x.e.alive.exists(g => canLeave(x, g)),
    x.e.sidecarRequests.exists(r => canCardFrame(x, r)),
    x.e.sidecarCards.exists(r => canCardEnd(x, r)),
  }

  /// No callback and no exit timer waits, and a sidecar runs, or its restart
  /// budget is spent, or the app wants no sidecar.
  pure def supervisorSettled(x: World): bool = and {
    x.e.terminations == Set(),
    x.e.spawnFailures == Set(),
    x.e.backoffs == Set(),
    x.e.exitTimers == Set(),
    x.e.writeFailures == Set(),
    or { not(x.a.wanted), running(x), x.a.restartsSpent },
  }

  /// The work that waits, in steps (see the header).
  pure def backlogOf(x: World): int =
    x.e.terminations.size()
      + x.e.spawnFailures.size()
      + x.e.backoffs.size()
      + x.e.exitTimers.size()
      + x.e.writeFailures.size()
      + 2 * discarded(x).size()
      + 2 * waiting(x).size()
      + x.e.sidecarCards.filter(r => r.gen == x.m.generation).size()

  // ---------------------------------------------------------------- state machine

  action init = all {
    m' = INITIAL_MANAGER,
    e' = {
      alive: Set(), launched: Set(), stdinClosed: Set(), ignoresClose: Set(),
      terminations: Set(), spawnFailures: Set(), backoffs: Set(), exitTimers: Set(), writeFailures: Set(),
      auth: 0, sidecarRequests: Set(), sidecarCards: Set(),
    },
    a' = {
      status: allIds(MAX_REQUEST).mapBy(_ => Waiting),
      cardsShown: allIds(MAX_REQUEST).mapBy(_ => 0),
      nextRequest: 0,
      sessionLive: false,
      knowsSession: false,
      failBatches: List(),
      autoOutside: 0,
      recordingHasSession: false,
      wanted: false,
      unwantedSpawn: false,
      restartsSpent: false,
      expectedAuth: 0,
      crashHeld: false,
      resets: Set(),
      unexplainedReset: false,
      staleCall: false,
      before: INITIAL_MANAGER,
      cardGen: Map(),
      nextWrite: 0,
      nextAuto: MAX_REQUEST + 1,
      leftAtStop: Set(),
      quiet: false,
      broken: false,
      quietSteps: 0,
      waitingAtQuiet: Set(),
      researchingAtQuiet: Set(),
      discardedAtQuiet: Set(),
      backlog: 0,
      seen: Set(),
    },
  }

  def world: World = { m: m, e: e, a: a }

  /// Take the next state. A step after the quiet point counts. `cause` is
  /// the reason that the action has to reset the restart budget, and
  /// `stale` says that the action is a callback of an old generation, or
  /// a frame of a sidecar that crashed.
  action settle(w: World, cause: ResetCause, stale: bool): bool = {
    val reset = w.m.restartAttempts < m.restartAttempts
    all {
      m' = w.m,
      e' = w.e,
      a' = { ...w.a,
        quietSteps: if (a.quiet) w.a.quietSteps + 1 else w.a.quietSteps,
        before: m,
        staleCall: stale,
        resets: if (reset) w.a.resets.union(Set(cause)) else w.a.resets,
        unexplainedReset: w.a.unexplainedReset or (reset and cause == NoReason) },
    }
  }

  /// Take the next state, for an action that is no callback of an old
  /// generation, and has no reason to reset the restart budget.
  action become(w: World): bool = settle(w, NoReason, false)

  /// `start()`, from `AppServices.start` at launch.
  action start(ok: bool): bool = all {
    not(a.quiet),
    not(m.started),
    m.process == None,
    // The launch comes before any session (see the header).
    m.generation == 0,
    not(m.lastSessionId),
    m.generation < MAX_GENERATION,
    settle(note(spawn({ ...world, m: { ...m, started: true, restartAttempts: 0 }, a: { ...a, wanted: true } }, ok),
      Launched), Launch, false),
  }

  /// `sendSessionStart(_:context:notes:)`, at Listen.
  action sendSessionStart(ok: bool): bool = {
    val w0 = { ...world,
      m: { ...m, lastSessionId: true, acceptsAutomaticCards: true },
      a: { ...a, sessionLive: true, recordingHasSession: true, wanted: true, expectedAuth: e.auth } }
    val replace = m.process == None or m.spawnedAuth != e.auth
    val replaced = {
      val f = if (m.process != None) failResearching(w0, ResearchFailedAtReplacement) else w0
      val d = failAwaitedIf(discardProcess(f), USE_FAIL_ON_DISCARD)
      val authNote = if (m.process != None) note(d, AuthReplaced) else d
      spawn({ ...authNote, m: { ...authNote.m, restartAttempts: 0 } }, ok)
    }
    all {
      not(a.quiet),
      m.generation + 1 < MAX_GENERATION,
      settle(
        if (replace) (if (replaced.m.process == None) replaced else sendSessionStartFrame(replaced))
        else sendSessionStartFrame(w0),
        if (replace) Replacement else NoReason, false),
    }
  }

  /// `sendSessionEnd()`. A running sidecar gets the `session_end`, so it
  /// knows no session any more.
  action sendSessionEnd: bool = {
    val w1 = sendFrame({ ...world, m: { ...m, lastSessionId: false }, a: { ...a, sessionLive: false } })
    all {
      not(a.quiet),
      m.lastSessionId,
      become(note(
        if (canSend(m)) note({ ...w1, a: { ...w1.a, knowsSession: false } }, SessionEndSent) else w1,
        SessionEnded)),
    }
  }

  /// `closeRecording()`, when the recording window closes
  /// (`AppServices.releaseRecording`). Each card that researches gets a
  /// `cancel`, and the store is cleared, so no card researches any more.
  action closeRecording: bool = {
    val w = giveUpAwaited(world)
    all {
      not(a.quiet),
      become(cancelResearching({ ...w,
        m: { ...w.m, acceptsAutomaticCards: false },
        a: { ...w.a, recordingHasSession: false } })),
    }
  }

  /// Stop and Close (`AppServices.stopAgents`): each card that researches is
  /// cancelled, with a `cancel` to the sidecar for each one, and `abandonAwaitedCards()`
  /// gives up the awaited requests.
  action abandonAwaitedCards: bool = {
    val w = giveUpAwaited(world)
    val cancelled =
      if (m.researching == Set()) w
      else note(cancelResearching(w), CardsCancelled)
    all {
      not(a.quiet),
      m.awaitedCards.length() > 0 or m.researching != Set(),
      become(cancelled),
    }
  }

  /// `stop()`. The cards that research stay as they are: the app exits.
  action stop: bool = {
    val w1 = { ...world,
      m: { ...m, lastSessionId: false },
      a: { ...a, sessionLive: false, wanted: false, crashHeld: false,
        leftAtStop: a.leftAtStop.union(m.researching) } }
    val w2 = if (m.researching == Set()) w1 else note(w1, CardLeftAtStop)
    all {
      not(a.quiet),
      m.started,
      become(note(failAwaitedIf(discardProcess(w2), USE_FAIL_ON_DISCARD), Stopped)),
    }
  }

  /// `sendQuery(_:)` (also `sendAction` and a new `sendSummariseLive`):
  /// `awaitCard` sends the request, or shows a failed card when no sidecar
  /// runs. Without USE_FAIL_UNSENT, a request that was not sent is lost
  /// with no card.
  action sendQuery: bool = {
    val id = a.nextRequest
    val w = sendFrame({ ...world, a: { ...a, nextRequest: id + 1 } })
    all {
      not(a.quiet),
      id <= MAX_REQUEST,
      become(
        if (canSend(m))
          { ...w,
            m: { ...w.m, awaitedCards: m.awaitedCards.append(id) },
            e: if (e.alive.contains(m.generation))
                 { ...w.e, sidecarRequests: w.e.sidecarRequests.union(Set({ gen: m.generation, id: id })) }
               else w.e }
        else if (USE_FAIL_UNSENT)
          note({ ...w, a: { ...w.a,
            status: a.status.set(id, FailedCard),
            cardsShown: a.cardsShown.set(id, 1) } }, NotSentFailed)
        else w),
    }
  }

  /// Any other message (an utterance, a note, the session context, a
  /// cancel): `send(_:)`.
  action sendMessage: bool = all {
    not(a.quiet),
    become(sendFrame(world)),
  }

  /// A `card` frame that answers a request. An answered request opens a card
  /// that researches, which the sidecar now runs. The app sends a `cancel` for
  /// a card that it refuses.
  action cardFrame(r: Request): bool = {
    val w = { ...world, e: { ...e, sidecarRequests: e.sidecarRequests.exclude(Set(r)) } }
    all {
      canCardFrame(world, r),
      settle(
        if (not(current(world, r.gen))) note(w, StaleFrame)
        else if (droppedAfterCrash(world)) note(w, LateFrame)
        else if (m.awaitedCards.indices().exists(i => m.awaitedCards[i] == r.id))
          note({ ...w,
            m: { ...m,
              awaitedCards: m.awaitedCards.select(id => id != r.id),
              researching: m.researching.union(Set(r.id)) },
            e: { ...w.e, sidecarCards: w.e.sidecarCards.union(Set(r)) },
            a: { ...a,
              status: a.status.set(r.id, Answered),
              cardsShown: a.cardsShown.set(r.id, a.cardsShown.get(r.id) + 1),
              cardGen: a.cardGen.put(r.id, r.gen) } }, CardShown)
        else note(sendFrame(w), CardRefused),
        NoReason, r.gen != m.generation or m.process == None),
    }
  }

  /// A `card` frame with no request: an automatic card from the current
  /// sidecar, also just after its crash. An accepted one researches.
  action autoCardFrame: bool = {
    val card = { gen: m.generation, id: a.nextAuto }
    all {
      not(a.quiet),
      e.launched.contains(m.generation),
      settle(
        if (droppedAfterCrash(world)) note(world, LateFrame)
        else if (m.acceptsAutomaticCards)
          note({ ...world,
            m: { ...m, researching: m.researching.union(Set(card.id)) },
            e: { ...e, sidecarCards: e.sidecarCards.union(Set(card)) },
            a: { ...a,
              autoOutside: if (a.recordingHasSession) a.autoOutside else a.autoOutside + 1,
              cardGen: a.cardGen.put(card.id, card.gen),
              nextAuto: a.nextAuto + 1 } },
            AutoAccepted)
        else note(sendFrame(world), AutoRefused),
        NoReason, m.process == None),
    }
  }

  /// The terminal `card_update` of a card (done or failed). The card stops
  /// researching, if it is still in the store and researches.
  action cardEnds(r: Request): bool = {
    val w = { ...world, e: { ...e, sidecarCards: e.sidecarCards.exclude(Set(r)) } }
    all {
      canCardEnd(world, r),
      settle(
        if (not(current(world, r.gen))) note(w, StaleFrame)
        else if (droppedAfterCrash(world)) note(w, LateFrame)
        else if (m.researching.contains(r.id))
          note({ ...w, m: { ...m, researching: m.researching.exclude(Set(r.id)) } }, CardEnded)
        else w,
        NoReason, r.gen != m.generation or m.process == None),
    }
  }

  /// `restartIfDown()`, from Resume.
  action restartIfDown(ok: bool): bool = {
    val down = m.process == None and m.lastSessionId
    all {
      not(a.quiet),
      m.generation < MAX_GENERATION,
      settle(
        if (down) note(restart({ ...world, m: { ...m, restartAttempts: 0 } }, ok), Resumed)
        else world,
        if (down) Resume else NoReason, false),
    }
  }

  /// The user changes the authentication setting.
  action changeAuth: bool = all {
    not(a.quiet),
    become({ ...world, e: { ...e, auth: 1 - e.auth } }),
  }

  /// A sidecar process ends: a crash of the current one, or the exit of a
  /// discarded one. Its termination handler waits on the main queue.
  action processExits(g: int): bool = all {
    not(a.quiet),
    e.alive.contains(g),
    become({ ...world, e: { ...e,
      alive: e.alive.exclude(Set(g)),
      terminations: e.terminations.union(Set(g)) } }),
  }

  /// A process that runs stops reading its stdin, so it will ignore the
  /// close (for example, its event loop hangs).
  action processIgnoresClose(g: int): bool = all {
    not(a.quiet),
    e.alive.contains(g),
    not(e.stdinClosed.contains(g)),
    not(e.ignoresClose.contains(g)),
    become(note({ ...world, e: { ...e, ignoresClose: e.ignoresClose.union(Set(g)) } }, IgnoredClose)),
  }

  /// A discarded process leaves after the close of its stdin (its `close`
  /// handler), also after the quiet point.
  action processLeaves(g: int): bool = all {
    canLeave(world, g),
    become(note({ ...world, e: { ...e,
      alive: e.alive.exclude(Set(g)),
      terminations: e.terminations.union(Set(g)) } }, DiscardedLeft)),
  }

  /// The exit timer of `discardProcess` fires: `if process.isRunning {
  /// process.terminate() }`. It acts only on its own process.
  action onExitTimer(g: int): bool = {
    val w = { ...world, e: { ...e, exitTimers: e.exitTimers.exclude(Set(g)) } }
    val terminated = { ...w, e: { ...w.e,
      alive: w.e.alive.exclude(Set(g)),
      terminations: w.e.terminations.union(Set(g)) } }
    all {
      canExitTimer(world, g),
      settle(
        if (e.alive.contains(g)) note(note(terminated, Terminated), if (a.quiet) QuietTerminated else Terminated)
        else w,
        NoReason, g != m.generation),
    }
  }

  /// `handleTermination(_:generation:)`. `healthy` says whether the run was
  /// longer than the healthy-run window.
  action onTermination(g: int, healthy: bool): bool = {
    val w = { ...world, e: { ...e, terminations: e.terminations.exclude(Set(g)) } }
    val failed = failAwaitedIf({ ...w, m: { ...m, process: None }, a: { ...a, crashHeld: true } }, USE_FAIL_ON_EXIT)
    val crashed = failResearching(failed, ResearchFailedAtCrash)
    val budget = if (healthy) note({ ...crashed, m: { ...crashed.m, restartAttempts: 0 } }, HealthyReset) else crashed
    all {
      canTerminate(world, g),
      settle(
        if (current(world, g)) note(scheduleRestart(budget), Crashed)
        else note(w, StaleCallback),
        if (current(world, g) and healthy) HealthyRun else NoReason, g != m.generation),
    }
  }

  /// `handleSpawnFailure(_:generation:)`.
  action onSpawnFailure(g: int): bool = {
    val w = { ...world, e: { ...e, spawnFailures: e.spawnFailures.exclude(Set(g)) } }
    all {
      canSpawnFail(world, g),
      settle(
        if (current(world, g)) scheduleRestart({ ...w, m: { ...w.m, process: None }, a: { ...w.a, crashHeld: true } })
        else note(w, StaleCallback),
        NoReason, g != m.generation),
    }
  }

  /// The backoff timer of `scheduleRestart` fires. After the quiet point,
  /// the spawn fails only when the environment is broken.
  action onBackoff(g: int, ok: bool): bool = {
    val w = { ...world, e: { ...e, backoffs: e.backoffs.exclude(Set(g)) } }
    val spawnOk = if (a.quiet) not(a.broken) else ok
    all {
      canBackoff(world, g),
      settle(
        if (current(world, g)) note(restart(w, spawnOk), Restarted)
        else note(w, StaleCallback),
        NoReason, g != m.generation),
    }
  }

  /// The task of a failed write: `guard self.generation == generation,
  /// self.process != nil`, then the status says that the write failed. After
  /// a crash, the process is gone, so the crash status stays (#150).
  action onWriteFailure(f: Request): bool = {
    val w = { ...world, e: { ...e, writeFailures: e.writeFailures.exclude(Set(f)) } }
    all {
      canWriteFail(world, f),
      settle(
        if (not(current(world, f.gen))) note(w, StaleCallback)
        else if (m.process != None) note({ ...w, m: { ...w.m, status: WriteFailedStatus } }, WriteFailed)
        else note(w, WriteFailureKept),
        NoReason, f.gen != m.generation),
    }
  }

  /// The quiet point: from here on the user and the outside world do
  /// nothing more (see the header). With `broken`, no spawn succeeds after
  /// it. The fields record what was under way, for the bound and the
  /// observations.
  action goQuiet(broken: bool): bool = {
    val x = { ...world, a: { ...a,
      quiet: true, broken: broken, quietSteps: 0,
      waitingAtQuiet: waiting(world),
      researchingAtQuiet: m.researching.exclude(a.leftAtStop),
      discardedAtQuiet: discarded(world),
      backlog: backlogOf(world) } }
    all {
      not(a.quiet),
      become(if (a.wanted and not(running(world)) and not(a.restartsSpent)) note(x, QuietDown) else x),
    }
  }

  /// Time passes, after the quiet point, when no reaction and no frame can
  /// come. A hang makes this the only step.
  action tick: bool = all {
    a.quiet,
    not(anyTaskCanRun(world)),
    become(note(world, Ticked)),
  }

  action step = {
    nondet okRoll = 1.to(3).oneOf()
    val ok = okRoll > 1
    nondet healthy = Set(true, false).oneOf()
    // Each callback picks from the generations whose callback can run, or
    // -1 (no action).
    nondet exiting = orNone(e.alive).oneOf()
    nondet leaving = orNone(e.alive.filter(g => canLeave(world, g))).oneOf()
    nondet terminated = orNone(e.terminations.filter(g => canTerminate(world, g))).oneOf()
    nondet failedSpawn = orNone(e.spawnFailures.filter(g => canSpawnFail(world, g))).oneOf()
    nondet backoff = orNone(e.backoffs.filter(g => canBackoff(world, g))).oneOf()
    nondet exitTimer = orNone(e.exitTimers.filter(g => canExitTimer(world, g))).oneOf()
    nondet failedWrite = (
      if (e.writeFailures == Set()) Set({ gen: -1, id: -1 }) else e.writeFailures).oneOf()
    nondet req = (
      val answerable = e.sidecarRequests.filter(r => canCardFrame(world, r))
      if (answerable == Set()) Set({ gen: -1, id: -1 }) else answerable).oneOf()
    nondet ended = (
      val endable = e.sidecarCards.filter(r => canCardEnd(world, r))
      if (endable == Set()) Set({ gen: -1, id: -1 }) else endable).oneOf()
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet broken = Set(true, false).oneOf()
    any {
      start(ok),
      sendSessionStart(ok),
      sendSessionEnd,
      closeRecording,
      abandonAwaitedCards,
      stop,
      sendQuery,
      sendMessage,
      cardFrame(req),
      autoCardFrame,
      cardEnds(ended),
      restartIfDown(ok),
      changeAuth,
      processExits(exiting),
      processIgnoresClose(exiting),
      processLeaves(leaving),
      onTermination(terminated, healthy),
      onSpawnFailure(failedSpawn),
      onBackoff(backoff, ok),
      onExitTimer(exitTimer),
      onWriteFailure(failedWrite),
      all { quietPick == 1, goQuiet(broken) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def waitingIds: Set[int] = waiting(world)

  /// Representation: the process is the newest generation; a failure status
  /// needs a missing process; the awaited ids are distinct and sent; a card
  /// that researches runs on its sidecar, unless a stop left it.
  invariant managerConsistent: bool = and {
    match m.process {
      | Some(g) => g == m.generation
      | None => true
    },
    m.downAfterFailure implies m.process == None,
    m.awaitedCards.indices().forall(i => m.awaitedCards[i] < a.nextRequest
      and m.awaitedCards.indices().forall(j => i < j implies m.awaitedCards[i] < m.awaitedCards[j])),
    0 <= m.restartAttempts and m.restartAttempts <= MAX_RESTARTS,
    m.researching.forall(c => a.leftAtStop.contains(c)
      or e.sidecarCards.contains({ gen: a.cardGen.get(c), id: c })),
  }

  /// Refinement: `awaitedCards` holds exactly the waiting requests.
  invariant awaitedAreWaiting: bool =
    m.awaitedCards.foldl(Set(), (s, id) => s.union(Set(id))) == waitingIds

  /// Refinement: `lastSessionId` is set while a session is live, and
  /// `acceptsAutomaticCards` while the recording has a session.
  invariant sessionFieldsAgree: bool = and {
    m.lastSessionId == a.sessionLive,
    m.acceptsAutomaticCards == a.recordingHasSession,
  }

  /// Each request shows at most one card: none while it waits or after it
  /// was given up, and one when it was answered or failed.
  invariant oneCardPerRequest: bool =
    allIds(MAX_REQUEST).forall(id => id < a.nextRequest implies
      a.cardsShown.get(id) == (match a.status.get(id) {
        | Waiting => 0
        | GivenUp => 0
        | Answered => 1
        | FailedCard => 1
      }))

  /// No request waits while no sidecar runs: its card could never come.
  invariant noWaitWithoutSidecar: bool = m.process == None implies m.awaitedCards == List()

  /// Lost requests fail in the order that they were sent.
  invariant lostFailInSendOrder: bool =
    a.failBatches.foldl(true, (ok, batch) => ok and
      batch.indices().forall(i => i == 0 or batch[i - 1] < batch[i]))

  /// A running sidecar knows the live session: it got its `session_start`.
  invariant liveSessionReplayed: bool = (m.process != None and a.sessionLive) implies a.knowsSession

  /// No session is replayed after it ends: a sidecar that runs while no
  /// session is live knows no session.
  invariant noSessionAfterItEnds: bool = (m.process != None and not(a.sessionLive)) implies not(a.knowsSession)

  /// `#sidecar-auth-refresh`: a live sidecar runs with the authentication
  /// setting of its session start, or of its latest restart, which reads the
  /// setting again.
  invariant liveSidecarUsesItsAuth: bool =
    (a.sessionLive and m.process != None) implies m.spawnedAuth == a.expectedAuth

  /// At most one backoff timer can restart the sidecar: the others are stale.
  invariant oneLiveBackoff: bool = e.backoffs.filter(g => g == m.generation).size() <= 1

  /// `#sidecar-auth-generation`: a callback of an old generation (a
  /// termination handler, a spawn-failure task, a backoff timer, a
  /// write-failure task, a frame, an exit timer) changes nothing in the
  /// manager, and neither does a frame that comes after the crash of its
  /// sidecar.
  invariant staleCallbackChangesNothing: bool = a.staleCall implies m == a.before

  /// No sidecar starts while the app wants none: none before the launch,
  /// and none after a stop, also when a backoff timer of the stopped
  /// sidecar fires.
  invariant noSpawnAfterAStop: bool = and {
    not(a.unwantedSpawn),
    not(a.wanted) implies m.process == None,
  }

  /// No card researches on a sidecar that is gone (#49): each one runs on
  /// the current process, unless a stop left it.
  invariant noCardOnAGoneSidecar: bool =
    m.researching.forall(c => a.leftAtStop.contains(c) or m.process == Some(a.cardGen.get(c)))

  /// `#sidecar-crash`: the restart budget resets only for a reason: a
  /// launch, a healthy run, a Resume, or a session start that replaces the
  /// sidecar.
  invariant budgetResetsForAReason: bool = not(a.unexplainedReset)

  /// `#sidecar-crash` (#150): from a crash or a failed spawn until the next
  /// spawn or a stop, a dropped message or a failed write does not replace
  /// the crash status.
  invariant crashStatusStays: bool = a.crashHeld implies m.status == CrashStatus

  /// No automatic card enters a recording that has no session.
  invariant noAutomaticCardOutsideASession: bool = a.autoOutside == 0

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet
  /// point, plus the backlog at it.
  def settleDue: bool = a.quiet and a.quietSteps >= SETTLE_STEPS + a.backlog

  /// `#lost-requests-fail`, `#close-awaited-cards`: each request that waited
  /// at the quiet point got its card, or a failed card.
  invariant requestsSettleInTime: bool = settleDue implies waitingIds == Set()

  /// `#sidecar-crash`: no callback and no exit timer waits, and a sidecar
  /// runs, or its restart budget is spent, or the app wants no sidecar.
  invariant supervisorSettlesInTime: bool = settleDue implies supervisorSettled(world)

  /// The stop contract: no discarded process runs. Each one left after the
  /// close of its stdin, or the exit timer terminated it.
  invariant discardedLeaveInTime: bool = settleDue implies discarded(world) == Set()

  /// `#sidecar-crash`: no card researches, other than the ones that a stop
  /// left. The running sidecar ended each card, or a crash failed it.
  invariant cardsSettleInTime: bool = settleDue implies m.researching.subseteq(a.leftAtStop)

  // ---------------------------------------------------------------- observations

  def saw(n: Note): bool = a.seen.contains(n)

  observation launched: bool = saw(Launched)
  observation spawnFailed: bool = saw(SpawnFailed)
  observation crashed: bool = saw(Crashed)
  observation restarted: bool = saw(Restarted) and m.process != None
  observation exhausted: bool = saw(Exhausted)
  observation resumed: bool = saw(Resumed)
  observation healthyReset: bool = saw(HealthyReset)
  observation staleCallback: bool = saw(StaleCallback)
  /// A frame of an old sidecar came, and the app dropped it.
  observation staleFrame: bool = saw(StaleFrame)
  /// A frame came after the crash of its sidecar, and the app dropped it.
  observation lateFrame: bool = saw(LateFrame)
  observation authReplaced: bool = saw(AuthReplaced)
  observation cardShown: bool = saw(CardShown)
  observation lostFailed: bool = saw(LostFailed)
  observation lostTwoInOrder: bool = a.failBatches.foldl(false, (found, b) => found or b.length() >= 2)
  observation notSentFailed: bool = saw(NotSentFailed)
  observation gaveUp: bool = saw(GaveUp)
  observation cardRefused: bool = saw(CardRefused)
  observation autoAccepted: bool = saw(AutoAccepted)
  observation autoRefused: bool = saw(AutoRefused)
  observation sessionReplayedAfterCrash: bool = saw(Restarted) and a.sessionLive and a.knowsSession
  observation stopped: bool = saw(Stopped)
  /// The `session_end` reached a running sidecar.
  observation sessionEndSent: bool = saw(SessionEndSent)
  /// A restart in a live session took the new authentication setting.
  observation authAtRestart: bool = saw(AuthAtRestart)
  /// A session start that replaced the sidecar reset a restart budget that was in use.
  observation budgetResetByReplacement: bool = a.resets.contains(Replacement)
  /// A Resume reset a restart budget that was in use.
  observation budgetResetByResume: bool = a.resets.contains(Resume)
  /// A discarded process left after the close of its stdin.
  observation discardedLeft: bool = saw(DiscardedLeft)
  /// A process stopped reading its stdin.
  observation closeIgnored: bool = saw(IgnoredClose)
  /// The exit timer terminated a discarded process that still ran.
  observation backstopTerminated: bool = saw(Terminated)
  /// A message was dropped, and the status says so.
  observation messageDropped: bool = saw(Dropped)
  /// A message was dropped after a crash, and the crash status stayed.
  observation dropKeptCrashStatus: bool = saw(DropKeptCrash)
  /// A write failed, and the status says so.
  observation writeFailed: bool = saw(WriteFailed)
  /// A write failed after a crash, and the crash status stayed.
  observation writeFailureKeptCrashStatus: bool = saw(WriteFailureKept)
  /// A card ended with its terminal frame.
  observation cardEnded: bool = saw(CardEnded)
  /// A crash failed the cards that researched.
  observation researchFailedAtCrash: bool = saw(ResearchFailedAtCrash)
  /// A session start that replaced the sidecar failed the cards that researched.
  observation researchFailedAtReplacement: bool = saw(ResearchFailedAtReplacement)
  /// Stop and Close cancelled the cards that researched.
  observation cardsCancelled: bool = saw(CardsCancelled)
  /// A stop left cards that researched.
  observation cardLeftAtStop: bool = saw(CardLeftAtStop)
}

/// The instance that `quint run` uses for the safety invariants. It never
/// goes quiet.
module SidecarSupervisorSmall {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).*
}

/// The instance of the liveness invariants: runs go quiet, often early, so
/// that most of them reach the bound.
module SidecarSupervisorLive {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*

  /// A request that waited at the quiet point got its card from the running sidecar.
  observation quietRequestAnswered: bool =
    a.quiet and a.waitingAtQuiet.exists(id => a.status.get(id) == Answered)
  /// A request that waited at the quiet point failed: its sidecar had ended.
  observation quietRequestFailed: bool =
    a.quiet and a.waitingAtQuiet.exists(id => a.status.get(id) == FailedCard)
  /// A sidecar that was down at the quiet point runs again.
  observation quietRecovered: bool = a.quiet and saw(QuietDown) and running(world)
  /// A sidecar that cannot start spent its restart budget after the quiet point.
  observation quietRestartsSpent: bool = a.quiet and a.broken and saw(QuietDown) and a.restartsSpent
  /// A run with work under way at the quiet point reached the bound.
  observation boundReached: bool = settleDue and (a.waitingAtQuiet != Set() or saw(QuietDown))
  /// Time passed after the quiet point: nothing could run.
  observation ticked: bool = saw(Ticked)
  /// A discarded process that ran at the quiet point is gone.
  observation quietDiscardedGone: bool =
    a.quiet and a.discardedAtQuiet != Set() and a.discardedAtQuiet.forall(g => not(e.alive.contains(g)))
  /// The exit timer terminated a discarded process after the quiet point.
  observation quietBackstopTerminated: bool = saw(QuietTerminated)
  /// The cards that researched at the quiet point settled.
  observation quietCardsSettled: bool =
    a.quiet and a.researchingAtQuiet != Set() and m.researching.subseteq(a.leftAtStop)
}

/// Counterexample demo: a crash does not fail the awaited requests.
module SidecarSupervisorNoFailOnExit {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = false, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a stop or a replacement does not fail the awaited requests.
module SidecarSupervisorNoFailOnDiscard {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = false, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a request sent while no sidecar runs is lost (before #161).
module SidecarSupervisorNoFailUnsent {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = false,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a failed spawn schedules no restart (before #63).
module SidecarSupervisorNoSpawnRetry {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = false, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a crash schedules no backoff timer.
module SidecarSupervisorNoBackoff {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = false, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: no restart budget. A sidecar that cannot start is
/// restarted with no end.
module SidecarSupervisorNoBudget {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = false,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: the callbacks have no generation check. A
/// termination handler of a replaced sidecar clears the new one, and a
/// backoff timer of a stopped sidecar starts a sidecar after the stop.
module SidecarSupervisorNoGeneration {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = false, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).*
}

/// Counterexample demo: `discardProcess` starts no exit timer. A discarded
/// sidecar that ignores the close of its stdin runs for ever.
module SidecarSupervisorNoExitBackstop {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = false, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a crash or a replacement does not fail the cards
/// that research (the code before #49). Such a card researches for ever.
module SidecarSupervisorNoFailResearching {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = false,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: the output handler checks only the generation. A card
/// that comes after the crash of its sidecar researches for ever.
module SidecarSupervisorNoProcessCheck {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = false, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo of the assumption: a running sidecar that sends no
/// card. The app has no timeout of its own, so the request never settles.
module SidecarSupervisorSilent {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = false,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

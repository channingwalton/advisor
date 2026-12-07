// -*- mode: Bluespec; -*-
/**
 * How the app supervises the Node sidecar: spawn, crash, backoff restart,
 * the session that a restart replays, and the requests that await a card.
 *
 * Source: App/Sources/Advisor/SidecarManager.swift (`SidecarManager`), and
 * the calls from AppServices.swift and TranscriptView.swift.
 *
 * The code state (`m`) mirrors these fields: `process` (as the generation of
 * the process, or None), `generation`, `restartAttempts`, `downAfterFailure`,
 * `lastSessionId` (whether it is set), `awaitedCards` (the request ids in
 * send order; the send order is the `sequence`), `acceptsAutomaticCards`, and
 * `spawnedAuth` (an int for the authentication setting).
 *
 * The environment (`e`) holds what the code reacts to: the OS processes that
 * run, the callbacks that wait on the main queue (termination handlers,
 * spawn-failure tasks, backoff timers, each with the generation that it
 * captured), the authentication setting, and the requests that each sidecar
 * got. Each callback is its own action, because it runs later on the main
 * actor; all other methods are atomic on the main actor.
 *
 * The abstract model (`a`) is the history of each request (a query, an
 * action, a new summary): waiting, answered with a card, failed with a card,
 * or given up by Stop or Close. The design rules: each request gets at most
 * one card, and a waiting one gets one unless the user gives it up; no
 * request waits while no sidecar runs; lost requests fail in send order; a
 * running sidecar knows the live session; a callback of an old generation
 * changes nothing; the restarts stop after MAX_RESTARTS in a crash loop.
 *
 * Assumptions, from the callers: `start()` runs once, at launch, before any
 * session (`AppServices.start`). Only the quit calls `stop()`
 * (`stopForExit`); the spec lets it come at any time. Request ids are fresh
 * (UUIDs).
 *
 * Bounded liveness (issue #169). `quint run` has no fairness, so the checks
 * assume a quiet environment: at a point in a run (`goQuiet`), the user and
 * the outside world stop. After it there is no new request, no Stop or
 * Close, no session start or end, no Resume, no change of the
 * authentication setting, and no new automatic card. No sidecar process
 * ends: the current one does not crash, and a discarded one that has not
 * left yet stays (its callback would be stale). The callbacks that wait on
 * the main queue still run (termination handlers, spawn-failure tasks and
 * backoff timers, of any generation), and so do the restarts that they
 * start. With `broken`, no spawn succeeds after the quiet point (for
 * example, Node is missing); otherwise each spawn succeeds. `tick` (time
 * passes) fires only when no callback and no card can come.
 *
 * Assumption (SIDECAR_ANSWERS): a running sidecar answers each request that
 * it got with a card. OneShotLanes.qnt and CardFrames.qnt model that side,
 * and the sidecar's task timeout. The app has no timeout of its own for a
 * request whose sidecar runs but sends no card.
 *
 * Each liveness invariant says that a state is reached within the bound
 * after the quiet point:
 * - each request that waited at the quiet point is settled: answered with a
 *   card, or failed with a card (`#lost-requests-fail`). Stop and Close and
 *   the close (`#close-awaited-cards`) cannot come after the quiet point.
 * - the supervisor settles: no callback waits, and a sidecar runs, or its
 *   restart budget is spent and the status says to press Stop, then Resume
 *   (`#sidecar-crash`), or the app wants no sidecar (before the launch, or
 *   after the stop).
 * The bound is SETTLE_STEPS steps, plus one step for each callback that
 * waits at the quiet point. Without fairness, the runs let stale callbacks
 * wait for long before the quiet point (up to one for each generation), and
 * each takes one step after it. SETTLE_STEPS bounds the work that remains:
 * the cards of the running sidecar (at most MAX_REQUEST + 1), or, when no
 * sidecar runs, the restarts after its callback (at most 2 * MAX_RESTARTS:
 * a backoff and a failed spawn for each attempt). The instances use 5.
 * A hang makes `tick` fire until the count passes the bound. Only the
 * instances with QUIET_ODDS > 0 go quiet.
 *
 * Each guard that the liveness invariants depend on is a constant; each
 * instance without one is a counterexample demo:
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
 * - SIDECAR_ANSWERS = false: after the quiet point the running sidecar
 *   sends no card, and its request never settles.
 *
 * Left out: the NDJSON framing and the write queue, the status texts, the
 * replay of lanes, the Auto setting and the notes (only `session_start` is
 * modelled), card states in the store (`failResearchingCards`), document
 * requests (DocumentRequestHandlers.qnt), re-summarise of an existing card,
 * and the healthy-run time window: a termination callback says
 * nondeterministically whether the run was longer than the window.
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
  /// The assumption: a running sidecar answers each request that it got.
  const SIDECAR_ANSWERS: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point.
  const SETTLE_STEPS: int

  type OptInt = None | Some(int)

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
  }

  type Request = { gen: int, id: int }

  type Environment = {
    // The generations of the sidecar processes that run.
    alive: Set[int],
    // Termination handlers that wait to run, by generation.
    terminations: Set[int],
    // Spawn-failure tasks that wait to run, by generation.
    spawnFailures: Set[int],
    // Backoff timers that wait to fire, by the generation that they captured.
    backoffs: Set[int],
    // The authentication setting that `apiKeyEnv()` reads.
    auth: int,
    // The requests that each sidecar got, and has not answered yet.
    sidecarRequests: Set[Request],
  }

  type RequestStatus = Waiting | Answered | FailedCard | GivenUp

  /// Things that happened, for the observations.
  type Note =
    | Launched | SpawnFailed | Crashed | Restarted | Exhausted | Resumed | HealthyReset
    | StaleCallback | AuthReplaced | CardShown | LostFailed | NotSentFailed | GaveUp
    | CardRefused | AutoAccepted | AutoRefused | SessionEnded | Stopped
    // The quiet part of a run: a wanted sidecar was down at the quiet point, and a tick.
    | QuietDown | Ticked

  type Abstract = {
    status: int -> RequestStatus,
    cardsShown: int -> int,
    nextRequest: int,
    // The live session, by the calls: from a session start to its end or a stop.
    sessionLive: bool,
    // Whether the current process got the `session_start` of the live session.
    knowsSession: bool,
    // The request ids of each `failAwaitedCards` call, in the order of their cards.
    failBatches: List[List[int]],
    // Automatic cards accepted while no recording had a session.
    autoOutside: int,
    // Whether a session started since the last close of the recording.
    recordingHasSession: bool,
    // The app wants a sidecar: from the launch or a session start, until a stop.
    wanted: bool,
    // The last failure found the restart budget spent, and no spawn came
    // since: the status says to press Stop, then Resume.
    restartsSpent: bool,
    // The user and the outside world stopped (`goQuiet`).
    quiet: bool,
    // After the quiet point, no spawn succeeds.
    broken: bool,
    // The steps after the quiet point.
    quietSteps: int,
    // The requests that waited at the quiet point.
    waitingAtQuiet: Set[int],
    // The callbacks that waited at the quiet point: each takes one step.
    backlog: int,
    seen: Set[Note],
  }

  type World = { m: Manager, e: Environment, a: Abstract }

  var m: Manager
  var e: Environment
  var a: Abstract

  // ---------------------------------------------------------------- functional layer

  pure def note(w: World, n: Note): World = { ...w, a: { ...w.a, seen: w.a.seen.union(Set(n)) } }

  /// `spawn(auth:)`. `ok` is whether `launchProcess` succeeds.
  pure def spawn(w: World, ok: bool): World = {
    val gen = w.m.generation + 1
    val w1 = { ...w, a: { ...w.a, restartsSpent: false } }
    if (ok)
      { ...w1,
        m: { ...w1.m, generation: gen, process: Some(gen), downAfterFailure: false, spawnedAuth: w1.e.auth },
        e: { ...w1.e, alive: w1.e.alive.union(Set(gen)) },
        a: { ...w1.a, knowsSession: false } }
    else
      note({ ...w1,
        m: { ...w1.m, generation: gen },
        e: if (USE_SPAWN_RETRY) { ...w1.e, spawnFailures: w1.e.spawnFailures.union(Set(gen)) } else w1.e },
        SpawnFailed)
  }

  /// `discardProcess()`: the old process gets its stdin closed and leaves later.
  pure def discardProcess(w: World): World =
    { ...w, m: { ...w.m, generation: w.m.generation + 1, process: None, downAfterFailure: false } }

  /// `send(_:)` returns whether a process is there.
  pure def canSend(m: Manager): bool = m.process != None

  /// `send` of a `session_start` frame.
  pure def sendSessionStartFrame(w: World): World =
    if (canSend(w.m)) { ...w, a: { ...w.a, knowsSession: true } } else w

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

  /// Give up every awaited request (`abandonAwaitedCards`, `closeRecording`).
  pure def giveUpAwaited(w: World): World = {
    val gone = w.m.awaitedCards
    if (gone.length() == 0) w
    else note({ ...w,
      m: { ...w.m, awaitedCards: List() },
      a: { ...w.a, status: gone.foldl(w.a.status, (st, id) => st.set(id, GivenUp)) } }, GaveUp)
  }

  /// `scheduleRestart(reason:)`.
  pure def scheduleRestart(w: World): World = {
    val down = { ...w, m: { ...w.m, downAfterFailure: true } }
    if (not(USE_BUDGET) or w.m.restartAttempts < MAX_RESTARTS)
      { ...down,
        m: { ...down.m, restartAttempts: w.m.restartAttempts + 1 },
        e: if (USE_BACKOFF) { ...w.e, backoffs: w.e.backoffs.union(Set(w.m.generation)) } else w.e }
    else note({ ...down, a: { ...down.a, restartsSpent: true } }, Exhausted)
  }

  /// `restart()`: spawn, then replay the live session.
  pure def restart(w: World, ok: bool): World = {
    val spawned = spawn(w, ok)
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

  // The guards of the callbacks and of the sidecar's cards: they still run
  // after the quiet point. `tick` fires only when none of them holds.

  /// The termination handler of generation `g` waits to run.
  pure def canTerminate(x: World, g: int): bool = x.e.terminations.contains(g)

  /// The spawn-failure task of generation `g` waits to run.
  pure def canSpawnFail(x: World, g: int): bool = x.e.spawnFailures.contains(g)

  /// The backoff timer of generation `g` can fire.
  pure def canBackoff(x: World, g: int): bool =
    x.e.backoffs.contains(g) and (x.a.quiet or x.m.generation < MAX_GENERATION)

  /// The card frame that answers `r` can come. The output handler drops a
  /// frame of an old generation. After the quiet point, only a running
  /// sidecar answers, and only if SIDECAR_ANSWERS.
  pure def canCardFrame(x: World, r: Request): bool = and {
    x.e.sidecarRequests.contains(r),
    r.gen == x.m.generation,
    x.a.quiet implies (SIDECAR_ANSWERS and x.e.alive.contains(r.gen)),
  }

  /// A callback or a card can come.
  pure def anyTaskCanRun(x: World): bool = or {
    x.e.terminations.exists(g => canTerminate(x, g)),
    x.e.spawnFailures.exists(g => canSpawnFail(x, g)),
    x.e.backoffs.exists(g => canBackoff(x, g)),
    x.e.sidecarRequests.exists(r => canCardFrame(x, r)),
  }

  /// No callback waits, and a sidecar runs, or its restart budget is spent,
  /// or the app wants no sidecar.
  pure def supervisorSettled(x: World): bool = and {
    x.e.terminations == Set(),
    x.e.spawnFailures == Set(),
    x.e.backoffs == Set(),
    or { not(x.a.wanted), running(x), x.a.restartsSpent },
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    m' = {
      process: None, generation: 0, restartAttempts: 0, downAfterFailure: false,
      lastSessionId: false, awaitedCards: List(), acceptsAutomaticCards: false,
      spawnedAuth: -1, started: false,
    },
    e' = {
      alive: Set(), terminations: Set(), spawnFailures: Set(), backoffs: Set(),
      auth: 0, sidecarRequests: Set(),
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
      restartsSpent: false,
      quiet: false,
      broken: false,
      quietSteps: 0,
      waitingAtQuiet: Set(),
      backlog: 0,
      seen: Set(),
    },
  }

  def world: World = { m: m, e: e, a: a }

  /// Take the next state. A step after the quiet point counts.
  action become(w: World): bool = all {
    m' = w.m,
    e' = w.e,
    a' = if (a.quiet) { ...w.a, quietSteps: w.a.quietSteps + 1 } else w.a,
  }

  /// `start()`, from `AppServices.start` at launch.
  action start(ok: bool): bool = all {
    not(a.quiet),
    not(m.started),
    m.process == None,
    // The launch comes before any session (see the header).
    m.generation == 0,
    not(m.lastSessionId),
    m.generation < MAX_GENERATION,
    become(note(spawn({ ...world, m: { ...m, started: true, restartAttempts: 0 }, a: { ...a, wanted: true } }, ok),
      Launched)),
  }

  /// `sendSessionStart(_:context:notes:)`, at Listen.
  action sendSessionStart(ok: bool): bool = {
    val w0 = { ...world,
      m: { ...m, lastSessionId: true, acceptsAutomaticCards: true },
      a: { ...a, sessionLive: true, recordingHasSession: true, wanted: true } }
    val replace = m.process == None or m.spawnedAuth != e.auth
    val replaced = {
      val d = failAwaitedIf(discardProcess(w0), USE_FAIL_ON_DISCARD)
      val authNote = if (m.process != None) note(d, AuthReplaced) else d
      spawn({ ...authNote, m: { ...authNote.m, restartAttempts: 0 } }, ok)
    }
    all {
      not(a.quiet),
      m.generation + 1 < MAX_GENERATION,
      become(
        if (replace) (if (replaced.m.process == None) replaced else sendSessionStartFrame(replaced))
        else sendSessionStartFrame(w0)),
    }
  }

  /// `sendSessionEnd()`.
  action sendSessionEnd: bool = all {
    not(a.quiet),
    m.lastSessionId,
    become(note({ ...world, m: { ...m, lastSessionId: false }, a: { ...a, sessionLive: false } }, SessionEnded)),
  }

  /// `closeRecording()`, when the recording window closes.
  action closeRecording: bool = all {
    not(a.quiet),
    become({ ...giveUpAwaited(world),
      m: { ...giveUpAwaited(world).m, acceptsAutomaticCards: false },
      a: { ...giveUpAwaited(world).a, recordingHasSession: false } }),
  }

  /// `abandonAwaitedCards()`, from Stop and Close.
  action abandonAwaitedCards: bool = all {
    not(a.quiet),
    m.awaitedCards.length() > 0,
    become(giveUpAwaited(world)),
  }

  /// `stop()`.
  action stop: bool = all {
    not(a.quiet),
    m.started,
    become(note(failAwaitedIf(discardProcess(
      { ...world, m: { ...m, lastSessionId: false }, a: { ...a, sessionLive: false, wanted: false } }),
      USE_FAIL_ON_DISCARD), Stopped)),
  }

  /// `sendQuery(_:)` (also `sendAction` and a new `sendSummariseLive`):
  /// `awaitCard` sends the request, or shows a failed card when no sidecar
  /// runs. Without USE_FAIL_UNSENT, a request that was not sent is lost
  /// with no card.
  action sendQuery: bool = {
    val id = a.nextRequest
    val w = { ...world, a: { ...a, nextRequest: id + 1 } }
    all {
      not(a.quiet),
      id <= MAX_REQUEST,
      become(
        if (canSend(m))
          { ...w,
            m: { ...w.m, awaitedCards: m.awaitedCards.append(id) },
            e: if (e.alive.contains(m.generation))
                 { ...e, sidecarRequests: e.sidecarRequests.union(Set({ gen: m.generation, id: id })) }
               else e }
        else if (USE_FAIL_UNSENT)
          note({ ...w, a: { ...w.a,
            status: a.status.set(id, FailedCard),
            cardsShown: a.cardsShown.set(id, 1) } }, NotSentFailed)
        else w),
    }
  }

  /// A `card` frame that answers a request. The output handler drops a frame
  /// of an old generation, so the action needs the current one.
  action cardFrame(r: Request): bool = {
    val w = { ...world, e: { ...e, sidecarRequests: e.sidecarRequests.exclude(Set(r)) } }
    all {
      canCardFrame(world, r),
      become(
        if (m.awaitedCards.indices().exists(i => m.awaitedCards[i] == r.id))
          note({ ...w,
            m: { ...m, awaitedCards: m.awaitedCards.select(id => id != r.id) },
            a: { ...a,
              status: a.status.set(r.id, Answered),
              cardsShown: a.cardsShown.set(r.id, a.cardsShown.get(r.id) + 1) } }, CardShown)
        else note(w, CardRefused)),
    }
  }

  /// A `card` frame with no request: an automatic card from the current sidecar.
  action autoCardFrame: bool = all {
    not(a.quiet),
    m.process != None,
    become(
      if (m.acceptsAutomaticCards)
        note({ ...world, a: { ...a, autoOutside: if (a.recordingHasSession) a.autoOutside else a.autoOutside + 1 } },
          AutoAccepted)
      else note(world, AutoRefused)),
  }

  /// `restartIfDown()`, from Resume.
  action restartIfDown(ok: bool): bool = all {
    not(a.quiet),
    m.generation < MAX_GENERATION,
    become(
      if (m.process == None and m.lastSessionId)
        note(restart({ ...world, m: { ...m, restartAttempts: 0 } }, ok), Resumed)
      else world),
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

  /// `handleTermination(_:generation:)`. `healthy` says whether the run was
  /// longer than the healthy-run window.
  action onTermination(g: int, healthy: bool): bool = {
    val w = { ...world, e: { ...e, terminations: e.terminations.exclude(Set(g)) } }
    val crashed = failAwaitedIf({ ...w, m: { ...m, process: None } }, USE_FAIL_ON_EXIT)
    val budget = if (healthy) note({ ...crashed, m: { ...crashed.m, restartAttempts: 0 } }, HealthyReset) else crashed
    all {
      canTerminate(world, g),
      become(
        if (g == m.generation) note(scheduleRestart(budget), Crashed)
        else note(w, StaleCallback)),
    }
  }

  /// `handleSpawnFailure(_:generation:)`.
  action onSpawnFailure(g: int): bool = {
    val w = { ...world, e: { ...e, spawnFailures: e.spawnFailures.exclude(Set(g)) } }
    all {
      canSpawnFail(world, g),
      become(
        if (g == m.generation) scheduleRestart({ ...w, m: { ...w.m, process: None } })
        else note(w, StaleCallback)),
    }
  }

  /// The backoff timer of `scheduleRestart` fires. After the quiet point,
  /// the spawn fails only when the environment is broken.
  action onBackoff(g: int, ok: bool): bool = {
    val w = { ...world, e: { ...e, backoffs: e.backoffs.exclude(Set(g)) } }
    val spawnOk = if (a.quiet) not(a.broken) else ok
    all {
      canBackoff(world, g),
      become(
        if (g == m.generation) note(restart(w, spawnOk), Restarted)
        else note(w, StaleCallback)),
    }
  }

  /// The quiet point: from here on the user and the outside world do
  /// nothing more (see the header). With `broken`, no spawn succeeds after
  /// it. The events record what was under way, for the observations.
  action goQuiet(broken: bool): bool = {
    val backlog = e.terminations.size() + e.spawnFailures.size() + e.backoffs.size()
    val x = { ...world, a: { ...a,
      quiet: true, broken: broken, quietSteps: 0, waitingAtQuiet: waiting(world), backlog: backlog } }
    all {
      not(a.quiet),
      become(if (a.wanted and not(running(world)) and not(a.restartsSpent)) note(x, QuietDown) else x),
    }
  }

  /// Time passes, after the quiet point, when no callback and no card can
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
    nondet terminated = orNone(e.terminations.filter(g => canTerminate(world, g))).oneOf()
    nondet failedSpawn = orNone(e.spawnFailures.filter(g => canSpawnFail(world, g))).oneOf()
    nondet backoff = orNone(e.backoffs.filter(g => canBackoff(world, g))).oneOf()
    nondet req = (
      val answerable = e.sidecarRequests.filter(r => canCardFrame(world, r))
      if (answerable == Set()) Set({ gen: -1, id: -1 }) else answerable).oneOf()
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
      cardFrame(req),
      autoCardFrame,
      restartIfDown(ok),
      changeAuth,
      processExits(exiting),
      onTermination(terminated, healthy),
      onSpawnFailure(failedSpawn),
      onBackoff(backoff, ok),
      all { quietPick == 1, goQuiet(broken) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def waitingIds: Set[int] = waiting(world)

  /// Representation: the process is the newest generation; a failure status
  /// needs a missing process; the awaited ids are distinct and sent.
  invariant managerConsistent: bool = and {
    match m.process {
      | Some(g) => g == m.generation
      | None => true
    },
    m.downAfterFailure implies m.process == None,
    m.awaitedCards.indices().forall(i => m.awaitedCards[i] < a.nextRequest
      and m.awaitedCards.indices().forall(j => i < j implies m.awaitedCards[i] < m.awaitedCards[j])),
    0 <= m.restartAttempts and m.restartAttempts <= MAX_RESTARTS,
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

  /// At most one backoff timer can restart the sidecar: the others are stale.
  invariant oneLiveBackoff: bool = e.backoffs.filter(g => g == m.generation).size() <= 1

  /// No automatic card enters a recording that has no session.
  invariant noAutomaticCardOutsideASession: bool = a.autoOutside == 0

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet
  /// point, plus one step for each callback that waited at it.
  def settleDue: bool = a.quiet and a.quietSteps >= SETTLE_STEPS + a.backlog

  /// `#lost-requests-fail`, `#close-awaited-cards`: each request that waited
  /// at the quiet point got its card, or a failed card.
  invariant requestsSettleInTime: bool = settleDue implies waitingIds == Set()

  /// `#sidecar-crash`: no callback waits, and a sidecar runs, or its restart
  /// budget is spent, or the app wants no sidecar.
  invariant supervisorSettlesInTime: bool = settleDue implies supervisorSettled(world)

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
}

/// The instance that `quint run` uses for the safety invariants. It never
/// goes quiet.
module SidecarSupervisorSmall {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).*
}

/// The instance of the liveness invariants: runs go quiet, often early, so
/// that most of them reach the bound.
module SidecarSupervisorLive {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
}

/// Counterexample demo: a crash does not fail the awaited requests.
module SidecarSupervisorNoFailOnExit {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = false, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a stop or a replacement does not fail the awaited requests.
module SidecarSupervisorNoFailOnDiscard {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = false, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a request sent while no sidecar runs is lost (before #161).
module SidecarSupervisorNoFailUnsent {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = false,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a failed spawn schedules no restart (before #63).
module SidecarSupervisorNoSpawnRetry {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = false, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: a crash schedules no backoff timer.
module SidecarSupervisorNoBackoff {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = false, USE_BUDGET = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo: no restart budget. A sidecar that cannot start is
/// restarted with no end.
module SidecarSupervisorNoBudget {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = false, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

/// Counterexample demo of the assumption: a running sidecar that sends no
/// card. The app has no timeout of its own, so the request never settles.
module SidecarSupervisorSilent {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = false,
    QUIET_ODDS = 2, SETTLE_STEPS = 5).*
}

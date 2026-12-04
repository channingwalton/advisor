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
 * session (`AppServices.start`). Request ids are fresh (UUIDs).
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
  /// The highest generation (keeps the runs small).
  const MAX_GENERATION: int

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
    if (ok)
      { ...w,
        m: { ...w.m, generation: gen, process: Some(gen), downAfterFailure: false, spawnedAuth: w.e.auth },
        e: { ...w.e, alive: w.e.alive.union(Set(gen)) },
        a: { ...w.a, knowsSession: false } }
    else
      note({ ...w,
        m: { ...w.m, generation: gen },
        e: { ...w.e, spawnFailures: w.e.spawnFailures.union(Set(gen)) } }, SpawnFailed)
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
    if (w.m.restartAttempts < MAX_RESTARTS)
      { ...down,
        m: { ...down.m, restartAttempts: w.m.restartAttempts + 1 },
        e: { ...w.e, backoffs: w.e.backoffs.union(Set(w.m.generation)) } }
    else note(down, Exhausted)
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
      seen: Set(),
    },
  }

  def world: World = { m: m, e: e, a: a }

  action become(w: World): bool = all {
    m' = w.m,
    e' = w.e,
    a' = w.a,
  }

  /// `start()`, from `AppServices.start` at launch.
  action start(ok: bool): bool = all {
    not(m.started),
    m.process == None,
    // The launch comes before any session (see the header).
    m.generation == 0,
    not(m.lastSessionId),
    m.generation < MAX_GENERATION,
    become(note(spawn({ ...world, m: { ...m, started: true, restartAttempts: 0 } }, ok), Launched)),
  }

  /// `sendSessionStart(_:context:notes:)`, at Listen.
  action sendSessionStart(ok: bool): bool = {
    val w0 = { ...world,
      m: { ...m, lastSessionId: true, acceptsAutomaticCards: true },
      a: { ...a, sessionLive: true, recordingHasSession: true } }
    val replace = m.process == None or m.spawnedAuth != e.auth
    val replaced = {
      val d = failAwaitedCards(discardProcess(w0))
      val authNote = if (m.process != None) note(d, AuthReplaced) else d
      spawn({ ...authNote, m: { ...authNote.m, restartAttempts: 0 } }, ok)
    }
    all {
      m.generation + 1 < MAX_GENERATION,
      become(
        if (replace) (if (replaced.m.process == None) replaced else sendSessionStartFrame(replaced))
        else sendSessionStartFrame(w0)),
    }
  }

  /// `sendSessionEnd()`.
  action sendSessionEnd: bool = all {
    m.lastSessionId,
    become(note({ ...world, m: { ...m, lastSessionId: false }, a: { ...a, sessionLive: false } }, SessionEnded)),
  }

  /// `closeRecording()`, when the recording window closes.
  action closeRecording: bool =
    become({ ...giveUpAwaited(world),
      m: { ...giveUpAwaited(world).m, acceptsAutomaticCards: false },
      a: { ...giveUpAwaited(world).a, recordingHasSession: false } })

  /// `abandonAwaitedCards()`, from Stop and Close.
  action abandonAwaitedCards: bool = all {
    m.awaitedCards.length() > 0,
    become(giveUpAwaited(world)),
  }

  /// `stop()`.
  action stop: bool = all {
    m.started,
    become(note(failAwaitedCards(discardProcess(
      { ...world, m: { ...m, lastSessionId: false }, a: { ...a, sessionLive: false } })), Stopped)),
  }

  /// `sendQuery(_:)` (also `sendAction` and a new `sendSummariseLive`):
  /// `awaitCard` sends the request, or shows a failed card when no sidecar runs.
  action sendQuery: bool = {
    val id = a.nextRequest
    val w = { ...world, a: { ...a, nextRequest: id + 1 } }
    all {
      id <= MAX_REQUEST,
      become(
        if (canSend(m))
          { ...w,
            m: { ...w.m, awaitedCards: m.awaitedCards.append(id) },
            e: if (e.alive.contains(m.generation))
                 { ...e, sidecarRequests: e.sidecarRequests.union(Set({ gen: m.generation, id: id })) }
               else e }
        else note({ ...w, a: { ...w.a,
            status: a.status.set(id, FailedCard),
            cardsShown: a.cardsShown.set(id, 1) } }, NotSentFailed)),
    }
  }

  /// A `card` frame that answers a request. The output handler drops a frame
  /// of an old generation, so the action needs the current one.
  action cardFrame(r: Request): bool = {
    val w = { ...world, e: { ...e, sidecarRequests: e.sidecarRequests.exclude(Set(r)) } }
    all {
      e.sidecarRequests.contains(r),
      r.gen == m.generation,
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
    m.process != None,
    become(
      if (m.acceptsAutomaticCards)
        note({ ...world, a: { ...a, autoOutside: if (a.recordingHasSession) a.autoOutside else a.autoOutside + 1 } },
          AutoAccepted)
      else note(world, AutoRefused)),
  }

  /// `restartIfDown()`, from Resume.
  action restartIfDown(ok: bool): bool = all {
    m.generation < MAX_GENERATION,
    become(
      if (m.process == None and m.lastSessionId)
        note(restart({ ...world, m: { ...m, restartAttempts: 0 } }, ok), Resumed)
      else world),
  }

  /// The user changes the authentication setting.
  action changeAuth: bool = become({ ...world, e: { ...e, auth: 1 - e.auth } })

  /// A sidecar process ends: a crash of the current one, or the exit of a
  /// discarded one. Its termination handler waits on the main queue.
  action processExits(g: int): bool = all {
    e.alive.contains(g),
    become({ ...world, e: { ...e,
      alive: e.alive.exclude(Set(g)),
      terminations: e.terminations.union(Set(g)) } }),
  }

  /// `handleTermination(_:generation:)`. `healthy` says whether the run was
  /// longer than the healthy-run window.
  action onTermination(g: int, healthy: bool): bool = {
    val w = { ...world, e: { ...e, terminations: e.terminations.exclude(Set(g)) } }
    val crashed = failAwaitedCards({ ...w, m: { ...m, process: None } })
    val budget = if (healthy) note({ ...crashed, m: { ...crashed.m, restartAttempts: 0 } }, HealthyReset) else crashed
    all {
      e.terminations.contains(g),
      become(
        if (g == m.generation) note(scheduleRestart(budget), Crashed)
        else note(w, StaleCallback)),
    }
  }

  /// `handleSpawnFailure(_:generation:)`.
  action onSpawnFailure(g: int): bool = {
    val w = { ...world, e: { ...e, spawnFailures: e.spawnFailures.exclude(Set(g)) } }
    all {
      e.spawnFailures.contains(g),
      become(
        if (g == m.generation) scheduleRestart({ ...w, m: { ...w.m, process: None } })
        else note(w, StaleCallback)),
    }
  }

  /// The backoff timer of `scheduleRestart` fires.
  action onBackoff(g: int, ok: bool): bool = {
    val w = { ...world, e: { ...e, backoffs: e.backoffs.exclude(Set(g)) } }
    all {
      e.backoffs.contains(g),
      m.generation < MAX_GENERATION,
      become(
        if (g == m.generation) note(restart(w, ok), Restarted)
        else note(w, StaleCallback)),
    }
  }

  action step = {
    nondet ok = Set(true, true, false).oneOf()
    nondet healthy = Set(true, false).oneOf()
    // Each callback picks from the generations that wait for it, or -1 (no action).
    nondet exiting = orNone(e.alive).oneOf()
    nondet terminated = orNone(e.terminations).oneOf()
    nondet failedSpawn = orNone(e.spawnFailures).oneOf()
    nondet backoff = orNone(e.backoffs).oneOf()
    nondet req = (if (e.sidecarRequests == Set()) Set({ gen: -1, id: -1 }) else e.sidecarRequests).oneOf()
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
    }
  }

  // ---------------------------------------------------------------- invariants

  def waitingIds: Set[int] = allIds(MAX_REQUEST).filter(id => id < a.nextRequest and a.status.get(id) == Waiting)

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

/// The instance that `quint run` uses.
module SidecarSupervisorSmall {
  import SidecarSupervisor(MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12).*
}

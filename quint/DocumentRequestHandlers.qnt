// -*- mode: Bluespec; -*-
/**
 * The main-actor registry for saved-document requests (Sessions Ask,
 * Summarise, Research, Reply).
 *
 * Source: App/Sources/Advisor/SidecarManager.swift (`DocumentRequestHandlers`)
 *
 * The code state is the private dictionary `handlers`. A handler is a
 * closure, so the spec gives it the identity of its request id, and models
 * the dictionary as the set of its keys. `count` is the size of that set.
 *
 * The abstract model is, for each request that was registered, its status
 * and the frames that its handler got. The design rules: a handler gets no
 * frame after a terminal state (done, failed, cancelled); a removed handler
 * gets no more frames; `failAll` gives each open request one failed frame
 * with the reason, and clears the registry.
 *
 * Request ids are fresh: `register` takes the next id. The app makes each id
 * a UUID, so it never registers an id twice. Left out: a second `register`
 * of an id that is open, which would drop the first handler without a frame.
 * `receive`, `remove` and `failAll` can name any id, also an unknown one.
 *
 * Bounded liveness (issue #170; see README.md). The registry itself starts
 * nothing: a request ends when its terminal frame comes, or when `failAll`
 * runs. At the quiet point (`goQuiet`), the user sends and discards no
 * request, and no streamed text comes. With `down`, the sidecar's process
 * ended: no frame comes again, and SidecarManager calls `failAll` (at a
 * crash, a failed spawn, a stop and a replacement). Without it, the sidecar
 * sends the last frame of each request that it got (OneShotLanes.qnt,
 * `requestsSettleInTime`). `tick` (time passes) fires only when none of these
 * can come. Then within SETTLE_STEPS steps each request has a terminal status
 * (`requestsSettleInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 4 steps, and SETTLE_STEPS = 6 adds a margin.
 * Each instance without one of these is a counterexample demo:
 * - USE_FAIL_ALL = false removes the calls of `failAll`: the requests of a
 *   sidecar that ended wait for ever.
 * - SIDECAR_ANSWERS = false takes out the assumption on the sidecar. The app
 *   has no timeout of its own for a document request.
 *
 * Left out: the bodies of the frames, other than which value they carry, and
 * the effect of a handler on the Sessions view.
 */
module DocumentRequestHandlers {
  /// The bodies that the sidecar can send.
  const BODIES: Set[str]
  /// The reasons that `failAll` can give.
  const REASONS: Set[str]
  /// The highest request id (keeps the runs small).
  const MAX_ID: int
  /// true models the calls of `failAll` when the sidecar's process ends.
  const USE_FAIL_ALL: bool
  /// The assumption that a running sidecar answers each request.
  const SIDECAR_ANSWERS: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariant: the steps after the quiet point.
  const SETTLE_STEPS: int

  type Status = Open | Answered | Removed | FailedAll

  type Frame = { body: str, state: str }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // The sidecar's process ended at the quiet point.
    down: bool,
    // The steps after the quiet point.
    steps: int,
    // How many requests were open at the quiet point.
    open: int,
  }

  /// The keys of `handlers`.
  var handlers: Set[int]
  /// The id that the next `register` takes.
  var nextId: int
  /// The status of each registered request (abstract model).
  var status: int -> Status
  /// The frames that each request's handler got, in order (abstract model).
  var delivered: int -> List[Frame]
  /// The ids of the `receive` calls that found no handler (for the observations).
  var ignored: Set[int]
  var quiet: Quiet

  pure val STATES: Set[str] = Set("streaming", "done", "failed", "cancelled")

  // ---------------------------------------------------------------- functional layer

  pure def isTerminal(state: str): bool =
    state == "done" or state == "failed" or state == "cancelled"

  pure def canRegister(fresh: int, maxId: int): bool = fresh <= maxId

  /// `register(_:handler:)`
  pure def applyRegister(hs: Set[int], id: int): Set[int] = hs.union(Set(id))

  /// `remove(_:)`
  pure def applyRemove(hs: Set[int], id: int): Set[int] = hs.exclude(Set(id))

  /// `receive(id:body:state:)`: a terminal frame removes the handler before the call.
  pure def applyReceive(hs: Set[int], id: int, state: str): Set[int] =
    if (hs.contains(id) and isTerminal(state)) hs.exclude(Set(id)) else hs

  /// Whether `receive` calls a handler.
  pure def receiveCalls(hs: Set[int], id: int): bool = hs.contains(id)

  /// The abstraction function: the open requests.
  pure def openRequests(st: int -> Status): Set[int] = st.keys().filter(id => st.get(id) == Open)

  // ---------------------------------------------------------------- state machine

  action init = all {
    handlers' = Set(),
    nextId' = 0,
    status' = Map(),
    delivered' = Map(),
    ignored' = Set(),
    quiet' = { on: false, down: false, steps: 0, open: 0 },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point. `tick`
  // fires only when none of them holds.

  /// A frame can come for `id`. After the quiet point, only the terminal
  /// frame of an open request, from a running sidecar.
  def canReceive(id: int, state: str): bool =
    quiet.on implies and {
      SIDECAR_ANSWERS,
      not(quiet.down),
      handlers.contains(id),
      isTerminal(state),
    }

  /// `failAll` can run. After the quiet point, once, when the process ended.
  def canFailAll: bool = quiet.on implies (USE_FAIL_ALL and quiet.down and handlers != Set())

  def anyTaskCanRun: bool = canFailAll or handlers.exists(id => canReceive(id, "done"))

  action register: bool = all {
    outside,
    canRegister(nextId, MAX_ID),
    handlers' = applyRegister(handlers, nextId),
    nextId' = nextId + 1,
    status' = status.put(nextId, Open),
    delivered' = delivered.put(nextId, List()),
    ignored' = ignored,
  }

  action remove(id: int): bool = all {
    outside,
    handlers' = applyRemove(handlers, id),
    nextId' = nextId,
    status' = if (handlers.contains(id)) status.put(id, Removed) else status,
    delivered' = delivered,
    ignored' = ignored,
  }

  action receive(id: int, body: str, state: str): bool = all {
    canReceive(id, state),
    countStep,
    handlers' = applyReceive(handlers, id, state),
    nextId' = nextId,
    status' = if (handlers.contains(id) and isTerminal(state)) status.put(id, Answered) else status,
    delivered' =
      if (receiveCalls(handlers, id)) delivered.put(id, delivered.get(id).append({ body: body, state: state }))
      else delivered,
    ignored' = if (receiveCalls(handlers, id)) ignored else ignored.union(Set(id)),
  }

  action failAll(reason: str): bool = all {
    canFailAll,
    countStep,
    handlers' = Set(),
    nextId' = nextId,
    status' = status.keys().mapBy(id => if (handlers.contains(id)) FailedAll else status.get(id)),
    delivered' = delivered.keys().mapBy(id =>
      if (handlers.contains(id)) delivered.get(id).append({ body: reason, state: "failed" })
      else delivered.get(id)),
    ignored' = ignored,
  }

  action sameRegistry: bool = all {
    handlers' = handlers,
    nextId' = nextId,
    status' = status,
    delivered' = delivered,
    ignored' = ignored,
  }

  /// The quiet point: from here on the user does nothing new, and no
  /// streamed text comes. With `down`, the sidecar's process ended.
  action goQuiet(down: bool): bool = all {
    not(quiet.on),
    quiet' = { on: true, down: down, steps: 0, open: handlers.size() },
    sameRegistry,
  }

  /// Time passes, after the quiet point, when no reaction can run. A hang
  /// makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    sameRegistry,
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet down = Set(true, false).oneOf()
    nondet body = BODIES.oneOf()
    nondet reason = REASONS.oneOf()
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet state = STATES.oneOf()
    nondet id = 0.to(nextId).oneOf()
    any {
      register,
      remove(id),
      receive(id, body, state),
      failAll(reason),
      all { quietPick == 1, goQuiet(down) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Representation: every handler belongs to a registered id.
  invariant handlersRegistered: bool = handlers.forall(id => 0 <= id and id < nextId)

  /// Refinement: the registry holds exactly the open requests.
  invariant handlersAreOpen: bool = handlers == openRequests(status)

  /// No frame after a terminal state, and at most one terminal frame.
  invariant noFrameAfterTerminal: bool =
    delivered.keys().forall(id => {
      val fs = delivered.get(id)
      fs.indices().forall(i => isTerminal(fs[i].state) implies i == fs.length() - 1)
    })

  /// A request ends as its frames say: an answered request has a terminal
  /// frame last, a failed one has the failed frame of `failAll` last, and an
  /// open or removed one has no terminal frame.
  invariant statusAgreesWithFrames: bool =
    status.keys().forall(id => {
      val fs = delivered.get(id)
      val endsTerminal = fs.length() > 0 and isTerminal(fs[fs.length() - 1].state)
      match status.get(id) {
        | Open => not(endsTerminal)
        | Removed => not(endsTerminal)
        | Answered => endsTerminal
        | FailedAll => endsTerminal and fs[fs.length() - 1].state == "failed"
            and REASONS.contains(fs[fs.length() - 1].body)
      }
    })

  /// The liveness invariant holds from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// Each request reaches a terminal status: its handler gets a last frame,
  /// or the user discarded it.
  invariant requestsSettleInTime: bool = settleDue implies openRequests(status) == Set()

  // ---------------------------------------------------------------- observations

  observation registered: bool = nextId > 0
  observation streamed: bool = delivered.keys().exists(id => delivered.get(id).length() > 0
    and delivered.get(id)[0].state == "streaming")
  observation answered: bool = status.keys().exists(id => status.get(id) == Answered)
  observation removedOpen: bool = status.keys().exists(id => status.get(id) == Removed)
  observation failedAll: bool = status.keys().exists(id => status.get(id) == FailedAll)
  /// `failAll` failed two requests at once.
  observation failedTwo: bool = status.keys().filter(id => status.get(id) == FailedAll).size() >= 2
  /// A frame came for a request that was answered, removed or failed, and reached nothing.
  observation lateFrameDropped: bool = ignored.exists(id => status.keys().contains(id))
}

/// The instance that `quint run` uses.
module DocumentRequestHandlersSmall {
  import DocumentRequestHandlers(
    BODIES = Set("partial", "answer"),
    REASONS = Set("sidecar crashed", "sidecar stopped"),
    MAX_ID = 4,
    USE_FAIL_ALL = true, SIDECAR_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 6,
  ).*
}

/// The instance of the liveness invariant: runs go quiet, and most of them
/// reach the bound.
module DocumentRequestHandlersLive {
  import DocumentRequestHandlers(
    BODIES = Set("partial", "answer"),
    REASONS = Set("sidecar crashed", "sidecar stopped"),
    MAX_ID = 4,
    USE_FAIL_ALL = true, SIDECAR_ANSWERS = true, QUIET_ODDS = 10, SETTLE_STEPS = 6,
  ).*

  /// Requests were open when the sidecar's process ended, and each one failed.
  observation openRequestsFailed: bool = quiet.down and quiet.open > 0 and settleDue
  /// Two requests were open at the quiet point, and the sidecar ended both.
  observation openRequestsAnswered: bool = not(quiet.down) and quiet.open >= 2 and settleDue
}

/// Counterexample demo: nothing fails the open requests when the sidecar ends.
module DocumentRequestHandlersNoFailAll {
  import DocumentRequestHandlers(
    BODIES = Set("partial", "answer"),
    REASONS = Set("sidecar crashed", "sidecar stopped"),
    MAX_ID = 4,
    USE_FAIL_ALL = false, SIDECAR_ANSWERS = true, QUIET_ODDS = 10, SETTLE_STEPS = 6,
  ).*
}

/// Counterexample demo: a running sidecar that does not answer. The request
/// waits for ever.
module DocumentRequestHandlersSilent {
  import DocumentRequestHandlers(
    BODIES = Set("partial", "answer"),
    REASONS = Set("sidecar crashed", "sidecar stopped"),
    MAX_ID = 4,
    USE_FAIL_ALL = true, SIDECAR_ANSWERS = false, QUIET_ODDS = 10, SETTLE_STEPS = 6,
  ).*
}

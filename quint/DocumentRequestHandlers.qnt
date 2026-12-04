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

  type Status = Open | Answered | Removed | FailedAll

  type Frame = { body: str, state: str }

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
  }

  action register: bool = all {
    canRegister(nextId, MAX_ID),
    handlers' = applyRegister(handlers, nextId),
    nextId' = nextId + 1,
    status' = status.put(nextId, Open),
    delivered' = delivered.put(nextId, List()),
    ignored' = ignored,
  }

  action remove(id: int): bool = all {
    handlers' = applyRemove(handlers, id),
    nextId' = nextId,
    status' = if (handlers.contains(id)) status.put(id, Removed) else status,
    delivered' = delivered,
    ignored' = ignored,
  }

  action receive(id: int, body: str, state: str): bool = all {
    handlers' = applyReceive(handlers, id, state),
    nextId' = nextId,
    status' = if (handlers.contains(id) and isTerminal(state)) status.put(id, Answered) else status,
    delivered' =
      if (receiveCalls(handlers, id)) delivered.put(id, delivered.get(id).append({ body: body, state: state }))
      else delivered,
    ignored' = if (receiveCalls(handlers, id)) ignored else ignored.union(Set(id)),
  }

  action failAll(reason: str): bool = all {
    handlers' = Set(),
    nextId' = nextId,
    status' = status.keys().mapBy(id => if (handlers.contains(id)) FailedAll else status.get(id)),
    delivered' = delivered.keys().mapBy(id =>
      if (handlers.contains(id)) delivered.get(id).append({ body: reason, state: "failed" })
      else delivered.get(id)),
    ignored' = ignored,
  }

  action step = {
    nondet id = 0.to(nextId).oneOf()
    nondet body = BODIES.oneOf()
    nondet state = STATES.oneOf()
    nondet reason = REASONS.oneOf()
    any {
      register,
      remove(id),
      receive(id, body, state),
      failAll(reason),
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
  ).*
}

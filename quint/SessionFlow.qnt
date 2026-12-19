// -*- mode: Bluespec; -*-
/**
 * One recording window from the user's side, through the app and the sidecar
 * and back: Listen, a question, its card, a follow-up in the card, Stop and
 * Resume, the close, and a crash of the sidecar. The other specs each check
 * one component and assume what its neighbours do. This one is small in each
 * component, and checks that they fit together.
 *
 * Source, in the app: TranscriptView.swift (`submitQuery`, `onReply`,
 * `stopRecording`, `resumeRecording`, `onCancelCard`, `onDeleteCard`),
 * AppServices.swift (`stopAgents`, `endRecording`, `finishClose`), and
 * SidecarManager.swift (`submitReply`, `Card.apply`, `Card.cancel`, `acceptsCard`,
 * `awaitCard`, `handleTermination`, `restart`, `sendSessionStart`). In the
 * sidecar: main.ts (`handle`), lanes.ts (`runCard`, `QueryLanes`), oneShot.ts
 * (`reply`), guardedRun.ts and cancel.ts.
 *
 * The app's state is `app`: the session, the requests that await a card, and
 * the cards. The sidecar's state is `side`: its session, the runs, and
 * `cancelledCards`. Two channels join them, and each keeps its order, as the
 * pipes do. A question (an Ask or a follow-up) is a number, and the body of a
 * card is the list of the questions that it answers (`thread`). A follow-up
 * carries the body of its card, and the sidecar puts the new answer after it.
 *
 * Stop only pauses the capture: it sends nothing to the sidecar, and the
 * answers still come. Resume sends nothing either, unless the sidecar is down.
 * The close (`stopAndClose`, then `finishClose`) is what gives up the agent
 * work.
 *
 * A crash has two steps: the process ends (`crash`), then the app sees it
 * (`seeCrash`). Until then, the app still receives the frames that the
 * process sent, and its own messages are lost.
 *
 * Nothing waits for ever (`nothingWaitsForEver`): when no reaction can run,
 * no request waits and no card researches. A reaction is the delivery of a
 * message, the end of a run, the app's handling of a crash, or a restart. No
 * quiet point is needed, as in the other specs: without the user, each
 * reaction uses up a message, a run or a crash, so the reactions come to an
 * end.
 *
 * Each guard is a constant, and each instance without one is a counterexample
 * demo:
 * - USE_TIMEOUT = false: a hung agent never ends its run.
 * - USE_REQUEST_CHECK = false: the app takes a card that no request awaits.
 * - USE_FAIL_AWAITED = false: a crash drops the requests that await a card,
 *   and no card says so.
 * - USE_FAIL_RESEARCHING = false: a crash does not fail the cards that
 *   research (the code before #49).
 * - USE_SESSION_REPLAY = false: a restarted sidecar does not get the session.
 * - USE_LOCAL_CANCEL = false: a stream frame changes a card that the close
 *   cancelled (the code before 2026-12-08).
 * - USE_REPLY_LOCK = false: a card takes a follow-up while it answers one.
 * - USE_PROCESS_CHECK = false: a frame that the app read from the pipe reaches
 *   the main queue after the termination handler. Until the restart, its
 *   generation is still the current one, so a stream frame makes a failed card
 *   research again, and nothing ends it.
 * - USE_REPLY_ID = false: a follow-up reuses the original card id. A late
 *   Skip acknowledgement ends the reply in the app alone, so a second reply
 *   can replace its answer or the card can reopen during close.
 *
 * The app keeps the original card key and routes updates and cancellations
 * by the current run id. The sidecar echoes that opaque id. A fresh reply id
 * is the negative of its question number here, distinct from sidecar ids
 * and from failed Asks. No assumption bounds the delay of a Skip.
 * AwaitedCardsTests exercises these schedules through SidecarManager.
 * The two processes have separate schedulers, so we check selected histories
 * at the boundary instead of replaying this whole model.
 *
 * Left out: the audio and the transcript, the automatic cards
 * (AutoPipeline.qnt), the summary, the right-click actions (they run as an
 * Ask does), the Sessions browser, the throttle (CardFrames.qnt), and the
 * restart budget and the failed spawns (SidecarSupervisor.qnt).
 */
module SessionFlow {
  /// The most questions, crashes and windows in one run.
  const MAX_QUESTIONS: int
  const MAX_CRASHES: int
  const MAX_WINDOWS: int
  /// The most queries, and the most replies, that run at the same time.
  const QUERY_CAP: int
  const REPLY_CAP: int
  /// The session ends a run at its timeout.
  const USE_TIMEOUT: bool
  /// `acceptsCard`: a card must answer a request that awaits it.
  const USE_REQUEST_CHECK: bool
  /// `failAwaitedCards` at a crash.
  const USE_FAIL_AWAITED: bool
  /// `failResearchingCards` at a crash.
  const USE_FAIL_RESEARCHING: bool
  /// `restart` sends the session again.
  const USE_SESSION_REPLAY: bool
  /// `cancelledLocally` in `Card.apply`.
  const USE_LOCAL_CANCEL: bool
  /// The view and the send path both reject overlapping replies.
  const USE_REPLY_LOCK: bool
  /// The app drops a frame that comes after the crash of its sidecar.
  const USE_PROCESS_CHECK: bool
  /// A new wire id separates the reply from earlier turns of the same card.
  const USE_REPLY_ID: bool

  type CardState = Researching | ADone | AFailed | ACancelled

  type Card = {
    runId: int,
    state: CardState,
    // The questions in the body.
    thread: List[int],
    // `settledBody`: the questions of the last finished answer; empty for nil.
    settled: List[int],
    replying: bool,
    cancelledLocally: bool,
  }

  type FrameState = Pending | Streaming | Done | Failed | Cancelled

  /// `Open` is a `card` frame for a request; `Update` is a `card_update`.
  type Frame = { open: bool, card: int, state: FrameState, thread: List[int] }

  type Message =
    | SessionStart(int)
    | SessionEnd
    | Query(int)
    | Reply({ card: int, base: List[int], question: int })
    | Cancel(int)

  type Run = { card: int, thread: List[int], isReply: bool }

  type Capture = Idle | Listening | Stopped

  type App = {
    capture: Capture,
    // `lastSessionId`; 0 for nil.
    session: int,
    // The close runs: the controls are locked.
    closing: bool,
    // A sidecar process is set.
    up: bool,
    awaited: Set[int],
    cards: int -> Card,
  }

  type Side = {
    // The process runs.
    alive: bool,
    session: int,
    runs: Set[Run],
    cancelledCards: Set[int],
  }

  /// What the design rules need.
  type Model = {
    questions: int,
    sessions: int,
    windows: int,
    crashes: int,
    cardIds: int,
    // The card, the window and the session of each question.
    home: int -> int,
    windowOf: int -> int,
    sessionOf: int -> int,
    // The questions that an Ask sent (not the follow-ups).
    asks: Set[int],
    // The cards that the user deleted.
    deleted: Set[int],
    // A finished answer replaced another one that it does not hold.
    lostAnswer: bool,
    // The sidecar took a question in another session than the app's.
    wrongSession: bool,
  }

  type Event =
    | FollowUpAnswered | FollowUpCutOff | RefusedCard | QuerySkipped | LateFrame | LateCancel | OldSkipDropped | OverCap
    | AnsweredWhileStopped | ResumeRestarted | StreamAfterClose | AskedBeforeListen

  var app: App
  var side: Side
  var toSidecar: List[Message]
  var toApp: List[Frame]
  var model: Model
  var seen: Set[Event]

  // ---------------------------------------------------------------- functional layer

  pure def last(l: List[int]): int = l[l.length() - 1]

  pure def has(l: List[int], x: int): bool = l.select(y => y == x).length() > 0

  pure def without(m: int -> Card, id: int): int -> Card = m.keys().exclude(Set(id)).mapBy(k => m.get(k))

  /// The end of a follow-up that gave no answer: the last answer stands.
  pure def giveUp(c: Card, otherwise: CardState): Card =
    if (c.settled.length() > 0) { ...c, state: ADone, thread: c.settled, replying: false }
    else { ...c, state: otherwise, replying: false }

  /// `Card.apply` for a frame of the sidecar.
  pure def applyFrame(c0: Card, f: Frame): Card = {
    val streams = f.state == Pending or f.state == Streaming
    if (c0.cancelledLocally and streams) c0
    else {
      val c = if (streams) c0 else { ...c0, cancelledLocally: false }
      match f.state {
        | Pending => { ...c, state: Researching, thread: f.thread }
        | Streaming => { ...c, state: Researching, thread: f.thread }
        | Done => { ...c, state: ADone, thread: f.thread, settled: f.thread, replying: false }
        | Failed => { ...c, state: AFailed, thread: f.thread, replying: false }
        | Cancelled => giveUp(c, ACancelled)
      }
    }
  }

  /// `openCard`.
  pure def opened(f: Frame): Card = {
    runId: f.card, state: if (f.state == Failed) AFailed else Researching,
    thread: f.thread, settled: List(), replying: false, cancelledLocally: false,
  }

  /// `failResearchingCards`.
  pure def failResearching(cards: int -> Card): int -> Card =
    cards.keys().mapBy(id => {
      val c = cards.get(id)
      if (USE_FAIL_RESEARCHING and c.state == Researching) { ...giveUp(c, AFailed), cancelledLocally: false } else c
    })

  /// A request that no sidecar answers shows as a failed card. The model gives
  /// it the negative of the question's number: the card has the request's id.
  pure def failedCards(cards: int -> Card, lost: Set[int]): int -> Card =
    lost.fold(cards, (m, q) => m.put(-q, {
      runId: -q, state: AFailed, thread: [q], settled: List(), replying: false, cancelledLocally: false,
    }))

  pure def homes(m: int -> int, lost: Set[int]): int -> int = lost.fold(m, (h, q) => h.put(q, -q))

  /// The card of a cancel; 0 for the other messages.
  pure def cancelOf(m: Message): int = match m { | Cancel(c) => c | _ => 0 }

  // ---------------------------------------------------------------- guards

  /// The cards that research in the app.
  def researching: Set[int] = app.cards.keys().filter(id => app.cards.get(id).state == Researching)

  /// The message goes to the process, also when it ended and the app does not
  /// know that yet (`seeCrash` then drops it).
  def sends(ms: List[Message]): List[Message] = if (app.up) toSidecar.concat(ms) else toSidecar

  /// The app accepts input: no close runs.
  def open: bool = not(app.closing)

  def canAsk: bool = open and model.questions < MAX_QUESTIONS

  /// The reply field shows on a done card that does not reply.
  def canFollowUp(id: int): bool = and {
    canAsk,
    app.up,
    app.cards.keys().contains(id),
    {
      val c = app.cards.get(id)
      or {
        c.state == ADone and not(c.replying),
        not(USE_REPLY_LOCK) and c.replying,
      }
    },
  }

  /// "Skip this card" shows while a card researches, but not for a follow-up.
  def canSkip(id: int): bool = and {
    open,
    app.cards.keys().contains(id),
    app.cards.get(id).state == Researching,
    not(app.cards.get(id).replying),
  }

  // The reactions: what still runs when the user does nothing.

  def canSidecarReceive: bool = side.alive and toSidecar.length() > 0

  def canAppReceive: bool = toApp.length() > 0

  def canEndRun: bool = USE_TIMEOUT and side.runs != Set()

  def canSeeCrash: bool = app.up and not(side.alive)

  def canRestart: bool = not(app.up)

  def anyReactionCanRun: bool = or {
    canSidecarReceive, canAppReceive, canEndRun, canSeeCrash, canRestart, app.closing,
  }

  /// `flows` and `disturbs` have an enabled action, for `step`.
  def anyFlow: bool = canSidecarReceive or canAppReceive or side.runs != Set()

  def anyDisturbance: bool =
    (side.alive and model.crashes < MAX_CRASHES) or (open and (app.cards.keys() != Set() or model.windows < MAX_WINDOWS))

  // ---------------------------------------------------------------- state machine

  action init = all {
    app' = { capture: Idle, session: 0, closing: false, up: true, awaited: Set(), cards: Map() },
    side' = { alive: true, session: 0, runs: Set(), cancelledCards: Set() },
    toSidecar' = List(),
    toApp' = List(),
    model' = {
      questions: 0, sessions: 0, windows: 1, crashes: 0, cardIds: 0,
      home: Map(), windowOf: Map(), sessionOf: Map(), asks: Set(), deleted: Set(),
      lostAnswer: false, wrongSession: false,
    },
    seen' = Set(),
  }

  /// A new process, which gets the live session first.
  action spawned(a: App, replay: bool): bool = all {
    app' = { ...a, up: true },
    side' = { alive: true, session: 0, runs: Set(), cancelledCards: Set() },
    toSidecar' = if (replay and a.session != 0) [SessionStart(a.session)] else List(),
    toApp' = List(),
  }

  /// Listen: a new session. With no sidecar, the app starts one now.
  action listen: bool = {
    val s = model.sessions + 1
    val a = { ...app, capture: Listening, session: s }
    all {
      open,
      app.capture == Idle,
      if (app.up) all {
        app' = a,
        side' = side,
        toSidecar' = sends([SessionStart(s)]),
        toApp' = toApp,
      } else spawned(a, true),
      model' = { ...model, sessions: s },
      seen' = seen,
    }
  }

  /// Ask. With no sidecar, the question shows as a failed card (#161).
  action ask: bool = {
    val q = model.questions + 1
    all {
      canAsk,
      app' =
        if (app.up) { ...app, awaited: app.awaited.union(Set(q)) }
        else { ...app, cards: failedCards(app.cards, Set(q)) },
      side' = side,
      toSidecar' = sends([Query(q)]),
      toApp' = toApp,
      model' = {
        ...model,
        questions: q,
        asks: model.asks.union(Set(q)),
        home: if (app.up) model.home else model.home.put(q, -q),
        windowOf: model.windowOf.put(q, model.windows),
        sessionOf: model.sessionOf.put(q, app.session),
      },
      seen' = if (app.capture == Idle) seen.union(Set(AskedBeforeListen)) else seen,
    }
  }

  /// A follow-up in card `id`. It shows in the card at once.
  action followUp(id: int): bool = all {
    canFollowUp(id),
    {
      val q = model.questions + 1
      val c = app.cards.get(id)
      val runId = if (USE_REPLY_ID) -q else id
      all {
        app' = { ...app, cards: app.cards.set(id,
          { ...c, runId: runId, state: Researching, thread: c.thread.append(q), replying: true }) },
        toSidecar' = sends([Reply({ card: runId, base: c.thread, question: q })]),
        model' = {
          ...model,
          questions: q,
          home: model.home.put(q, id),
          windowOf: model.windowOf.put(q, model.windows),
          sessionOf: model.sessionOf.put(q, app.session),
        },
      }
    },
    side' = side,
    toApp' = toApp,
    seen' = seen,
  }

  /// "Skip this card": the card waits for the sidecar's `cancelled` frame.
  action skip(id: int): bool = all {
    canSkip(id),
    app' = app,
    side' = side,
    toSidecar' = sends([Cancel(app.cards.get(id).runId)]),
    toApp' = toApp,
    model' = model,
    seen' = seen,
  }

  action delete(id: int): bool = all {
    open,
    app.cards.keys().contains(id),
    app' = { ...app, cards: without(app.cards, id) },
    side' = side,
    toSidecar' = if (app.cards.get(id).state == Researching) sends([Cancel(app.cards.get(id).runId)]) else toSidecar,
    toApp' = toApp,
    model' = { ...model, deleted: model.deleted.union(Set(id)) },
    seen' = seen,
  }

  /// Stop pauses the capture, and nothing else.
  action stop: bool = all {
    open,
    app.capture == Listening,
    app' = { ...app, capture: Stopped },
    side' = side,
    toSidecar' = toSidecar,
    toApp' = toApp,
    model' = model,
    seen' = seen,
  }

  /// Resume goes on with the same session. A sidecar that is down starts now.
  action resume: bool = {
    val a = { ...app, capture: Listening }
    all {
      open,
      app.capture == Stopped,
      if (app.up) all {
        app' = a,
        side' = side,
        toSidecar' = toSidecar,
        toApp' = toApp,
      } else spawned(a, USE_SESSION_REPLAY),
      model' = model,
      seen' = if (app.up) seen else seen.union(Set(ResumeRestarted)),
    }
  }

  /// "Stop and Close": `stopAgents`, then `endRecording`.
  action stopAndClose: bool = all {
    open,
    app' = {
      ...app,
      closing: true,
      session: 0,
      awaited: Set(),
      cards: app.cards.keys().mapBy(id => {
        val c = app.cards.get(id)
        if (c.state == Researching) { ...giveUp(c, ACancelled), cancelledLocally: USE_LOCAL_CANCEL } else c
      }),
    },
    side' = side,
    toSidecar' = sends(researching.fold(List(), (l, id) => l.append(Cancel(app.cards.get(id).runId))).append(SessionEnd)),
    toApp' = toApp,
    model' = model,
    seen' = seen,
  }

  /// `finishClose`: the note is saved, and the store is cleared. The next
  /// window can open.
  action finishClose: bool = all {
    app.closing,
    app' = { ...app, closing: false, capture: Idle, awaited: Set(), cards: Map() },
    side' = side,
    toSidecar' = sends(researching.fold(List(), (l, id) => l.append(Cancel(app.cards.get(id).runId)))),
    toApp' = toApp,
    model' = { ...model, windows: model.windows + 1 },
    seen' = seen,
  }

  /// The sidecar process ends by itself.
  action crash: bool = all {
    side.alive,
    model.crashes < MAX_CRASHES,
    app' = app,
    side' = { alive: false, session: 0, runs: Set(), cancelledCards: Set() },
    toSidecar' = List(),
    toApp' = toApp,
    model' = { ...model, crashes: model.crashes + 1 },
    seen' = seen,
  }

  /// `handleTermination`: the requests and the cards of the process fail.
  action seeCrash: bool = all {
    canSeeCrash,
    app' = {
      ...app,
      up: false,
      awaited: Set(),
      cards: failedCards(failResearching(app.cards), if (USE_FAIL_AWAITED) app.awaited else Set()),
    },
    side' = side,
    toSidecar' = List(),
    // A frame that the app read before the crash can still come, until the
    // restart changes the generation.
    toApp' = toApp,
    model' = if (USE_FAIL_AWAITED) { ...model, home: homes(model.home, app.awaited) } else model,
    seen' = if (researching.exists(id => app.cards.get(id).replying)) seen.union(Set(FollowUpCutOff)) else seen,
  }

  /// The backoff timer of `scheduleRestart`.
  action restart: bool = all {
    canRestart,
    spawned(app, USE_SESSION_REPLAY),
    model' = model,
    seen' = seen,
  }

  // The sidecar.

  /// The sidecar's state and its frames after a message.
  type Handled = { side: Side, frames: List[Frame], opened: bool }

  /// `handle` in main.ts. `id` is the next card id.
  pure def handled(s: Side, m: Message, id: int): Handled = match m {
    | SessionStart(n) => { side: { ...s, session: n }, frames: List(), opened: false }
    | SessionEnd => { side: { ...s, session: 0 }, frames: List(), opened: false }
    | Query(q) =>
      if (s.runs.filter(r => not(r.isReply)).size() >= QUERY_CAP)
        { side: s, frames: [{ open: true, card: id, state: Failed, thread: [q] }], opened: true }
      else {
        side: { ...s, runs: s.runs.union(Set({ card: id, thread: [q], isReply: false })) },
        frames: [{ open: true, card: id, state: Pending, thread: [q] }],
        opened: true,
      }
    | Reply(r) => {
        val thread = r.base.append(r.question)
        if (s.runs.filter(x => x.isReply).size() >= REPLY_CAP)
          { side: s, frames: [{ open: false, card: r.card, state: Failed, thread: thread }], opened: false }
        else {
          side: { ...s, runs: s.runs.union(Set({ card: r.card, thread: thread, isReply: true })) },
          frames: [{ open: false, card: r.card, state: Pending, thread: thread }],
          opened: false,
        }
      }
    | Cancel(c) => {
        side: if (s.runs.exists(r => r.card == c)) { ...s, cancelledCards: s.cancelledCards.union(Set(c)) } else s,
        frames: [{ open: false, card: c, state: Cancelled, thread: List() }],
        opened: false,
      }
  }

  /// The question of a message; 0 for the others.
  pure def questionOf(m: Message): int = match m {
    | Query(q) => q
    | Reply(r) => r.question
    | _ => 0
  }

  action sidecarReceives: bool = all {
    canSidecarReceive,
    {
      val m = toSidecar[0]
      val q = questionOf(m)
      val h = handled(side, m, model.cardIds + 1)
      all {
        side' = h.side,
        toApp' = toApp.concat(h.frames),
        model' = {
          ...model,
          cardIds: if (h.opened) model.cardIds + 1 else model.cardIds,
          wrongSession: model.wrongSession or (q != 0 and side.session != model.sessionOf.get(q)),
        },
        seen' = seen
          .union(if (q != 0 and h.side == side) Set(OverCap) else Set())
          .union(if (cancelOf(m) != 0 and h.side.cancelledCards == side.cancelledCards) Set(LateCancel) else Set()),
      }
    },
    app' = app,
    toSidecar' = toSidecar.slice(1, toSidecar.length()),
  }

  /// The frame of a run, unless its card is cancelled.
  def runSends(r: Run, s: FrameState): List[Frame] =
    if (side.cancelledCards.contains(r.card)) toApp
    else toApp.append({ open: false, card: r.card, state: s, thread: r.thread })

  /// The agent of a run writes.
  action stream(r: Run): bool = all {
    app' = app,
    side' = side,
    toSidecar' = toSidecar,
    toApp' = runSends(r, Streaming),
    model' = model,
    seen' = seen,
  }

  /// A run ends: the agent's result, an error, an interrupt or the timeout.
  action endRun(r: Run, ok: bool): bool = all {
    USE_TIMEOUT,
    app' = app,
    side' = { ...side, runs: side.runs.exclude(Set(r)), cancelledCards: side.cancelledCards.exclude(Set(r.card)) },
    toSidecar' = toSidecar,
    toApp' = runSends(r, if (ok) Done else Failed),
    model' = model,
    seen' = seen,
  }

  // The app receives.

  /// A `card` frame: the card of a request, or a card that nothing awaits any
  /// more, which the app refuses and cancels.
  action receiveCard(f: Frame): bool = {
    val q = f.thread[0]
    val accepted = app.awaited.contains(q) or not(USE_REQUEST_CHECK)
    all {
      app' =
        if (accepted) { ...app, awaited: app.awaited.exclude(Set(q)), cards: app.cards.put(f.card, opened(f)) }
        else app,
      toSidecar' = if (accepted) toSidecar else sends([Cancel(f.card)]),
      model' = if (accepted) { ...model, home: model.home.put(q, f.card) } else model,
      seen' = if (accepted) seen else seen.union(Set(RefusedCard)),
    }
  }

  /// A `card_update` frame. An unknown card changes nothing.
  action receiveUpdate(f: Frame): bool = {
    val matching = app.cards.keys().filter(id => app.cards.get(id).runId == f.card)
    val known = matching != Set()
    val id = if (known) matching.getOnlyElement() else 0
    // A completed reply for a card still here must reach it even if another
    // reply displaced its run. Look up the original question independently.
    val missed = not(known) and f.state == Done and f.thread.length() > 1
      and app.cards.keys().contains(model.home.get(f.thread[0]))
    val staleSkip = not(known) and f.state == Cancelled and app.cards.keys().contains(f.card)
    all {
      app' = if (known) { ...app, cards: app.cards.set(id, applyFrame(app.cards.get(id), f)) } else app,
      toSidecar' = toSidecar,
      model' =
        if (missed) { ...model, lostAnswer: true }
        else if (known and f.state == Done) {
          val settled = app.cards.get(id).settled
          { ...model, lostAnswer: model.lostAnswer or settled.select(q => not(has(f.thread, q))).length() > 0 }
        } else model,
      seen' =
        if (staleSkip) seen.union(Set(OldSkipDropped))
        else if (not(known)) seen
        else seen
          .union(if (f.state == Done and f.thread.length() > 1) Set(FollowUpAnswered) else Set())
          .union(if (f.state == Done and app.capture == Stopped) Set(AnsweredWhileStopped) else Set())
          .union(if (f.state == Streaming and app.closing) Set(StreamAfterClose) else Set())
          .union(if (f.state == Cancelled and not(app.closing)) Set(QuerySkipped) else Set()),
    }
  }

  action appReceives: bool = all {
    canAppReceive,
    if (USE_PROCESS_CHECK and not(app.up)) all {
      app' = app,
      toSidecar' = toSidecar,
      model' = model,
      seen' = seen.union(Set(LateFrame)),
    } else if (toApp[0].open) receiveCard(toApp[0]) else receiveUpdate(toApp[0]),
    side' = side,
    toApp' = toApp.slice(1, toApp.length()),
  }

  /// The messages, the answers and the follow-ups.
  action flows = any {
    sidecarReceives,
    appReceives,
    all {
      side.runs != Set(),
      nondet r = side.runs.oneOf()
      nondet pick = 1.to(6).oneOf()
      if (pick <= 2) stream(r) else endRun(r, pick <= 5)
    },
    all { app.cards.keys() != Set(), nondet id = app.cards.keys().oneOf() followUp(id) },
  }

  /// What breaks into the flow.
  action disturbs = any {
    all { app.cards.keys() != Set(), nondet id = app.cards.keys().oneOf() skip(id) },
    all { app.cards.keys() != Set(), nondet id = app.cards.keys().oneOf() delete(id) },
    all { model.windows < MAX_WINDOWS, stopAndClose },
    crash,
  }

  /// Most steps carry a message or an answer on, so that most runs reach a
  /// follow-up before a close or a crash.
  action step = {
    nondet weight = 1.to(10).oneOf()
    if (weight == 1 and anyDisturbance) disturbs
    else if (weight >= 4 and anyFlow) flows
    else any { listen, ask, stop, resume, finishClose, seeCrash, restart, flows, disturbs }
  }

  // ---------------------------------------------------------------- invariants

  /// Liveness: when no reaction can run, every question has its end.
  invariant nothingWaitsForEver: bool =
    not(anyReactionCanRun) implies (app.awaited == Set() and researching == Set())

  /// No card waits for a process that is gone.
  invariant noCardOnAGoneSidecar: bool = not(app.up) implies (app.awaited == Set() and researching == Set())

  /// Each Ask of this window waits for its card, or shows in a card, unless
  /// the user deleted that card or closes the window.
  invariant everyAskShows: bool =
    not(app.closing) implies model.asks.filter(q => model.windowOf.get(q) == model.windows).forall(q => or {
      app.awaited.contains(q),
      model.home.keys().contains(q) and model.deleted.contains(model.home.get(q)),
      app.cards.keys().exists(id => has(app.cards.get(id).thread, q)),
    })

  /// A card holds only its own question and its own follow-ups.
  invariant answersOnOwnCard: bool =
    app.cards.keys().forall(id => app.cards.get(id).thread.indices().forall(i =>
      model.home.get(app.cards.get(id).thread[i]) == id))

  /// A new answer keeps the answers that the card had.
  invariant noAnswerLost: bool = not(model.lostAnswer)

  /// A card in the window answers a question of this window.
  invariant noCardOfAnotherWindow: bool =
    app.cards.keys().forall(id => app.cards.get(id).thread.indices().forall(i =>
      model.windowOf.get(app.cards.get(id).thread[i]) == model.windows))

  /// The sidecar answers a question in the session that the user asked it in,
  /// also after a restart.
  invariant questionSeesItsSession: bool = not(model.wrongSession)

  /// After "Stop and Close", no card researches again.
  invariant closeStopsCards: bool = app.closing implies researching == Set()

  // ---------------------------------------------------------------- observations

  observation followUpAnswered: bool = seen.contains(FollowUpAnswered)
  /// A crash cut a follow-up off, and the last answer stands.
  observation followUpCutOff: bool = seen.contains(FollowUpCutOff)
  /// A card came for a request that the close gave up.
  observation cardRefused: bool = seen.contains(RefusedCard)
  observation querySkipped: bool = seen.contains(QuerySkipped)
  /// A cancel found no run: the answer was on its way.
  observation lateCancel: bool = seen.contains(LateCancel)
  /// A frame came after the crash of its sidecar, and the app dropped it.
  observation lateFrame: bool = seen.contains(LateFrame)
  observation overCap: bool = seen.contains(OverCap)
  observation answeredWhileStopped: bool = seen.contains(AnsweredWhileStopped)
  observation resumeRestarted: bool = seen.contains(ResumeRestarted)
  observation streamAfterClose: bool = seen.contains(StreamAfterClose)
  observation askedBeforeListen: bool = seen.contains(AskedBeforeListen)
  /// Nothing runs, and a card has an answer.
  observation idleWithAnswer: bool =
    not(anyReactionCanRun) and app.cards.keys().exists(id => app.cards.get(id).settled.length() > 0)
  observation secondSession: bool = model.sessions > 1
}

/// The instance that `quint run` uses.
module SessionFlowSmall {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*

  /// A Skip acknowledgement arrived after a follow-up took the card.
  observation oldSkipDropped: bool = seen.contains(OldSkipDropped)
}

/// Counterexample demo: a hung agent never ends its run. Its card researches for ever.
module SessionFlowNoTimeout {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = false, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Counterexample demo: a card whose request the close gave up shows in
/// the next window.
module SessionFlowNoRequestCheck {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = false, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Counterexample demo: a crash drops a question that waits for its card, and
/// nothing shows it.
module SessionFlowNoFailAwaited {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = false,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Counterexample demo: a crash leaves the cards of the process as they
/// are, and they research for ever.
module SessionFlowNoFailResearching {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = false, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Counterexample demo: a restarted sidecar does not know the session, so
/// it answers the next question without it.
module SessionFlowNoSessionReplay {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = false, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Counterexample demo: a stream frame on its way at the close shows the
/// card as researching again.
module SessionFlowNoLocalCancel {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = false,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Counterexample demo: a second follow-up starts while the first runs, and
/// the later answer replaces the earlier one.
module SessionFlowNoReplyLock {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = false, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).*
}

/// Without independent run ids, a Skip can cancel the next reply in the app.
module SessionFlowNoReplyId {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = false).*
}

/// Counterexample demo: a stream frame that comes after the crash of its
/// sidecar makes a failed card research again.
module SessionFlowNoProcessCheck {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = false, USE_REPLY_ID = true).*
}

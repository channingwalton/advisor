// -*- mode: Bluespec; -*-
/**
 * The frames that a card sends to the app, from its `card` frame to its last
 * frame, and how a cancel stops them.
 *
 * Source: sidecar/src/lanes.ts (`runCard`), sidecar/src/guardedRun.ts
 * (`guardedRun`), sidecar/src/throttle.ts (`throttle`), sidecar/src/cancel.ts
 * (`handleCancel`), the task timeout of `run` in sidecar/src/agent.ts and
 * sidecar/src/codex.ts; and the app's side in App/Sources/Advisor/SidecarManager.swift
 * (`handle` for `card` and `card_update`, `Card.apply`, `Card.cancel`).
 *
 * A pooled lane runs one card at a time. `runCard` sets the lane's
 * `currentCardId` and sends the `card` frame (`Open`). While the agent runs,
 * each text or activity event asks the throttle for a frame: the first request
 * sends one at once, and the requests within the interval collapse into one
 * trailing frame. A frame is `Stream` once there is text, and `Pending` with
 * the activity before that. When the run ends, `guardedRun` sends one terminal
 * frame (`Done` with text, else `Failed`), cancels the throttle, and `runCard`
 * clears `currentCardId` and the card's entry in `cancelledCards`. These steps
 * run in one macrotask, so the spec takes them as one action. The session's
 * task timeout (180 s) starts with the run, in the same macrotask as the `card`
 * frame. When it fires, the run resolves with "timed out", and `guardedRun`
 * sends a `Failed` frame.
 *
 * A cancel from the app goes to `handleCancel`. When a lane runs the card, it
 * adds the id to `cancelledCards` and interrupts the session; every later frame
 * of that run is then suppressed. It always sends a `Cancelled` frame, also for
 * a card that no lane runs (a cancel that arrives after the card ended): the
 * spec models that late frame, and the app keeps a done card done. The
 * interrupt does not end the run in the spec. Before the quiet point, the
 * run's own end can come at any time, and that covers an interrupt that ends
 * the run (Codex stops the turn; Claude ends it with a `result`).
 *
 * The two channels are FIFO queues: frames to the app (`toApp`), and cancels to
 * the sidecar (`toSidecar`). The app applies each frame as `Card.apply` does,
 * and a local cancel as `Card.cancel` does.
 *
 * The abstract model: the list of frames that each card sent, the cards that a
 * cancel found running, and the card's state in the app.
 *
 * Bounded liveness (issue #169). `quint run` has no fairness, so the checks
 * assume a quiet environment: at a point in a run (`goQuiet`), no new card
 * starts, the user cancels nothing more, and the agent hangs: it sends no
 * more text or activity, and it never ends a run by itself, also after an
 * interrupt. The frames and cancels in the channels are still delivered, and
 * the throttle's timers and the task timeout still fire. `tick` (time passes)
 * fires after the quiet point only when none of them can run. The liveness
 * invariants say that each run ends and each card settles in the app within
 * SETTLE_STEPS steps after the quiet point, plus one step for each frame and
 * two steps for each cancel that waited in the channels then: the channels
 * have no bound, so a fixed bound would hold only for the run lengths that
 * were measured. A hang makes `tick` fire until the count passes the bound.
 * Only the instances with QUIET_ODDS > 0 go quiet.
 *
 * Each guard of the liveness invariants is a constant; each instance without
 * one is a counterexample demo:
 * - USE_TIMEOUT = false removes the session's task timeout. A hung agent then
 *   holds its lane and its card's spinner for ever.
 * - USE_FAILED_FRAME = false removes the `failed` frame of a run that fails
 *   (an error result, a throw, or the timeout). A card whose run times out
 *   then shows its spinner for ever.
 * - USE_THROTTLE_CANCEL = false removes `live.cancel()` from guardedRun's
 *   `finally`. A trailing frame then fires after the terminal frame, and the
 *   app shows a done card as streaming again, for ever.
 * - USE_CANCEL_FRAME = false removes the `cancelled` frame of `handleCancel`.
 *   A frame that was in flight when the user cancelled then puts the card back
 *   to streaming, the run's later frames are suppressed, and the card shows
 *   its spinner for ever.
 * - USE_CLEANUP = false removes `cancelledCards.delete(cardId)` from runCard's
 *   `finally` (the code before #55). The id of a cancelled card then stays in
 *   the set for ever.
 *
 * Left out: the frame bodies and the activity text, document lanes (their
 * cancel frame is `document_answer`; the same rules hold), reply and summary
 * lanes (the same `guardedRun`), follow-ups (`settledBody` from an earlier
 * answer), the app's refusal of a card that no request awaits, a sidecar crash,
 * and the lane's session recycle after a failure.
 */
module CardFrames {
  /// The pooled lanes.
  const LANES: Set[int]
  /// The most cards in one trace.
  const MAX_CARDS: int
  /// STREAM_INTERVAL_MS, in clock ticks.
  const INTERVAL: int
  /// The session's task timeout (`timeoutMs`, 180 s), in clock ticks.
  const TIMEOUT: int
  /// The session ends a run at its timeout.
  const USE_TIMEOUT: bool
  /// guardedRun sends a `failed` frame for a run that fails.
  const USE_FAILED_FRAME: bool
  /// guardedRun's `finally` cancels the throttle.
  const USE_THROTTLE_CANCEL: bool
  /// handleCancel sends a `cancelled` frame.
  const USE_CANCEL_FRAME: bool
  /// runCard's `finally` removes the card from `cancelledCards`.
  const USE_CLEANUP: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point,
  /// on top of the messages that waited in the channels then.
  const SETTLE_STEPS: int

  type Frame =
    | Open       // `card`, state pending, from runCard
    | Pending    // card_update "pending" with the activity, before any text
    | Stream     // card_update "streaming"
    | Done       // the terminal card_update "done"
    | Failed     // the terminal card_update "failed"
    | Cancelled  // card_update "cancelled", from handleCancel

  type Phase = Running | Finished

  /// One run of `runCard` and `guardedRun`, with its throttle.
  type CardRun = {
    lane: int,
    phase: Phase,
    hasText: bool,  // guardedRun's `text` is not empty
    last: int,      // the throttle's `last`; NEVER for -Infinity
    timer: int,     // the throttle's timer deadline; NONE when no timer
    deadline: int,  // the time at which the session's task timeout fires
  }

  type AppState = APending | AStreaming | ADone | AFailed | ACancelled

  /// A card in the app's feed: its state, and whether it has a `settledBody`.
  type AppCard = { state: AppState, settled: bool }

  /// The quiet part of a run. `on` after the quiet point; `steps` and `ticks`
  /// count the steps and the ticks after it. The other fields record what
  /// was under way at the quiet point: `backlog` is one for each frame and
  /// two for each cancel in the channels, `running` the cards that a lane
  /// ran, `cancels` the cancels in flight, and `timerSet` a throttle timer.
  type Quiet = {
    on: bool,
    steps: int,
    ticks: int,
    backlog: int,
    running: int,
    cancels: int,
    timerSet: bool,
  }

  pure val NEVER: int = -100
  pure val NONE: int = -1
  pure val NOT_QUIET: Quiet =
    { on: false, steps: 0, ticks: 0, backlog: 0, running: 0, cancels: 0, timerSet: false }

  /// The `currentCardId` of each lane; 0 when none.
  var currentCard: int -> int
  var cancelledCards: Set[int]
  var runs: int -> CardRun
  var now: int
  var toApp: List[(int, Frame)]
  var toSidecar: List[int]
  var app: int -> AppCard
  /// The abstract model: the frames that each card sent, in order.
  var sent: int -> List[Frame]
  /// The abstract model: the times of the throttle's frames of each card.
  var throttleTimes: int -> List[int]
  /// The abstract model: the cards that a cancel found running.
  var cancelledWhileRunning: Set[int]
  /// The cards that the app cancelled locally.
  var appCancelled: Set[int]
  var stats: { coalesced: int, trailing: int, suppressed: int, lateCancels: int, timeouts: int }
  /// The quiet part of the run, for the liveness invariants.
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def isTerminal(f: Frame): bool = f == Done or f == Failed or f == Cancelled

  /// The throttle's `fn`: a frame unless the card is cancelled.
  pure def throttleFrame(r: CardRun): Frame = if (r.hasText) Stream else Pending

  /// `Card.apply` for a sidecar frame (each has a body), and `openCard`.
  pure def applyFrame(c: AppCard, f: Frame): AppCard =
    match f {
      | Open => { state: APending, settled: false }
      | Pending => { ...c, state: APending }
      | Stream => { ...c, state: AStreaming }
      | Done => { state: ADone, settled: true }
      | Failed => { ...c, state: AFailed }
      | Cancelled => if (c.settled) { ...c, state: ADone } else { ...c, state: ACancelled }
    }

  /// `Card.cancel()`: `apply(body: nil, state: "cancelled")`.
  pure def applyLocalCancel(c: AppCard): AppCard =
    if (c.settled) { ...c, state: ADone } else { ...c, state: ACancelled }

  pure def isResearching(c: AppCard): bool = c.state == APending or c.state == AStreaming

  /// The frames after the first terminal frame are only late `Cancelled` ones.
  pure def terminalIsFinalFor(frames: List[Frame]): bool =
    frames.indices().forall(i => frames.indices().forall(j =>
      (i < j and isTerminal(frames[i])) implies frames[j] == Cancelled))

  // ---------------------------------------------------------------- guards

  def runningCards: Set[int] = LANES.map(l => currentCard.get(l)).exclude(Set(0))

  // The guards of the reactions: the steps that still run after the quiet
  // point. `tick` fires after it only when none of them holds.

  /// The throttle's trailing timer of card `id` is due.
  def canTimerFire(id: int): bool = and {
    runs.keys().contains(id),
    runs.get(id).timer != NONE,
    now >= runs.get(id).timer,
  }

  /// The session's task timeout of card `id` is due.
  def canTimeOut(id: int): bool = and {
    USE_TIMEOUT,
    runs.keys().contains(id),
    runs.get(id).phase == Running,
    now >= runs.get(id).deadline,
  }

  /// A cancel waits for the sidecar.
  def canSidecarCancel: bool = toSidecar.length() > 0

  /// A frame waits for the app.
  def canAppReceive: bool = toApp.length() > 0

  /// A reaction can run.
  def anyReactionCanRun: bool = or {
    canAppReceive,
    canSidecarCancel,
    runs.keys().exists(id => canTimerFire(id) or canTimeOut(id)),
  }

  /// `quiet` after one more step: a step after the quiet point counts.
  def counted: Quiet = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // ---------------------------------------------------------------- state machine

  action init = all {
    currentCard' = LANES.mapBy(_ => 0),
    cancelledCards' = Set(),
    runs' = Map(),
    now' = 0,
    toApp' = List(),
    toSidecar' = List(),
    app' = Map(),
    sent' = Map(),
    throttleTimes' = Map(),
    cancelledWhileRunning' = Set(),
    appCancelled' = Set(),
    stats' = { coalesced: 0, trailing: 0, suppressed: 0, lateCancels: 0, timeouts: 0 },
    quiet' = NOT_QUIET,
  }

  /// `runCard` up to its `await`: the lane takes the card, the `card` frame
  /// goes out, and the session's task timeout starts.
  action startCard(lane: int): bool = {
    val id = runs.keys().size() + 1
    all {
      not(quiet.on),
      currentCard.get(lane) == 0,
      runs.keys().size() < MAX_CARDS,
      currentCard' = currentCard.set(lane, id),
      cancelledCards' = cancelledCards,
      runs' = runs.put(id,
        { lane: lane, phase: Running, hasText: false, last: NEVER, timer: NONE, deadline: now + TIMEOUT }),
      now' = now,
      toApp' = toApp.append((id, Open)),
      toSidecar' = toSidecar,
      app' = app,
      sent' = sent.put(id, List(Open)),
      throttleTimes' = throttleTimes.put(id, List()),
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = stats,
      quiet' = counted,
    }
  }

  /// `onText` or `onActivity` of a running card, then `live.request()`.
  action agentEvent(id: int, text: bool): bool = {
    val r0 = runs.get(id)
    val r = { ...r0, hasText: r0.hasText or text }
    val coalesce = r.timer != NONE
    val fireNow = not(coalesce) and r.last + INTERVAL - now <= 0
    val send = fireNow and not(cancelledCards.contains(id))
    all {
      not(quiet.on),
      runs.keys().contains(id),
      r0.phase == Running,
      currentCard' = currentCard,
      cancelledCards' = cancelledCards,
      runs' = runs.set(id,
        if (coalesce) r
        else if (fireNow) { ...r, last: now }
        else { ...r, timer: r.last + INTERVAL }),
      now' = now,
      toApp' = if (send) toApp.append((id, throttleFrame(r))) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(throttleFrame(r))) else sent,
      throttleTimes' = if (fireNow) throttleTimes.set(id, throttleTimes.get(id).append(now)) else throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = {
        ...stats,
        coalesced: stats.coalesced + (if (coalesce) 1 else 0),
        suppressed: stats.suppressed + (if (fireNow and not(send)) 1 else 0),
      },
      quiet' = counted,
    }
  }

  /// The throttle's trailing timer fires: `fire()`.
  action timerFires(id: int): bool = {
    val r = runs.get(id)
    val send = not(cancelledCards.contains(id))
    all {
      canTimerFire(id),
      currentCard' = currentCard,
      cancelledCards' = cancelledCards,
      runs' = runs.set(id, { ...r, timer: NONE, last: now }),
      now' = now,
      toApp' = if (send) toApp.append((id, throttleFrame(r))) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(throttleFrame(r))) else sent,
      throttleTimes' = throttleTimes.set(id, throttleTimes.get(id).append(now)),
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = {
        ...stats,
        trailing: stats.trailing + 1,
        suppressed: stats.suppressed + (if (send) 0 else 1),
      },
      quiet' = counted,
    }
  }

  /// The end of a run: guardedRun's terminal frame (unless the card is
  /// cancelled), `live.cancel()`, and runCard's `finally`.
  action endRun(id: int, final: Frame, timedOut: bool): bool = {
    val r = runs.get(id)
    val cancelled = cancelledCards.contains(id)
    val send = not(cancelled) and (final == Done or USE_FAILED_FRAME)
    all {
      currentCard' = currentCard.set(r.lane, 0),
      cancelledCards' = if (USE_CLEANUP) cancelledCards.exclude(Set(id)) else cancelledCards,
      runs' = runs.set(id, { ...r, phase: Finished, timer: if (USE_THROTTLE_CANCEL) NONE else r.timer }),
      now' = now,
      toApp' = if (send) toApp.append((id, final)) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(final)) else sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = {
        ...stats,
        suppressed: stats.suppressed + (if (cancelled) 1 else 0),
        timeouts: stats.timeouts + (if (timedOut) 1 else 0),
      },
      quiet' = counted,
    }
  }

  /// The agent ends the run by itself. `answer`: the result has text.
  action runEnds(id: int, answer: bool): bool = all {
    not(quiet.on),
    runs.keys().contains(id),
    runs.get(id).phase == Running,
    endRun(id, if (answer) Done else Failed, false),
  }

  /// The session's task timeout fires: the run resolves with "timed out", so
  /// guardedRun sends a `failed` frame.
  action timeOut(id: int): bool = all {
    canTimeOut(id),
    endRun(id, Failed, true),
  }

  /// `handleCancel` for the oldest cancel from the app.
  action sidecarCancel: bool = {
    val id = toSidecar[0]
    val running = LANES.exists(l => currentCard.get(l) == id)
    all {
      canSidecarCancel,
      currentCard' = currentCard,
      cancelledCards' = if (running) cancelledCards.union(Set(id)) else cancelledCards,
      runs' = runs,
      now' = now,
      toApp' = if (USE_CANCEL_FRAME) toApp.append((id, Cancelled)) else toApp,
      toSidecar' = toSidecar.slice(1, toSidecar.length()),
      app' = app,
      sent' = if (USE_CANCEL_FRAME) sent.set(id, sent.get(id).append(Cancelled)) else sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = if (running) cancelledWhileRunning.union(Set(id)) else cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = { ...stats, lateCancels: stats.lateCancels + (if (running) 0 else 1) },
      quiet' = counted,
    }
  }

  /// The app reads the oldest frame.
  action appReceive: bool = {
    val id = toApp[0]._1
    val f = toApp[0]._2
    all {
      canAppReceive,
      currentCard' = currentCard,
      cancelledCards' = cancelledCards,
      runs' = runs,
      now' = now,
      toApp' = toApp.slice(1, toApp.length()),
      toSidecar' = toSidecar,
      // `card_update` for a card the app does not hold is dropped.
      app' = if (f == Open) app.put(id, applyFrame({ state: APending, settled: false }, Open))
             else if (app.keys().contains(id)) app.set(id, applyFrame(app.get(id), f))
             else app,
      sent' = sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = stats,
      quiet' = counted,
    }
  }

  /// The user cancels a card that researches in the app: `Card.cancel()`, and `sendCancel`.
  action appCancel(id: int): bool = all {
    not(quiet.on),
    app.keys().contains(id),
    isResearching(app.get(id)),
    currentCard' = currentCard,
    cancelledCards' = cancelledCards,
    runs' = runs,
    now' = now,
    toApp' = toApp,
    toSidecar' = toSidecar.append(id),
    app' = app.set(id, applyLocalCancel(app.get(id))),
    sent' = sent,
    throttleTimes' = throttleTimes,
    cancelledWhileRunning' = cancelledWhileRunning,
    appCancelled' = appCancelled.union(Set(id)),
    stats' = stats,
    quiet' = counted,
  }

  /// The quiet point: from here on no new card starts, the user cancels
  /// nothing more, and the agent sends nothing more and never ends a run by
  /// itself. `quiet` records what was under way.
  action goQuiet: bool = all {
    not(quiet.on),
    currentCard' = currentCard,
    cancelledCards' = cancelledCards,
    runs' = runs,
    now' = now,
    toApp' = toApp,
    toSidecar' = toSidecar,
    app' = app,
    sent' = sent,
    throttleTimes' = throttleTimes,
    cancelledWhileRunning' = cancelledWhileRunning,
    appCancelled' = appCancelled,
    stats' = stats,
    quiet' = {
      on: true,
      steps: 0,
      ticks: 0,
      backlog: toApp.length() + 2 * toSidecar.length(),
      running: runningCards.size(),
      cancels: toSidecar.length(),
      timerSet: runs.keys().exists(id => runs.get(id).timer != NONE),
    },
  }

  /// Time passes. After the quiet point, only when no reaction can run: a
  /// hang makes this the only step.
  action tick: bool = all {
    not(quiet.on) or not(anyReactionCanRun),
    currentCard' = currentCard,
    cancelledCards' = cancelledCards,
    runs' = runs,
    now' = now + 1,
    toApp' = toApp,
    toSidecar' = toSidecar,
    app' = app,
    sent' = sent,
    throttleTimes' = throttleTimes,
    cancelledWhileRunning' = cancelledWhileRunning,
    appCancelled' = appCancelled,
    stats' = stats,
    quiet' = if (quiet.on) { ...counted, ticks: quiet.ticks + 1 } else quiet,
  }

  action step = {
    nondet lane = LANES.oneOf()
    nondet id = 1.to(MAX_CARDS).oneOf()
    nondet text = Set(true, false).oneOf()
    nondet answer = Set(true, false).oneOf()
    // A card's end and a user's cancel are rarer than its events: one pick in three.
    nondet rarePick = 0.to(2).oneOf()
    val rare = rarePick == 0
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    any {
      startCard(lane),
      agentEvent(id, text),
      timerFires(id),
      all { rare, runEnds(id, answer) },
      timeOut(id),
      sidecarCancel,
      appReceive,
      all { rare, appCancel(id) },
      all { quietPick == 1, goQuiet },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def framesInFlight(id: int): bool = toApp.indices().exists(i => toApp[i]._1 == id)

  /// A lane holds exactly the card that runs on it.
  invariant laneHoldsItsCard: bool = and {
    LANES.forall(l => currentCard.get(l) != 0 implies
      (runs.get(currentCard.get(l)).lane == l and runs.get(currentCard.get(l)).phase == Running)),
    runs.keys().forall(id => runs.get(id).phase == Running implies currentCard.get(runs.get(id).lane) == id),
  }

  /// `cancelledCards` holds only the cards that a lane runs, so it stays
  /// bounded by the number of lanes (issue #55).
  invariant cancelledOnlyRunning: bool = cancelledCards.subseteq(runningCards)

  /// The throttle's timer is set only while the card runs, one interval after its last frame.
  invariant timerOnlyWhileRunning: bool =
    runs.keys().forall(id => runs.get(id).timer != NONE implies and {
      runs.get(id).phase == Running,
      runs.get(id).timer == runs.get(id).last + INTERVAL,
    })

  /// Each card's frames start with one `card` frame.
  invariant openFirst: bool =
    sent.keys().forall(id => and {
      sent.get(id)[0] == Open,
      sent.get(id).indices().forall(i => i == 0 or sent.get(id)[i] != Open),
    })

  /// No frame after a terminal frame, except a late `Cancelled`: no stream and
  /// no answer after a cancel, and nothing after the answer (issue #55, #66).
  invariant terminalIsFinal: bool = sent.keys().forall(id => terminalIsFinalFor(sent.get(id)))

  /// A card whose run ended sent a terminal frame.
  invariant finishedHasTerminal: bool =
    runs.keys().forall(id => runs.get(id).phase == Finished implies
      sent.get(id).indices().exists(i => isTerminal(sent.get(id)[i])))

  /// The throttle's frames of a card are at least one interval apart.
  invariant throttleSpacing: bool =
    throttleTimes.keys().forall(id => throttleTimes.get(id).indices().forall(i =>
      i == 0 or throttleTimes.get(id)[i] - throttleTimes.get(id)[i - 1] >= INTERVAL))

  /// Once the app has every frame of a card that ended, the card is settled in
  /// the app: no card researches for ever.
  invariant appSettles: bool =
    runs.keys().forall(id => (runs.get(id).phase == Finished and not(framesInFlight(id))) implies
      not(isResearching(app.get(id))))

  /// A card that a cancel found running ends cancelled in the app.
  invariant cancelWins: bool =
    cancelledWhileRunning.forall(id => (runs.get(id).phase == Finished and not(framesInFlight(id))) implies
      app.get(id).state == ACancelled)

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet
  /// point, plus one step for each frame and two for each cancel that waited
  /// in the channels then.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS + quiet.backlog

  /// The sidecar holds nothing more for a card: no lane runs one, every run
  /// ended, no throttle timer is set, and `cancelledCards` is empty.
  def runsSettled: bool = and {
    runningCards == Set(),
    runs.keys().forall(id => runs.get(id).phase == Finished and runs.get(id).timer == NONE),
    cancelledCards == Set(),
  }

  /// The app has every frame, the sidecar has every cancel, and each card
  /// that opened shows done, failed or cancelled.
  def cardsSettled: bool = and {
    toApp == List(),
    toSidecar == List(),
    runs.keys().forall(id => app.keys().contains(id) and not(isResearching(app.get(id)))),
  }

  /// Each run ends within the bound, also when the agent hangs: the task
  /// timeout ends it, and runCard's `finally` frees the lane and the card's
  /// entry in `cancelledCards`.
  invariant runsEndInTime: bool = settleDue implies runsSettled

  /// Each card settles in the app within the bound after the sidecar stops
  /// sending: no card shows its spinner for ever.
  invariant cardsSettleInTime: bool = settleDue implies cardsSettled

  // ---------------------------------------------------------------- observations

  def sentSome(f: Frame): bool = sent.keys().exists(id => sent.get(id).indices().exists(i => sent.get(id)[i] == f))

  observation streamed: bool = sentSome(Stream)
  observation activityFrame: bool = sentSome(Pending)
  observation doneCard: bool = sentSome(Done)
  observation failedCard: bool = sentSome(Failed)
  observation trailingFire: bool = stats.trailing > 0
  observation coalescedRequest: bool = stats.coalesced > 0
  observation cancelWhileRunning: bool = cancelledWhileRunning.size() > 0
  observation frameSuppressed: bool = stats.suppressed > 0
  /// A cancel arrived after its card ended.
  observation lateCancel: bool = stats.lateCancels > 0
  observation twoLanesBusy: bool = runningCards.size() >= 2
  observation appShowsCancelled: bool = app.keys().exists(id => app.get(id).state == ACancelled)
  /// The app cancelled a card, and its answer came anyway.
  observation answerAfterLocalCancel: bool = appCancelled.exists(id => app.get(id).state == ADone)
  /// The session's task timeout ended a run.
  observation timedOut: bool = stats.timeouts > 0
}

/// The instance that `quint run` uses for the safety invariants. It never
/// goes quiet. Its timeout is long, so that most runs end by the agent, and
/// the runs stream as long as before the timeout was in the spec.
module CardFramesSmall {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 12,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// The instance of the liveness invariants: runs go quiet, often early, so
/// that most of them reach the bound. The bound: after the quiet point, each
/// of the two lanes has at most a trailing timer, its frame, the timeout and
/// its frame (4 steps each), and time passes for at most TIMEOUT ticks. So
/// SETTLE_STEPS = TIMEOUT + 4 * 2 = 12, the smallest bound that the
/// measurement found.
module CardFramesLive {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).*

  /// A card ran at the quiet point, and its hung run ended by the timeout and
  /// settled in the app.
  observation hungCardSettled: bool = quiet.running > 0 and runsSettled and cardsSettled
  /// Both lanes ran a card at the quiet point, and both settled.
  observation twoHungCardsSettled: bool = quiet.running == 2 and runsSettled and cardsSettled
  /// A cancel was in flight to a running card at the quiet point, and it settled.
  observation cancelInFlightSettled: bool =
    quiet.cancels > 0 and quiet.running > 0 and runsSettled and cardsSettled
  /// A throttle timer was set at the quiet point, and the card settled.
  observation timerAtQuietSettled: bool = quiet.timerSet and runsSettled and cardsSettled
  /// Time passed after the quiet point while a hung run held its lane.
  observation hungRunWaited: bool = quiet.ticks > 0 and runningCards != Set()
}

/// Counterexample demo: the session has no task timeout. A hung agent holds
/// its lane and its card's spinner.
module CardFramesNoTimeout {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = false, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: a run that fails sends no `failed` frame. A card whose
/// run times out keeps its spinner.
module CardFramesNoFailedFrame {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = false, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: the end of a run does not cancel the throttle. A
/// trailing frame after the answer shows a done card as streaming.
module CardFramesNoThrottleCancel {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = false,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: `handleCancel` sends no `cancelled` frame. A frame in
/// flight at the user's cancel shows the card as streaming.
module CardFramesNoCancelFrame {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = false, USE_CLEANUP = true,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: runCard's `finally` keeps a cancelled card in
/// `cancelledCards` (the code before #55).
module CardFramesNoCleanup {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = false,
    QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

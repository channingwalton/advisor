// -*- mode: Bluespec; -*-
/**
 * The frames that a card sends to the app, from its `card` frame to its last
 * frame, and how a cancel stops them.
 *
 * Source: sidecar/src/lanes.ts (`runCard`), sidecar/src/guardedRun.ts
 * (`guardedRun`), sidecar/src/throttle.ts (`throttle`), sidecar/src/cancel.ts
 * (`handleCancel`); and the app's side in App/Sources/Advisor/SidecarManager.swift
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
 * run in one macrotask, so the spec takes them as one action.
 *
 * A cancel from the app goes to `handleCancel`. When a lane runs the card, it
 * adds the id to `cancelledCards` and interrupts the session; every later frame
 * of that run is then suppressed. It always sends a `Cancelled` frame, also for
 * a card that no lane runs (a cancel that arrives after the card ended): the
 * spec models that late frame, and the app keeps a done card done.
 *
 * The two channels are FIFO queues: frames to the app (`toApp`), and cancels to
 * the sidecar (`toSidecar`). The app applies each frame as `Card.apply` does,
 * and a local cancel as `Card.cancel` does.
 *
 * The abstract model: the list of frames that each card sent, the cards that a
 * cancel found running, and the card's state in the app.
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
    hasText: bool, // guardedRun's `text` is not empty
    last: int,     // the throttle's `last`; NEVER for -Infinity
    timer: int,    // the throttle's timer deadline; NONE when no timer
  }

  type AppState = APending | AStreaming | ADone | AFailed | ACancelled

  /// A card in the app's feed: its state, and whether it has a `settledBody`.
  type AppCard = { state: AppState, settled: bool }

  pure val NEVER: int = -100
  pure val NONE: int = -1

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
  var stats: { coalesced: int, trailing: int, suppressed: int, lateCancels: int }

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
    stats' = { coalesced: 0, trailing: 0, suppressed: 0, lateCancels: 0 },
  }

  /// `runCard` up to its `await`: the lane takes the card, and the `card` frame goes out.
  action startCard(lane: int): bool = {
    val id = runs.keys().size() + 1
    all {
      currentCard.get(lane) == 0,
      runs.keys().size() < MAX_CARDS,
      currentCard' = currentCard.set(lane, id),
      cancelledCards' = cancelledCards,
      runs' = runs.put(id, { lane: lane, phase: Running, hasText: false, last: NEVER, timer: NONE }),
      now' = now,
      toApp' = toApp.append((id, Open)),
      toSidecar' = toSidecar,
      app' = app,
      sent' = sent.put(id, List(Open)),
      throttleTimes' = throttleTimes.put(id, List()),
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = stats,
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
    }
  }

  /// The throttle's trailing timer fires: `fire()`.
  action timerFires(id: int): bool = {
    val r = runs.get(id)
    val send = not(cancelledCards.contains(id))
    all {
      runs.keys().contains(id),
      r.timer != NONE,
      now >= r.timer,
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
    }
  }

  /// The run ends: guardedRun's terminal frame (unless cancelled), `live.cancel()`,
  /// and runCard's `finally`. `answer`: the result has text.
  action runEnds(id: int, answer: bool): bool = {
    val r = runs.get(id)
    val send = not(cancelledCards.contains(id))
    val final = if (answer) Done else Failed
    all {
      runs.keys().contains(id),
      r.phase == Running,
      currentCard' = currentCard.set(r.lane, 0),
      cancelledCards' = cancelledCards.exclude(Set(id)),
      runs' = runs.set(id, { ...r, phase: Finished, timer: NONE }),
      now' = now,
      toApp' = if (send) toApp.append((id, final)) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(final)) else sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = { ...stats, suppressed: stats.suppressed + (if (send) 0 else 1) },
    }
  }

  /// `handleCancel` for the oldest cancel from the app.
  action sidecarCancel: bool = {
    val id = toSidecar[0]
    val running = LANES.exists(l => currentCard.get(l) == id)
    all {
      toSidecar.length() > 0,
      currentCard' = currentCard,
      cancelledCards' = if (running) cancelledCards.union(Set(id)) else cancelledCards,
      runs' = runs,
      now' = now,
      toApp' = toApp.append((id, Cancelled)),
      toSidecar' = toSidecar.slice(1, toSidecar.length()),
      app' = app,
      sent' = sent.set(id, sent.get(id).append(Cancelled)),
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = if (running) cancelledWhileRunning.union(Set(id)) else cancelledWhileRunning,
      appCancelled' = appCancelled,
      stats' = { ...stats, lateCancels: stats.lateCancels + (if (running) 0 else 1) },
    }
  }

  /// The app reads the oldest frame.
  action appReceive: bool = {
    val id = toApp[0]._1
    val f = toApp[0]._2
    all {
      toApp.length() > 0,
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
    }
  }

  /// The user cancels a card that researches in the app: `Card.cancel()`, and `sendCancel`.
  action appCancel(id: int): bool = all {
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
  }

  action tick: bool = all {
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
  }

  action step = {
    nondet lane = LANES.oneOf()
    nondet id = 1.to(MAX_CARDS).oneOf()
    nondet text = Set(true, false).oneOf()
    nondet answer = Set(true, false).oneOf()
    // A card's end and a user's cancel are rarer than its events: one pick in three.
    nondet rarePick = 0.to(2).oneOf()
    val rare = rarePick == 0
    any {
      startCard(lane),
      agentEvent(id, text),
      timerFires(id),
      all { rare, runEnds(id, answer) },
      sidecarCancel,
      appReceive,
      all { rare, appCancel(id) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def framesInFlight(id: int): bool = toApp.indices().exists(i => toApp[i]._1 == id)

  def runningCards: Set[int] = LANES.map(l => currentCard.get(l)).exclude(Set(0))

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
}

module CardFramesSmall {
  import CardFrames(LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2).*
}

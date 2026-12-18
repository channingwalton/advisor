// -*- mode: Bluespec; -*-
/**
 * The frames that a card sends to the app, from its `card` frame to its last
 * frame, and how a cancel stops them.
 *
 * Source: sidecar/src/lanes.ts (`runCard`), sidecar/src/guardedRun.ts
 * (`guardedRun`), sidecar/src/throttle.ts (`throttle`), sidecar/src/cards.ts
 * (`cardOutcome`), sidecar/src/cancel.ts (`handleCancel`), the task timeout
 * of `run` in sidecar/src/agent.ts and sidecar/src/codex.ts; and the app's
 * side in App/Sources/Advisor/SidecarManager.swift (`handle` for `card` and
 * `card_update`, `Card.apply`, `Card.cancel`), AppServices.swift
 * (`stopAgents`), TranscriptView.swift (`onCancelCard`, `onDeleteCard`) and
 * `TranscriptStore.dismissCard`.
 *
 * A pooled lane runs one card at a time. `runCard` sets the lane's
 * `currentCardId` and sends the `card` frame (`Open`). While the agent runs,
 * each text or activity event asks the throttle for a frame: the first request
 * sends one at once, and the requests within the interval collapse into one
 * trailing frame. A frame is `Stream` once there is text, and `Pending` before
 * that. A text event clears the activity, and an activity event sets it; each
 * throttle frame carries the activity that is set. When the run ends,
 * `guardedRun` sends one terminal frame with `cardOutcome` of the result: `Done`
 * with the result's whole text when it has text (also when the run failed or
 * timed out after some text: "Stopped early"), else `Failed`. Then it cancels
 * the throttle, and `runCard` clears `currentCardId` and the card's entry in
 * `cancelledCards`. These steps run in one macrotask, so the spec takes them as
 * one action. The session's task timeout (180 s) starts with the run, in the
 * same macrotask as the `card` frame. When it fires, the run resolves with the
 * text so far and "timed out".
 *
 * Text lengths. A run has the length of guardedRun's `text` (each text event
 * makes it one longer), and a frame has the length of the answer text in its
 * body: the text for `Stream` and `Done`, 0 for "…", an error and "cancelled".
 * The result of a run can hold more text than the last text event (`more`).
 *
 * A cancel from the app goes to `handleCancel`. When a lane runs the card, it
 * adds the id to `cancelledCards` and interrupts the session; every later frame
 * of that run is then suppressed. It always sends a `Cancelled` frame, also for
 * a card that no lane runs (a cancel that arrives after the card ended): the
 * spec models that late frame, and the app keeps a done card done.
 * Assumption (INTERRUPT_ENDS_RUN): an interrupt that the agent answers ends
 * the run soon (Codex stops the turn; Claude ends it with a `result`, which
 * sidecar/src/agent.interrupt.sdk.test.ts checks on the bundled CLI). The
 * cancel picks whether the agent answers the interrupt: one that does not
 * models a wedged CLI, and the task timeout ends its run. Before the quiet
 * point, the run's own end can also come at any time.
 *
 * The user stops a card in three ways, each of which sends a cancel:
 * - Stop and Close (`appCancel`): `stopAgents` marks the card cancelled at
 *   once (`Card.cancel()`). From then on, a `pending` or `streaming` frame
 *   does not change the card, until a terminal frame (the sidecar's
 *   `cancelled`, or an answer) clears the mark (USE_CANCEL_STANDS).
 * - Skip (`appSkip`, `onCancelCard`): only the cancel; the card turns
 *   cancelled when the sidecar's `cancelled` frame arrives.
 * - Delete (`appDelete`, `onDeleteCard`): a cancel for a card that
 *   researches, and the card leaves the feed (`dismissCard`). The app then
 *   drops the frames of the card: `card_update` finds no card.
 *
 * The two channels are FIFO queues: frames to the app (`toApp`), and cancels to
 * the sidecar (`toSidecar`). The app applies each frame as `Card.apply` does:
 * its state, its body, the settled answer, and the activity line, which shows
 * only while the card researches.
 *
 * The abstract model: the list of frames that each card sent, with their
 * bodies, the cards that a cancel found running, the cards that the user
 * stopped, and the card's state in the app.
 *
 * Time. The clock moves by `tick`. Time does not pass a throttle timer that
 * is due: Node runs a due timer before later timers, so `tick` waits for it.
 * So the text of each text event gets a frame (or is suppressed for a
 * cancelled card) within INTERVAL ticks.
 *
 * Bounded liveness (issue #169). `quint run` has no fairness, so the checks
 * assume a quiet environment: at a point in a run (`goQuiet`), no new card
 * starts, the user stops nothing more, and the agent hangs: it sends no more
 * text or activity, and it never ends a run by itself. It still answers an
 * interrupt that it answers (see above). The frames and cancels in the
 * channels are still delivered, and the throttle's timers, the interrupts and
 * the task timeout still fire. `tick` (time passes) fires after the quiet
 * point only when none of them can run. The liveness invariants say that each
 * run ends and each card settles in the app within SETTLE_STEPS steps after
 * the quiet point, plus one step for each frame and two steps for each cancel
 * that waited in the channels then: the channels have no bound, so a fixed
 * bound would hold only for the run lengths that were measured. A hang makes
 * `tick` fire until the count passes the bound. A third one says that a run
 * of a card that the user stopped ends before time passes after the quiet
 * point, unless its agent ignored the interrupt: the interrupt ends it within
 * a round trip, not at the task timeout. Only the instances with QUIET_ODDS > 0
 * go quiet.
 *
 * Each guard of the invariants is a constant; each instance without one is a
 * counterexample demo:
 * - USE_TIMEOUT = false removes the session's task timeout. A hung agent then
 *   holds its lane and its card's spinner for ever.
 * - USE_FAILED_FRAME = false removes the `failed` frame of a run that fails
 *   with no text (an error result, a throw, or the timeout). A card whose run
 *   times out before any text then shows its spinner for ever.
 * - USE_THROTTLE_CANCEL = false removes `live.cancel()` from guardedRun's
 *   `finally`. A trailing frame then fires after the terminal frame, and the
 *   app shows a done card as streaming again, for ever.
 * - USE_CANCEL_FRAME = false removes the `cancelled` frame of `handleCancel`.
 *   A card that the user skipped then waits for a frame that never comes, as
 *   the run's later frames are suppressed, and shows its spinner for ever.
 * - USE_CLEANUP = false removes `cancelledCards.delete(cardId)` from runCard's
 *   `finally` (the code before #55). The id of a cancelled card then stays in
 *   the set for ever.
 * - INTERRUPT_ENDS_RUN = false: an interrupt does not end the run. A card that
 *   the user stopped then holds its lane until the task timeout.
 * - USE_CANCEL_STANDS = false: the app applies a `pending` or `streaming`
 *   frame to a card that it cancelled (the code before 2026-12-08). A frame in
 *   flight at Stop and Close then shows the card as streaming again.
 * - USE_INTERVAL = false: the throttle sends a frame for each event at once.
 * - USE_TRAILING = false: the throttle sets no trailing timer. The text of an
 *   event within the interval then waits for the next event.
 *
 * Measurement of the bound (CardFramesLive): in 60,000 runs of 60 steps
 * (seeds 1, 7 and 11), the longest settle after the quiet point took
 * SETTLE_STEPS = 12 steps on top of the backlog, and a bound of 11 fails.
 *
 * Left out: the text of the bodies (only their lengths), document lanes (their
 * cancel frame is `document_answer`; the same rules hold), reply and summary
 * lanes (the same `guardedRun`), follow-ups and re-summarise (a later run of
 * the same card, `settledBody` from an earlier answer, `replying`), the
 * app's refusal of a card that no request awaits, a sidecar crash, the close
 * of the window (it clears the store), and the lane's session recycle after a
 * failure.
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
  /// The assumption: an interrupt that the agent answers ends the run.
  const INTERRUPT_ENDS_RUN: bool
  /// `Card.apply` keeps a card that the app cancelled from a `pending` or
  /// `streaming` frame, until a terminal frame.
  const USE_CANCEL_STANDS: bool
  /// The throttle waits INTERVAL between two frames.
  const USE_INTERVAL: bool
  /// The throttle sets a trailing timer for an event within the interval.
  const USE_TRAILING: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point,
  /// on top of the messages that waited in the channels then.
  const SETTLE_STEPS: int

  type Frame =
    | Open       // `card`, state pending, from runCard
    | Pending    // card_update "pending", before any text
    | Stream     // card_update "streaming"
    | Done       // the terminal card_update "done"
    | Failed     // the terminal card_update "failed"
    | Cancelled  // card_update "cancelled", from handleCancel

  /// A frame with its body and its activity line. `body` is the length of
  /// the answer text in the frame's body.
  type Msg = { frame: Frame, body: int, activity: bool }

  type Phase = Running | Finished

  /// How a run ended.
  type End = NotEnded | ByAgent | ByTimeout | ByInterrupt

  /// One run of `runCard` and `guardedRun`, with its throttle.
  type CardRun = {
    lane: int,
    phase: Phase,
    text: int,          // the length of guardedRun's `text`
    activity: bool,     // guardedRun's `activity` is set
    last: int,          // the throttle's `last`; NEVER for -Infinity
    timer: int,         // the throttle's timer deadline; NONE when no timer
    deadline: int,      // the time at which the session's task timeout fires
    pendingSince: int,  // the time of the oldest request that the throttle has not served; NONE
    interrupted: bool,  // a cancel interrupted the run, and the agent answers it
    ignored: bool,      // a cancel interrupted the run, and the agent ignores it
    result: int,        // the length of the result's text; NONE until the run ends
    ended: End,
  }

  type AppState = APending | AStreaming | ADone | AFailed | ACancelled

  /// A card in the app's feed: its state, the length of its body, its
  /// `settledBody` (NONE when it has none), whether it shows an activity
  /// line, and whether the app cancelled it and waits for a terminal frame.
  type AppCard = { state: AppState, body: int, settledBody: int, activity: bool, cancelledLocally: bool }

  /// What the user did: the cards that Stop and Close cancelled, that the
  /// user skipped, that the user deleted, and the deleted cards that
  /// researched then.
  type User = { cancelled: Set[int], skipped: Set[int], deleted: Set[int], deletedResearching: Set[int] }

  /// The quiet part of a run. `on` after the quiet point; `steps` and `ticks`
  /// count the steps and the ticks after it, and `interruptEnds` the runs that
  /// an interrupt ended after it. The other fields record what was under way
  /// at the quiet point: `backlog` is one for each frame and two for each
  /// cancel in the channels, `running` the cards that a lane ran, `cancels`
  /// the cancels in flight, and `timerSet` a throttle timer.
  type Quiet = {
    on: bool,
    steps: int,
    ticks: int,
    interruptEnds: int,
    backlog: int,
    running: int,
    cancels: int,
    timerSet: bool,
  }

  type Stats = {
    coalesced: int, trailing: int, suppressed: int, lateCancels: int, timeouts: int,
    textTimeouts: int, interruptEnds: int, ignoredTimeouts: int, trailingAtBound: int,
    droppedAfterDelete: int, droppedAfterCancel: int,
  }

  pure val NEVER: int = -100
  pure val NONE: int = -1
  pure val NOT_QUIET: Quiet =
    { on: false, steps: 0, ticks: 0, interruptEnds: 0, backlog: 0, running: 0, cancels: 0, timerSet: false }
  pure val NO_STATS: Stats = {
    coalesced: 0, trailing: 0, suppressed: 0, lateCancels: 0, timeouts: 0,
    textTimeouts: 0, interruptEnds: 0, ignoredTimeouts: 0, trailingAtBound: 0,
    droppedAfterDelete: 0, droppedAfterCancel: 0,
  }
  pure val NO_USER: User = { cancelled: Set(), skipped: Set(), deleted: Set(), deletedResearching: Set() }
  /// The card that `openCard` adds, before the `card` frame applies.
  pure val NEW_CARD: AppCard =
    { state: APending, body: 0, settledBody: NONE, activity: false, cancelledLocally: false }

  /// The `currentCardId` of each lane; 0 when none.
  var currentCard: int -> int
  var cancelledCards: Set[int]
  var runs: int -> CardRun
  var now: int
  var toApp: List[(int, Msg)]
  var toSidecar: List[int]
  var app: int -> AppCard
  /// The abstract model: the frames that each card sent, in order.
  var sent: int -> List[Msg]
  /// The abstract model: the times of the throttle's frames of each card.
  var throttleTimes: int -> List[int]
  /// The abstract model: the cards that a cancel found running.
  var cancelledWhileRunning: Set[int]
  /// The abstract model: what the user did.
  var user: User
  var stats: Stats
  /// The quiet part of the run, for the liveness invariants.
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def isTerminal(f: Frame): bool = f == Done or f == Failed or f == Cancelled

  pure def isResearchingState(s: AppState): bool = s == APending or s == AStreaming

  pure def isResearching(c: AppCard): bool = isResearchingState(c.state)

  /// The throttle's `fn`: a frame with the text and the activity so far.
  pure def throttleMsg(r: CardRun): Msg =
    { frame: if (r.text > 0) Stream else Pending, body: r.text, activity: r.activity }

  /// `cardOutcome` of a result with `result` text: `done` with the text, or
  /// `failed` with no text.
  pure def outcome(result: int): Msg =
    if (result > 0) { frame: Done, body: result, activity: false }
    else { frame: Failed, body: 0, activity: false }

  /// `Card.apply` for a sidecar frame (each has a body), and `openCard`. The
  /// activity line shows only while the card researches.
  pure def applyFrame(c: AppCard, m: Msg): AppCard =
    if (USE_CANCEL_STANDS and c.cancelledLocally and (m.frame == Pending or m.frame == Stream)) c
    else {
      val applied = match m.frame {
        | Open => { ...NEW_CARD, body: m.body }
        | Pending => { ...c, state: APending, body: m.body }
        | Stream => { ...c, state: AStreaming, body: m.body }
        | Done => { ...c, state: ADone, body: m.body, settledBody: m.body, cancelledLocally: false }
        | Failed => { ...c, state: AFailed, body: m.body, cancelledLocally: false }
        | Cancelled =>
          if (c.settledBody != NONE) { ...c, state: ADone, body: c.settledBody, cancelledLocally: false }
          else { ...c, state: ACancelled, body: m.body, cancelledLocally: false }
      }
      { ...applied, activity: isResearching(applied) and m.activity }
    }

  /// `Card.cancel()`: `apply(body: nil, state: "cancelled")`, and the mark
  /// that the app waits for the sidecar's terminal frame.
  pure def applyLocalCancel(c: AppCard): AppCard = {
    val applied = if (c.settledBody != NONE) { ...c, state: ADone, body: c.settledBody } else { ...c, state: ACancelled }
    { ...applied, activity: false, cancelledLocally: USE_CANCEL_STANDS }
  }

  /// The frames after the first terminal frame are only late `Cancelled` ones.
  pure def terminalIsFinalFor(msgs: List[Msg]): bool =
    msgs.indices().forall(i => msgs.indices().forall(j =>
      (i < j and isTerminal(msgs[i].frame)) implies msgs[j].frame == Cancelled))

  // ---------------------------------------------------------------- guards

  def runningCards: Set[int] = LANES.map(l => currentCard.get(l)).exclude(Set(0))

  /// The cards that the user stopped while they researched in the app.
  def userStopped: Set[int] = user.cancelled.union(user.skipped).union(user.deletedResearching)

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

  /// An interrupt that the agent answers ends the run of card `id`.
  def canInterruptEnd(id: int): bool = and {
    INTERRUPT_ENDS_RUN,
    runs.keys().contains(id),
    runs.get(id).phase == Running,
    runs.get(id).interrupted,
  }

  /// A cancel waits for the sidecar.
  def canSidecarCancel: bool = toSidecar.length() > 0

  /// A frame waits for the app.
  def canAppReceive: bool = toApp.length() > 0

  /// A throttle timer is due: time does not pass it.
  def anyTimerDue: bool = runs.keys().exists(id => canTimerFire(id))

  /// A reaction can run.
  def anyReactionCanRun: bool = or {
    canAppReceive,
    canSidecarCancel,
    runs.keys().exists(id => canTimerFire(id) or canTimeOut(id) or canInterruptEnd(id)),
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
    user' = NO_USER,
    stats' = NO_STATS,
    quiet' = NOT_QUIET,
  }

  /// `runCard` up to its `await`: the lane takes the card, the `card` frame
  /// goes out, and the session's task timeout starts.
  action startCard(lane: int): bool = {
    val id = runs.keys().size() + 1
    val open = { frame: Open, body: 0, activity: false }
    all {
      not(quiet.on),
      currentCard.get(lane) == 0,
      runs.keys().size() < MAX_CARDS,
      currentCard' = currentCard.set(lane, id),
      cancelledCards' = cancelledCards,
      runs' = runs.put(id, {
        lane: lane, phase: Running, text: 0, activity: false, last: NEVER, timer: NONE,
        deadline: now + TIMEOUT, pendingSince: NONE, interrupted: false, ignored: false,
        result: NONE, ended: NotEnded,
      }),
      now' = now,
      toApp' = toApp.append((id, open)),
      toSidecar' = toSidecar,
      app' = app,
      sent' = sent.put(id, List(open)),
      throttleTimes' = throttleTimes.put(id, List()),
      cancelledWhileRunning' = cancelledWhileRunning,
      user' = user,
      stats' = stats,
      quiet' = counted,
    }
  }

  /// `onText` (`text`) or `onActivity` of a running card, then `live.request()`.
  action agentEvent(id: int, text: bool): bool = {
    val r0 = runs.get(id)
    val r = { ...r0, text: if (text) r0.text + 1 else r0.text, activity: not(text) }
    val coalesce = r.timer != NONE
    val fireNow = not(coalesce) and (not(USE_INTERVAL) or r.last + INTERVAL - now <= 0)
    val send = fireNow and not(cancelledCards.contains(id))
    all {
      not(quiet.on),
      runs.keys().contains(id),
      r0.phase == Running,
      currentCard' = currentCard,
      cancelledCards' = cancelledCards,
      runs' = runs.set(id,
        if (coalesce) r
        else if (fireNow) { ...r, last: now, pendingSince: NONE }
        else if (USE_TRAILING) { ...r, timer: r.last + INTERVAL, pendingSince: now }
        else { ...r, pendingSince: if (r.pendingSince == NONE) now else r.pendingSince }),
      now' = now,
      toApp' = if (send) toApp.append((id, throttleMsg(r))) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(throttleMsg(r))) else sent,
      throttleTimes' = if (fireNow) throttleTimes.set(id, throttleTimes.get(id).append(now)) else throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      user' = user,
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
      runs' = runs.set(id, { ...r, timer: NONE, last: now, pendingSince: NONE }),
      now' = now,
      toApp' = if (send) toApp.append((id, throttleMsg(r))) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(throttleMsg(r))) else sent,
      throttleTimes' = throttleTimes.set(id, throttleTimes.get(id).append(now)),
      cancelledWhileRunning' = cancelledWhileRunning,
      user' = user,
      stats' = {
        ...stats,
        trailing: stats.trailing + 1,
        suppressed: stats.suppressed + (if (send) 0 else 1),
        trailingAtBound: stats.trailingAtBound +
          (if (r.pendingSince != NONE and now == r.pendingSince + INTERVAL) 1 else 0),
      },
      quiet' = counted,
    }
  }

  /// The end of a run with `result` text: guardedRun's terminal frame (unless
  /// the card is cancelled), `live.cancel()`, and runCard's `finally`.
  action endRun(id: int, result: int, how: End): bool = {
    val r = runs.get(id)
    val cancelled = cancelledCards.contains(id)
    val final = outcome(result)
    val send = not(cancelled) and (final.frame == Done or USE_FAILED_FRAME)
    all {
      currentCard' = currentCard.set(r.lane, 0),
      cancelledCards' = if (USE_CLEANUP) cancelledCards.exclude(Set(id)) else cancelledCards,
      runs' = runs.set(id, {
        ...r,
        phase: Finished,
        timer: if (USE_THROTTLE_CANCEL) NONE else r.timer,
        pendingSince: NONE,
        result: result,
        ended: how,
      }),
      now' = now,
      toApp' = if (send) toApp.append((id, final)) else toApp,
      toSidecar' = toSidecar,
      app' = app,
      sent' = if (send) sent.set(id, sent.get(id).append(final)) else sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      user' = user,
      stats' = {
        ...stats,
        suppressed: stats.suppressed + (if (cancelled) 1 else 0),
        timeouts: stats.timeouts + (if (how == ByTimeout) 1 else 0),
        textTimeouts: stats.textTimeouts + (if (how == ByTimeout and result > 0 and send) 1 else 0),
        ignoredTimeouts: stats.ignoredTimeouts + (if (how == ByTimeout and r.ignored) 1 else 0),
        interruptEnds: stats.interruptEnds + (if (how == ByInterrupt) 1 else 0),
      },
      quiet' = if (quiet.on and how == ByInterrupt) { ...counted, interruptEnds: quiet.interruptEnds + 1 }
               else counted,
    }
  }

  /// The agent ends the run by itself. `more`: the result has more text than
  /// the last text event gave.
  action runEnds(id: int, more: bool): bool = all {
    not(quiet.on),
    runs.keys().contains(id),
    runs.get(id).phase == Running,
    endRun(id, runs.get(id).text + (if (more) 1 else 0), ByAgent),
  }

  /// The session's task timeout fires: the run resolves with the text so far
  /// and "timed out".
  action timeOut(id: int): bool = all {
    canTimeOut(id),
    endRun(id, runs.get(id).text, ByTimeout),
  }

  /// The agent answers the interrupt of a cancel: the run ends. Its frame is
  /// suppressed, as the card is cancelled.
  action interruptEnds(id: int): bool = all {
    canInterruptEnd(id),
    endRun(id, runs.get(id).text, ByInterrupt),
  }

  /// `handleCancel` for the oldest cancel from the app. `answers`: the agent
  /// answers the interrupt.
  action sidecarCancel(answers: bool): bool = {
    val id = toSidecar[0]
    val running = LANES.exists(l => currentCard.get(l) == id)
    val cancelledMsg = { frame: Cancelled, body: 0, activity: false }
    all {
      canSidecarCancel,
      currentCard' = currentCard,
      cancelledCards' = if (running) cancelledCards.union(Set(id)) else cancelledCards,
      runs' = if (running)
                runs.set(id, { ...runs.get(id),
                  interrupted: runs.get(id).interrupted or answers,
                  ignored: runs.get(id).ignored or not(answers) })
              else runs,
      now' = now,
      toApp' = if (USE_CANCEL_FRAME) toApp.append((id, cancelledMsg)) else toApp,
      toSidecar' = toSidecar.slice(1, toSidecar.length()),
      app' = app,
      sent' = if (USE_CANCEL_FRAME) sent.set(id, sent.get(id).append(cancelledMsg)) else sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = if (running) cancelledWhileRunning.union(Set(id)) else cancelledWhileRunning,
      user' = user,
      stats' = { ...stats, lateCancels: stats.lateCancels + (if (running) 0 else 1) },
      quiet' = counted,
    }
  }

  /// The app reads the oldest frame. A `card_update` for a card that the app
  /// does not hold (a deleted one) is dropped.
  action appReceive: bool = {
    val id = toApp[0]._1
    val m = toApp[0]._2
    val held = app.keys().contains(id)
    val dropped = held and USE_CANCEL_STANDS and app.get(id).cancelledLocally and
      (m.frame == Pending or m.frame == Stream)
    all {
      canAppReceive,
      currentCard' = currentCard,
      cancelledCards' = cancelledCards,
      runs' = runs,
      now' = now,
      toApp' = toApp.slice(1, toApp.length()),
      toSidecar' = toSidecar,
      app' = if (m.frame == Open) app.put(id, applyFrame(NEW_CARD, m))
             else if (held) app.set(id, applyFrame(app.get(id), m))
             else app,
      sent' = sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      user' = user,
      stats' = {
        ...stats,
        droppedAfterDelete: stats.droppedAfterDelete + (if (user.deleted.contains(id)) 1 else 0),
        droppedAfterCancel: stats.droppedAfterCancel + (if (dropped) 1 else 0),
      },
      quiet' = counted,
    }
  }

  /// Stop and Close (`stopAgents`) on a card that researches in the app:
  /// `sendCancel`, and `Card.cancel()`.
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
    user' = { ...user, cancelled: user.cancelled.union(Set(id)) },
    stats' = stats,
    quiet' = counted,
  }

  /// Skip on a card that researches (`onCancelCard`): only `sendCancel`. The
  /// card turns cancelled when the sidecar's frame arrives.
  action appSkip(id: int): bool = all {
    not(quiet.on),
    app.keys().contains(id),
    isResearching(app.get(id)),
    currentCard' = currentCard,
    cancelledCards' = cancelledCards,
    runs' = runs,
    now' = now,
    toApp' = toApp,
    toSidecar' = toSidecar.append(id),
    app' = app,
    sent' = sent,
    throttleTimes' = throttleTimes,
    cancelledWhileRunning' = cancelledWhileRunning,
    user' = { ...user, skipped: user.skipped.union(Set(id)) },
    stats' = stats,
    quiet' = counted,
  }

  /// Delete (`onDeleteCard`): `sendCancel` for a card that researches, then
  /// `dismissCard`.
  action appDelete(id: int): bool = {
    val researching = app.keys().contains(id) and isResearching(app.get(id))
    all {
      not(quiet.on),
      app.keys().contains(id),
      currentCard' = currentCard,
      cancelledCards' = cancelledCards,
      runs' = runs,
      now' = now,
      toApp' = toApp,
      toSidecar' = if (researching) toSidecar.append(id) else toSidecar,
      app' = app.keys().exclude(Set(id)).mapBy(k => app.get(k)),
      sent' = sent,
      throttleTimes' = throttleTimes,
      cancelledWhileRunning' = cancelledWhileRunning,
      user' = { ...user,
        deleted: user.deleted.union(Set(id)),
        deletedResearching: if (researching) user.deletedResearching.union(Set(id)) else user.deletedResearching,
      },
      stats' = stats,
      quiet' = counted,
    }
  }

  /// The quiet point: from here on no new card starts, the user stops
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
    user' = user,
    stats' = stats,
    quiet' = {
      ...NOT_QUIET,
      on: true,
      backlog: toApp.length() + 2 * toSidecar.length(),
      running: runningCards.size(),
      cancels: toSidecar.length(),
      timerSet: runs.keys().exists(id => runs.get(id).timer != NONE),
    },
  }

  /// Time passes, but not past a throttle timer that is due. After the quiet
  /// point, only when no reaction can run: a hang makes this the only step.
  action tick: bool = all {
    not(anyTimerDue),
    quiet.on implies not(anyReactionCanRun),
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
    user' = user,
    stats' = stats,
    quiet' = if (quiet.on) { ...counted, ticks: quiet.ticks + 1 } else quiet,
  }

  action step = {
    nondet lane = LANES.oneOf()
    nondet id = 1.to(MAX_CARDS).oneOf()
    nondet text = Set(true, false).oneOf()
    nondet more = Set(true, false).oneOf()
    nondet answers = Set(true, false).oneOf()
    // A card's end and the user's actions on a card are rarer than its
    // events: one pick in three. A delete is rarer still: it removes the card
    // from the app.
    nondet rarePick = 0.to(5).oneOf()
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    any {
      startCard(lane),
      agentEvent(id, text),
      timerFires(id),
      all { rarePick <= 1, runEnds(id, more) },
      timeOut(id),
      interruptEnds(id),
      sidecarCancel(answers),
      appReceive,
      all { rarePick <= 1, appCancel(id) },
      all { rarePick <= 1, appSkip(id) },
      all { rarePick == 0, appDelete(id) },
      all { quietPick == 1, goQuiet },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  def framesInFlight(id: int): bool = toApp.indices().exists(i => toApp[i]._1 == id)

  /// The kinds of the frames that card `id` sent, in order.
  def framesOf(id: int): List[Frame] = sent.get(id).foldl(List(), (l, m) => l.append(m.frame))

  /// The bodies of the frames that card `id` sent, in order.
  def bodiesOf(id: int): List[int] = sent.get(id).foldl(List(), (l, m) => l.append(m.body))

  /// Card `id` sent a frame of kind `f`.
  def sentFrame(id: int, f: Frame): bool =
    sent.keys().contains(id) and sent.get(id).indices().exists(i => sent.get(id)[i].frame == f)

  /// The user deleted card `id`, or the app holds it and `p` holds for it.
  def appCardIs(id: int, p: AppCard => bool): bool =
    user.deleted.contains(id) or (app.keys().contains(id) and p(app.get(id)))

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
      sent.get(id)[0].frame == Open,
      sent.get(id).indices().forall(i => i == 0 or sent.get(id)[i].frame != Open),
    })

  /// No frame after a terminal frame, except a late `Cancelled`: no stream and
  /// no answer after a cancel, and nothing after the answer (issue #55, #66).
  invariant terminalIsFinal: bool = sent.keys().forall(id => terminalIsFinalFor(sent.get(id)))

  /// A card whose run ended sent a terminal frame.
  invariant finishedHasTerminal: bool =
    runs.keys().forall(id => runs.get(id).phase == Finished implies
      sent.get(id).indices().exists(i => isTerminal(sent.get(id)[i].frame)))

  /// The throttle's frames of a card are at least one interval apart.
  invariant throttleSpacing: bool =
    throttleTimes.keys().forall(id => throttleTimes.get(id).indices().forall(i =>
      i == 0 or throttleTimes.get(id)[i] - throttleTimes.get(id)[i - 1] >= INTERVAL))

  /// The text of each text or activity event gets a frame within INTERVAL
  /// ticks: the throttle serves each request by then (a frame, or a
  /// suppressed one for a cancelled card), or the run's terminal frame does.
  invariant textFramedInTime: bool =
    runs.keys().forall(id => runs.get(id).pendingSince != NONE implies
      now <= runs.get(id).pendingSince + INTERVAL)

  /// The `done` frame holds the result's whole text, and no earlier or later
  /// frame of the card holds more.
  invariant terminalHoldsWholeText: bool =
    sent.keys().forall(id => sent.get(id).indices().forall(i => sent.get(id)[i].frame == Done implies and {
      sent.get(id)[i].body == runs.get(id).result,
      sent.get(id).indices().forall(j => sent.get(id)[j].body <= sent.get(id)[i].body),
    }))

  /// Once the app has every frame of a card that sent its answer, the card
  /// shows the whole answer.
  invariant appShowsWholeAnswer: bool =
    runs.keys().forall(id => (sentFrame(id, Done) and not(framesInFlight(id))) implies
      appCardIs(id, c => c.body == runs.get(id).result))

  /// The activity line shows only while the card researches.
  invariant activityOnlyWhileResearching: bool =
    app.keys().forall(id => app.get(id).activity implies isResearching(app.get(id)))

  /// A card that Stop and Close cancelled never researches again: a frame in
  /// flight at the cancel does not show it as streaming.
  invariant localCancelStands: bool =
    user.cancelled.forall(id => app.keys().contains(id) implies not(isResearching(app.get(id))))

  /// Once the app has every frame of a card that ended, the card is settled in
  /// the app: no card researches for ever.
  invariant appSettles: bool =
    runs.keys().forall(id => (runs.get(id).phase == Finished and not(framesInFlight(id))) implies
      appCardIs(id, c => not(isResearching(c))))

  /// A card that a cancel found running ends cancelled in the app.
  invariant cancelWins: bool =
    cancelledWhileRunning.forall(id => (runs.get(id).phase == Finished and not(framesInFlight(id))) implies
      appCardIs(id, c => c.state == ACancelled))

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
  /// that opened shows done, failed or cancelled, or the user deleted it.
  def cardsSettled: bool = and {
    toApp == List(),
    toSidecar == List(),
    runs.keys().forall(id => appCardIs(id, c => not(isResearching(c)))),
  }

  /// Each run ends within the bound, also when the agent hangs: the task
  /// timeout ends it, and runCard's `finally` frees the lane and the card's
  /// entry in `cancelledCards`. A deleted card frees its lane too.
  invariant runsEndInTime: bool = settleDue implies runsSettled

  /// Each card settles in the app within the bound after the sidecar stops
  /// sending: no card shows its spinner for ever, also after a Skip.
  invariant cardsSettleInTime: bool = settleDue implies cardsSettled

  /// After the quiet point, time passes only when no run of a card that the
  /// user stopped (Stop and Close, Skip, or Delete) still runs, unless its
  /// agent ignored the interrupt: the interrupt ends the run within a round
  /// trip, not at the task timeout.
  invariant stoppedRunsEndInTime: bool =
    (quiet.on and quiet.ticks > 0) implies
      userStopped.forall(id => runs.get(id).phase == Running implies runs.get(id).ignored)

  // ---------------------------------------------------------------- observations

  def sentSome(f: Frame): bool = sent.keys().exists(id => sentFrame(id, f))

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
  observation answerAfterLocalCancel: bool =
    user.cancelled.exists(id => app.keys().contains(id) and app.get(id).state == ADone)
  /// The session's task timeout ended a run.
  observation timedOut: bool = stats.timeouts > 0
  /// A run that timed out after some text sent its text as the answer.
  observation timedOutWithText: bool = stats.textTimeouts > 0
  /// The answer held more text than the last streamed frame.
  observation wholeTextInTerminal: bool =
    runs.keys().exists(id => sentFrame(id, Done) and runs.get(id).result > runs.get(id).text)
  /// A trailing frame fired at the bound: INTERVAL ticks after its request.
  observation trailingAtBound: bool = stats.trailingAtBound > 0
  /// The app shows the activity line of a card.
  observation activityShown: bool = app.keys().exists(id => app.get(id).activity)
  /// The app shows the activity line of a card that streams.
  observation activityWhileStreaming: bool =
    app.keys().exists(id => app.get(id).activity and app.get(id).state == AStreaming)
  /// The app dropped a frame of a card that Stop and Close cancelled.
  observation frameDroppedAfterCancel: bool = stats.droppedAfterCancel > 0
  /// A card that the user skipped shows cancelled.
  observation skipSettled: bool =
    user.skipped.exists(id => app.keys().contains(id) and app.get(id).state == ACancelled)
  /// A card that the user deleted while it researched freed its lane.
  observation deletedRunEnded: bool =
    user.deletedResearching.exists(id => runs.get(id).phase == Finished)
  /// The app dropped a frame of a deleted card.
  observation frameAfterDelete: bool = stats.droppedAfterDelete > 0
  /// An interrupt ended a run.
  observation interruptEnded: bool = stats.interruptEnds > 0
  /// The task timeout ended a run whose agent ignored the interrupt.
  observation interruptIgnored: bool = stats.ignoredTimeouts > 0
}

/// The instance that `quint run` uses for the safety invariants. It never
/// goes quiet. Its timeout is long, so that most runs end by the agent, and
/// the runs stream as long as before the timeout was in the spec.
module CardFramesSmall {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 12,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// The instance of the liveness invariants: runs go quiet, often early, so
/// that most of them reach the bound. The bound: after the quiet point, each
/// of the two lanes has at most a trailing timer, its frame, the end of the
/// run (the timeout or an interrupt) and its frame (4 steps each), and time
/// passes for at most TIMEOUT ticks. So SETTLE_STEPS = TIMEOUT + 4 * 2 = 12,
/// the smallest bound that the measurement found.
module CardFramesLive {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*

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
  /// An interrupt ended a run after the quiet point, before the task timeout.
  observation quietInterruptEnded: bool = quiet.interruptEnds > 0
}

/// Counterexample demo: the session has no task timeout. A hung agent holds
/// its lane and its card's spinner.
module CardFramesNoTimeout {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = false, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: a run that fails sends no `failed` frame. A card whose
/// run times out before any text keeps its spinner.
module CardFramesNoFailedFrame {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = false, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: the end of a run does not cancel the throttle. A
/// trailing frame after the answer shows a done card as streaming.
module CardFramesNoThrottleCancel {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = false,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: `handleCancel` sends no `cancelled` frame. A card that
/// the user skipped keeps its spinner.
module CardFramesNoCancelFrame {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = false, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: runCard's `finally` keeps a cancelled card in
/// `cancelledCards` (the code before #55).
module CardFramesNoCleanup {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = false, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo of the assumption: an interrupt does not end the run.
/// A card that the user stopped holds its lane until the task timeout.
module CardFramesNoInterrupt {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 4,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = false, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 1, SETTLE_STEPS = 12).*
}

/// Counterexample demo: the app applies a stream frame to a card that it
/// cancelled (the code before 2026-12-08). A frame in flight at Stop and
/// Close shows the card as streaming again.
module CardFramesStreamAfterCancel {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 12,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = false,
    USE_INTERVAL = true, USE_TRAILING = true, QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// Counterexample demo: the throttle has no interval. A frame goes to the app
/// for each piece of text.
module CardFramesNoInterval {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 12,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = false, USE_TRAILING = true, QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// Counterexample demo: the throttle sets no trailing timer. The last text
/// before a pause of the agent does not show.
module CardFramesNoTrailing {
  import CardFrames(
    LANES = Set(1, 2), MAX_CARDS = 3, INTERVAL = 2, TIMEOUT = 12,
    USE_TIMEOUT = true, USE_FAILED_FRAME = true, USE_THROTTLE_CANCEL = true,
    USE_CANCEL_FRAME = true, USE_CLEANUP = true, INTERRUPT_ENDS_RUN = true, USE_CANCEL_STANDS = true,
    USE_INTERVAL = true, USE_TRAILING = false, QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

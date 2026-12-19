// -*- mode: Bluespec; -*-
/**
 * The start, stop and recovery lifecycle of the recorder: the capture
 * sources (microphone, system audio), the two speech engines (the sinks),
 * and the serial chain that runs each lifecycle operation.
 *
 * Source: App/Sources/Advisor/Recorder.swift (`Recorder`: `start`,
 * `requestStop`, `performStart`, `performStop`, `recoverFromSpeechEnd`,
 * `performRecovery`, `microphoneStopped`, `systemAudioStopped`,
 * `scheduleSourceRestart`, `restartSource`, `enqueueLifecycle`).
 *
 * The code state (`r`) mirrors the main-actor fields and the atomics:
 * `desiredRunning`, `lifecycleEpoch`, `stopQueued`, `recoveryInFlight`,
 * `sinksMayBeActive`, `micCaptureActive`, `systemActive`, `samplesEnabled`,
 * `speechRunToken`, `micRun`, and the store's `listening`.
 *
 * `enqueueLifecycle` makes a FIFO chain (`chain`): an operation starts when
 * the one before it ends. Granularity: an operation runs one segment at a
 * time, from one `await` that waits to the next, so the main actor can run a
 * request (start, stop) or a callback between two segments. `pc` is the
 * segment. A call that does not suspend makes no segment: `stopSystem` with no
 * system capture, and a start without system audio. So a test can hold the
 * real code at each boundary (RecorderLifecycleTraceTests.swift).
 * `stopSinksIfNeeded` waits for both engines, and is one step here.
 * The effect of an awaited call happens in the segment that makes the call.
 * Requests and callbacks are atomic, because they do not await.
 *
 * The environment (`env`) is the hardware and the engines: whether each
 * source and each engine runs, and the callbacks that wait on the main actor
 * (an engine that ended by itself, a source that stopped by itself, a retry
 * timer of a failed source restart). Each fallible call (permission, engine
 * start, capture start) takes its result from a nondeterministic `ok`.
 *
 * USE_EPOCH = false removes the `isCurrent(epoch)` checks: `isCurrent`
 * always holds. That instance is a counterexample demo: a start that a stop
 * superseded resumes, and turns the microphone on after the stop.
 *
 * The abstract model is the user's requests: whether the last one was
 * Listen (`wanted`), and whether the recorder gave up by itself since then
 * (`gaveUp`: permission denied, an engine or a source that failed to start).
 *
 * Bounded liveness (issue #170; see README.md). At the quiet point
 * (`goQuiet`), the user asks for nothing more, and no engine and no source
 * stops by itself. With `broken`, no permission, engine or source start
 * succeeds again. Each awaited call still returns (ENGINES_ANSWER). After it
 * only the chain, the callbacks that wait and the retry timers run, and
 * `tick` (time passes) fires only when none of them can. Then, within
 * SETTLE_STEPS steps:
 * - a stop that the user or the recorder asked for is complete: nothing runs
 *   (`stopCompletesInTime`);
 * - no lifecycle work is left, and the window shows Listening exactly when
 *   the recorder wants to run (`lifecycleSettlesInTime`): a start ended as
 *   running, or it failed and the recorder gave up.
 * The restart budget counts after the quiet point: all its attempts fall in
 * one window, because a retry comes after 0.5 s and the window is 60 s.
 * Measured: in 60,000 runs of 70 steps (seeds 1, 2 and 3), each settle took
 * at most 13 steps, and SETTLE_STEPS = 18 adds a margin.
 * Each instance without one of these is a counterexample demo:
 * - USE_BUDGET = false removes the restart budget: a source that cannot start
 *   is tried again for ever.
 * - ENGINES_ANSWER = false takes out the assumption that each awaited call
 *   returns. The recorder has no timeout, so a wedged engine then holds the
 *   chain, and the stop behind it, for ever (issue #140). RecordingClose.qnt
 *   specifies the deadline that lets a close go on without it.
 *
 * Left out: the transcript path (finals, the echo dedup, the session
 * generation, `drainTranscripts`), mute, the status texts, the device, and
 * the drain that a stop with no lifecycle work queues. The answer of the
 * restart budget is nondeterministic, or a count (ROLL_BUDGET);
 * TimingPolicyTests.swift checks the sliding window.
 */
module RecorderLifecycle {
  /// true models the `isCurrent(epoch)` checks. false removes them.
  const USE_EPOCH: bool
  /// The most lifecycle operations in the chain (keeps the runs small).
  const MAX_CHAIN: int
  /// true models the restart budget after the quiet point.
  const USE_BUDGET: bool
  /// true: before the quiet point, the answer of the restart budget is a
  /// roll, because its window can pass at any time. false: the whole run falls
  /// in one window, so the budget allows RESTART_LIMIT attempts of each source
  /// after each start, as in a replay.
  const ROLL_BUDGET: bool
  /// The attempts that the budget allows each source in one window.
  const RESTART_LIMIT: int
  /// The assumption that each awaited call of an operation returns.
  const ENGINES_ANSWER: bool
  /// The picks, of 10, that lose the microphone, and those that lose the system audio.
  const LOSS_PICKS: int
  /// A waiting report of a lost source can run on one pick in REPORT_ODDS (1: on each).
  const REPORT_ODDS: int
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point.
  const SETTLE_STEPS: int

  type Source = Mic | Sys

  type OpKind = OpStart | OpStop | OpRecover | OpRestart

  /// One queued lifecycle operation. `epoch`, `token` and `withSystem` are
  /// the arguments that the closure captured (`captureSystem` for a start,
  /// `restartSystem` for a recovery); `source` is for a source restart; `pc`
  /// is the next segment; `ok` holds the result of the last awaited call.
  type Op = { kind: OpKind, epoch: int, token: int, withSystem: bool, source: Source, pc: int, ok: bool }

  type Recorder = {
    desiredRunning: bool,
    lifecycleEpoch: int,
    stopQueued: bool,
    recoveryInFlight: bool,
    sinksMayBeActive: bool,
    micCaptureActive: bool,
    systemActive: bool,
    samplesEnabled: bool,
    listening: bool,
    speechRunToken: int,
    micRun: int,
    // The attempts that `micRestarts` and `systemRestarts` hold.
    micRestarts: int,
    sysRestarts: int,
  }

  /// A retry timer. `attempt` is the number of the failed attempt, so two
  /// failed restarts in one epoch are two timers.
  type Retry = { source: Source, epoch: int, attempt: int }

  type SpeechEnd = { token: int, micSide: bool }

  type Environment = {
    micRunning: bool,
    sysRunning: bool,
    micEngine: bool,
    sysEngine: bool,
    // The run token that the engines were started with.
    engineToken: int,
    // The `micRun` of the running microphone capture.
    captureRun: int,
    // Callbacks that wait on the main actor. An engine end carries the run
    // token, and which engine ended, so two ends are two callbacks.
    speechEnds: Set[SpeechEnd],
    micLosses: Set[int],
    // The system-audio losses that wait. A loss carries nothing, so they are a count.
    sysLosses: int,
    retries: Set[Retry],
  }

  type Note =
    | Listening | Stopped | PermissionDenied | StartFailed | Recovered | RecoveryFailed
    | MicRestarted | SysRestarted | RestartRefused | RestartRetried | SupersededStart
    | StopDuringStart | SysStartFailed | StaleMicLoss

  type Abstract = { wanted: bool, gaveUp: bool, seen: Set[Note] }

  type World = { r: Recorder, chain: List[Op], env: Environment, abs: Abstract }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // After the quiet point, no permission, engine or source start succeeds.
    broken: bool,
    // The steps after the quiet point.
    steps: int,
    // The restarts of each source that the budget allowed after it.
    restarts: Source -> int,
    // What held at the quiet point (for the observations): a stop waited or
    // ran, a start waited or ran, and a source was lost.
    stopping: bool,
    starting: bool,
    sourceLost: bool,
  }

  var r: Recorder
  var chain: List[Op]
  var env: Environment
  var abs: Abstract
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def note(w: World, n: Note): World = { ...w, abs: { ...w.abs, seen: w.abs.seen.union(Set(n)) } }

  /// `isCurrent(_:)`.
  pure def isCurrent(useEpoch: bool, rec: Recorder, epoch: int): bool =
    not(useEpoch) or (rec.desiredRunning and rec.lifecycleEpoch == epoch)

  pure def op(kind: OpKind, epoch: int, token: int, withSystem: bool, source: Source): Op =
    { kind: kind, epoch: epoch, token: token, withSystem: withSystem, source: source, pc: 0, ok: true }

  /// `enqueueLifecycle(_:)`.
  pure def enqueue(w: World, o: Op): World = { ...w, chain: w.chain.append(o) }

  /// The head operation ends.
  pure def finish(w: World): World = { ...w, chain: w.chain.slice(1, w.chain.length()) }

  /// The head operation moves to segment `pc`, with the result `ok` of its awaited call.
  pure def resumeAt(w: World, pc: int, ok: bool): World =
    { ...w, chain: w.chain.replaceAt(0, { ...w.chain[0], pc: pc, ok: ok }) }

  /// `stopMicrophoneSource()`.
  pure def stopMicSource(w: World): World =
    if (w.r.micCaptureActive)
      { ...w, r: { ...w.r, micCaptureActive: false }, env: { ...w.env, micRunning: false } }
    else w

  /// `stopSystem()`: the awaited stop happens in this segment.
  pure def stopSystem(w: World): World =
    if (w.r.systemActive)
      { ...w, r: { ...w.r, systemActive: false }, env: { ...w.env, sysRunning: false } }
    else w

  /// `stopSinksIfNeeded()`: both awaited engine stops happen in this segment.
  pure def stopSinks(w: World): World =
    if (w.r.sinksMayBeActive)
      { ...w, r: { ...w.r, sinksMayBeActive: false }, env: { ...w.env, micEngine: false, sysEngine: false } }
    else w

  /// `startMicrophoneSource(device:)`, which throws when `ok` is false.
  pure def startMicSource(w: World, ok: bool): World = {
    val newRun = w.r.micRun + 1
    if (ok)
      { ...w, r: { ...w.r, micRun: newRun, micCaptureActive: true }, env: { ...w.env, micRunning: true, captureRun: newRun } }
    else { ...w, r: { ...w.r, micRun: newRun } }
  }

  /// `requestStop(status:)`. `byUser` is false when the recorder gives up by itself.
  pure def requestStop(w: World, byUser: bool): World = {
    val rec = w.r
    val hasWork = rec.desiredRunning or rec.sinksMayBeActive or rec.micCaptureActive
      or rec.systemActive or rec.recoveryInFlight
    val a = if (byUser) { ...w.abs, wanted: false } else { ...w.abs, gaveUp: true }
    if (not(hasWork) and not(rec.stopQueued))
      { ...w, r: { ...rec, listening: false }, abs: a }
    else {
      val stopped = stopMicSource({ ...w,
        r: { ...rec, desiredRunning: false, recoveryInFlight: false, lifecycleEpoch: rec.lifecycleEpoch + 1,
             speechRunToken: rec.speechRunToken + 1, samplesEnabled: false },
        abs: a })
      val silenced = { ...stopped, r: { ...stopped.r, listening: false } }
      if (rec.stopQueued) silenced
      else enqueue({ ...silenced, r: { ...silenced.r, stopQueued: true } }, op(OpStop, 0, 0, false, Mic))
    }
  }

  /// `start(device:captureSystem:)`.
  pure def requestStart(w: World, withSystem: bool): World = {
    val rec = w.r
    val epoch = rec.lifecycleEpoch + 1
    val token = rec.speechRunToken + 1
    val w1 = stopMicSource({ ...w,
      r: { ...rec, desiredRunning: true, recoveryInFlight: false, lifecycleEpoch: epoch,
           speechRunToken: token, samplesEnabled: false, micRestarts: 0, sysRestarts: 0 },
      abs: { ...w.abs, wanted: true, gaveUp: false } })
    enqueue({ ...w1, r: { ...w1.r, listening: false } }, op(OpStart, epoch, token, withSystem, Mic))
  }

  /// `performStart` from `await stopSinksIfNeeded()` to the permission request.
  pure def startSinks(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    val w1 = stopSinks(w)
    // guard isCurrent; await requestMicPermission()
    if (not(isCurrent(useEpoch, w1.r, o.epoch))) note(finish(w1), SupersededStart)
    else resumeAt(w1, 2, ok)
  }

  /// The end of `performStart`, with the microphone start result `ok`: guard
  /// isCurrent; samplesEnabled = true; try startMicrophoneSource; guard
  /// isCurrent; listening = true.
  pure def startCapture(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    if (not(isCurrent(useEpoch, w.r, o.epoch))) note(finish(w), SupersededStart)
    else {
      val w1 = startMicSource({ ...w, r: { ...w.r, samplesEnabled: true } }, ok)
      if (not(ok)) note(finish(requestStop({ ...w1, r: { ...w1.r, samplesEnabled: false } }, false)), StartFailed)
      else if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
      else note(finish({ ...w1, r: { ...w1.r, listening: true } }), Listening)
    }
  }

  /// One segment of `performStart`.
  pure def startSegment(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    val current = isCurrent(useEpoch, w.r, o.epoch)
    if (o.pc == 0)
      // await stopSystem(), which waits only when the system capture runs
      (if (w.r.systemActive) resumeAt(stopSystem(w), 1, true) else startSinks(useEpoch, w, ok))
    else if (o.pc == 1) startSinks(useEpoch, w, ok)
    else if (o.pc == 2)
      // the permission answer: `ok` of the segment before
      (if (not(o.ok))
         (if (not(current)) finish(w)
          else note(finish({ ...w,
            r: { ...w.r, desiredRunning: false, lifecycleEpoch: w.r.lifecycleEpoch + 1 },
            abs: { ...w.abs, gaveUp: true } }), PermissionDenied))
       else if (not(current)) note(finish(w), SupersededStart)
       // sinksMayBeActive = true; try await appleMic.start(...)
       else resumeAt({ ...w, r: { ...w.r, sinksMayBeActive: true },
                       env: { ...w.env, micEngine: ok, engineToken: if (ok) o.token else w.env.engineToken } }, 3, ok))
    else if (o.pc == 3)
      (if (not(o.ok))
         (if (not(current)) finish(w) else note(finish(requestStop(w, false)), StartFailed))
       else if (not(current)) note(finish(w), SupersededStart)
       // try await appleSys.start(...)
       else resumeAt({ ...w, env: { ...w.env, sysEngine: ok } }, 4, ok))
    else if (o.pc == 4)
      (if (not(o.ok))
         (if (not(current)) finish(w) else note(finish(requestStop(w, false)), StartFailed))
       else if (not(current)) note(finish(w), SupersededStart)
       else {
         val w1 = { ...w, r: { ...w.r, systemActive: false } }
         // try await systemCapture.start(), when capture of system audio is asked for
         if (o.withSystem) resumeAt({ ...w1, env: { ...w1.env, sysRunning: ok } }, 5, ok)
         else startCapture(useEpoch, w1, ok)
       })
    // pc 5, the system capture answer: systemActive = true; or a note on failure
    else if (o.ok) startCapture(useEpoch, { ...w, r: { ...w.r, systemActive: true } }, ok)
    else startCapture(useEpoch, note(w, SysStartFailed), ok)
  }

  /// One segment of `performStop`.
  pure def stopSegment(w: World): World = {
    val o = w.chain[0]
    // await stopSystem(), which waits only when the system capture runs
    if (o.pc == 0 and w.r.systemActive) resumeAt(stopSystem(w), 1, true)
    else if (o.pc <= 1) resumeAt(stopSinks(w), 2, true)
    // await drainTranscripts(); stopQueued = false
    else note(finish({ ...w, r: { ...w.r, stopQueued: false } }), Stopped)
  }

  /// `recoverFromSpeechEnd`: the main-actor task of an engine that ended by itself.
  pure def recoverFromSpeechEnd(w: World, token: int): World =
    if (not(w.r.desiredRunning) or token != w.r.speechRunToken) w
    else if (not(w.r.listening)) note(requestStop(w, false), StartFailed)
    else if (w.r.recoveryInFlight) note(requestStop(w, false), RecoveryFailed)
    else {
      val epoch = w.r.lifecycleEpoch + 1
      val restartToken = w.r.speechRunToken + 1
      val w1 = stopMicSource({ ...w, r: { ...w.r, recoveryInFlight: true, lifecycleEpoch: epoch,
        speechRunToken: restartToken, samplesEnabled: false } })
      enqueue(w1, op(OpRecover, epoch, restartToken, w.r.systemActive, Mic))
    }

  /// `performRecovery` from `await stopSinksIfNeeded()` to the start of the
  /// microphone engine: guard isCurrent; sinksMayBeActive = true; try await
  /// appleMic.start.
  pure def recoverSinks(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    val w1 = stopSinks(w)
    if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
    else resumeAt({ ...w1, r: { ...w1.r, sinksMayBeActive: true },
                    env: { ...w1.env, micEngine: ok, engineToken: if (ok) o.token else w1.env.engineToken } }, 2, ok)
  }

  /// The end of `performRecovery`, with the microphone start result `ok`:
  /// guard isCurrent; samplesEnabled = true; try startMicrophoneSource; guard
  /// isCurrent; recoveryInFlight = false.
  pure def recoverCapture(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    if (not(isCurrent(useEpoch, w.r, o.epoch))) finish(w)
    else {
      val w1 = startMicSource({ ...w, r: { ...w.r, samplesEnabled: true } }, ok)
      if (not(ok)) note(finish(requestStop({ ...w1, r: { ...w1.r, samplesEnabled: false } }, false)), RecoveryFailed)
      else if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
      else note(finish({ ...w1, r: { ...w1.r, recoveryInFlight: false } }), Recovered)
    }
  }

  /// One segment of `performRecovery`.
  pure def recoverySegment(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    val current = isCurrent(useEpoch, w.r, o.epoch)
    if (o.pc == 0)
      (if (w.r.systemActive) resumeAt(stopSystem(w), 1, true) else recoverSinks(useEpoch, w, ok))
    else if (o.pc == 1) recoverSinks(useEpoch, w, ok)
    else if (o.pc == 2)
      (if (not(o.ok)) (if (not(current)) finish(w) else note(finish(requestStop(w, false)), RecoveryFailed))
       else if (not(current)) finish(w)
       else resumeAt({ ...w, env: { ...w.env, sysEngine: ok } }, 3, ok))
    else if (o.pc == 3)
      (if (not(o.ok)) (if (not(current)) finish(w) else note(finish(requestStop(w, false)), RecoveryFailed))
       else if (not(current)) finish(w)
       else if (o.withSystem) resumeAt({ ...w, env: { ...w.env, sysRunning: ok } }, 4, ok)
       else recoverCapture(useEpoch, w, ok))
    // pc 4, the system capture answer: systemActive = true; or a note on failure
    else if (o.ok) recoverCapture(useEpoch, { ...w, r: { ...w.r, systemActive: true } }, ok)
    else recoverCapture(useEpoch, note(w, SysStartFailed), ok)
  }

  /// One segment of `restartSource(_:epoch:lastError:)`. `allowed` is the
  /// answer of the restart budget; `ok` the result of the source start.
  pure def restartSegment(useEpoch: bool, w: World, allowed: bool, ok: bool): World = {
    val o = w.chain[0]
    val current = isCurrent(useEpoch, w.r, o.epoch)
    // `scheduleSourceRestart` after the failed attempt that the budget counted last.
    pure def retryLater(failed: World): World = {
      val attempt = if (o.source == Mic) failed.r.micRestarts else failed.r.sysRestarts
      val retry = { source: o.source, epoch: o.epoch, attempt: attempt }
      note(finish({ ...failed, env: { ...failed.env, retries: failed.env.retries.union(Set(retry)) } }), RestartRetried)
    }
    if (o.pc == 0)
      (if (not(current)) finish(w)
       else if (o.source == Mic and w.r.micCaptureActive) finish(w)
       else if (o.source == Sys and w.r.systemActive) finish(w)
       else if (not(allowed)) note(finish(w), RestartRefused)
       else if (o.source == Mic) {
         val w1 = startMicSource({ ...w, r: { ...w.r, micRestarts: w.r.micRestarts + 1 } }, ok)
         if (ok) note(finish(w1), MicRestarted)
         else if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
         else retryLater(w1)
       }
       // try await systemCapture.start()
       else resumeAt({ ...w, r: { ...w.r, sysRestarts: w.r.sysRestarts + 1 },
                       env: { ...w.env, sysRunning: ok } }, 1, ok))
    else
      // the system capture answer: systemActive = true; guard isCurrent
      (if (o.ok) note(finish({ ...w, r: { ...w.r, systemActive: true } }), SysRestarted)
       else if (not(current)) finish(w)
       else retryLater(w))
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    r' = {
      desiredRunning: false, lifecycleEpoch: 0, stopQueued: false, recoveryInFlight: false,
      sinksMayBeActive: false, micCaptureActive: false, systemActive: false, samplesEnabled: false,
      listening: false, speechRunToken: 0, micRun: 0, micRestarts: 0, sysRestarts: 0,
    },
    chain' = List(),
    env' = {
      micRunning: false, sysRunning: false, micEngine: false, sysEngine: false, engineToken: 0,
      captureRun: 0, speechEnds: Set(), micLosses: Set(), sysLosses: 0, retries: Set(),
    },
    abs' = { wanted: false, gaveUp: false, seen: Set() },
    quiet' = {
      on: false, broken: false, steps: 0, restarts: Map(Mic -> 0, Sys -> 0),
      stopping: false, starting: false, sourceLost: false,
    },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point. `tick`
  // fires only when none of them holds.

  def canRunSegment: bool = chain.length() > 0 and (quiet.on implies ENGINES_ANSWER)

  def callbackWaits: bool = or {
    env.speechEnds != Set(),
    env.micLosses != Set(),
    env.sysLosses > 0,
    env.retries != Set(),
  }

  def anyTaskCanRun: bool = canRunSegment or (callbackWaits and chain.length() < MAX_CHAIN)

  /// The budget allows a restart of `s`. Before the quiet point, `roll` is
  /// its answer (ROLL_BUDGET); after it, the limit counts too.
  def budgetAllows(s: Source, roll: bool): bool =
    if (not(ROLL_BUDGET)) (if (s == Mic) r.micRestarts else r.sysRestarts) < RESTART_LIMIT
    else if (not(quiet.on)) roll
    else if (not(USE_BUDGET)) true
    else roll and quiet.restarts.get(s) < RESTART_LIMIT

  def world: World = { r: r, chain: chain, env: env, abs: abs }

  action become(w: World): bool = all {
    r' = w.r,
    chain' = w.chain,
    env' = w.env,
    abs' = w.abs,
  }

  /// Listen or Resume: `start(device:captureSystem:)`.
  action start(withSystem: bool): bool = all {
    outside,
    chain.length() < MAX_CHAIN,
    become(requestStart(world, withSystem)),
  }

  /// Stop: `stop()`.
  action stop: bool = {
    val startRuns = chain.length() > 0 and chain[0].kind == OpStart
    all {
      outside,
      chain.length() < MAX_CHAIN,
      become(if (startRuns) note(requestStop(world, true), StopDuringStart) else requestStop(world, true)),
    }
  }

  /// The head of the lifecycle chain runs its next segment.
  action runSegment(allowedRoll: bool, okRoll: bool): bool = {
    val ok = okRoll and not(quiet.on and quiet.broken)
    val restarts = chain.length() > 0 and chain[0].kind == OpRestart and chain[0].pc == 0
    val allowed = if (restarts) budgetAllows(chain[0].source, allowedRoll) else allowedRoll
    all {
      canRunSegment,
      quiet' =
        if (not(quiet.on)) quiet
        else { ...quiet, steps: quiet.steps + 1,
               restarts: if (restarts and allowed) quiet.restarts.setBy(chain[0].source, n => n + 1) else quiet.restarts },
      become(
        if (chain[0].kind == OpStart) startSegment(USE_EPOCH, world, ok)
        else if (chain[0].kind == OpStop) stopSegment(world)
        else if (chain[0].kind == OpRecover) recoverySegment(USE_EPOCH, world, ok)
        else restartSegment(USE_EPOCH, world, allowed, ok)),
    }
  }

  /// A speech engine ends by itself; its `onUnexpectedEnd` task waits.
  action engineEnds(micSide: bool): bool = all {
    outside,
    if (micSide) env.micEngine else env.sysEngine,
    become({ ...world, env: { ...env,
      micEngine: if (micSide) false else env.micEngine,
      sysEngine: if (micSide) env.sysEngine else false,
      speechEnds: env.speechEnds.union(Set({ token: env.engineToken, micSide: micSide })) } }),
  }

  /// The `onUnexpectedEnd` task runs `recoverFromSpeechEnd`.
  action onSpeechEnd(ended: SpeechEnd): bool = all {
    env.speechEnds.contains(ended),
    countStep,
    chain.length() < MAX_CHAIN,
    become(recoverFromSpeechEnd({ ...world, env: { ...env, speechEnds: env.speechEnds.exclude(Set(ended)) } }, ended.token)),
  }

  /// The microphone capture stops by itself (a headset is connected).
  action micLost: bool = all {
    outside,
    env.micRunning,
    become({ ...world, env: { ...env, micRunning: false, micLosses: env.micLosses.union(Set(env.captureRun)) } }),
  }

  /// `microphoneStopped(_:run:)`.
  action onMicStopped(lostRun: int): bool = {
    val w = { ...world, env: { ...env, micLosses: env.micLosses.exclude(Set(lostRun)) } }
    all {
      env.micLosses.contains(lostRun),
      countStep,
      chain.length() < MAX_CHAIN,
      become(
        if (r.desiredRunning and r.listening and r.micCaptureActive and lostRun == r.micRun)
          enqueue(stopMicSource(w), op(OpRestart, r.lifecycleEpoch, 0, false, Mic))
        else if (r.listening and r.micCaptureActive and lostRun != r.micRun) note(w, StaleMicLoss)
        else w),
    }
  }

  /// The system-audio stream stops by itself; `onStopped` clears `systemActive` at once.
  action sysLost: bool = all {
    outside,
    env.sysRunning,
    r.systemActive,
    become({ ...world, r: { ...r, systemActive: false }, env: { ...env, sysRunning: false, sysLosses: env.sysLosses + 1 } }),
  }

  /// `systemAudioStopped(_:)`.
  action onSysStopped: bool = {
    val w = { ...world, env: { ...env, sysLosses: env.sysLosses - 1 } }
    all {
      env.sysLosses > 0,
      countStep,
      chain.length() < MAX_CHAIN,
      become(
        if (r.desiredRunning and r.listening) enqueue(w, op(OpRestart, r.lifecycleEpoch, 0, false, Sys))
        else w),
    }
  }

  /// The delayed task of `scheduleSourceRestart` after a failed restart.
  action onRetry(t: Retry): bool = {
    val w = { ...world, env: { ...env, retries: env.retries.exclude(Set(t)) } }
    all {
      env.retries.contains(t),
      countStep,
      chain.length() < MAX_CHAIN,
      become(
        if (isCurrent(USE_EPOCH, r, t.epoch)) enqueue(w, op(OpRestart, t.epoch, 0, false, t.source))
        else w),
    }
  }

  /// The quiet point: from here on the user asks for nothing, and nothing
  /// stops by itself. With `broken`, nothing starts again.
  action goQuiet(broken: bool): bool = all {
    not(quiet.on),
    quiet' = {
      ...quiet, on: true, broken: broken,
      stopping: chain.select(o => o.kind == OpStop).length() > 0,
      starting: chain.length() > 0 and chain[chain.length() - 1].kind == OpStart,
      sourceLost: env.micLosses != Set() or env.sysLosses > 0 or env.retries != Set()
        or chain.select(o => o.kind == OpRestart).length() > 0,
    },
    become(world),
  }

  /// Time passes, after the quiet point, when no reaction can run. A hang
  /// makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    become(world),
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet broken = Set(true, false).oneOf()
    nondet withSystem = Set(true, false).oneOf()
    nondet okRoll = 1.to(8).oneOf()
    val ok = okRoll > 1
    nondet allowedRoll = 1.to(3).oneOf()
    val allowed = allowedRoll > 1
    nondet micSide = Set(true, false).oneOf()
    // The user and the hardware act less often than the lifecycle runs, so
    // that some starts complete without a stop in between.
    nondet userActs = 1.to(10).oneOf()
    nondet hardwareActs = 1.to(10).oneOf()
    nondet reportActs = 1.to(REPORT_ODDS).oneOf()
    nondet ended = (if (env.speechEnds == Set()) Set({ token: -1, micSide: true }) else env.speechEnds).oneOf()
    nondet lostRun = (if (env.micLosses == Set()) Set(-1) else env.micLosses).oneOf()
    nondet retry = (if (env.retries == Set()) Set({ source: Mic, epoch: -1, attempt: 0 }) else env.retries).oneOf()
    any {
      all { userActs == 1, start(withSystem) },
      all { userActs == 2, stop },
      runSegment(allowed, ok),
      all { hardwareActs == 1, engineEnds(micSide) },
      onSpeechEnd(ended),
      all { hardwareActs > 1 and hardwareActs <= 1 + LOSS_PICKS, micLost },
      all { reportActs == 1, onMicStopped(lostRun) },
      all { hardwareActs > 1 + LOSS_PICKS and hardwareActs <= 1 + 2 * LOSS_PICKS, sysLost },
      all { reportActs == 1, onSysStopped },
      onRetry(retry),
      all { quietPick == 1, goQuiet(broken) },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// No lifecycle work runs or waits: the chain is empty and no callback waits.
  val idle: bool = and {
    chain.length() == 0,
    env.speechEnds == Set(),
    env.micLosses == Set(),
    env.sysLosses == 0,
    env.retries == Set(),
  }

  /// Representation: the code's flags cover what runs, so a stop can reach
  /// it. A source or engine that runs while its flag is clear can be left on.
  invariant flagsCoverHardware: bool = and {
    env.micRunning implies r.micCaptureActive,
    (env.micEngine or env.sysEngine) implies r.sinksMayBeActive,
    idle implies (env.sysRunning implies r.systemActive),
  }

  /// Samples go to the engines only while the engines may run.
  invariant samplesNeedSinks: bool = r.samplesEnabled implies r.sinksMayBeActive

  /// At most one stop waits in the chain, and `stopQueued` says so.
  invariant oneQueuedStop: bool = and {
    chain.select(o => o.kind == OpStop).length() <= 1,
    chain.select(o => o.kind == OpStop).length() == 1 implies r.stopQueued,
  }

  /// Refinement: the recorder wants to run when the user's last request was
  /// Listen and it has not given up by itself since then.
  invariant desiredRunningAgrees: bool = r.desiredRunning == (abs.wanted and not(abs.gaveUp))

  /// After a stop, when the lifecycle work is done, nothing runs and the
  /// window does not show Listening.
  invariant stoppedIsSilent: bool =
    (idle and not(r.desiredRunning)) implies and {
      not(env.micRunning),
      not(env.sysRunning),
      not(env.micEngine),
      not(env.sysEngine),
      not(r.samplesEnabled),
      not(r.listening),
      not(r.micCaptureActive),
      not(r.systemActive),
      not(r.sinksMayBeActive),
    }

  /// When the lifecycle work is done and the window shows Listening, the
  /// recorder wants to run and samples go to both engines.
  invariant listeningIsLive: bool =
    (idle and r.listening) implies and {
      r.desiredRunning,
      r.samplesEnabled,
      env.micEngine,
      env.sysEngine,
    }

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// A requested stop completes: nothing runs, and the window does not show
  /// Listening. `stoppedIsSilent` says which parts are off.
  invariant stopCompletesInTime: bool =
    (settleDue and not(r.desiredRunning)) implies (idle and not(r.stopQueued) and not(r.listening))

  /// No lifecycle work is left, and a recorder that wants to run listens.
  invariant lifecycleSettlesInTime: bool =
    settleDue implies (idle and r.listening == r.desiredRunning and not(r.recoveryInFlight))

  // ---------------------------------------------------------------- observations

  def saw(n: Note): bool = abs.seen.contains(n)

  observation listened: bool = saw(Listening)
  observation stopped: bool = saw(Stopped) and saw(Listening)
  observation permissionDenied: bool = saw(PermissionDenied)
  observation startFailed: bool = saw(StartFailed)
  observation recovered: bool = saw(Recovered)
  observation recoveryFailed: bool = saw(RecoveryFailed)
  observation micRestarted: bool = saw(MicRestarted)
  observation sysRestarted: bool = saw(SysRestarted)
  observation restartRefused: bool = saw(RestartRefused)
  observation restartRetried: bool = saw(RestartRetried)
  observation supersededStart: bool = saw(SupersededStart)
  observation stopDuringStart: bool = saw(StopDuringStart)
  observation sysStartFailed: bool = saw(SysStartFailed)
  /// Listening with system audio.
  observation listeningWithSystem: bool = idle and r.listening and env.sysRunning
  /// The work is done after a stop that came during a start.
  observation quietAfterARace: bool = idle and saw(StopDuringStart) and not(r.desiredRunning)
}

/// The real code: every `guard isCurrent(epoch)` is there.
module RecorderLifecycleGuarded {
  import RecorderLifecycle(
    USE_EPOCH = true, MAX_CHAIN = 4, USE_BUDGET = true, ROLL_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = true,
    LOSS_PICKS = 1, REPORT_ODDS = 1, QUIET_ODDS = 0, SETTLE_STEPS = 18).*
}

/// The instance of the replay (RecorderLifecycleTraceTests.swift): the
/// restart budget of the real code answers, so it counts and does not roll.
/// More sources are lost, so that runs spend the budget. Their reports wait
/// longer, so that one also comes after a newer start.
module RecorderLifecycleReplay {
  import RecorderLifecycle(
    USE_EPOCH = true, MAX_CHAIN = 4, USE_BUDGET = true, ROLL_BUDGET = false, RESTART_LIMIT = 3,
    ENGINES_ANSWER = true, LOSS_PICKS = 4, REPORT_ODDS = 3, QUIET_ODDS = 0, SETTLE_STEPS = 18).*

  /// A loss report of an earlier capture came while a newer one runs.
  observation staleMicLoss: bool = saw(StaleMicLoss)
}

/// Counterexample demo: the same code without the epoch checks.
module RecorderLifecycleUnguarded {
  import RecorderLifecycle(
    USE_EPOCH = false, MAX_CHAIN = 4, USE_BUDGET = true, ROLL_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = true,
    LOSS_PICKS = 1, REPORT_ODDS = 1, QUIET_ODDS = 0, SETTLE_STEPS = 18).*
}

/// The instance of the liveness invariants: runs go quiet, and most of them
/// reach the bound.
module RecorderLifecycleLive {
  import RecorderLifecycle(
    USE_EPOCH = true, MAX_CHAIN = 4, USE_BUDGET = true, ROLL_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = true,
    LOSS_PICKS = 1, REPORT_ODDS = 1, QUIET_ODDS = 15, SETTLE_STEPS = 18).*

  /// A stop waited or ran at the quiet point, and completed.
  observation quietStopCompleted: bool = quiet.stopping and settleDue and not(r.desiredRunning)
  /// The last request at the quiet point was a start, and the recorder listens.
  observation quietStartListens: bool = quiet.starting and settleDue and r.listening
  /// A start could not succeed, and the recorder gave up.
  observation quietStartGaveUp: bool = quiet.starting and quiet.broken and settleDue and abs.gaveUp
  /// A source was lost at the quiet point, and a restart of it was tried.
  observation quietSourceRestarted: bool =
    quiet.sourceLost and settleDue and quiet.restarts.get(Mic) + quiet.restarts.get(Sys) > 0
}

/// Counterexample demo: no restart budget. A source that cannot start is tried
/// again for ever.
module RecorderLifecycleNoBudget {
  import RecorderLifecycle(
    USE_EPOCH = true, MAX_CHAIN = 4, USE_BUDGET = false, ROLL_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = true,
    LOSS_PICKS = 1, REPORT_ODDS = 1, QUIET_ODDS = 15, SETTLE_STEPS = 18).*
}

/// Counterexample demo: an awaited call of an engine never returns. The stop
/// behind it never runs.
module RecorderLifecycleWedged {
  import RecorderLifecycle(
    USE_EPOCH = true, MAX_CHAIN = 4, USE_BUDGET = true, ROLL_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = false,
    LOSS_PICKS = 1, REPORT_ODDS = 1, QUIET_ODDS = 15, SETTLE_STEPS = 18).*
}

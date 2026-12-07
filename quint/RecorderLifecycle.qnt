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
 * time, from one `await` to the next, so the main actor can run a request
 * (start, stop) or a callback between two segments. `pc` is the segment.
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
 * Left out: the transcript path (finals, the echo dedup, the session
 * generation, `drainTranscripts`), mute, the status texts, the device, and
 * the drain that a stop with no lifecycle work queues. The restart budget is
 * a nondeterministic `allowed` (RestartBudget.qnt specifies it).
 */
module RecorderLifecycle {
  /// true models the `isCurrent(epoch)` checks. false removes them.
  const USE_EPOCH: bool
  /// The most lifecycle operations in the chain (keeps the runs small).
  const MAX_CHAIN: int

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
  }

  type Retry = { source: Source, epoch: int }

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
    sysLoss: bool,
    retries: Set[Retry],
  }

  type Note =
    | Listening | Stopped | PermissionDenied | StartFailed | Recovered | RecoveryFailed
    | MicRestarted | SysRestarted | RestartRefused | RestartRetried | SupersededStart
    | StopDuringStart | SysStartFailed

  type Abstract = { wanted: bool, gaveUp: bool, seen: Set[Note] }

  type World = { r: Recorder, chain: List[Op], env: Environment, abs: Abstract }

  var r: Recorder
  var chain: List[Op]
  var env: Environment
  var abs: Abstract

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
      val quiet = { ...stopped, r: { ...stopped.r, listening: false } }
      if (rec.stopQueued) quiet
      else enqueue({ ...quiet, r: { ...quiet.r, stopQueued: true } }, op(OpStop, 0, 0, false, Mic))
    }
  }

  /// `start(device:captureSystem:)`.
  pure def requestStart(w: World, withSystem: bool): World = {
    val rec = w.r
    val epoch = rec.lifecycleEpoch + 1
    val token = rec.speechRunToken + 1
    val w1 = stopMicSource({ ...w,
      r: { ...rec, desiredRunning: true, recoveryInFlight: false, lifecycleEpoch: epoch,
           speechRunToken: token, samplesEnabled: false },
      abs: { ...w.abs, wanted: true, gaveUp: false } })
    enqueue({ ...w1, r: { ...w1.r, listening: false } }, op(OpStart, epoch, token, withSystem, Mic))
  }

  /// One segment of `performStart`.
  pure def startSegment(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    val current = isCurrent(useEpoch, w.r, o.epoch)
    if (o.pc == 0)
      // await stopSystem()
      resumeAt(stopSystem(w), 1, true)
    else if (o.pc == 1)
      // await stopSinksIfNeeded(); guard isCurrent; await requestMicPermission()
      (if (not(isCurrent(useEpoch, stopSinks(w).r, o.epoch))) note(finish(stopSinks(w)), SupersededStart)
       else resumeAt(stopSinks(w), 2, ok))
    else if (o.pc == 2)
      // the permission answer: `ok` of segment 1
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
         else resumeAt(w1, 6, true)
       })
    else if (o.pc == 5)
      // the system capture answer: systemActive = true; or a note on failure
      (if (o.ok) resumeAt({ ...w, r: { ...w.r, systemActive: true } }, 6, true)
       else note(resumeAt(w, 6, true), SysStartFailed))
    else {
      // pc 6, with the mic start result `ok`: guard isCurrent;
      // samplesEnabled = true; try startMicrophoneSource; guard isCurrent; listening = true
      if (not(current)) note(finish(w), SupersededStart)
      else {
        val w1 = startMicSource({ ...w, r: { ...w.r, samplesEnabled: true } }, ok)
        if (not(ok)) note(finish(requestStop({ ...w1, r: { ...w1.r, samplesEnabled: false } }, false)), StartFailed)
        else if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
        else note(finish({ ...w1, r: { ...w1.r, listening: true } }), Listening)
      }
    }
  }

  /// One segment of `performStop`.
  pure def stopSegment(w: World): World = {
    val o = w.chain[0]
    if (o.pc == 0) resumeAt(stopSystem(w), 1, true)
    else if (o.pc == 1) resumeAt(stopSinks(w), 2, true)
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

  /// One segment of `performRecovery`.
  pure def recoverySegment(useEpoch: bool, w: World, ok: bool): World = {
    val o = w.chain[0]
    val current = isCurrent(useEpoch, w.r, o.epoch)
    if (o.pc == 0) resumeAt(stopSystem(w), 1, true)
    else if (o.pc == 1)
      // await stopSinksIfNeeded(); guard isCurrent; sinksMayBeActive = true; try await appleMic.start
      (if (not(isCurrent(useEpoch, stopSinks(w).r, o.epoch))) finish(stopSinks(w))
       else {
         val w1 = stopSinks(w)
         resumeAt({ ...w1, r: { ...w1.r, sinksMayBeActive: true },
                    env: { ...w1.env, micEngine: ok, engineToken: if (ok) o.token else w1.env.engineToken } }, 2, ok)
       })
    else if (o.pc == 2)
      (if (not(o.ok)) (if (not(current)) finish(w) else note(finish(requestStop(w, false)), RecoveryFailed))
       else if (not(current)) finish(w)
       else resumeAt({ ...w, env: { ...w.env, sysEngine: ok } }, 3, ok))
    else if (o.pc == 3)
      (if (not(o.ok)) (if (not(current)) finish(w) else note(finish(requestStop(w, false)), RecoveryFailed))
       else if (not(current)) finish(w)
       else if (o.withSystem) resumeAt({ ...w, env: { ...w.env, sysRunning: ok } }, 4, ok)
       else resumeAt(w, 5, true))
    else if (o.pc == 4)
      (if (o.ok) resumeAt({ ...w, r: { ...w.r, systemActive: true } }, 5, true)
       else note(resumeAt(w, 5, true), SysStartFailed))
    else {
      // pc 5: guard isCurrent; samplesEnabled = true; try startMicrophoneSource;
      // guard isCurrent; recoveryInFlight = false
      if (not(current)) finish(w)
      else {
        val w1 = startMicSource({ ...w, r: { ...w.r, samplesEnabled: true } }, ok)
        if (not(ok)) note(finish(requestStop({ ...w1, r: { ...w1.r, samplesEnabled: false } }, false)), RecoveryFailed)
        else if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
        else note(finish({ ...w1, r: { ...w1.r, recoveryInFlight: false } }), Recovered)
      }
    }
  }

  /// One segment of `restartSource(_:epoch:lastError:)`. `allowed` is the
  /// answer of the restart budget; `ok` the result of the source start.
  pure def restartSegment(useEpoch: bool, w: World, allowed: bool, ok: bool): World = {
    val o = w.chain[0]
    val current = isCurrent(useEpoch, w.r, o.epoch)
    val retry = { ...w, env: { ...w.env, retries: w.env.retries.union(Set({ source: o.source, epoch: o.epoch })) } }
    if (o.pc == 0)
      (if (not(current)) finish(w)
       else if (o.source == Mic and w.r.micCaptureActive) finish(w)
       else if (o.source == Sys and w.r.systemActive) finish(w)
       else if (not(allowed)) note(finish(w), RestartRefused)
       else if (o.source == Mic) {
         val w1 = startMicSource(w, ok)
         if (ok) note(finish(w1), MicRestarted)
         else if (not(isCurrent(useEpoch, w1.r, o.epoch))) finish(w1)
         else note(finish({ ...w1, env: retry.env }), RestartRetried)
       }
       // try await systemCapture.start()
       else resumeAt({ ...w, env: { ...w.env, sysRunning: ok } }, 1, ok))
    else
      // the system capture answer: systemActive = true; guard isCurrent
      (if (o.ok) note(finish({ ...w, r: { ...w.r, systemActive: true } }), SysRestarted)
       else if (not(current)) finish(w)
       else note(finish(retry), RestartRetried))
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    r' = {
      desiredRunning: false, lifecycleEpoch: 0, stopQueued: false, recoveryInFlight: false,
      sinksMayBeActive: false, micCaptureActive: false, systemActive: false, samplesEnabled: false,
      listening: false, speechRunToken: 0, micRun: 0,
    },
    chain' = List(),
    env' = {
      micRunning: false, sysRunning: false, micEngine: false, sysEngine: false, engineToken: 0,
      captureRun: 0, speechEnds: Set(), micLosses: Set(), sysLoss: false, retries: Set(),
    },
    abs' = { wanted: false, gaveUp: false, seen: Set() },
  }

  def world: World = { r: r, chain: chain, env: env, abs: abs }

  action become(w: World): bool = all {
    r' = w.r,
    chain' = w.chain,
    env' = w.env,
    abs' = w.abs,
  }

  /// Listen or Resume: `start(device:captureSystem:)`.
  action start(withSystem: bool): bool = all {
    chain.length() < MAX_CHAIN,
    become(requestStart(world, withSystem)),
  }

  /// Stop: `stop()`.
  action stop: bool = {
    val startRuns = chain.length() > 0 and chain[0].kind == OpStart
    all {
      chain.length() < MAX_CHAIN,
      become(if (startRuns) note(requestStop(world, true), StopDuringStart) else requestStop(world, true)),
    }
  }

  /// The head of the lifecycle chain runs its next segment.
  action runSegment(allowed: bool, ok: bool): bool = all {
    chain.length() > 0,
    become(
      if (chain[0].kind == OpStart) startSegment(USE_EPOCH, world, ok)
      else if (chain[0].kind == OpStop) stopSegment(world)
      else if (chain[0].kind == OpRecover) recoverySegment(USE_EPOCH, world, ok)
      else restartSegment(USE_EPOCH, world, allowed, ok)),
  }

  /// A speech engine ends by itself; its `onUnexpectedEnd` task waits.
  action engineEnds(micSide: bool): bool = all {
    if (micSide) env.micEngine else env.sysEngine,
    become({ ...world, env: { ...env,
      micEngine: if (micSide) false else env.micEngine,
      sysEngine: if (micSide) env.sysEngine else false,
      speechEnds: env.speechEnds.union(Set({ token: env.engineToken, micSide: micSide })) } }),
  }

  /// The `onUnexpectedEnd` task runs `recoverFromSpeechEnd`.
  action onSpeechEnd(ended: SpeechEnd): bool = all {
    env.speechEnds.contains(ended),
    chain.length() < MAX_CHAIN,
    become(recoverFromSpeechEnd({ ...world, env: { ...env, speechEnds: env.speechEnds.exclude(Set(ended)) } }, ended.token)),
  }

  /// The microphone capture stops by itself (a headset is connected).
  action micLost: bool = all {
    env.micRunning,
    become({ ...world, env: { ...env, micRunning: false, micLosses: env.micLosses.union(Set(env.captureRun)) } }),
  }

  /// `microphoneStopped(_:run:)`.
  action onMicStopped(lostRun: int): bool = {
    val w = { ...world, env: { ...env, micLosses: env.micLosses.exclude(Set(lostRun)) } }
    all {
      env.micLosses.contains(lostRun),
      chain.length() < MAX_CHAIN,
      become(
        if (r.desiredRunning and r.listening and r.micCaptureActive and lostRun == r.micRun)
          enqueue(stopMicSource(w), op(OpRestart, r.lifecycleEpoch, 0, false, Mic))
        else w),
    }
  }

  /// The system-audio stream stops by itself; `onStopped` clears `systemActive` at once.
  action sysLost: bool = all {
    env.sysRunning,
    r.systemActive,
    become({ ...world, r: { ...r, systemActive: false }, env: { ...env, sysRunning: false, sysLoss: true } }),
  }

  /// `systemAudioStopped(_:)`.
  action onSysStopped: bool = {
    val w = { ...world, env: { ...env, sysLoss: false } }
    all {
      env.sysLoss,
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
      chain.length() < MAX_CHAIN,
      become(
        if (isCurrent(USE_EPOCH, r, t.epoch)) enqueue(w, op(OpRestart, t.epoch, 0, false, t.source))
        else w),
    }
  }

  action step = {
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
    nondet ended = (if (env.speechEnds == Set()) Set({ token: -1, micSide: true }) else env.speechEnds).oneOf()
    nondet lostRun = (if (env.micLosses == Set()) Set(-1) else env.micLosses).oneOf()
    nondet retry = (if (env.retries == Set()) Set({ source: Mic, epoch: -1 }) else env.retries).oneOf()
    any {
      all { userActs == 1, start(withSystem) },
      all { userActs == 2, stop },
      runSegment(allowed, ok),
      all { hardwareActs == 1, engineEnds(micSide) },
      onSpeechEnd(ended),
      all { hardwareActs == 2, micLost },
      onMicStopped(lostRun),
      all { hardwareActs == 3, sysLost },
      onSysStopped,
      onRetry(retry),
    }
  }

  // ---------------------------------------------------------------- invariants

  /// No lifecycle work runs or waits: the chain is empty and no callback waits.
  val idle: bool = and {
    chain.length() == 0,
    env.speechEnds == Set(),
    env.micLosses == Set(),
    not(env.sysLoss),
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
  import RecorderLifecycle(USE_EPOCH = true, MAX_CHAIN = 4).*
}

/// Counterexample demo: the same code without the epoch checks.
module RecorderLifecycleUnguarded {
  import RecorderLifecycle(USE_EPOCH = false, MAX_CHAIN = 4).*
}

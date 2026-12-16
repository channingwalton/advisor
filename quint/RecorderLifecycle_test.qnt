// -*- mode: Bluespec; -*-
/// Scenario tests for RecorderLifecycle.qnt. They follow the lifecycle tests
/// in App/Tests/AdvisorTests/RecorderSTTRecoveryTests.swift.
module RecorderLifecycle_test {
  import RecorderLifecycle(
    USE_EPOCH = true, MAX_CHAIN = 4, USE_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 18).* from "./RecorderLifecycle"

  /// One segment of the head operation; every awaited call succeeds.
  action seg: bool = runSegment(true, true)

  /// Listen, and run the start to its end (no system audio: six segments).
  action listen: bool = start(false).then(seg).then(seg).then(seg).then(seg).then(seg).then(seg)

  /// Listen with system audio (seven segments).
  action listenWithSystem: bool =
    start(true).then(seg).then(seg).then(seg).then(seg).then(seg).then(seg).then(seg)

  /// Stop, and run the stop to its end (three segments).
  action stopAll: bool = stop.then(seg).then(seg).then(seg)

  run listenThenStopTest =
    init
      .then(listen)
      .expect(and { r.listening, env.micRunning, env.micEngine, env.sysEngine, r.samplesEnabled, idle, listeningIsLive })
      .then(stopAll)
      .expect(and { not(r.listening), not(env.micRunning), not(env.micEngine), idle, stoppedIsSilent })

  run listenWithSystemAudioTest =
    init
      .then(listenWithSystem)
      .expect(env.sysRunning and r.systemActive and r.listening)
      .then(stopAll)
      .expect(not(env.sysRunning) and not(r.systemActive))

  /// stopDuringStartPreventsCaptureAndTeardownRunsOnce.
  run stopDuringStartPreventsCaptureTest =
    init
      .then(start(false))
      .then(seg).then(seg)
      .then(stop)
      .expect(chain.length() == 2 and r.stopQueued)
      .then(seg)
      .expect(supersededStart and chain.length() == 1)
      .then(seg).then(seg).then(seg)
      .expect(and { idle, r.micRun == 0, not(env.micRunning), not(env.micEngine), stoppedIsSilent })

  /// req_recording_retry_permission: a denied permission stops the start; Listen works again.
  run deniedPermissionThenListenAgainTest =
    init
      .then(start(false))
      .then(seg)
      .then(runSegment(true, false))
      .then(seg)
      .expect(and { permissionDenied, not(r.desiredRunning), idle, not(env.micEngine), stoppedIsSilent })
      .then(listen)
      .expect(r.listening and listeningIsLive)

  /// repeatedStopDoesNotOverlapOrRepeatTeardown.
  run repeatedStopQueuesOneTeardownTest =
    init
      .then(listen)
      .then(stop)
      .then(stop)
      .expect(chain.length() == 1 and oneQueuedStop)
      .then(seg).then(seg).then(seg)
      .expect(idle and stoppedIsSilent)

  /// An engine that ends by itself is restarted, and listening goes on.
  run speechEndRestartsTheEnginesTest =
    init
      .then(listen)
      .then(engineEnds(true))
      .then(onSpeechEnd({ token: 1, micSide: true }))
      .expect(r.recoveryInFlight and not(r.samplesEnabled) and not(env.micRunning))
      .then(seg).then(seg).then(seg).then(seg).then(seg)
      .expect(and { recovered, not(r.recoveryInFlight), r.listening, idle, listeningIsLive })

  /// simultaneousSpeechEndCoalescesToOneRestart.
  run simultaneousSpeechEndCoalescesToOneRestartTest =
    init
      .then(listen)
      .then(engineEnds(true))
      .then(engineEnds(false))
      .then(onSpeechEnd({ token: 1, micSide: true }))
      .then(onSpeechEnd({ token: 1, micSide: false }))
      .expect(chain.length() == 1 and chain[0].kind == OpRecover)

  /// staleSpeechEndDoesNotRestart: an engine end of an earlier run does nothing.
  run staleSpeechEndDoesNotRestartTest =
    init
      .then(listen)
      .then(engineEnds(true))
      .then(stopAll)
      .then(listen)
      .then(onSpeechEnd({ token: 1, micSide: true }))
      .expect(chain.length() == 0 and not(r.recoveryInFlight) and r.listening)

  /// failedSpeechRestartStopsListeningWithClearStatus.
  run failedSpeechRestartStopsListeningTest =
    init
      .then(listen)
      .then(engineEnds(false))
      .then(onSpeechEnd({ token: 1, micSide: false }))
      .then(seg)
      .then(runSegment(true, false))
      .then(seg)
      .expect(recoveryFailed and r.stopQueued)
      .then(seg).then(seg).then(seg)
      .expect(and { idle, not(r.desiredRunning), stoppedIsSilent })

  /// speechEndDuringStartCannotPublishDeadListeningState.
  run speechEndDuringStartStopsTheStartTest =
    init
      .then(start(false))
      .then(seg).then(seg).then(seg).then(seg)
      .then(engineEnds(true))
      .then(onSpeechEnd({ token: 1, micSide: true }))
      .expect(not(r.desiredRunning) and r.stopQueued)
      .then(seg).then(seg).then(seg).then(seg)
      .expect(and { idle, not(r.listening), stoppedIsSilent })

  /// req_capture_mic_restart.
  run aLostMicrophoneRestartsTest =
    init
      .then(listen)
      .then(micLost)
      .then(onMicStopped(1))
      .expect(not(r.micCaptureActive) and chain.length() == 1)
      .then(seg)
      .expect(and { micRestarted, env.micRunning, r.micCaptureActive, r.micRun == 2, idle, listeningIsLive })

  /// micRestartRetriesAFailedStart.
  run aFailedMicrophoneRestartIsRetriedTest =
    init
      .then(listen)
      .then(micLost)
      .then(onMicStopped(1))
      .then(runSegment(true, false))
      .expect(restartRetried and env.retries == Set({ source: Mic, epoch: 1 }))
      .then(onRetry({ source: Mic, epoch: 1 }))
      .then(seg)
      .expect(micRestarted and env.micRunning)

  /// req_capture_mic_restart_failed / req_capture_restart_bounded: the budget is spent.
  run aRefusedRestartLeavesTheMicrophoneOffTest =
    init
      .then(listen)
      .then(micLost)
      .then(onMicStopped(1))
      .then(runSegment(false, true))
      .expect(and { restartRefused, not(env.micRunning), r.listening, idle })

  /// twoMicLossReportsRestartTheMicrophoneOnce: a handled loss report is
  /// gone, so the microphone restarts once.
  run aSecondLossReportDoesNothingTest =
    init
      .then(listen)
      .then(micLost)
      .then(onMicStopped(1))
      .then(seg)
      .then(onMicStopped(1).fail())

  /// micLossAfterStopIsIgnored.
  run aMicrophoneLossAfterStopIsIgnoredTest =
    init
      .then(listen)
      .then(micLost)
      .then(stopAll)
      .then(onMicStopped(1))
      .expect(idle and chain.length() == 0 and stoppedIsSilent)

  /// req_capture_system_restart.
  run aLostSystemStreamRestartsTest =
    init
      .then(listenWithSystem)
      .then(sysLost)
      .expect(not(r.systemActive))
      .then(onSysStopped)
      .then(seg).then(seg)
      .expect(sysRestarted and env.sysRunning and r.systemActive and idle)

  /// systemLossAfterStopIsIgnored.
  run aSystemLossAfterStopIsIgnoredTest =
    init
      .then(listenWithSystem)
      .then(sysLost)
      .then(stopAll)
      .then(onSysStopped)
      .expect(idle and stoppedIsSilent)

  /// A source that cannot start again: the budget ends the retries, and the
  /// recorder goes on without it.
  run theBudgetEndsTheRetriesTest =
    init
      .then(listenWithSystem)
      .then(sysLost)
      .then(goQuiet(true))
      .then(onSysStopped)
      .then(seg).then(seg)
      .then(onRetry({ source: Sys, epoch: r.lifecycleEpoch }))
      .then(seg).then(seg)
      .then(onRetry({ source: Sys, epoch: r.lifecycleEpoch }))
      .then(seg).then(seg)
      .expect(quiet.restarts.get(Sys) == 3)
      .then(onRetry({ source: Sys, epoch: r.lifecycleEpoch }))
      .then(seg)
      .expect(idle and r.listening and saw(RestartRefused) and not(anyTaskCanRun))

  /// A stop behind a start completes with no more requests.
  run aStopBehindAStartCompletesTest =
    init
      .then(start(false))
      .then(seg)
      .then(stop)
      .then(goQuiet(false))
      .then(seg)
      .then(seg).then(seg).then(seg)
      .expect(idle and not(r.stopQueued) and not(r.listening) and not(anyTaskCanRun))
}

/// The race that the epoch checks prevent, as a fixed trace.
module RecorderLifecycleRace_test {
  import RecorderLifecycle(
    USE_EPOCH = false, MAX_CHAIN = 4, USE_BUDGET = true, RESTART_LIMIT = 3, ENGINES_ANSWER = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 18).* from "./RecorderLifecycle"

  action seg: bool = runSegment(true, true)

  /// A stop during the start: without the checks, the start resumes, turns
  /// the microphone on and shows Listening; the stop then leaves it on.
  run aSupersededStartLeavesTheMicrophoneOnTest =
    init
      .then(start(false))
      .then(seg).then(seg)
      .then(stop)
      .then(seg).then(seg).then(seg).then(seg)
      .then(seg).then(seg).then(seg)
      .expect(and {
        idle,
        not(r.desiredRunning),
        env.micRunning,
        r.listening,
        not(stoppedIsSilent),
      })
}

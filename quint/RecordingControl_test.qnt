// -*- mode: Bluespec; -*-
/// Scenario tests for RecordingControl.qnt. They follow
/// App/Tests/AdvisorTests/RecordControlTests.swift.
module RecordingControl_test {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 10).* from "./RecordingControl"

  run listeningIsRecordingRegardlessOfStoppedFlagTest = all {
    assert(state({ sessionStart: Some(0), stoppedAt: None, isStarting: false, startID: 0 }, true) == 1),
    assert(state({ sessionStart: Some(0), stoppedAt: Some(1), isStarting: true, startID: 1 }, true) == 1),
  }

  run notListeningWithStoppedSessionIsResumableTest =
    assert(state({ sessionStart: Some(0), stoppedAt: Some(1), isStarting: false, startID: 0 }, false) == 2)

  run noSessionIsIdleTest =
    assert(state({ sessionStart: None, stoppedAt: None, isStarting: false, startID: 0 }, false) == 0)

  /// 30 s of recording, then 70 s stopped: the elapsed time is still 30 s.
  run resumeExcludesTheStoppedSpanFromElapsedTest = all {
    assert(resumedStart(1000, 1030, 1100) == 1070),
    assert(1100 - resumedStart(1000, 1030, 1100) == 30),
  }

  /// Listen, and the capture starts.
  action recording =
    init.then(listen).then(opEnds(1, true)).then(completes(1))

  run aStartCountsFromListenTest =
    recording
      .then(tick(3))
      .expect(shown(rc, env.rec.listening, env.now) == 3 and not(rc.isStarting))

  /// Stop freezes the timer, and Resume carries on from the frozen time.
  run stopAndResumeCountOnlyTheRecordingTest =
    recording
      .then(tick(2))
      .then(stop)
      .then(tick(3))
      .expect(shown(rc, env.rec.listening, env.now) == 2)
      .then(resume)
      .then(tick(1))
      .expect(shown(rc, env.rec.listening, env.now) == 2 and rc.isStarting)
      .then(opEnds(2, true))
      .expect(rc.stoppedAt == None and rc.sessionStart == Some(4) and rc.isStarting and timerAgrees)
      .then(completes(2))
      .expect(rc.stoppedAt == None and rc.sessionStart == Some(4) and timerAgrees)
      .then(tick(2))
      .expect(shown(rc, env.rec.listening, env.now) == 4)

  /// Listen, 2 s, Stop, 3 s, Resume, and the capture starts.
  action resumedCapture =
    recording
      .then(tick(2))
      .then(stop)
      .then(tick(3))
      .then(resume)
      .then(opEnds(2, true))

  /// A Stop as soon as a Resume's capture starts freezes the timer at the
  /// recorded time (the fault fixed on 2026-12-04).
  run aStopAtTheStartOfAResumeFreezesTheTimerTest =
    resumedCapture
      .then(stop)
      .then(completes(2))
      .expect(shown(rc, env.rec.listening, env.now) == 2 and rc.stoppedAt == Some(5) and timerAgrees)

  /// A start that fails leaves a stopped session that can resume.
  run aFailedStartLeavesAResumableSessionTest =
    init
      .then(listen)
      .then(tick(2))
      .then(opEnds(1, false))
      .then(completes(1))
      .expect(state(rc, env.rec.listening) == 2 and rc.stoppedAt == Some(2))

  /// A failed Resume keeps the first stop time.
  run aFailedResumeKeepsTheStopTimeTest =
    recording
      .then(tick(1))
      .then(stop)
      .then(tick(2))
      .then(resume)
      .then(opEnds(2, false))
      .then(completes(2))
      .expect(rc.stoppedAt == Some(1) and timerAgrees)

  /// An automatic stop marks the session stopped, as a Stop does.
  run anAutomaticStopIsResumableTest =
    recording
      .then(tick(2))
      .then(autoStop)
      .expect(rc.stoppedAt == Some(2) and state(rc, env.rec.listening) == 2)

  /// Stop needs a capture that runs.
  run stopNeedsListeningTest =
    init.then(listen).then(stop.fail())

  /// Resume is refused while a start runs.
  run resumeIsRefusedWhileStartingTest =
    recording.then(stop).then(resume).then(resume.fail())

  /// The window closes during a start: the start's end changes nothing.
  run theEndOfACancelledStartChangesNothingTest =
    init
      .then(listen)
      .then(endSession)
      .then(listen)
      .then(opEnds(1, true))
      .then(completes(1))
      .expect(rc.isStarting and rc.startID == 2 and startingAgrees)

  /// A start that fails in silence ends as a stopped session, which Resume
  /// can start again.
  run aFailedStartEndsStoppedTest =
    init
      .then(listen)
      .then(goQuiet)
      .expect(rc.isStarting and not(canComplete(1)))
      .then(opEnds(1, false))
      .then(completes(1))
      .expect(not(rc.isStarting) and state(rc, env.rec.listening) == 2 and not(anyTaskCanRun))
}

/// The counterexample instance: with no `startID` check, the end of a
/// cancelled start clears `isStarting` while the newer start runs.
module RecordingControlNoStartId_test {
  import RecordingControl(
    USE_START_ID = false, USE_SHIFT_AT_CAPTURE = true, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 10).* from "./RecordingControl"

  run theEndOfACancelledStartClearsTheNewStartTest =
    init
      .then(listen)
      .then(endSession)
      .then(listen)
      .then(opEnds(1, true))
      .then(completes(1))
      .expect(not(rc.isStarting) and not(startingAgrees))
}

/// The counterexample instance: the timer shifts in `startAudio`'s task, and
/// a Stop as soon as a Resume's capture starts makes the timer jump.
module RecordingControlLateShift_test {
  import RecordingControl(
    USE_START_ID = true, USE_SHIFT_AT_CAPTURE = false, MAX_TICK = 3, MAX_STARTS = 6,
    USE_STOP_MARK = true, RECORDER_ANSWERS = true, QUIET_ODDS = 0, SETTLE_STEPS = 10).* from "./RecordingControl"

  run aStopAtTheStartOfAResumeMakesTheTimerJumpTest =
    init
      .then(listen)
      .then(opEnds(1, true))
      .then(completes(1))
      .then(tick(2))
      .then(stop)
      .then(tick(3))
      .then(resume)
      .then(opEnds(2, true))
      .then(stop)
      .then(completes(2))
      .expect(shown(rc, env.rec.listening, env.now) == 5 and a.counted == 2 and not(timerAgrees))
}

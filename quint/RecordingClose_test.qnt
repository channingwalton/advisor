// -*- mode: Bluespec; -*-
/// Scenario tests for RecordingClose.qnt. They follow the close and quit
/// tests of App/Tests/AdvisorTests/RecorderSTTRecoveryTests.swift and
/// UnsavedNoteTests.swift. Task ids are given in order: the first close makes
/// the end task 1, the drain 2 and the close 3.
module RecordingClose_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  /// A window with a session that records: recorder 1, session 1, generation 1.
  action recording = init.then(openWindow).then(setUp).then(listen)

  val line1: Line = { id: 1, gen: 1 }

  /// The window closes with no agent work: end task 1, drain 2, close 3.
  run aCloseStartsOneEndOneDrainAndOneCloseTest =
    recording
      .then(closeClicked(Wait))
      .expect(and {
        not(c.win.open),
        c.svc.closing,
        c.svc.endTask == 1, c.svc.drainTask == 2, c.svc.closeTask == 3,
        e.recs.get(1).phase == Stopping,
      })

  /// req_close_mic_delay, req_close_speech_finals: a final in the echo delay,
  /// and one that the engines emit while they stop, reach the saved note.
  run theCloseSavesTheFinalsOfTheTeardownTest =
    recording
      .then(emitFinal(1))
      .then(closeClicked(Wait))
      .then(emitFinal(1))
      .then(finalLands(1, line1))
      .then(finalLands(1, { id: 2, gen: 1 }))
      .then(stopDone(1))
      .then(endResumes(1))
      .then(drainWorkDone(2))
      .then(closeResumes(3, true, true))
      .expect(and {
        a.disk.get(1) == Set(line1, { id: 2, gen: 1 }),
        a.diskEnded.get(1),
        c.w.file == 0,
        c.st.lines == Set(),
        c.st.gen == 2,
        not(c.svc.closing),
        c.svc.recorder == 0,
      })

  /// The recorder does not stop while a final waits in the echo delay.
  run theStopWaitsForTheEchoDelayTest =
    recording
      .then(emitFinal(1))
      .then(closeClicked(Wait))
      .then(stopDone(1).fail())

  /// req_close_deadline (#140): an engine that never stops does not hold the
  /// close. The note is ended, saved and released at the deadline.
  run aWedgedEngineDoesNotHoldTheCloseTest =
    recording
      .then(emitFinal(1))
      .then(finalLands(1, line1))
      .then(closeClicked(Wait))
      .expect(not(canDrainDeadline(world, 2)))
      .then(timePasses(DEADLINE))
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .expect(and {
        a.disk.get(1) == Set(line1),
        a.diskEnded.get(1),
        a.endMarks.get(1) == 1,
        c.ends.get(1).cancelled,
        c.w.file == 0,
        c.svc.closeTask == 0,
      })

  /// aLateStopDoesNotEndTheNextSession (#140): the end task of a close that
  /// gave up resumes in the next session, and does nothing.
  run aLateStopDoesNotEndTheNextSessionTest =
    recording
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE))
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(stopDone(1))
      .then(endResumes(1))
      .expect(and {
        c.w.active,
        c.w.file == 2,
        a.endMarks.get(2) == 0,
        a.foreignEnds == 0,
      })

  /// A reopened window waits for the close before it builds its recorder.
  run aReopenedWindowWaitsForTheCloseTest =
    recording
      .then(closeClicked(Wait))
      .then(openWindow)
      .then(setUp.fail())

  /// req_close_generation_isolation: a late final of the old session is
  /// dropped in the next one. The engine emits it while it stops, just
  /// before the deadline, so it is still in the echo delay at the deadline.
  run aStaleFinalDoesNotCrossTheBoundaryTest =
    recording
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE - 1))
      .then(emitFinal(1))
      .then(timePasses(1))
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(finalLands(1, { id: 1, gen: 1 }))
      .expect(and {
        c.st.lines == Set(),
        a.seen.contains(StaleDropped),
        a.heard.get(2) == Set(),
      })

  /// req_close_mic_delay (#171): time cannot pass a final that waits in the
  /// echo delay, so the drain's deadline is not due before it lands.
  run timeWaitsForTheEchoDelayTest =
    recording
      .then(emitFinal(1))
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE))
      .expect(and {
        t.now == ECHO_DELAY,
        not(canDrainDeadline(world, 2)),
        a.echoAtDrain.get(2) == Set(line1),
      })
      .then(timePasses(1).fail())

  /// req_close_mic_delay (#171): with an engine that does not stop, the
  /// final in the echo delay lands before the deadline, and the close keeps
  /// it.
  run theCloseKeepsTheEchoFinalAtTheDeadlineTest =
    recording
      .then(emitFinal(1))
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE))
      .then(finalLands(1, line1))
      .then(timePasses(DEADLINE))
      .then(drainDeadline(2))
      .expect(a.seen.contains(EchoBeforeDeadline) and echoLandsBeforeDeadline)
      .then(closeResumes(3, true, true))
      .expect(and {
        a.disk.get(1) == Set(line1),
        a.released.contains(1),
        closeKeepsEchoFinals,
        echoFinalKept,
      })

  /// UnsavedNoteTests: a final save that fails keeps a recovery copy, and
  /// the alert reports it.
  run aFailedSaveKeepsACopyAndReportsItTest =
    recording
      .then(emitFinal(1))
      .then(finalLands(1, line1))
      .then(closeClicked(Wait))
      .then(stopDone(1))
      .then(endResumes(1))
      .then(drainWorkDone(2))
      .then(closeResumes(3, false, true))
      .expect(and {
        a.recovery.get(1) == Set(line1),
        a.reported.contains(1),
        a.released.contains(1),
      })

  /// Issue #7: with agent work in flight, Wait covers the window, and the
  /// window closes when the work ends.
  action waiting =
    recording
      .then(agentStarts)
      .then(closeClicked(Wait))
      .expect(c.win.open and c.win.finishing and not(c.win.session))
      .then(stopDone(1))
      .then(endResumes(1))
      .then(drainWorkDone(2))

  run waitKeepsTheWindowWhileAnAgentWorksTest =
    waiting.then(waitPoll(false).fail())

  run waitClosesTheWindowWhenTheAgentsFinishTest =
    waiting
      .then(agentEnds)
      .then(waitPoll(false))
      .expect(and {
        not(c.win.open),
        c.svc.closing,
        a.diskEnded.get(1),
      })

  /// A close while Wait finishes is ignored.
  run aCloseWhileWaitFinishesIsIgnoredTest =
    recording
      .then(agentStarts)
      .then(closeClicked(Wait))
      .then(closeClicked(Terminate).fail())

  /// Stop and Close cancels the agent work, then closes.
  run stopAndCloseCancelsTheAgentsTest =
    recording
      .then(agentStarts)
      .then(closeClicked(Terminate))
      .expect(not(c.win.open) and e.agents == 0 and a.closedWithAgents == 0)

  /// A close that gave up at its deadline, and whose writes fail, keeps a
  /// recovery copy: the end and the final save write in one turn, so the
  /// note on disk keeps what it had.
  run aFailedCloseAfterTheDeadlineKeepsACopyTest =
    recording
      .then(emitFinal(1))
      .then(finalLands(1, line1))
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE))
      .then(drainDeadline(2))
      .then(closeResumes(3, false, true))
      .expect(and {
        a.recovery.get(1) == Set(line1),
        a.disk.get(1) == Set(),
        not(a.diskEnded.get(1)),
        a.endMarks.get(1) == 1,
        a.reported.contains(1),
        c.ends.get(1).cancelled,
      })

  /// The quit's deadline starts after `shutdown`, so it cannot cut off a
  /// quit whose `shutdown` has not run.
  run theQuitDeadlineFollowsTheShutdownTest =
    recording
      .then(cmdQ)
      .then(quitDeadline.fail())

  /// A quit cut off at its deadline still ends and saves the note.
  run aCutOffQuitStillSavesTheNoteTest =
    recording
      .then(emitFinal(1))
      .then(finalLands(1, line1))
      .then(cmdQ)
      .then(quitShutdown)
      .expect(not(canQuitDeadline(world)))
      .then(timePasses(DEADLINE))
      .then(quitDeadline)
      .then(quitFinish(true, true))
      .expect(and {
        not(c.w.active),
        a.disk.get(1) == Set(line1),
        a.diskEnded.get(1),
        a.endMarks.get(1) == 1,
      })

  /// quitWithNoRecordingOpenClosesNothing.
  run aQuitWithNoRecordingClosesNothingTest =
    init
      .then(cmdQ)
      .then(quitShutdown)
      .expect(c.quit == QShutdownDone and c.st.gen == 0 and c.svc.closeTask == 0)

  /// A failed save at ⌘Q is not reported: the alert cannot outlive the exit.
  run aCloseUnderQuitDoesNotReportTest =
    recording
      .then(cmdQ)
      .then(quitShutdown)
      .then(stopDone(1))
      .then(endResumes(1))
      .then(drainWorkDone(2))
      .then(closeResumes(3, false, false))
      .expect(a.lost.contains(1) and not(a.reported.contains(1)))

  /// After the quiet point, the user and the agents do nothing more. A
  /// `.fail()` ends a run, so each action has its own run.
  action quietWithAgent =
    recording
      .then(agentStarts)
      .then(goQuiet(false))
      .expect(a.quiet and a.quietSteps == 0)

  run noCloseAfterTheQuietPointTest = quietWithAgent.then(closeClicked(Wait).fail())
  run noStopAfterTheQuietPointTest = quietWithAgent.then(userStop.fail())
  run noFinalAfterTheQuietPointTest = quietWithAgent.then(emitFinal(1).fail())
  run noAgentEndsAfterTheQuietPointTest = quietWithAgent.then(agentEnds.fail())
  run noQuitAfterTheQuietPointTest = quietWithAgent.then(cmdQ.fail())

  /// Time passes only when no task and no timer can run: a recording with
  /// nothing to close settles at once.
  run aQuietRecordingTicksTest =
    recording
      .then(goQuiet(false))
      .then(tick)
      .expect(a.quietSteps == 1 and closeSettled(world))

  /// req_close_deadline, req_folder_owned_released: with a wedged engine,
  /// the final lands, time passes to the deadline, the deadline fires, and
  /// the close saves and releases the note. Time passes only when no task
  /// can run.
  run aWedgedCloseSettlesAfterTheQuietPointTest =
    recording
      .then(emitFinal(1))
      .then(closeClicked(Wait))
      .then(goQuiet(true))
      .expect(a.seen.contains(QuietClose))
      .expect(anyTaskCanRun(world))
      .then(finalLands(1, line1))
      .expect(not(canStopDone(world, 1)))
      .then(debouncedWrite)
      .expect(not(anyTaskCanRun(world)))
      .then(tick)
      .expect(t.now == DEADLINE)
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .then(debouncedWrite)
      .then(tick)
      .expect(and {
        closeSettled(world),
        c.w.file == 0,
        a.disk.get(1) == Set(line1),
        a.diskEnded.get(1),
        a.quietSteps == 7,
      })

  /// A reopened window does not wait for the old recorder: it is set up
  /// once the close gives up at its deadline.
  run aReopenedWindowIsSetUpAfterTheDeadlineTest =
    recording
      .then(closeClicked(Wait))
      .then(openWindow)
      .then(goQuiet(true))
      .expect(a.seen.contains(QuietReopen) and not(canSetUp(world)))
      .then(tick)
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .then(setUp)
      .expect(c.win.ready)

  /// req_quit_deadline: ⌘Q with a wedged engine exits at its deadline.
  run aQuitWithAWedgedEngineExitsTest =
    recording
      .then(cmdQ)
      .then(goQuiet(true))
      .expect(a.seen.contains(QuietQuit))
      .then(quitShutdown)
      .then(tick)
      .then(quitDeadline)
      .then(quitFinish(true, true))
      .expect(c.quit == QExited and not(quitUnderWay(world)) and a.diskEnded.get(1))

  /// The "Wait" overlay with agent work that never ends: the backstop closes
  /// the window.
  run theBackstopEndsAWaitAfterTheQuietPointTest =
    recording
      .then(agentStarts)
      .then(closeClicked(Wait))
      .then(goQuiet(true))
      .then(tick)
      .then(drainDeadline(2))
      .expect(not(canWaitPoll(world, false)))
      .then(waitPoll(true))
      .expect(not(c.win.open) and not(c.win.finishing) and c.svc.closing)
}

/// Each step of the liveness counterexamples: time passes until the bound.
/// With no deadline, a wedged engine holds the close and the "Wait" overlay.
module RecordingCloseNoDeadline_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = false, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  run aWedgedEngineHoldsTheCloseTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(closeClicked(Wait))
      .then(openWindow)
      .then(goQuiet(true))
      .expect(not(canDrainDeadline(world, 2)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { not(closeEndsInTime), not(windowSetsUpInTime), quitExitsInTime })

  /// ⌘Q still exits at its own deadline.
  run theQuitStillExitsTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(cmdQ)
      .then(goQuiet(true))
      .then(quitShutdown)
      .then(tick)
      .then(quitDeadline)
      .then(quitFinish(true, true))
      .expect(c.quit == QExited and a.diskEnded.get(1))
}

/// With no deadline at all, a wedged engine holds ⌘Q.
module RecordingCloseNoDeadlines_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = false, USE_QUIT_DEADLINE = false, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  run aWedgedEngineHoldsTheQuitTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(cmdQ)
      .then(goQuiet(true))
      .then(quitShutdown)
      .expect(not(canQuitDeadline(world)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(quitExitsInTime))
}

/// With no backstop, agent work that never ends holds the "Wait" overlay.
module RecordingCloseNoBackstop_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = false,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  run anAgentThatNeverEndsHoldsTheWaitTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(agentStarts)
      .then(closeClicked(Wait))
      .then(goQuiet(false))
      .then(stopDone(1))
      .then(endResumes(1))
      .then(drainWorkDone(2))
      .expect(not(canWaitPoll(world, true)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(closeEndsInTime) and c.win.finishing)
}

/// With no join of the shared tasks, a "Wait" close starts two end tasks,
/// and both end the note.
module RecordingCloseUnshared_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = false, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  run aWaitCloseEndsTheNoteTwiceTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(agentStarts)
      .then(closeClicked(Wait))
      .then(stopDone(1))
      .then(endResumes(1))
      .then(endResumes(2))
      .expect(not(endedOnce) and a.endMarks.get(1) == 2)
}

/// The counterexample instance: with no cancel check, the late end task
/// ends the next session's note.
module RecordingCloseUncancelled_test {
  import RecordingClose(
    USE_CANCEL_CHECK = false, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  run aLateStopEndsTheNextSessionTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE))
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(stopDone(1))
      .then(endResumes(1))
      .expect(and { not(endOnlyOwnNote), not(c.w.active), a.endMarks.get(2) == 1 })
}

/// Record calls and arguments for the Swift replay. `quint test` does not
/// include the action and nondeterministic pick metadata from `quint run`.
module RecordingCloseScenario_test {
  // quint-mbd: witness RecordingCloseScenario_test
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  type Call = NoCall | OpenWindowCall | SetUpCall | ListenCall | EmitFinalCall({ r: int })
    | CmdQCall | QuitShutdownCall | FinalLandsCall({ r: int, l: Line }) | StopDoneCall({ r: int })
    | EndResumesCall({ endId: int }) | DrainWorkDoneCall({ drainId: int })
    | CloseResumesCall({ closeId: int, ok: bool, copyOk: bool }) | QuitCloseDoneCall | QuitFinishCall({ ok: bool, copyOk: bool })
  var lastCall: Call
  val line1: Line = { id: 1, gen: 1 }

  /// req_quit_saves_tail_finals: ⌘Q closes the recording as the window close
  /// does, then saves and exits.
  run quitSavesTheTailFinalsTest =
    all { init, lastCall' = NoCall }
      .then(all { openWindow, lastCall' = OpenWindowCall })
      .then(all { setUp, lastCall' = SetUpCall })
      .then(all { listen, lastCall' = ListenCall })
      .then(all { emitFinal(1), lastCall' = EmitFinalCall({ r: 1 }) })
      .then(all { cmdQ, lastCall' = CmdQCall })
      .then(all { quitShutdown, lastCall' = QuitShutdownCall })
      .expect(c.quit == QAwaitClose(3) and c.svc.quitting)
      .then(all { finalLands(1, line1), lastCall' = FinalLandsCall({ r: 1, l: line1 }) })
      .then(all { stopDone(1), lastCall' = StopDoneCall({ r: 1 }) })
      .then(all { endResumes(1), lastCall' = EndResumesCall({ endId: 1 }) })
      .then(all { drainWorkDone(2), lastCall' = DrainWorkDoneCall({ drainId: 2 }) })
      .then(all { closeResumes(3, true, true), lastCall' = CloseResumesCall({ closeId: 3, ok: true, copyOk: true }) })
      .then(all { quitCloseDone, lastCall' = QuitCloseDoneCall })
      .expect(quitCloseReturned)
      .then(all { quitFinish(true, true), lastCall' = QuitFinishCall({ ok: true, copyOk: true }) })
      .expect(and {
        c.quit == QExited,
        a.disk.get(1) == Set(line1),
        a.diskEnded.get(1),
      })
}

/// With an echo delay (6 s) longer than the deadline (5 s), the deadline
/// fires while the final waits, and the close releases the note without it.
module RecordingCloseLongEcho_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 12, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).* from "./RecordingClose"

  run theDeadlineCutsTheEchoDelayTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(emitFinal(1))
      .then(closeClicked(Wait))
      .then(timePasses(DEADLINE))
      .then(drainDeadline(2))
      .expect(not(echoLandsBeforeDeadline))
      .then(closeResumes(3, true, true))
      .expect(and { not(closeKeepsEchoFinals), a.disk.get(1) == Set(), a.released.contains(1) })
}

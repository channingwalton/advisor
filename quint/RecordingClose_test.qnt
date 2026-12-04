// -*- mode: Bluespec; -*-
/// Scenario tests for RecordingClose.qnt. They follow the close and quit
/// tests of App/Tests/AdvisorTests/RecorderSTTRecoveryTests.swift and
/// UnsavedNoteTests.swift. Task ids are given in order: the first close makes
/// the end task 1, the drain 2 and the close 3.
module RecordingClose_test {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8).* from "./RecordingClose"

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
  /// dropped in the next one.
  run aStaleFinalDoesNotCrossTheBoundaryTest =
    recording
      .then(closeClicked(Wait))
      .then(emitFinal(1))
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

  /// req_quit_saves_tail_finals: ⌘Q closes the recording as the window close
  /// does, then saves and exits.
  run quitSavesTheTailFinalsTest =
    recording
      .then(emitFinal(1))
      .then(cmdQ)
      .then(quitShutdown)
      .expect(c.quit == QAwaitClose(3) and c.svc.quitting)
      .then(finalLands(1, line1))
      .then(stopDone(1))
      .then(endResumes(1))
      .then(drainWorkDone(2))
      .then(closeResumes(3, true, true))
      .then(quitCloseDone)
      .then(quitFinish(true, true))
      .expect(and {
        c.quit == QExited,
        a.disk.get(1) == Set(line1),
        a.diskEnded.get(1),
      })

  /// A close that gave up at its deadline, and whose writes fail, keeps a
  /// recovery copy: the end and the final save write in one turn, so the
  /// note on disk keeps what it had.
  run aFailedCloseAfterTheDeadlineKeepsACopyTest =
    recording
      .then(emitFinal(1))
      .then(finalLands(1, line1))
      .then(closeClicked(Wait))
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
}

/// The counterexample instance: with no cancel check, the late end task
/// ends the next session's note.
module RecordingCloseUncancelled_test {
  import RecordingClose(
    USE_CANCEL_CHECK = false, USE_GENERATION = true, USE_RELEASE = true,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8).* from "./RecordingClose"

  run aLateStopEndsTheNextSessionTest =
    init
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(closeClicked(Wait))
      .then(drainDeadline(2))
      .then(closeResumes(3, true, true))
      .then(openWindow)
      .then(setUp)
      .then(listen)
      .then(stopDone(1))
      .then(endResumes(1))
      .expect(and { not(endOnlyOwnNote), not(c.w.active), a.endMarks.get(2) == 1 })
}

// -*- mode: Bluespec; -*-
/// Scenario tests for SessionFolderWatch.qnt. They follow
/// App/Tests/AdvisorTests/SessionFolderWatchTests.swift. Ids are given in
/// order: the first watch object is 1 and its stream 2.
module SessionFolderWatch_test {
  import SessionFolderWatch(
    USE_DEFER = true, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = true, USE_CONFIG_RELOAD = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./SessionFolderWatch"

  /// The Sessions view shows, and watches folder 1 with stream 2.
  action watching = init.then(appear(true))

  run theViewWatchesTheListedFolderTest =
    watching.expect(c.obj == 1 and c.stream == 2 and c.folder == 1 and c.listed == 1)

  /// req_sessions_reload_on_disk: another app's change to a note is
  /// reported, and the browser reloads.
  run aChangeByAnotherAppReloadsTheBrowserTest =
    watching
      .then(externalChange(1, 1, true))
      .expect(a.owed == Set(3))
      .then(deliver(true))
      .expect(e.jobs.get(4).changes == Set(3) and a.owed == Set(3))
      .then(runJob(4, true))
      .expect(a.owed == Set() and a.seen.contains(Reported) and c.stream == 2)

  /// An attribute change, or a file that the browser does not show, is not
  /// reported.
  run aChangeThatTheBrowserDoesNotShowIsNotReportedTest =
    watching
      .then(externalChange(1, 1, false))
      .then(deliver(true))
      .expect(e.jobs.keys() == Set() and a.seen.contains(OnlyIgnored))

  /// aChangeToTheLiveNoteIsNotReported.
  run aChangeToTheLiveNoteIsNotReportedTest =
    watching
      .then(sessionToggles)
      .then(externalChange(1, 3, true))
      .expect(a.owed == Set())
      .then(deliver(true))
      .expect(e.jobs.keys() == Set() and a.seen.contains(LiveIgnored))

  /// A reload of the same folder keeps the stream and its changes.
  run aReloadKeepsTheStreamTest =
    watching
      .then(externalChange(1, 1, true))
      .then(appPost(true))
      .expect(c.stream == 2 and e.streams.get(2).pending.size() == 1 and a.owed == Set())

  /// theWatchFollowsANewFolder: a new session folder moves the watch, and
  /// the old folder is no longer held.
  run theWatchFollowsANewFolderTest =
    watching
      .then(configWritten(2))
      .then(configNotified(true))
      .expect(c.folder == 2 and c.stream == 3 and not(e.streams.get(2).running))
      .then(externalChange(1, 1, true))
      .expect(e.streams.get(3).pending == Set() and a.owed == Set())

  /// theWatchCanMoveFromInsideABatch: a report reloads the list after a new
  /// folder was written, and the watch moves on the next turn.
  run theWatchCanMoveFromInsideABatchTest =
    watching
      .then(externalChange(1, 1, true))
      .then(configWritten(2))
      .then(deliver(true))
      .then(runJob(4, true))
      .expect(c.folder == 2 and c.stream == 5 and noStopInsideCallback)
      .then(externalChange(2, 1, true))
      .expect(a.owed == Set(6))

  /// A start that fails is tried again at the next reload.
  run aFailedStartIsRetriedTest =
    init
      .then(appear(false))
      .expect(c.obj == 1 and c.stream == 0)
      .then(appPost(true))
      .expect(c.stream == 3 and c.folder == 1)

  /// A report that waits when the view disappears does nothing.
  run aReportAfterTheViewDisappearsDoesNothingTest =
    watching
      .then(externalChange(1, 1, true))
      .then(deliver(true))
      .then(disappear)
      .then(runJob(4, true))
      .expect(c.obj == 0 and c.stream == 0 and a.seen.contains(GoneJobDropped) and not(a.seen.contains(Reported)))

  /// A change by another app reaches the browser with no other event.
  run aChangeReachesTheBrowserTest =
    init
      .then(appear(true))
      .then(externalChange(1, 1, true))
      .then(goQuiet)
      .expect(quiet.owed and canDeliver)
      .then(deliver(true))
      .expect(a.owed != Set() and e.jobs.keys().size() == 1)
      .then(nondet j = e.jobs.keys().oneOf() runJob(j, true))
      .expect(a.owed == Set() and not(anyTaskCanRun))

  /// A new session folder reaches the browser.
  run aNewFolderIsListedTest =
    init
      .then(appear(true))
      .then(configWritten(2))
      .then(goQuiet)
      .expect(quiet.oldFolder and anyTaskCanRun)
      .then(configNotified(true))
      .expect(c.listed == 2 and c.folder == 2 and not(anyTaskCanRun))
}

/// The counterexample instance: a report inside the stream's callback stops
/// the stream there when the list moves to a new folder.
module SessionFolderWatchUndeferred_test {
  import SessionFolderWatch(
    USE_DEFER = false, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = true, USE_CONFIG_RELOAD = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./SessionFolderWatch"

  run aMoveInsideTheCallbackStopsTheStreamThereTest =
    init
      .then(appear(true))
      .then(externalChange(1, 1, true))
      .then(configWritten(2))
      .then(deliver(true))
      .expect(c.folder == 2 and not(noStopInsideCallback))
}

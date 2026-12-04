// -*- mode: Bluespec; -*-
/// Scenario tests for SessionWriter.qnt. They follow the title tests of
/// App/Tests/AdvisorTests (the writer's gates, the live rename, and the
/// tags through the writer). Values: 0 is the empty text.
module SessionWriter_test {
  import SessionWriter(USE_SESSION_CHECK = true, USE_REFRESH = true, USE_RENAME_REFRESH = true, VALUES = 2, MAX_SESSIONS = 2).* from "./SessionWriter"

  /// The toolbar holds context 1, name 1 and tags 1, then Listen.
  action recording =
    init
      .then(edit({ context: 1, name: 1, tags: 1 }, true))
      .then(listen(true))

  run listenWritesTheToolbarTitleTest =
    recording.expect(disk == { context: 1, name: 1, tags: 1 } and browser == 1 and listed)

  run anEditInTheSessionReachesTheNoteTest =
    recording
      .then(edit({ context: 2, name: 1, tags: 1 }, true))
      .expect(w.title.context == 2 and w.pending and disk.context == 1)
      .then(debouncedWrite(true))
      .expect(disk.context == 2)

  /// Tags go through the writer, which flushes them at once.
  run tagsFlushAtOnceTest =
    recording
      .then(edit({ context: 1, name: 1, tags: 2 }, true))
      .expect(disk.tags == 2 and not(w.pending))

  /// The end of the session resets the toolbar, and the note keeps its title.
  run theResetAtTheEndKeepsTheTitleTest =
    recording
      .then(endSession(true))
      .then(writerEnd(true))
      .expect(and {
        view.fields == empty,
        w.title == { context: 1, name: 1, tags: 1 },
        disk == { context: 1, name: 1, tags: 1 },
        not(w.active),
      })

  /// A card that ends after the session rewrites the note with its title.
  run aLateRewriteKeepsTheTitleTest =
    recording
      .then(endSession(true))
      .then(writerEnd(true))
      .then(debouncedWrite(true))
      .expect(disk == { context: 1, name: 1, tags: 1 })

  /// A live rename reaches the browser with the next write.
  run aLiveRenameReachesTheBrowserTest =
    recording
      .then(edit({ context: 1, name: 2, tags: 1 }, true))
      .expect(w.refresh and browser == 1)
      .then(debouncedWrite(true))
      .expect(not(w.refresh) and browser == 2 and disk.name == 2)

  /// A failed write keeps the refresh for the next one.
  run aFailedWriteKeepsTheRefreshTest =
    recording
      .then(edit({ context: 1, name: 2, tags: 1 }, true))
      .then(debouncedWrite(false))
      .expect(w.refresh and browser == 1)

  /// A live rename whose write fails reaches the browser with the next
  /// write that succeeds, such as a late card's rewrite (the fault fixed on
  /// 2026-12-04).
  run aFailedRenameReachesTheBrowserLaterTest =
    recording
      .then(endSession(true))
      .then(writerEnd(true))
      .then(browserRename(2, false))
      .expect(w.refresh and browser == 1 and disk.name == 1)
      .then(debouncedWrite(true))
      .expect(not(w.refresh) and browser == 2 and disk.name == 2 and browserAgrees)

  /// The browser renames the note after the session (`renameOwnedNote`).
  run theBrowserRenamesTheEndedNoteTest =
    recording
      .then(endSession(true))
      .then(writerEnd(true))
      .then(browserRename(2, true))
      .expect(disk.name == 2 and browser == 2 and w.title.name == 2)
}

/// The counterexample instance: with no `sessionStart` check, the reset at
/// the end of the session blanks the note's title.
module SessionWriterUnchecked_test {
  import SessionWriter(USE_SESSION_CHECK = false, USE_REFRESH = true, USE_RENAME_REFRESH = true, VALUES = 2, MAX_SESSIONS = 2).* from "./SessionWriter"

  run theResetBlanksTheTitleTest =
    init
      .then(edit({ context: 1, name: 1, tags: 1 }, true))
      .then(listen(true))
      .then(endSession(true))
      .expect(w.title == empty and disk.tags == 0 and not(writerHoldsIntent))
}

/// The counterexample instance: with no refresh, a live rename does not
/// reach the browser.
module SessionWriterNoRefresh_test {
  import SessionWriter(USE_SESSION_CHECK = true, USE_REFRESH = false, USE_RENAME_REFRESH = true, VALUES = 2, MAX_SESSIONS = 2).* from "./SessionWriter"

  run aLiveRenameDoesNotReachTheBrowserTest =
    init
      .then(edit({ context: 1, name: 1, tags: 1 }, true))
      .then(listen(true))
      .then(edit({ context: 1, name: 2, tags: 1 }, true))
      .then(debouncedWrite(true))
      .expect(disk.name == 2 and browser == 1 and not(browserAgrees))
}

/// The counterexample instance: `renameOwnedNote` does not ask for a refresh,
/// so a rename whose write fails never reaches the browser.
module SessionWriterRenameNoRefresh_test {
  import SessionWriter(USE_SESSION_CHECK = true, USE_REFRESH = true, USE_RENAME_REFRESH = false, VALUES = 2, MAX_SESSIONS = 2).* from "./SessionWriter"

  run aFailedRenameNeverReachesTheBrowserTest =
    init
      .then(edit({ context: 1, name: 1, tags: 1 }, true))
      .then(listen(true))
      .then(endSession(true))
      .then(writerEnd(true))
      .then(browserRename(2, false))
      .then(debouncedWrite(true))
      .expect(disk.name == 2 and browser == 1 and not(browserAgrees))
}

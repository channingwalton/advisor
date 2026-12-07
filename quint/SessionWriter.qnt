// -*- mode: Bluespec; -*-
/**
 * The title fields of the live session note (the context, the name and the
 * tags), from the recording toolbar to the note on disk and the Sessions
 * browser: the edits in a session reach the note, the toolbar's reset at the
 * end of a session does not, and a live rename reaches the browser.
 *
 * Source: App/Sources/Advisor/SessionWriter.swift (`start`, `updateContext`,
 * `updateName`, `renameOwnedNote`, `setOwnedNoteTags`, `end`, `flush`,
 * `noteChanged`, `write`, `browserRefreshPending`), the handlers of
 * TranscriptView.swift (`onChange(of: recordingDraft.context)`,
 * `onChange(of: sessionName)`, `onChange(of: recordingDraft.tags)`,
 * `endSession`, `startSession`), `renameSession` in SessionActions.swift, and
 * `applyTags` in SessionDetailPane.swift.
 *
 * The code state mirrors the writer's fields (`w`: whether it holds a note,
 * `sessionActive`, `context`, `name`, `tags`, `browserRefreshPending`, and a
 * debounced write that waits) and the window's (`view`: `sessionStart != nil`
 * and the three toolbar fields). The environment is the note on disk
 * (`disk`), and the name that the Sessions browser shows for it (`browser`):
 * the browser reloads from disk at each `advisorSessionsChanged`.
 *
 * Granularity: an edit and its `onChange` handler run in one update of
 * SwiftUI, so they are one action. `endSession` resets the toolbar's fields;
 * their handlers run after it in the same update, and read `sessionStart`
 * then. The writer's `end()` runs later, when the recorder has stopped
 * (RecordingClose.qnt), so it is its own action. A write can fail (`ok`).
 *
 * Values are small ints: 0 is the empty text, or no tags.
 *
 * The abstract model is the title that the user gave the session (`intent`):
 * the toolbar's values at Listen, the edits in the session, and a rename in
 * the browser. The design rules: the writer holds the title that the user
 * gave; the note on disk has it after each write that succeeds; and the
 * browser shows the note's name once the writer has nothing to tell it.
 *
 * Three constants take out a guard; each instance without one is a
 * counterexample demo:
 * - USE_SESSION_CHECK = false removes `if sessionStart != nil` from the
 *   toolbar's handlers. The reset of the fields at the end of the session
 *   then blanks the saved context, name and tags.
 * - USE_REFRESH = false removes `browserRefreshPending`. A live rename then
 *   never reaches the browser, which keeps the old name.
 * - USE_RENAME_REFRESH = false is the code before 2026-12-04:
 *   `renameOwnedNote` did not set `browserRefreshPending`. When its flush
 *   fails, the browser reloads the old name; the next write that succeeds
 *   (a late card's rewrite) puts the new name on disk and posts nothing, so
 *   the browser shows the old name until its next reload.
 *
 * Left out: the transcript and the cards (RecordingClose.qnt), the folder,
 * the end time, the release of the note, the export, and the sidecar's copy
 * of the context.
 */
module SessionWriter {
  /// true models `if sessionStart != nil` in the toolbar's handlers.
  const USE_SESSION_CHECK: bool
  /// true models `browserRefreshPending`.
  const USE_REFRESH: bool
  /// true: `renameOwnedNote` sets `browserRefreshPending`, as `updateName` does.
  const USE_RENAME_REFRESH: bool
  /// The values of each field: 0 (empty) to VALUES.
  const VALUES: int
  /// The most sessions in one run.
  const MAX_SESSIONS: int

  type Title = { context: int, name: int, tags: int }

  type Writer = {
    owns: bool, active: bool, title: Title, refresh: bool, pending: bool,
  }

  type View = { session: bool, fields: Title }

  type Event =
    | Listened | EditedInSession | EditedIdle | Ended | WriterEnded | WriteFailed
    | Debounced | BrowserRenamed | BrowserTagged | RefreshPosted | LateRewrite

  var w: Writer
  var view: View
  /// The title of the live note on disk (empty while it is not on disk).
  var disk: Title
  /// Whether the live note is on disk.
  var onDisk: bool
  /// The live note's name in the Sessions browser, and whether the browser
  /// listed the note: it reloads from disk at each post.
  var browser: int
  var listed: bool
  /// The title that the user gave the session (abstract).
  var intent: Title
  var sessions: int
  var seen: Set[Event]

  // ---------------------------------------------------------------- functional layer

  pure val empty: Title = { context: 0, name: 0, tags: 0 }

  /// What a write leaves: the writer, the note on disk, and whether it
  /// posted `advisorSessionsChanged`.
  type Written = { w: Writer, disk: Title, onDisk: bool, posted: bool }

  /// `write()`: on success the note gets the writer's title, and a pending
  /// refresh is posted.
  pure def write(wr: Writer, d: Title, on: bool, ok: bool): Written =
    if (not(wr.owns) or not(ok)) { w: wr, disk: d, onDisk: on, posted: false }
    else if (wr.refresh) { w: { ...wr, refresh: false }, disk: wr.title, onDisk: true, posted: true }
    else { w: wr, disk: wr.title, onDisk: true, posted: false }

  /// The browser after a post: it lists the note if the note is on disk.
  pure def reload(r: Written, b: int, l: bool, post: bool): { browser: int, listed: bool } =
    if (post and r.onDisk) { browser: r.disk.name, listed: true } else { browser: b, listed: l }

  /// `updateContext`: gated on `sessionActive`.
  pure def updateContext(wr: Writer, v: int): Writer =
    if (wr.active) { ...wr, title: { ...wr.title, context: v } } else wr

  /// `updateName`: gated on `sessionActive`; a new name asks for a refresh.
  pure def updateName(wr: Writer, v: int): Writer =
    if (not(wr.active)) wr
    else { ...wr,
      refresh: wr.refresh or (USE_REFRESH and v != wr.title.name),
      title: { ...wr.title, name: v } }

  /// The handlers of the toolbar's fields after a change from `old` to
  /// `cur`: each changed field goes to the writer while in a session.
  /// Context and name wait for the debounced write; tags flush.
  pure def handlers(wr: Writer, inSession: bool, old: Title, cur: Title): { w: Writer, flushTags: bool } = {
    val gate = not(USE_SESSION_CHECK) or inSession
    val w1 = if (gate and cur.context != old.context) { ...updateContext(wr, cur.context), pending: true } else wr
    val w2 = if (gate and cur.name != old.name) { ...updateName(w1, cur.name), pending: true } else w1
    val tags = gate and cur.tags != old.tags
    { w: if (tags) { ...w2, title: { ...w2.title, tags: cur.tags }, pending: false } else w2, flushTags: tags }
  }

  pure def values(n: int): Set[int] = 0.to(n)

  /// `intent` with the fields that changed from `old` to `cur`: an edit
  /// gives only the fields that it changes. The others keep their last
  /// value, which can come from the browser.
  pure def changedFrom(intent: Title, old: Title, cur: Title): Title = {
    context: if (cur.context != old.context) cur.context else intent.context,
    name: if (cur.name != old.name) cur.name else intent.name,
    tags: if (cur.tags != old.tags) cur.tags else intent.tags,
  }

  // ---------------------------------------------------------------- state machine

  action init = all {
    w' = { owns: false, active: false, title: empty, refresh: false, pending: false },
    view' = { session: false, fields: empty },
    disk' = empty,
    onDisk' = false,
    browser' = 0,
    listed' = false,
    intent' = empty,
    sessions' = 0,
    seen' = Set(),
  }

  /// The end of an action: the writer and the note after a write `r`, the
  /// browser after a post (`post`, or the write's own), and the event.
  action finish(r: Written, v: View, post: bool, i: Title, ev: Event): bool = {
    val b = reload(r, browser, listed, post or r.posted)
    all {
      w' = r.w,
      view' = v,
      disk' = r.disk,
      onDisk' = r.onDisk,
      browser' = b.browser,
      listed' = b.listed,
      intent' = i,
      sessions' = sessions,
      seen' = seen.union(Set(ev)),
    }
  }

  /// No write: the state as it is, with the writer `wr`.
  pure def unwritten(wr: Writer, d: Title, on: bool): Written = { w: wr, disk: d, onDisk: on, posted: false }

  /// `startSession()`: the writer starts a new note with the toolbar's
  /// values and writes it; `start` posts.
  action listen(ok: bool): bool = {
    val wr = { owns: true, active: true, title: view.fields, refresh: w.refresh, pending: w.pending }
    val r = write(wr, empty, false, ok)
    val b = reload(r, 0, false, true)
    all {
      not(view.session),
      not(w.active),
      sessions < MAX_SESSIONS,
      w' = r.w,
      view' = { ...view, session: true },
      disk' = r.disk,
      onDisk' = r.onDisk,
      browser' = b.browser,
      listed' = b.listed,
      intent' = view.fields,
      sessions' = sessions + 1,
      seen' = seen.union(Set(Listened)),
    }
  }

  /// The user edits a toolbar field; its handler runs in the same update.
  action edit(t: Title, ok: bool): bool = {
    val h = handlers(w, view.session, view.fields, t)
    val r = if (h.flushTags) write(h.w, disk, onDisk, ok) else unwritten(h.w, disk, onDisk)
    all {
      t != view.fields,
      finish(r, { ...view, fields: t }, false,
        if (view.session) changedFrom(intent, view.fields, t) else intent,
        if (view.session) EditedInSession else EditedIdle),
    }
  }

  /// `endSession()`: `sessionStart` is cleared, then the toolbar's fields
  /// are reset for the next session; their handlers run after it.
  action endSession(ok: bool): bool = {
    val h = handlers(w, false, view.fields, empty)
    val r = if (h.flushTags) write(h.w, disk, onDisk, ok) else unwritten(h.w, disk, onDisk)
    all {
      view.session,
      finish(r, { session: false, fields: empty }, false, intent, Ended),
    }
  }

  /// The writer's `end()`, after the recorder stopped: mark it ended, write,
  /// and post.
  action writerEnd(ok: bool): bool = all {
    not(view.session),
    w.active,
    finish(write({ ...w, active: false }, disk, onDisk, ok), view, true, intent, WriterEnded),
  }

  /// A debounced write fires, or a card that ends after the session asks
  /// for one (`noteChanged`).
  action debouncedWrite(ok: bool): bool = {
    val r = write({ ...w, pending: false }, disk, onDisk, ok)
    all {
      w.pending or (w.owns and not(w.active)),
      finish(r, view, false, intent,
        if (not(ok)) WriteFailed
        else if (r.posted) RefreshPosted
        else if (not(w.active)) LateRewrite
        else Debounced),
    }
  }

  /// The Sessions browser renames the live note (`renameSession`): the
  /// writer asks for a refresh and flushes, and the browser posts.
  action browserRename(v: int, ok: bool): bool = all {
    w.owns,
    v != w.title.name,
    finish(write({ ...w,
        title: { ...w.title, name: v },
        refresh: w.refresh or (USE_REFRESH and USE_RENAME_REFRESH),
        pending: false }, disk, onDisk, ok),
      view, true, { ...intent, name: v }, BrowserRenamed),
  }

  /// The Sessions browser sets the live note's tags (`applyTags`): the
  /// writer flushes them, the toolbar takes them (`advisorLiveTagsChanged`),
  /// and the browser posts. The toolbar's handler then sends the same tags,
  /// which changes nothing.
  action browserTags(v: int, ok: bool): bool = all {
    w.owns,
    v != w.title.tags,
    finish(write({ ...w, title: { ...w.title, tags: v }, pending: false }, disk, onDisk, ok),
      { ...view, fields: { ...view.fields, tags: v } }, true, { ...intent, tags: v }, BrowserTagged),
  }

  action step = {
    nondet okRoll = 1.to(4).oneOf()
    val ok = okRoll > 1
    nondet c = values(VALUES).oneOf()
    nondet n = values(VALUES).oneOf()
    nondet g = values(VALUES).oneOf()
    any {
      listen(ok),
      edit({ context: c, name: n, tags: g }, ok),
      endSession(ok),
      writerEnd(ok),
      debouncedWrite(ok),
      browserRename(n, ok),
      browserTags(g, ok),
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Representation: an active session has a note.
  invariant fieldsAgree: bool = and {
    w.active implies w.owns,
    view.session implies w.active,
  }

  /// The writer holds the title that the user gave the session.
  invariant writerHoldsIntent: bool = w.owns implies w.title == intent

  /// The note on disk has the user's title once the writer has written all
  /// it holds: no write waits, and the last write succeeded.
  invariant diskHasIntent: bool = (w.owns and not(w.pending) and disk == w.title) implies disk == intent

  /// The browser shows the name on disk of a note that it listed, once no
  /// refresh waits.
  invariant browserAgrees: bool = (w.owns and listed and not(w.refresh)) implies browser == disk.name

  // ---------------------------------------------------------------- observations

  observation editedInSession: bool = seen.contains(EditedInSession)
  observation editedIdle: bool = seen.contains(EditedIdle)
  observation ended: bool = seen.contains(Ended) and seen.contains(WriterEnded)
  observation writeFailed: bool = seen.contains(WriteFailed)
  observation refreshPosted: bool = seen.contains(RefreshPosted)
  observation lateRewrite: bool = seen.contains(LateRewrite) and intent != empty
  observation browserRenamed: bool = seen.contains(BrowserRenamed)
  observation browserTagged: bool = seen.contains(BrowserTagged)
  observation secondSession: bool = sessions >= 2
  /// The toolbar was reset while the note keeps a title.
  observation resetKeptTitle: bool = not(view.session) and w.owns and view.fields == empty and onDisk and disk != empty
}

/// The instance that `quint run` uses.
module SessionWriterGuarded {
  import SessionWriter(USE_SESSION_CHECK = true, USE_REFRESH = true, USE_RENAME_REFRESH = true, VALUES = 2, MAX_SESSIONS = 2).*
}

/// Counterexample demo: the toolbar's handlers do not check `sessionStart`.
module SessionWriterUnchecked {
  import SessionWriter(USE_SESSION_CHECK = false, USE_REFRESH = true, USE_RENAME_REFRESH = true, VALUES = 2, MAX_SESSIONS = 2).*
}

/// Counterexample demo: no `browserRefreshPending`.
module SessionWriterNoRefresh {
  import SessionWriter(USE_SESSION_CHECK = true, USE_REFRESH = false, USE_RENAME_REFRESH = true, VALUES = 2, MAX_SESSIONS = 2).*
}

/// Counterexample demo: `renameOwnedNote` does not ask for a refresh (the
/// code before 2026-12-04).
module SessionWriterRenameNoRefresh {
  import SessionWriter(USE_SESSION_CHECK = true, USE_REFRESH = true, USE_RENAME_REFRESH = false, VALUES = 2, MAX_SESSIONS = 2).*
}

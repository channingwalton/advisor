// -*- mode: Bluespec; -*-
/**
 * The watch of the session folder (issue #133): an FSEvents stream that
 * reports a change by another app, so that the Sessions browser reloads; and
 * the reload, which points the watch at the folder that it lists (#159).
 *
 * Source: App/Sources/Advisor/SessionFolderWatch.swift (`watch`, `stop`,
 * `receive`, `reports`, the `[weak self]` report on the next turn), and its
 * use in SessionsView.swift (`onAppear`, `onDisappear`, `reload`, the
 * `advisorSessionsChanged` and `advisorConfigChanged` handlers).
 *
 * The code state mirrors the view's `folderWatch` (`obj`: an object id, 0
 * for nil), the watch's `stream` (an id, 0 for nil) and `folder`, and the
 * view's `listedFolder` (`listed`). The environment is the session folder in
 * config.json (`config`), whether the Sessions view shows (`shown`), the
 * FSEvents streams with the changes that each one holds in its latency
 * (`streams`), the reports that wait on the main queue (`jobs`), and the
 * live note (`live`: an item id, 0 for none). A change is by another app:
 * FSEvents leaves out the app's own changes (`IgnoreSelf`). It is to an
 * item in a folder, and it is `visible` when the browser shows it (a change
 * of the content or the name of a note, a folder or its defaults).
 * `SessionFolderWatchTests.swift` tests that filter on real paths and flags.
 *
 * Granularity: each method and each callback is atomic on the main queue.
 * A reload reads config.json, and Preferences writes the file before it
 * posts `advisorConfigChanged`, so a reload in between lists the new folder.
 *
 * The abstract model is the changes that the browser owes the user
 * (`owed`): the visible changes, other than to the live note, in the folder
 * that the watch watches, since the last reload (a reload scans the whole
 * folder). The design rules: no owed change is lost, so each one waits in the
 * stream or in a report until the next reload; and the stream is never
 * stopped inside its own callback, which FSEvents does not say is safe.
 *
 * USE_DEFER = false reports in the stream's callback, not on the next turn
 * of the main queue. That instance is a counterexample demo: a report
 * reloads the list, and a reload that lists a new folder then stops the
 * stream inside its callback.
 *
 * The check in `watch` that keeps the stream on the same folder only saves
 * work: a reload moves the watch and then scans the folder, so a new stream
 * loses no change. A run with no check breaks no invariant here.
 *
 * Bounded liveness (issue #170; see README.md). At the quiet point
 * (`goQuiet`), the user, Preferences and the other apps stop. After it only
 * the stream's latency, the reports on the main queue and the handler of
 * `advisorConfigChanged` run, and `tick` (time passes) fires only when none
 * of them can. Then, within SETTLE_STEPS steps, the browser owes the user no
 * change, no change and no report waits, and the browser lists the folder in
 * config.json (`browserSettlesInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 4 steps, and SETTLE_STEPS = 6 adds a margin.
 * Two constants take out a guard that this invariant depends on:
 * - USE_REPORT_RELOAD = false removes the `reload()` of the view's
 *   `advisorSessionsChanged` handler for a report of the watch.
 * - USE_CONFIG_RELOAD = false removes the reload for a new session folder
 *   (#159): the browser keeps the old folder.
 * A stream that does not start (a failed `FSEventStreamStart`) is tried again
 * only at the next reload. A change by another app until then is not owed
 * here, and the browser shows it only at that reload.
 *
 * Left out: the paths and the flags (the unit tests check `reports`), the
 * order of the changes, a folder that moves (`RootChanged`), and the
 * latency itself: the stream can deliver at any time.
 */
module SessionFolderWatch {
  /// true models the report on the next turn of the main queue.
  const USE_DEFER: bool
  /// The session folders that Preferences can set.
  const FOLDERS: Set[int]
  /// The most changes in one run.
  const MAX_CHANGES: int
  /// true models the reload of the `advisorSessionsChanged` handler.
  const USE_REPORT_RELOAD: bool
  /// true models the reload of the `advisorConfigChanged` handler.
  const USE_CONFIG_RELOAD: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariant: the steps after the quiet point.
  const SETTLE_STEPS: int

  type Change = { id: int, folder: int, item: int, visible: bool }

  /// An FSEvents stream: its folder, whether it runs, and the changes that
  /// it holds in its latency.
  type Stream = { folder: int, running: bool, pending: Set[Change] }

  /// A report that waits on the main queue: the watch object that it holds
  /// weakly, and the ids of its changes.
  type Job = { obj: int, changes: Set[int] }

  type Event =
    | Appeared | Disappeared | Reloaded | Moved | StartFailed | Retried
    | Delivered | OnlyIgnored | Reported | StaleJobRan | GoneJobDropped | LiveIgnored
    | ConfigWritten | SessionStarted | SessionEnded

  type Code = { obj: int, stream: int, folder: int, listed: int }

  type Env = {
    config: int,
    shown: bool,
    streams: int -> Stream,
    jobs: int -> Job,
    live: int,
    changes: int,
    nextId: int,
    // True while the stream's callback runs.
    inCallback: bool,
  }

  type Abstract = { owed: Set[int], stoppedInCallback: bool, seen: Set[Event] }

  type World = { c: Code, e: Env, a: Abstract }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // The steps after the quiet point.
    steps: int,
    // What waited at the quiet point (for the observations).
    owed: bool,
    oldFolder: bool,
  }

  var c: Code
  var e: Env
  var a: Abstract
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def saw(x: World, ev: Event): World = { ...x, a: { ...x.a, seen: x.a.seen.union(Set(ev)) } }

  pure def newId(x: World): { x: World, id: int } =
    { x: { ...x, e: { ...x.e, nextId: x.e.nextId + 1 } }, id: x.e.nextId }

  /// `stop()`: the stream stops, and the changes that it holds are dropped.
  pure def stop(x: World): World =
    if (x.c.stream == 0) x
    else {
      val s = x.e.streams.get(x.c.stream)
      { ...x,
        c: { ...x.c, stream: 0, folder: 0 },
        e: { ...x.e, streams: x.e.streams.set(x.c.stream, { ...s, running: false, pending: Set() }) },
        a: { ...x.a, stoppedInCallback: x.a.stoppedInCallback or x.e.inCallback } }
    }

  /// `watch(folder)`: a watch on another folder, or with no stream, stops
  /// and starts a stream on `f`. The start succeeds when `ok`.
  pure def watch(x: World, f: int, ok: bool): World =
    if (x.c.stream != 0 and x.c.folder == f) x
    else {
      val had = x.c.stream
      val y = stop(x)
      val n = newId(y)
      val z = if (not(ok)) saw(n.x, StartFailed)
        else { ...n.x,
          c: { ...n.x.c, stream: n.id, folder: f },
          e: { ...n.x.e, streams: n.x.e.streams.put(n.id, { folder: f, running: true, pending: Set() }) } }
      if (had == 0) saw(z, Retried) else saw(z, Moved)
    }

  /// `reload()`: list the folder in config.json, point the watch at it, and
  /// scan it, so that the browser owes nothing.
  pure def reload(x: World, ok: bool): World = {
    val y = { ...x, c: { ...x.c, listed: x.e.config } }
    val z = if (y.c.obj != 0) watch(y, y.e.config, ok) else y
    saw({ ...z, a: { ...z.a, owed: Set() } }, Reloaded)
  }

  /// `onChange`: the view posts `advisorSessionsChanged`, and reloads.
  pure def onChange(x: World, ok: bool): World =
    saw(if (USE_REPORT_RELOAD) reload(x, ok) else x, Reported)

  /// `receive`: the changes that the watch reports, with the live note now.
  pure def reported(x: World, batch: Set[Change]): Set[int] =
    batch.filter(ch => ch.visible and ch.item != x.e.live).map(ch => ch.id)

  // ---------------------------------------------------------------- state machine

  /// The session folder in config.json starts as folder 1.
  action init = all {
    c' = { obj: 0, stream: 0, folder: 0, listed: 0 },
    e' = { config: 1, shown: false, streams: Map(), jobs: Map(), live: 0, changes: 0, nextId: 1, inCallback: false },
    a' = { owed: Set(), stoppedInCallback: false, seen: Set() },
    quiet' = { on: false, steps: 0, owed: false, oldFolder: false },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point. `tick`
  // fires only when none of them holds.

  def canDeliver: bool = c.stream != 0 and e.streams.get(c.stream).pending != Set()

  def canNotifyConfig: bool = USE_CONFIG_RELOAD and e.shown and e.config != c.listed

  def anyTaskCanRun: bool = canDeliver or canNotifyConfig or e.jobs.keys() != Set()

  def world: World = { c: c, e: e, a: a }

  action become(x: World): bool = all {
    c' = x.c,
    e' = x.e,
    a' = x.a,
  }

  /// `onAppear`: a new watch, and a reload.
  action appear(ok: bool): bool = {
    val n = newId(world)
    all {
      outside,
      not(e.shown),
      become(saw(reload({ ...n.x, c: { ...n.x.c, obj: n.id }, e: { ...n.x.e, shown: true } }, ok), Appeared)),
    }
  }

  /// `onDisappear`: stop the watch, and let it go. Its reports that wait
  /// hold it weakly, so they do nothing.
  action disappear: bool = {
    val x = stop(world)
    all {
      outside,
      e.shown,
      become(saw({ ...x,
        c: { ...x.c, obj: 0 },
        e: { ...x.e, shown: false },
        a: { ...x.a, owed: Set() } }, Disappeared)),
    }
  }

  /// An in-app action posts `advisorSessionsChanged`, and the view reloads.
  action appPost(ok: bool): bool = all {
    outside,
    e.shown,
    become(reload(world, ok)),
  }

  /// Preferences writes a new session folder to config.json.
  action configWritten(f: int): bool = all {
    outside,
    f != e.config,
    become(saw({ ...world, e: { ...e, config: f } }, ConfigWritten)),
  }

  /// `advisorConfigChanged`: a folder other than the listed one reloads.
  action configNotified(ok: bool): bool = all {
    canNotifyConfig,
    countStep,
    become(reload(world, ok)),
  }

  /// Another app changes the item `note` in folder `f`. The stream on `f` holds the
  /// change in its latency.
  action externalChange(f: int, note: int, visible: bool): bool = {
    val n = newId(world)
    val ch = { id: n.id, folder: f, item: note, visible: visible }
    val held = c.stream != 0 and e.streams.get(c.stream).folder == f
    val streams = if (held) n.x.e.streams.set(c.stream, { ...e.streams.get(c.stream),
        pending: e.streams.get(c.stream).pending.union(Set(ch)) }) else n.x.e.streams
    val owes = held and e.shown and visible and note != e.live
    all {
      outside,
      e.changes < MAX_CHANGES,
      note == 1 or (note == e.live and note != 0),
      become({ ...n.x,
        e: { ...n.x.e, streams: streams, changes: e.changes + 1 },
        a: { ...n.x.a, owed: if (owes) a.owed.union(Set(n.id)) else a.owed } }),
    }
  }

  /// A recording starts a new live note, or ends.
  action sessionToggles: bool = {
    val n = newId(world)
    all {
      outside,
      become(
        if (e.live == 0) saw({ ...n.x, e: { ...n.x.e, live: n.id } }, SessionStarted)
        else saw({ ...world, e: { ...e, live: 0 } }, SessionEnded)),
    }
  }

  /// The stream gives the changes that it holds (`receive`). A batch with a
  /// change to report schedules a report on the next turn, or reports at
  /// once with no deferral.
  action deliver(ok: bool): bool = {
    val s = e.streams.get(c.stream)
    val ids = reported(world, s.pending)
    val x = { ...world, e: { ...e, streams: e.streams.set(c.stream, { ...s, pending: Set() }) } }
    val ignoredLive = s.pending.exists(ch => ch.visible and ch.item == e.live and ch.item != 0)
    val y = if (ignoredLive) saw(x, LiveIgnored) else x
    val n = newId(y)
    all {
      canDeliver,
      countStep,
      become(saw(
        if (ids == Set()) saw(y, OnlyIgnored)
        else if (USE_DEFER) { ...n.x, e: { ...n.x.e, jobs: n.x.e.jobs.put(n.id, { obj: c.obj, changes: ids }) } }
        else {
          val z = onChange({ ...y, e: { ...y.e, inCallback: true } }, ok)
          { ...z, e: { ...z.e, inCallback: false } }
        }, Delivered)),
    }
  }

  /// A report runs on the main queue: its watch, if the view still holds
  /// it, calls `onChange`.
  action runJob(j: int, ok: bool): bool = {
    val job = e.jobs.get(j)
    val x = { ...world, e: { ...e, jobs: e.jobs.keys().exclude(Set(j)).mapBy(k => e.jobs.get(k)) } }
    all {
      e.jobs.keys().contains(j),
      countStep,
      become(
        if (job.obj != 0 and job.obj == c.obj) {
          val r = onChange(x, ok)
          if (job.obj == c.obj and c.stream != 0 and e.streams.get(c.stream).folder != c.folder) saw(r, StaleJobRan)
          else r
        }
        else saw(x, GoneJobDropped)),
    }
  }

  /// The quiet point: from here on the user, Preferences and the other apps
  /// do nothing new.
  action goQuiet: bool = all {
    not(quiet.on),
    quiet' = { on: true, steps: 0, owed: a.owed != Set(), oldFolder: e.shown and e.config != c.listed },
    become(world),
  }

  /// Time passes, after the quiet point, when no reaction can run. A lost
  /// change makes this the only step.
  action tick: bool = all {
    quiet.on,
    not(anyTaskCanRun),
    countStep,
    become(world),
  }

  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet okRoll = 1.to(4).oneOf()
    val ok = okRoll > 1
    nondet f = FOLDERS.oneOf()
    nondet visibleRoll = 1.to(3).oneOf()
    val visible = visibleRoll > 1
    nondet note = Set(1, e.live).oneOf()
    // The view and Preferences change on one pick in four, so that the runs
    // reach the stream's own actions more often.
    nondet rarePick = 1.to(4).oneOf()
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet j = e.jobs.keys().union(Set(0)).oneOf()
    any {
      all { rarePick == 1, appear(ok) },
      all { rarePick == 1, disappear },
      appPost(ok),
      all { rarePick == 1, configWritten(f) },
      configNotified(ok),
      externalChange(f, note, visible),
      all { rarePick == 1, sessionToggles },
      deliver(ok),
      runJob(j, ok),
      all { quietPick == 1, goQuiet },
      tick,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Representation: a stream has a folder and a watch, it runs, and no
  /// other stream runs.
  invariant fieldsAgree: bool = and {
    (c.stream == 0) == (c.folder == 0),
    c.stream != 0 implies c.obj != 0,
    c.obj != 0 implies e.shown,
    c.stream != 0 implies (e.streams.get(c.stream).running and e.streams.get(c.stream).folder == c.folder),
    e.streams.keys().forall(s => e.streams.get(s).running implies s == c.stream),
  }

  /// The watch watches the folder that the browser lists.
  invariant watchesListed: bool = c.stream != 0 implies c.folder == c.listed

  /// No owed change is lost: each one waits in the stream, or in a report
  /// of the watch, until the next reload.
  invariant noLostChange: bool = {
    val inStream = if (c.stream == 0) Set() else e.streams.get(c.stream).pending.map(ch => ch.id)
    val inJobs = e.jobs.keys().filter(j => e.jobs.get(j).obj == c.obj).map(j => e.jobs.get(j).changes).flatten()
    a.owed.subseteq(inStream.union(inJobs))
  }

  /// The stream is never stopped inside its own callback.
  invariant noStopInsideCallback: bool = not(a.stoppedInCallback)

  /// The liveness invariant holds from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// A change by another app reaches the browser, and the browser lists the
  /// session folder of config.json.
  invariant browserSettlesInTime: bool = settleDue implies and {
    a.owed == Set(),
    not(canDeliver),
    e.jobs.keys() == Set(),
    e.shown implies c.listed == e.config,
  }

  // ---------------------------------------------------------------- observations

  observation appeared: bool = a.seen.contains(Appeared)
  observation disappeared: bool = a.seen.contains(Disappeared)
  observation moved: bool = a.seen.contains(Moved)
  observation startFailed: bool = a.seen.contains(StartFailed)
  /// A reload after a failed start starts a stream.
  observation retriedAfterAFailure: bool = a.seen.contains(StartFailed) and a.seen.contains(Retried) and c.stream != 0
  observation delivered: bool = a.seen.contains(Delivered)
  observation onlyIgnored: bool = a.seen.contains(OnlyIgnored)
  observation liveIgnored: bool = a.seen.contains(LiveIgnored)
  observation reportedChange: bool = a.seen.contains(Reported)
  observation goneJobDropped: bool = a.seen.contains(GoneJobDropped)
  observation sessionEnded: bool = a.seen.contains(SessionEnded)
  /// A change is owed while the watch runs.
  observation changeOwed: bool = a.owed != Set() and c.stream != 0
  /// A report waits while the watch moved to a new folder.
  observation reportAfterAMove: bool = a.seen.contains(Moved) and e.jobs.keys().exists(j => e.jobs.get(j).obj == c.obj)
}

/// The instance that `quint run` uses.
module SessionFolderWatchGuarded {
  import SessionFolderWatch(
    USE_DEFER = true, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = true, USE_CONFIG_RELOAD = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// Counterexample demo: the report runs inside the stream's callback.
module SessionFolderWatchUndeferred {
  import SessionFolderWatch(
    USE_DEFER = false, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = true, USE_CONFIG_RELOAD = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).*
}

/// The instance of the liveness invariant: runs go quiet, and most of them
/// reach the bound.
module SessionFolderWatchLive {
  import SessionFolderWatch(
    USE_DEFER = true, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = true, USE_CONFIG_RELOAD = true, QUIET_ODDS = 10, SETTLE_STEPS = 6).*

  /// A change was owed at the quiet point, and reached the browser.
  observation quietChangeShown: bool = quiet.owed and settleDue
  /// The browser listed an old folder at the quiet point, and lists the new one.
  observation quietFolderMoved: bool = quiet.oldFolder and settleDue
}

/// Counterexample demo: a report of the watch does not reload the browser.
module SessionFolderWatchNoReportReload {
  import SessionFolderWatch(
    USE_DEFER = true, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = false, USE_CONFIG_RELOAD = true, QUIET_ODDS = 10, SETTLE_STEPS = 6).*
}

/// Counterexample demo: a new session folder does not reload the browser.
module SessionFolderWatchNoConfigReload {
  import SessionFolderWatch(
    USE_DEFER = true, FOLDERS = Set(1, 2), MAX_CHANGES = 6,
    USE_REPORT_RELOAD = true, USE_CONFIG_RELOAD = false, QUIET_ODDS = 10, SETTLE_STEPS = 6).*
}

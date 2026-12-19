// -*- mode: Bluespec; -*-
/**
 * The close of the recording window and the ⌘Q teardown: the end of the
 * session, the wait for the recorder with a deadline, the final save of the
 * session note, the release of the note, and the reset of the shared store.
 *
 * Source: App/Sources/Advisor/AppServices.swift (`endRecording`,
 * `drainRecording`, `releaseRecording`, `stopAgents`, `shutdown`,
 * `finishQuit`), QuitSequence.swift, TeardownWaits.swift, Deadline.swift, the `quit` of
 * AdvisorApp.swift (`applicationShouldTerminate`), SessionClose.swift
 * (`WindowCloseGuard`), the close paths of TranscriptView.swift (the `.task`
 * that waits for the last close, `onDisappear`, `endSession`,
 * `waitForAgentsThenClose`, `startSession`), the note lifecycle of
 * SessionWriter.swift (`start`, `end`, `markEnded`, `flush`, `saveFinal`,
 * `releaseNote`, the debounced write), and the generation check of the
 * transcript path in Recorder.swift (`acceptAsync`, `accept`).
 *
 * The code state (`c`) mirrors the fields of `AppServices` (`svc`), the
 * writer (`w`: `fileURL` as the session id of the note, or 0; `sessionActive`;
 * `ended`; whether a debounced write is pending), the store (`st`: the
 * session generation and the transcript lines), the recording window (`win`:
 * open, set up, `sessionStart != nil`, `finishing`, and the drain that a
 * "Wait" close awaits), the quit sequence (`quit`), and the tasks that each
 * method starts (`ends`, `drains`, `closes`), by a task id.
 *
 * Granularity: each method runs on the main actor up to its first `await`,
 * as one action. Each task resumes in its own action, when what it awaits is
 * done: an end task when its recorder has stopped, a drain when its end task
 * is done or its deadline fires, a close when its drain has a result. The
 * rest of a task after its `await` has no other `await`, so it is atomic.
 * `Deadline.wait` resumes once: the action that gives a drain its result
 * covers both racers. The quit task's first turn runs `shutdown`, which
 * starts the close and returns it; then the quit waits for that close at
 * most the deadline. The tasks start through two ports (`CloseWaits`,
 * `QuitWaits`), so a replay test holds each task until its action here.
 *
 * The environment (`e`) is each recorder (its phase, the generation that its
 * last start captured, and the finals that wait in the echo delay), and the
 * agent work in flight (`agents`: cards that research and requests that wait
 * for a card). The recorder's own lifecycle is RecorderLifecycle.qnt; here a
 * start runs at once, a stop is a request, and the stop completes in its own
 * action when the finals that wait have landed. A wedged speech engine is a
 * stop that never completes.
 *
 * The clock (`t`, issue #171) counts ticks of 0.5 s. A final that an engine
 * emits lands at most ECHO_DELAY ticks later (the mic delay of 1.5 s, or
 * none), at any time up to then: time cannot pass a final that waits for its
 * due time. The drain and ⌘Q each start `Deadline.wait` with
 * `Deadline.recordingTeardown` (5 s, DEADLINE ticks), so a deadline fires only
 * when its time is due, and the work can still win the race at that time.
 * Before the quiet point, `timePasses` moves the clock by up to DEADLINE
 * ticks; after it, `tick` moves it to the next deadline (see below). The
 * other waits of the app are not timed: a debounced write, a stop of the
 * engine, and the backstop of the "Wait" close (`maxPolls`) can come at any
 * time.
 *
 * The abstract model (`a`) is what the user keeps: the lines that each
 * session heard (the lines that reached the store under its generation), the
 * lines and the end time of each saved note, the recovery copies, the notes
 * that were lost or reported, and the calls to `writer.end()`. The design
 * rules: no line that a session heard is lost without a recovery copy or a
 * report; a saved note holds only its own session's lines, and has an end
 * time; each note is marked ended once, by its own session; ⌘Q saves and ends
 * the note before the exit.
 *
 * The writer holds the note of a session from its Listen until the close
 * releases it, also after a Stop and while the close waits (F17b
 * `#folder-owned-preserved`, F18 `#close-speech-finals`): the Sessions
 * browser locks the note's folder while the writer holds it.
 *
 * Bounded liveness (issue #169). `quint run` has no fairness, so the checks
 * assume a quiet environment: at a point in a run (`goQuiet`), the user and
 * the agents stop. After it there is no new action of the user, no new
 * final, and the agent work in flight never ends. With `wedged`, no speech
 * engine stops again. Only the app's tasks and timers run, and `tick` (time
 * passes, to the next deadline that is due) fires only when none of them can
 * run. Each liveness invariant says that a state is reached within
 * SETTLE_STEPS steps after the quiet point:
 * every close is done and its note is released (`#close-deadline`,
 * `#close-wait-deadline`, `#folder-owned-released`), a reopened window is set
 * up and does not wait for the old recorder, and a ⌘Q has exited
 * (`#quit-deadline`). A hang makes `tick` fire until the count passes the
 * bound. Only the instances with QUIET_ODDS > 0 go quiet. The bound is
 * measured, not derived: in 60,000 runs of 60 steps (seeds 1, 7 and 11) of
 * `RecordingCloseLive`, the longest settle took 18 steps, and a bound of 17
 * fails. That run is a "Wait" close and a ⌘Q: three finals land, each with
 * a debounced write, the stop completes, and the two closes and the quit
 * run one after the other. With the clock (issue #171) a deadline is due
 * only DEADLINE ticks after its start, so it no longer cuts such a healthy
 * drain short; without the clock, the longest settle was 11 steps. Only one
 * run in 60,000 took 18 steps, so SETTLE_STEPS = 20 keeps two steps of
 * margin. If a run with a new seed needs more, read its trace before you
 * raise the bound.
 *
 * `#close-mic-delay` (issue #171): each final of the session that waits in
 * the echo delay when a drain starts lands before the drain's deadline can
 * fire (`echoLandsBeforeDeadline`), so the note that the close releases
 * holds it (`closeKeepsEchoFinals`). This needs ECHO_DELAY < DEADLINE:
 * 1.5 s against 5 s. A final does not wait for the engine's stop, so this
 * holds also with a wedged engine. A final that the engines emit after the
 * drain starts (the flush of their teardown) can still miss the deadline,
 * when the engine is slow to stop.
 *
 * Each guard of the code is a constant; each instance without one is a
 * counterexample demo:
 * - USE_CANCEL_CHECK = false removes `guard !Task.isCancelled` from the end
 *   task. A stop that completes after a close gave up at its deadline then
 *   ends the next session's note (#140).
 * - USE_GENERATION = false removes `gen == store.sessionGeneration` from the
 *   store write. A late final of the old session reaches the next one.
 * - USE_RELEASE = false removes the reset of `fileURL` and `started` from
 *   `releaseNote`. A stray write after the close puts the cleared store over
 *   the saved note.
 * - USE_SHARED_TASKS = false removes the join of `endRecording`,
 *   `drainRecording` and `releaseRecording`: each call starts a new task. A
 *   "Wait" close then ends the note twice.
 * - USE_DEADLINE = false removes the deadline of the drain
 *   (`Deadline.wait` in `drain`). A wedged speech engine then holds the close,
 *   the "Wait" overlay and a reopened window for ever (#140).
 * - USE_QUIT_DEADLINE = false removes the deadline of ⌘Q (`QuitSequence`).
 *   The drain's deadline also bounds the close that the quit waits for, so
 *   only an instance without both deadlines shows a quit that never exits.
 * - USE_BACKSTOP = false removes `maxPolls` from the "Wait" close
 *   (`#close-wait-backstop`). Agent work that never ends then holds the
 *   window for ever.
 * - ECHO_DELAY > DEADLINE (an echo delay longer than the deadline): the
 *   deadline fires while a final waits in the echo delay, and the close
 *   releases the note without it (`#close-mic-delay`).
 *
 * Left out: the sidecar (SidecarSupervisor.qnt), the card states and the
 * cancel frames (CardFrames.qnt), the notes, the name, the context and the
 * tags of the note, the folder, the recorder's own start and recovery, the
 * text of the alert, `TranscriptWindowContext`, and a write that fails other
 * than the final save (the next save writes the same lines). The window's
 * `@State` recorder is taken to be `AppServices.recorder`. A second ⌘Q and
 * the "Cancel" choice change nothing, so they are not actions.
 */
module RecordingClose {
  /// true models `guard !Task.isCancelled` in `endRecording`'s task.
  const USE_CANCEL_CHECK: bool
  /// true models the generation check of the store write.
  const USE_GENERATION: bool
  /// true models the reset of `fileURL` and `started` in `releaseNote`.
  const USE_RELEASE: bool
  /// true models the join of the shared end, drain and close tasks.
  const USE_SHARED_TASKS: bool
  /// true models the deadline of the drain (`Deadline.wait` in `drain`).
  const USE_DEADLINE: bool
  /// true models the deadline of ⌘Q (`Deadline.wait` in `quit`).
  const USE_QUIT_DEADLINE: bool
  /// true models the backstop of the "Wait" close (`maxPolls`).
  const USE_BACKSTOP: bool
  /// The most time that a final waits in the echo delay, in ticks of 0.5 s:
  /// the mic delay of `acceptAsync` (1.5 s) is 3.
  const ECHO_DELAY: int
  /// `Deadline.recordingTeardown` (5 s), in ticks of 0.5 s: 10. The drain and
  /// ⌘Q both wait at most this long.
  const DEADLINE: int
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point.
  const SETTLE_STEPS: int
  /// The most recording windows (and so recorders) in one run.
  const MAX_WINDOWS: int
  /// The most sessions (Listen from idle) in one run.
  const MAX_SESSIONS: int
  /// The most speech finals in one run.
  const MAX_LINES: int
  /// The most agent tasks in flight at one time.
  const MAX_AGENTS: int
  /// A close of the window fires on one pick in CLOSE_ODDS, and ⌘Q on one
  /// pick in QUIT_ODDS. The replay instance makes them rare, so that its
  /// short runs reach the sessions and the steps of the close.
  const CLOSE_ODDS: int
  const QUIT_ODDS: int

  // ---------------------------------------------------------------- types

  /// A recorder's capture: it runs, a stop is under way, or it stopped.
  type Phase = Running | Stopping | Stopped

  /// A speech final, with the session generation that the engine carries.
  type Line = { id: int, gen: int }

  /// A `Recorder`. `pending` holds the finals in the echo delay and the
  /// main-actor hop (`pendingAcceptance`).
  type RecorderState = { gen: int, phase: Phase, pending: Set[Line] }

  /// The task of `endRecording`: it awaits the stop of `recorder` (0: no
  /// recorder), then calls `writer.end()`. `owner` is the note that the
  /// writer held when the task began (abstract, for `endOnlyOwnNote`).
  type EndTask = { recorder: int, owner: int, cancelled: bool, done: bool }

  /// `Deadline.wait`'s result: still waiting, the work finished, or the
  /// deadline came first.
  type DrainResult = DWaiting | DStopped | DTimedOut

  /// The task of `drainRecording`.
  type DrainTask = { end: int, result: DrainResult }

  /// The task of `releaseRecording`.
  type CloseTask = { end: int, drain: int, done: bool }

  /// The ⌘Q sequence: the quit task, its `shutdown` racer and its deadline.
  type QuitPhase =
    | QIdle
    | QPending          // `QuitSequence.start` ran; `shutdown` has not run yet
    | QAwaitClose(int)  // `shutdown` awaits this close task
    | QShutdownDone     // `shutdown` returned in time
    | QCutOff           // the deadline came first
    | QExited           // `finishQuit` ran, then `_exit`

  /// The user's answer to "Agent tasks still running".
  type Choice = Wait | Terminate

  /// `SessionWriter`: `file` is the session whose note `fileURL` names (0:
  /// nil); `active` is `sessionActive`; `ended` is `ended != nil`; `pending`
  /// is a debounced write that waits.
  type Writer = { file: int, active: bool, ended: bool, pending: bool }

  /// `TranscriptStore`: `sessionGeneration`, and the lines (`utterances`).
  type Store = { gen: int, lines: Set[Line] }

  /// `AppServices`: `isClosingRecording`, the three task fields (task ids,
  /// 0: nil), `quitting`, and `recorder` (0: nil).
  type Services = {
    closing: bool, endTask: int, drainTask: int, closeTask: int, quitting: bool, recorder: int,
  }

  /// The recording window: open, set up (its `.task` ran `setup()`), in a
  /// session (`sessionStart != nil`), `finishing`, and the drain that its
  /// "Wait" task awaits (0: none).
  type Window = { open: bool, ready: bool, session: bool, finishing: bool, waitDrain: int }

  type Code = {
    svc: Services,
    w: Writer,
    st: Store,
    win: Window,
    quit: QuitPhase,
    ends: int -> EndTask,
    drains: int -> DrainTask,
    closes: int -> CloseTask,
  }

  type Env = { recs: int -> RecorderState, agents: int, nextLine: int, nextRec: int, nextTask: int }

  /// Things that happened, for the observations.
  type Event =
    | Opened | SetUp | Listened | UserStopped | Resumed | Heard | StaleDropped
    | AgentEnded | ClosedNow | Terminated | WaitStarted | WaitClosed | WaitForced
    | EndRan | EndSkipped | ForeignEnd | Drained | DeadlineHit | CloseDone
    | SavedFinal | RecoveryKept | LostAll | Reported | DebouncedWrite
    | QuitAsked | QuitJoined | QuitNothing | QuitCloseReturned | QuitCutOff | Exited | LateStop
    // A drain's deadline fired after the finals in the echo delay at its start had landed.
    | EchoBeforeDeadline
    // The quiet part of a run: what was under way at the quiet point, and a tick.
    | QuietClose | QuietReopen | QuietQuit | Ticked

  type Abstract = {
    // The last session id: sessions are 1 to `sessions`.
    sessions: int,
    // The session of each generation that a Listen opened.
    genSession: int -> int,
    // The generation of each session.
    sessionGen: int -> int,
    // The lines that reached the store, by the session of their generation.
    heard: int -> Set[Line],
    // The lines in each saved note.
    disk: int -> Set[Line],
    // Whether each saved note has an end time.
    diskEnded: int -> bool,
    // The recovery copy of each note.
    recovery: int -> Set[Line],
    // The notes whose last final save succeeded.
    savedFinal: Set[int],
    // The notes whose final save at a close failed.
    unsaved: Set[int],
    // The notes whose final save and recovery copy both failed.
    lost: Set[int],
    // The notes that the alert reported.
    reported: Set[int],
    // The notes that a close released.
    released: Set[int],
    // The `markEnded` calls for each note.
    endMarks: int -> int,
    // The `writer.end()` calls of an end task on another session's note.
    foreignEnds: int,
    // The closes of the window with agent work in flight, other than the backstop.
    closedWithAgents: int,
    // The finals of the session that waited in the echo delay when each
    // drain started, by the drain's task id.
    echoAtDrain: int -> Set[Line],
    // The finals of `echoAtDrain` that still waited when their drain's
    // deadline fired.
    echoLate: Set[Line],
    // The user and the agents stopped (`goQuiet`).
    quiet: bool,
    // After the quiet point, no speech engine stops.
    wedged: bool,
    // The steps after the quiet point.
    quietSteps: int,
    seen: Set[Event],
  }

  /// The clock, in ticks of 0.5 s: the time now; the time by which each final
  /// in the echo delay lands, by line id; the time at which each drain's
  /// deadline fires, by task id; and the time at which the quit's deadline
  /// fires (-1: no deadline runs).
  type Clock = { now: int, due: int -> int, drainDue: int -> int, quitDue: int }

  type World = { c: Code, e: Env, a: Abstract, t: Clock }

  var c: Code
  var e: Env
  var a: Abstract
  var t: Clock

  // ---------------------------------------------------------------- functional layer

  pure def saw(x: World, ev: Event): World = { ...x, a: { ...x.a, seen: x.a.seen.union(Set(ev)) } }

  pure def sessionIds(maxSessions: int): Set[int] = 1.to(maxSessions)

  pure def withWriter(x: World, w: Writer): World = { ...x, c: { ...x.c, w: w } }
  pure def withSvc(x: World, s: Services): World = { ...x, c: { ...x.c, svc: s } }
  pure def withWin(x: World, win: Window): World = { ...x, c: { ...x.c, win: win } }

  /// `write()`: the note that the writer holds gets the store's lines and its
  /// end time. No note: no write.
  pure def write(x: World): World = {
    val f = x.c.w.file
    if (f == 0) x
    else { ...x, a: { ...x.a,
      disk: x.a.disk.set(f, x.c.st.lines),
      diskEnded: x.a.diskEnded.set(f, x.c.w.ended) } }
  }

  /// `markEnded()`.
  pure def markEnded(x: World): World = {
    val f = x.c.w.file
    val marked = withWriter(x, { ...x.c.w, ended: true, active: false })
    if (f == 0) marked
    else { ...marked, a: { ...marked.a, endMarks: marked.a.endMarks.setBy(f, n => n + 1) } }
  }

  /// `end()`: mark the session ended, then write.
  pure def endNote(x: World): World = write(markEnded(x))

  /// `flush()`: cancel the debounced write, and write now.
  pure def flush(x: World): World = write(withWriter(x, { ...x.c.w, pending: false }))

  /// `saveFinal(recoveringInto:)`. `ok` is whether the write succeeds, and
  /// `copyOk` whether the recovery copy does. `unsaved` is a non-nil result.
  pure def saveFinal(x: World, ok: bool, copyOk: bool): { x: World, unsaved: bool } = {
    val f = x.c.w.file
    val y = withWriter(x, { ...x.c.w, pending: false })
    if (f == 0) { x: y, unsaved: false }
    else if (ok) {
      val z = write(y)
      { x: saw({ ...z, a: { ...z.a, savedFinal: z.a.savedFinal.union(Set(f)) } }, SavedFinal), unsaved: false }
    }
    else if (copyOk)
      { x: saw({ ...y, a: { ...y.a,
          recovery: y.a.recovery.set(f, y.c.st.lines),
          savedFinal: y.a.savedFinal.exclude(Set(f)) } }, RecoveryKept),
        unsaved: true }
    else
      { x: saw({ ...y, a: { ...y.a,
          lost: y.a.lost.union(Set(f)),
          savedFinal: y.a.savedFinal.exclude(Set(f)) } }, LostAll),
        unsaved: true }
  }

  /// `releaseNote()`: cancel the debounced write, and let go of the note.
  pure def releaseNote(x: World): World = {
    val f = x.c.w.file
    val w1 =
      if (USE_RELEASE) { file: 0, active: false, ended: false, pending: false }
      else { ...x.c.w, active: false, pending: false }
    val y = withWriter(x, w1)
    if (f == 0) y else { ...y, a: { ...y.a, released: y.a.released.union(Set(f)) } }
  }

  /// `recorder?.stop()`: a capture that runs starts to stop. A stopped one
  /// gets a drain, which completes at once: its finals have landed.
  pure def stopRecorder(x: World, r: int): World =
    if (r != 0 and x.e.recs.get(r).phase == Running)
      { ...x, e: { ...x.e, recs: x.e.recs.setBy(r, rec => { ...rec, phase: Stopping }) } }
    else x

  /// `endRecording()`: join the end task, or stop the recorder and start one.
  pure def endRecording(x: World): World =
    if (USE_SHARED_TASKS and x.c.svc.endTask != 0) x
    else {
      val r = x.c.svc.recorder
      val y = stopRecorder(x, r)
      val id = y.e.nextTask
      { ...y,
        c: { ...y.c,
          svc: { ...y.c.svc, endTask: id },
          ends: y.c.ends.put(id, { recorder: r, owner: y.c.w.file, cancelled: false, done: false }) },
        e: { ...y.e, nextTask: id + 1 } }
    }

  /// The finals that wait in the echo delay, in every recorder.
  pure def pendingLines(x: World): Set[Line] =
    x.e.recs.keys().fold(Set(), (s, r) => s.union(x.e.recs.get(r).pending))

  /// The finals of the store's session that wait in the echo delay.
  pure def sessionEchoFinals(x: World): Set[Line] =
    pendingLines(x).filter(l => l.gen == x.c.st.gen and x.a.genSession.keys().contains(l.gen))

  /// `drainRecording()`: join the drain, or start one on the end task. Its
  /// deadline fires DEADLINE ticks later. The abstract model records the
  /// finals of the session that wait in the echo delay now.
  pure def drainRecording(x: World): World =
    if (USE_SHARED_TASKS and x.c.svc.drainTask != 0) x
    else {
      val y = endRecording(x)
      val id = y.e.nextTask
      { ...y,
        c: { ...y.c,
          svc: { ...y.c.svc, drainTask: id },
          drains: y.c.drains.put(id, { end: y.c.svc.endTask, result: DWaiting }) },
        e: { ...y.e, nextTask: id + 1 },
        a: { ...y.a, echoAtDrain: y.a.echoAtDrain.put(id, sessionEchoFinals(y)) },
        t: { ...y.t, drainDue: y.t.drainDue.put(id, y.t.now + DEADLINE) } }
    }

  /// `releaseRecording()`: join the close, or start one. The close task keeps
  /// the end task of its own `endRecording()` call.
  pure def releaseRecording(x: World): World =
    if (USE_SHARED_TASKS and x.c.svc.closeTask != 0) x
    else {
      val ended = endRecording(withSvc(x, { ...x.c.svc, closing: true }))
      val y = drainRecording(ended)
      val id = y.e.nextTask
      { ...y,
        c: { ...y.c,
          svc: { ...y.c.svc, closeTask: id },
          closes: y.c.closes.put(id, { end: ended.c.svc.endTask, drain: y.c.svc.drainTask, done: false }) },
        e: { ...y.e, nextTask: id + 1 } }
    }

  /// The window's `endSession()`: end the recording, and clear `sessionStart`.
  pure def endSession(x: World): World = {
    val y = endRecording(x)
    withWin(y, { ...y.c.win, session: false })
  }

  /// The window's `onDisappear`: end the session (or stop the recorder of an
  /// idle window), then release the recording.
  pure def windowDisappears(x: World): World = {
    val y = if (x.c.win.session) endSession(x) else stopRecorder(x, x.c.svc.recorder)
    val z = releaseRecording(withWin(y, { ...y.c.win, finishing: false }))
    withWin(z, { open: false, ready: false, session: false, finishing: false, waitDrain: 0 })
  }

  /// `waitForAgentsThenClose()`: end the session, drain the recorder, and
  /// cover the window. Its task polls once the drain has a result.
  pure def waitForAgents(x: World): World = {
    val y = drainRecording(endSession(x))
    withWin(y, { ...y.c.win, finishing: true, waitDrain: y.c.svc.drainTask })
  }

  /// Count a close of the window with agent work in flight.
  pure def countClose(x: World): World =
    if (x.e.agents > 0) { ...x, a: { ...x.a, closedWithAgents: x.a.closedWithAgents + 1 } } else x

  /// The rest of the close task, after its drain: end the note if the
  /// recorder did not stop in time, save it, release it, and reset the store.
  /// The step writes the note twice (the end, then the final save) in one
  /// turn, so `ok` is the result of both writes.
  pure def runClose(x: World, id: int, ok: bool, copyOk: bool): World = {
    val ct = x.c.closes.get(id)
    val timedOut = x.c.drains.get(ct.drain).result == DTimedOut
    val y =
      if (timedOut) {
        val cancelled = { ...x, c: { ...x.c, ends: x.c.ends.setBy(ct.end, t => { ...t, cancelled: true }) } }
        if (not(cancelled.c.w.active)) cancelled
        else if (ok) endNote(cancelled)
        else markEnded(cancelled)
      } else x
    val f = y.c.w.file
    val saved = saveFinal(y, ok, copyOk)
    val released = releaseNote(saved.x)
    val told =
      if (not(saved.unsaved)) released
      else {
        val u = { ...released, a: { ...released.a, unsaved: released.a.unsaved.union(Set(f)) } }
        if (u.c.svc.quitting) u
        else saw({ ...u, a: { ...u.a, reported: u.a.reported.union(Set(f)) } }, Reported)
      }
    saw({ ...told,
      c: { ...told.c,
        st: { gen: told.c.st.gen + 1, lines: Set() },
        // The cleared store posts a change: a debounced write waits.
        w: { ...told.c.w, pending: true },
        svc: { ...told.c.svc, recorder: 0, endTask: 0, drainTask: 0, closeTask: 0, closing: false },
        closes: told.c.closes.setBy(id, t => { ...t, done: true }) },
      // `closeRecording()` gives up the awaited requests, and the close
      // cancels the cards that research.
      e: { ...told.e, agents: 0 } }, CloseDone)
  }

  /// The store write of a final: it lands when its generation is current.
  pure def accepts(st: Store, l: Line): bool = not(USE_GENERATION) or l.gen == st.gen

  /// The task ids of `m` whose task is not done.
  pure def openEnds(m: int -> EndTask): Set[int] = m.keys().filter(i => not(m.get(i).done))
  pure def waitingDrains(m: int -> DrainTask): Set[int] = m.keys().filter(i => m.get(i).result == DWaiting)
  pure def openCloses(m: int -> CloseTask): Set[int] = m.keys().filter(i => not(m.get(i).done))

  // The guards of the app's tasks and timers. `tick` fires only when none of
  // them holds.

  /// The window's `.task` can build its recorder: no close runs.
  pure def canSetUp(x: World): bool = and {
    x.c.win.open,
    not(x.c.win.ready),
    x.c.svc.closeTask == 0,
    x.e.nextRec <= MAX_WINDOWS,
  }

  /// A final of recorder `r` waits in the echo delay.
  pure def canLand(x: World, r: int): bool =
    x.e.recs.keys().contains(r) and x.e.recs.get(r).pending != Set()

  /// The stop of recorder `r` can complete: its finals have landed, and the
  /// engine is not wedged.
  pure def canStopDone(x: World, r: int): bool = and {
    x.e.recs.keys().contains(r),
    x.e.recs.get(r).phase == Stopping,
    x.e.recs.get(r).pending == Set(),
    not(x.a.quiet and x.a.wedged),
  }

  /// End task `id` can resume: its recorder has stopped.
  pure def canEndResume(x: World, id: int): bool = and {
    x.c.ends.keys().contains(id),
    not(x.c.ends.get(id).done),
    x.c.ends.get(id).recorder == 0 or x.e.recs.get(x.c.ends.get(id).recorder).phase == Stopped,
  }

  /// Drain `id` waits, and its end task is done.
  pure def canDrainWorkDone(x: World, id: int): bool = and {
    x.c.drains.keys().contains(id),
    x.c.drains.get(id).result == DWaiting,
    x.c.ends.get(x.c.drains.get(id).end).done,
  }

  /// Drain `id` waits, and its deadline is due.
  pure def canDrainDeadline(x: World, id: int): bool = and {
    USE_DEADLINE,
    x.c.drains.keys().contains(id),
    x.c.drains.get(id).result == DWaiting,
    x.t.now >= x.t.drainDue.get(id),
  }

  /// Close task `id` can resume: its drain has a result.
  pure def canCloseResume(x: World, id: int): bool = and {
    x.c.closes.keys().contains(id),
    not(x.c.closes.get(id).done),
    x.c.drains.get(x.c.closes.get(id).drain).result != DWaiting,
  }

  /// The "Wait" task can close the window: its drain has a result, and no
  /// agent work is in flight, or the backstop fires (`forced`).
  pure def canWaitPoll(x: World, forced: bool): bool = and {
    x.c.win.open,
    x.c.win.finishing,
    x.c.win.waitDrain != 0,
    x.c.drains.get(x.c.win.waitDrain).result != DWaiting,
    x.e.agents == 0 or (forced and USE_BACKSTOP),
  }

  pure def canDebouncedWrite(x: World): bool = x.c.w.pending

  pure def canQuitShutdown(x: World): bool = x.c.quit == QPending

  pure def canQuitCloseDone(x: World): bool = match x.c.quit {
    | QAwaitClose(id) => x.c.closes.get(id).done
    | _ => false
  }

  /// The quit awaits its close, and its deadline is due.
  pure def canQuitDeadline(x: World): bool = USE_QUIT_DEADLINE and x.t.now >= x.t.quitDue and match x.c.quit {
    | QAwaitClose(_) => true
    | _ => false
  }

  /// The time to which time can pass: no further than the due time of a
  /// final that waits in the echo delay, and at most `dt` ticks.
  pure def timeLimit(x: World, dt: int): int =
    pendingLines(x).fold(x.t.now + dt, (m, l) => if (x.t.due.get(l.id) < m) x.t.due.get(l.id) else m)

  /// The next deadline that is not due yet, of a drain that waits or of the
  /// quit; with none, the next tick.
  pure def nextDeadline(x: World): int = {
    val drainTimes =
      if (USE_DEADLINE) waitingDrains(x.c.drains).map(id => x.t.drainDue.get(id)) else Set()
    val quitTimes = if (USE_QUIT_DEADLINE) match x.c.quit {
      | QAwaitClose(_) => Set(x.t.quitDue)
      | _ => Set()
    } else Set()
    val later = drainTimes.union(quitTimes).filter(time => time > x.t.now)
    if (later == Set()) x.t.now + 1
    else later.fold(x.t.now + DEADLINE + 1, (m, time) => if (time < m) time else m)
  }

  pure def canQuitFinish(x: World): bool = x.c.quit == QShutdownDone or x.c.quit == QCutOff

  /// A task or a timer of the app can run.
  pure def anyTaskCanRun(x: World): bool = or {
    canSetUp(x),
    x.e.recs.keys().exists(r => canLand(x, r) or canStopDone(x, r)),
    x.c.ends.keys().exists(id => canEndResume(x, id)),
    x.c.drains.keys().exists(id => canDrainWorkDone(x, id) or canDrainDeadline(x, id)),
    x.c.closes.keys().exists(id => canCloseResume(x, id)),
    canWaitPoll(x, false),
    canWaitPoll(x, true),
    canDebouncedWrite(x),
    canQuitShutdown(x),
    canQuitCloseDone(x),
    canQuitDeadline(x),
    canQuitFinish(x),
  }

  /// No close is under way, and the note of a closed window is released
  /// (`#folder-owned-released`): every close task is done, no "Wait" overlay
  /// covers the window, and with no window and no quit the writer holds no
  /// note.
  pure def closeSettled(x: World): bool = and {
    openCloses(x.c.closes) == Set(),
    not(x.c.win.finishing),
    (not(x.c.win.open) and x.c.quit == QIdle) implies x.c.w.file == 0,
  }

  /// A quit is under way: asked, and not exited yet.
  pure def quitUnderWay(x: World): bool = x.c.quit != QIdle and x.c.quit != QExited

  // ---------------------------------------------------------------- state machine

  action init = all {
    c' = {
      svc: { closing: false, endTask: 0, drainTask: 0, closeTask: 0, quitting: false, recorder: 0 },
      w: { file: 0, active: false, ended: false, pending: false },
      st: { gen: 0, lines: Set() },
      win: { open: false, ready: false, session: false, finishing: false, waitDrain: 0 },
      quit: QIdle,
      ends: Map(),
      drains: Map(),
      closes: Map(),
    },
    e' = { recs: Map(), agents: 0, nextLine: 1, nextRec: 1, nextTask: 1 },
    a' = {
      sessions: 0,
      genSession: Map(),
      sessionGen: Map(),
      heard: sessionIds(MAX_SESSIONS).mapBy(_ => Set()),
      disk: sessionIds(MAX_SESSIONS).mapBy(_ => Set()),
      diskEnded: sessionIds(MAX_SESSIONS).mapBy(_ => false),
      recovery: sessionIds(MAX_SESSIONS).mapBy(_ => Set()),
      savedFinal: Set(),
      unsaved: Set(),
      lost: Set(),
      reported: Set(),
      released: Set(),
      endMarks: sessionIds(MAX_SESSIONS).mapBy(_ => 0),
      foreignEnds: 0,
      closedWithAgents: 0,
      echoAtDrain: Map(),
      echoLate: Set(),
      quiet: false,
      wedged: false,
      quietSteps: 0,
      seen: Set(),
    },
    t' = { now: 0, due: Map(), drainDue: Map(), quitDue: -1 },
  }

  def world: World = { c: c, e: e, a: a, t: t }

  /// Take the next state. A step after the quiet point counts.
  action become(x: World): bool = all {
    c' = x.c,
    e' = x.e,
    a' = if (a.quiet) { ...x.a, quietSteps: x.a.quietSteps + 1 } else x.a,
    t' = x.t,
  }

  /// The user opens the recording window (⌘N, a record button).
  action openWindow: bool = all {
    not(a.quiet),
    not(c.win.open),
    e.nextRec <= MAX_WINDOWS,
    become(saw(withWin(world, { open: true, ready: false, session: false, finishing: false, waitDrain: 0 }), Opened)),
  }

  /// The window's `.task`: it awaits the last close task, then `setup()`
  /// builds the recorder and hands it to `AppServices`.
  action setUp: bool = {
    val r = e.nextRec
    val x = withSvc(withWin(world, { ...c.win, ready: true }), { ...c.svc, recorder: r })
    all {
      canSetUp(world),
      become(saw({ ...x, e: { ...e,
        recs: e.recs.put(r, { gen: c.st.gen, phase: Stopped, pending: Set() }),
        nextRec: r + 1 } }, SetUp)),
    }
  }

  /// `startSession()`, Listen from idle: a new generation, a new note, and
  /// the recorder's start (taken to succeed at once).
  action listen: bool = {
    val r = c.svc.recorder
    val k = a.sessions + 1
    val g = c.st.gen + 1
    val x = { ...world,
      c: { ...c,
        st: { gen: g, lines: Set() },
        w: { ...c.w, file: k, active: true, ended: false },
        win: { ...c.win, session: true } },
      e: { ...e, recs: e.recs.setBy(r, rec => { ...rec, gen: g, phase: Running }) },
      a: { ...a, sessions: k, genSession: a.genSession.put(g, k), sessionGen: a.sessionGen.put(k, g) } }
    all {
      not(a.quiet),
      c.win.open,
      c.win.ready,
      not(c.win.session),
      not(c.win.finishing),
      not(c.svc.closing),
      r != 0,
      k <= MAX_SESSIONS,
      become(saw(write(x), Listened)),
    }
  }

  /// Stop (resumable): the capture stops, and the session goes on.
  action userStop: bool = {
    val r = c.svc.recorder
    all {
      not(a.quiet),
      c.win.open,
      c.win.session,
      not(c.win.finishing),
      not(c.svc.closing),
      r != 0,
      e.recs.get(r).phase == Running,
      become(saw(stopRecorder(world, r), UserStopped)),
    }
  }

  /// Resume: the recorder starts again under the store's generation.
  action userResume: bool = {
    val r = c.svc.recorder
    all {
      not(a.quiet),
      c.win.open,
      c.win.session,
      not(c.win.finishing),
      not(c.svc.closing),
      r != 0,
      e.recs.get(r).phase == Stopped,
      become(saw({ ...world, e: { ...e,
        recs: e.recs.setBy(r, rec => { ...rec, gen: c.st.gen, phase: Running }) } }, Resumed)),
    }
  }

  /// A speech engine of recorder `r` emits a final: while it captures, or
  /// while it stops (the finals of the engines' teardown). It lands within
  /// the echo delay.
  action emitFinal(r: int): bool = {
    val id = e.nextLine
    all {
      not(a.quiet),
      e.recs.keys().contains(r),
      e.recs.get(r).phase != Stopped,
      id <= MAX_LINES,
      become({ ...world,
        e: { ...e,
          recs: e.recs.setBy(r, rec => { ...rec, pending: rec.pending.union(Set({ id: id, gen: rec.gen })) }),
          nextLine: id + 1 },
        t: { ...t, due: t.due.put(id, t.now + ECHO_DELAY) } }),
    }
  }

  /// A final reaches the store write after the echo delay (`accept`). The
  /// write is dropped when the session moved on. A landed line asks for a
  /// debounced write (`onChange(of: store.utterances)`).
  action finalLands(r: int, l: Line): bool = {
    val x = { ...world, e: { ...e, recs: e.recs.setBy(r, rec => { ...rec, pending: rec.pending.exclude(Set(l)) }) } }
    all {
      e.recs.keys().contains(r),
      e.recs.get(r).pending.contains(l),
      become(
        if (accepts(c.st, l)) {
          val k = a.genSession.get(l.gen)
          saw({ ...x,
            c: { ...x.c, st: { ...x.c.st, lines: x.c.st.lines.union(Set(l)) }, w: { ...x.c.w, pending: true } },
            a: { ...x.a, heard: x.a.heard.setBy(k, s => s.union(Set(l))) } }, Heard)
        }
        else saw(x, StaleDropped)),
    }
  }

  /// The stop of recorder `r` completes: its finals have landed. A wedged
  /// engine never takes this step.
  action stopDone(r: int): bool = all {
    canStopDone(world, r),
    become(
      saw({ ...world, e: { ...e, recs: e.recs.setBy(r, rec => { ...rec, phase: Stopped }) } },
        if (r != c.svc.recorder) LateStop else UserStopped)),
  }

  /// A card starts to research, or a request waits for its card. It can
  /// also happen while "Wait" finishes, though no new research starts then:
  /// the sidecar sends a card's first frame when its research starts, so a
  /// research that started just before `session_end` can show its card after
  /// the overlay is up (`AutoPipeline.drain`, `runCard`).
  action agentStarts: bool = all {
    not(a.quiet),
    c.win.open,
    c.win.ready,
    not(c.svc.closing),
    e.agents < MAX_AGENTS,
    become({ ...world, e: { ...e, agents: e.agents + 1 } }),
  }

  /// Agent work ends: its card changes, so a debounced write waits. After
  /// the quiet point, the work in flight never ends.
  action agentEnds: bool = all {
    not(a.quiet),
    e.agents > 0,
    become(saw({ ...world,
      c: { ...c, w: { ...c.w, pending: true } },
      e: { ...e, agents: e.agents - 1 } }, AgentEnded)),
  }

  /// The close button or ⌘W (`WindowCloseGuard.windowShouldClose`). A close
  /// while "Wait" finishes is ignored. With no agent work, the window closes.
  /// Otherwise the user picks: Stop and Close cancels the work first; Wait
  /// covers the window and closes it later.
  action closeClicked(choice: Choice): bool = all {
    not(a.quiet),
    c.win.open,
    not(c.win.finishing),
    become(
      if (e.agents == 0) saw(windowDisappears(world), ClosedNow)
      else match choice {
        | Terminate => saw(windowDisappears({ ...world, e: { ...e, agents: 0 } }), Terminated)
        | Wait => saw(waitForAgents(world), WaitStarted)
      }),
  }

  /// The "Wait" task, after its drain: it polls until no agent work is in
  /// flight, or until the backstop (`maxPolls`, `forced`). Then `closeNow`
  /// flushes the note and dismisses the window.
  action waitPoll(forced: bool): bool = {
    all {
      canWaitPoll(world, forced),
      {
        val x = flush(withWin(world, { ...c.win, finishing: false }))
        val counted = if (forced) x else countClose(x)
        become(saw(windowDisappears(counted), if (e.agents > 0) WaitForced else WaitClosed))
      },
    }
  }

  /// The end task resumes after its recorder's stop: `writer.end()`, unless
  /// a close cancelled it.
  action endResumes(id: int): bool = {
    val t = c.ends.get(id)
    val x = { ...world, c: { ...c, ends: c.ends.set(id, { ...t, done: true }) } }
    all {
      canEndResume(world, id),
      become(
        if (USE_CANCEL_CHECK and t.cancelled) saw(x, EndSkipped)
        else {
          val foreign = x.c.w.file != 0 and x.c.w.file != t.owner
          val y = if (foreign) saw({ ...x, a: { ...x.a, foreignEnds: x.a.foreignEnds + 1 } }, ForeignEnd) else x
          saw(endNote(y), EndRan)
        }),
    }
  }

  /// `Deadline.wait` in a drain: the end task finished first.
  action drainWorkDone(id: int): bool = {
    val d = c.drains.get(id)
    all {
      canDrainWorkDone(world, id),
      become(saw({ ...world, c: { ...c, drains: c.drains.set(id, { ...d, result: DStopped }) } }, Drained)),
    }
  }

  /// `Deadline.wait` in a drain: the deadline fired first. The abstract
  /// model records the finals that waited in the echo delay at the drain's
  /// start and wait still.
  action drainDeadline(id: int): bool = {
    val d = c.drains.get(id)
    val echo = a.echoAtDrain.get(id)
    val late = echo.intersect(pendingLines(world))
    val x = saw({ ...world,
      c: { ...c, drains: c.drains.set(id, { ...d, result: DTimedOut }) },
      a: { ...a, echoLate: a.echoLate.union(late) } }, DeadlineHit)
    all {
      canDrainDeadline(world, id),
      become(if (echo != Set() and late == Set()) saw(x, EchoBeforeDeadline) else x),
    }
  }

  /// The close task resumes after its drain. `ok` and `copyOk` are the
  /// results of the final save and of the recovery copy.
  action closeResumes(id: int, ok: bool, copyOk: bool): bool = all {
    canCloseResume(world, id),
    become(runClose(world, id, ok, copyOk)),
  }

  /// A debounced write fires (2 s after the last change, or at most 10 s
  /// after the first one, checked by TimingPolicyTests.swift).
  action debouncedWrite: bool = all {
    canDebouncedWrite(world),
    become(saw(write(withWriter(world, { ...c.w, pending: false })), DebouncedWrite)),
  }

  /// ⌘Q: `applicationShouldTerminate` starts the quit sequence once.
  action cmdQ: bool = all {
    not(a.quiet),
    c.quit == QIdle,
    become(saw({ ...world, c: { ...c, quit: QPending } }, QuitAsked)),
  }

  /// The quit task's first turn: `shutdown` sets `quitting`, and closes the
  /// recording (or joins its close) when there is one. It returns that close,
  /// for the quit to wait for.
  action quitShutdown: bool = {
    val x = withSvc(world, { ...c.svc, quitting: true })
    val hasRecording = c.svc.recorder != 0 or c.w.file != 0 or c.svc.closeTask != 0
    val y = releaseRecording(x)
    all {
      canQuitShutdown(world),
      become(
        if (hasRecording)
          saw({ ...y,
            c: { ...y.c, quit: QAwaitClose(y.c.svc.closeTask) },
            t: { ...y.t, quitDue: y.t.now + DEADLINE } }, QuitJoined)
        else saw({ ...x, c: { ...x.c, quit: QShutdownDone } }, QuitNothing)),
    }
  }

  /// `shutdown` returns: the close that it awaits is done, before or at its
  /// deadline.
  action quitCloseDone: bool = all {
    canQuitCloseDone(world),
    become(saw({ ...world, c: { ...c, quit: QShutdownDone } }, QuitCloseReturned)),
  }

  /// The quit's deadline fires before the close that `shutdown` started is
  /// done. The deadline starts after `shutdown`, so it cannot come first,
  /// and it fires DEADLINE ticks after it.
  action quitDeadline: bool = all {
    canQuitDeadline(world),
    become(saw({ ...world, c: { ...c, quit: QCutOff } }, QuitCutOff)),
  }

  /// `finishQuit()`, then `_exit`: end the session if it still records, save
  /// the note (no report: the alert cannot outlive the exit).
  action quitFinish(ok: bool, copyOk: bool): bool = {
    val x = if (c.w.active) markEnded(world) else world
    val saved = saveFinal(x, ok, copyOk)
    all {
      canQuitFinish(world),
      become(saw({ ...saved.x, c: { ...saved.x.c, quit: QExited } }, Exited)),
    }
  }

  /// The quiet point: from here on the user and the agents do nothing more.
  /// No new action of the user, no new final, and the agent work in flight
  /// never ends. With `wedged`, no speech engine stops again. The events
  /// record what was under way, for the observations.
  action goQuiet(wedged: bool): bool = {
    val x = { ...world, a: { ...a, quiet: true, wedged: wedged, quietSteps: 0 } }
    val x1 = if (closeSettled(x)) x else saw(x, QuietClose)
    val x2 = if (c.win.open and not(c.win.ready)) saw(x1, QuietReopen) else x1
    val x3 = if (quitUnderWay(x2)) saw(x2, QuietQuit) else x2
    all {
      not(a.quiet),
      become(x3),
    }
  }

  /// Time passes before the quiet point: by up to `dt` ticks, but not past
  /// the due time of a final that waits in the echo delay.
  action timePasses(dt: int): bool = {
    val limit = timeLimit(world, dt)
    all {
      not(a.quiet),
      limit > t.now,
      become({ ...world, t: { ...t, now: limit } }),
    }
  }

  /// Time passes, after the quiet point, when no task and no timer of the
  /// app can run: to the next deadline, or by one tick when none waits. A
  /// hang makes this the only step.
  action tick: bool = all {
    a.quiet,
    not(anyTaskCanRun(world)),
    become(saw({ ...world, t: { ...t, now: nextDeadline(world) } }, Ticked)),
  }

  /// The process has exited. No work can run, but a simulation can still
  /// take an idle step so a premature deadlock is distinguishable from exit.
  action afterExit = all { c.quit == QExited, c' = c, e' = e, a' = a, t' = t }

  // `any` records afterExit as the chosen action in replay traces.
  action step = if (c.quit == QExited) any { afterExit } else {
    nondet okRoll = 1.to(3).oneOf()
    val ok = okRoll > 1
    nondet copyOk = Set(true, false).oneOf()
    nondet forced = Set(true, false).oneOf()
    nondet choice = Set(Wait, Terminate).oneOf()
    // Each pick includes a value that names nothing (0), so that the other
    // actions stay enabled when there is nothing to pick.
    nondet r = e.recs.keys().union(Set(0)).oneOf()
    nondet l = (if (e.recs.keys().contains(r)) e.recs.get(r).pending else Set()).union(Set({ id: 0, gen: 0 })).oneOf()
    nondet endId = openEnds(c.ends).union(Set(0)).oneOf()
    nondet drainId = waitingDrains(c.drains).union(Set(0)).oneOf()
    nondet closeId = openCloses(c.closes).union(Set(0)).oneOf()
    // ⌘Q ends the app's work, so it fires only on one pick in QUIT_ODDS:
    // more of each run can explore the app before it exits.
    nondet quitPick = 1.to(QUIT_ODDS).oneOf()
    nondet closePick = 1.to(CLOSE_ODDS).oneOf()
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet wedged = Set(true, false).oneOf()
    // Time passes on one pick in three, by one tick or by a whole deadline,
    // so that a run reaches a deadline in a few steps and keeps most of its
    // steps for the app.
    nondet dt = Set(1, DEADLINE).oneOf()
    nondet timePick = 1.to(3).oneOf()
    all {
      c.quit != QExited,
      any {
        openWindow,
        setUp,
        listen,
        userStop,
        userResume,
        emitFinal(r),
        finalLands(r, l),
        stopDone(r),
        agentStarts,
        agentEnds,
        all { closePick == 1, closeClicked(choice) },
        waitPoll(forced),
        endResumes(endId),
        drainWorkDone(drainId),
        drainDeadline(drainId),
        closeResumes(closeId, ok, copyOk),
        debouncedWrite,
        all { quitPick == 1, cmdQ },
        quitShutdown,
        quitCloseDone,
        quitDeadline,
        quitFinish(ok, copyOk),
        all { timePick == 1, timePasses(dt) },
        all { quietPick == 1, goQuiet(wedged) },
        tick,
      },
    }
  }

  // ---------------------------------------------------------------- invariants

  /// The notes that the user keeps: each released note, and at the exit the
  /// note that the writer holds.
  def keptNotes: Set[int] =
    a.released.union(if (c.quit == QExited and c.w.file != 0) Set(c.w.file) else Set())

  /// Representation: `isClosingRecording` is a close task that runs; each
  /// task field names a task that is not done; an active session has a note
  /// with no end time.
  invariant fieldsAgree: bool = and {
    c.svc.closing == (c.svc.closeTask != 0),
    c.svc.closeTask != 0 implies (c.closes.keys().contains(c.svc.closeTask) and not(c.closes.get(c.svc.closeTask).done)),
    c.svc.drainTask != 0 implies c.drains.keys().contains(c.svc.drainTask),
    c.svc.endTask != 0 implies c.ends.keys().contains(c.svc.endTask),
    c.svc.closeTask != 0 implies c.svc.drainTask == c.closes.get(c.svc.closeTask).drain,
    c.w.active implies (c.w.file != 0 and not(c.w.ended)),
    c.win.finishing implies (c.win.open and c.win.waitDrain != 0),
  }

  /// The store holds only lines of its own generation.
  invariant storeHoldsCurrentLines: bool = c.st.lines.forall(l => l.gen == c.st.gen)

  /// A saved note holds only its own session's lines.
  invariant notesHoldOwnLines: bool =
    sessionIds(MAX_SESSIONS).forall(k => k <= a.sessions implies
      a.disk.get(k).forall(l => l.gen == a.sessionGen.get(k)))

  /// No heard line is lost without a trace: each kept note holds every line
  /// that its session heard, or its recovery copy does, or both writes failed
  /// (and the alert said so, unless the app quit).
  invariant noSilentLoss: bool =
    keptNotes.forall(k =>
      a.lost.contains(k) or a.heard.get(k).subseteq(a.disk.get(k).union(a.recovery.get(k))))

  /// A kept note that was saved has an end time.
  invariant keptNoteIsEnded: bool =
    keptNotes.forall(k => a.savedFinal.contains(k) implies a.diskEnded.get(k))

  /// Each note is marked ended once at most.
  invariant endedOnce: bool = sessionIds(MAX_SESSIONS).forall(k => a.endMarks.get(k) <= 1)

  /// An end task ends only its own session's note (#140).
  invariant endOnlyOwnNote: bool = a.foreignEnds == 0

  /// A close whose final save failed tells the user, unless the app quits.
  invariant unsavedIsReported: bool = a.unsaved.forall(k => a.reported.contains(k) or c.svc.quitting)

  /// The window closes with agent work in flight only by the backstop.
  invariant noCloseWithAgentsInFlight: bool = a.closedWithAgents == 0

  /// ⌘Q ends the session before the exit.
  invariant exitEndsSession: bool = c.quit == QExited implies not(c.w.active)

  /// `#folder-owned-preserved`, `#close-speech-finals`: the writer holds the
  /// note of each session that no close released, also after a Stop and
  /// while the close waits. So the folder stays locked, and later lines and
  /// cards reach the note.
  invariant ownedUntilReleased: bool =
    sessionIds(MAX_SESSIONS).forall(k =>
      (k <= a.sessions and not(a.released.contains(k))) implies c.w.file == k)

  /// `#close-speech-finals`: a close releases a note only after its final
  /// save, which saved it or kept a copy.
  invariant releasedAfterFinalSave: bool =
    a.released.forall(k => a.savedFinal.contains(k) or a.unsaved.contains(k))

  /// `#close-mic-delay`: each final of the session that waited in the echo
  /// delay when a drain started has landed when the drain's deadline fires.
  invariant echoLandsBeforeDeadline: bool = a.echoLate == Set()

  /// The finals of session `k` that waited in the echo delay when a drain
  /// started.
  def echoFinalsOf(k: int): Set[Line] =
    a.echoAtDrain.keys()
      .fold(Set(), (s, d) => s.union(a.echoAtDrain.get(d)))
      .filter(l => a.genSession.get(l.gen) == k)

  /// `#close-mic-delay`: each final of a session that waited in the echo
  /// delay when its close started a drain reached the store before the
  /// close released the note. With `noSilentLoss`, the released note or its
  /// recovery copy holds it. (A ⌘Q whose `shutdown` returned before a new
  /// session started exits without a drain of that session, so this is
  /// about the released notes, not the note that the exit keeps.)
  invariant closeKeepsEchoFinals: bool =
    a.released.forall(k => echoFinalsOf(k).subseteq(a.heard.get(k)))

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = a.quiet and a.quietSteps >= SETTLE_STEPS

  /// `#close-deadline`, `#close-wait-deadline`, `#folder-owned-released`:
  /// each close is done, the "Wait" overlay is gone, and the note of a closed
  /// window is released, also when the speech engine never stops.
  invariant closeEndsInTime: bool = settleDue implies (c.quit == QExited or closeSettled(world))

  /// `#close-deadline`: a reopened window is set up, and does not wait for
  /// the old recorder.
  invariant windowSetsUpInTime: bool =
    settleDue implies (c.quit == QExited or (c.win.open implies c.win.ready))

  /// `#quit-deadline`: a ⌘Q exits, also when the speech engine never stops.
  invariant quitExitsInTime: bool = settleDue implies not(quitUnderWay(world))

  // ---------------------------------------------------------------- observations

  observation opened: bool = a.seen.contains(Opened)
  observation listened: bool = a.seen.contains(Listened)
  observation stopped: bool = a.seen.contains(UserStopped)
  observation resumed: bool = a.seen.contains(Resumed)
  observation heardLine: bool = a.seen.contains(Heard)
  observation staleDropped: bool = a.seen.contains(StaleDropped)
  observation closedNow: bool = a.seen.contains(ClosedNow)
  observation terminated: bool = a.seen.contains(Terminated)
  observation waitClosed: bool = a.seen.contains(WaitClosed)
  observation waitForced: bool = a.seen.contains(WaitForced)
  observation endRan: bool = a.seen.contains(EndRan)
  observation endSkipped: bool = a.seen.contains(EndSkipped)
  observation drained: bool = a.seen.contains(Drained)
  observation deadlineHit: bool = a.seen.contains(DeadlineHit)
  observation closeDone: bool = a.seen.contains(CloseDone)
  observation recoveryKept: bool = a.seen.contains(RecoveryKept)
  observation lostAll: bool = a.seen.contains(LostAll)
  observation reportedLoss: bool = a.seen.contains(Reported)
  observation debounced: bool = a.seen.contains(DebouncedWrite)
  observation agentEnded: bool = a.seen.contains(AgentEnded)
  observation quitJoined: bool = a.seen.contains(QuitJoined)
  observation quitNothing: bool = a.seen.contains(QuitNothing)
  /// `shutdown` returned in time, after the close that it awaited.
  observation quitCloseReturned: bool = a.seen.contains(QuitCloseReturned)
  observation quitCutOff: bool = a.seen.contains(QuitCutOff)
  observation exited: bool = a.seen.contains(Exited)
  /// A recorder stopped after its close gave up on it.
  observation lateStop: bool = a.seen.contains(LateStop)
  /// A second session's note, after the first one was released.
  observation secondSession: bool = a.sessions >= 2 and a.released.contains(1)
  /// A late end task, cancelled by the close, did nothing while the next
  /// session ran. Only the instances that do not go quiet declare it as an
  /// observation: RecordingCloseLive goes quiet before most of its runs reach
  /// a second session.
  def lateEndSkippedNow: bool = a.seen.contains(EndSkipped) and c.w.active and c.w.file >= 2
  /// The quit exited with a session that still recorded.
  observation quitEndedSession: bool = c.quit == QExited and c.w.file != 0 and a.diskEnded.get(c.w.file)
  /// Time passed.
  observation timePassed: bool = t.now > 0
  /// A drain's deadline fired after the finals that waited in the echo delay
  /// at its start had landed.
  observation echoBeforeDeadline: bool = a.seen.contains(EchoBeforeDeadline)
  /// A released note holds a final that waited in the echo delay when its
  /// close started.
  observation echoFinalKept: bool =
    a.released.exists(k => echoFinalsOf(k) != Set() and echoFinalsOf(k).subseteq(a.disk.get(k)))
}

/// The instance that `quint run` uses for the safety invariants. It never
/// goes quiet.
module RecordingCloseGuarded {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*

  /// A late end task, cancelled by the close, did nothing while the next session ran.
  observation lateEndSkipped: bool = lateEndSkippedNow
}

/// The instance of the liveness invariants: runs go quiet, often early, so
/// that most of them reach the bound.
module RecordingCloseLive {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 2, SETTLE_STEPS = 20).*

  /// A close was under way at the quiet point, the engine was wedged, and the
  /// close is done within the bound.
  observation wedgedCloseSettled: bool =
    a.quiet and a.wedged and a.seen.contains(QuietClose) and closeSettled(world) and a.quietSteps >= SETTLE_STEPS
  /// A "Wait" overlay with agent work that never ends was closed by the backstop.
  observation quietWaitForced: bool = a.quiet and a.seen.contains(QuietClose) and a.seen.contains(WaitForced)
  /// A window that waited for the old close at the quiet point was set up.
  observation reopenedSetUp: bool = a.quiet and a.wedged and a.seen.contains(QuietReopen) and c.win.ready
  /// A quit under way at the quiet point exited, with a wedged engine.
  observation quietQuitExited: bool = a.quiet and a.wedged and a.seen.contains(QuietQuit) and c.quit == QExited
  /// Time passed after the quiet point: nothing could run.
  observation ticked: bool = a.seen.contains(Ticked)
}

/// Counterexample demo: no `Task.isCancelled` check in the end task.
module RecordingCloseUncancelled {
  import RecordingClose(
    USE_CANCEL_CHECK = false, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// Counterexample demo: no generation check at the store write.
module RecordingCloseNoGeneration {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = false, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// Counterexample demo: `releaseNote` keeps the note.
module RecordingCloseUnreleased {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = false,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// Counterexample demo: each call of `endRecording`, `drainRecording` and
/// `releaseRecording` starts a new task.
module RecordingCloseUnshared {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = false, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// Counterexample demo: the drain has no deadline. A wedged engine holds the
/// close, the "Wait" overlay and a reopened window. ⌘Q still exits at its own
/// deadline.
module RecordingCloseNoDeadline {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = false, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 2, SETTLE_STEPS = 20).*
}

/// Counterexample demo: neither the drain nor ⌘Q has a deadline. A wedged
/// engine holds the quit.
module RecordingCloseNoDeadlines {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = false, USE_QUIT_DEADLINE = false, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 2, SETTLE_STEPS = 20).*
}

/// Counterexample demo: the "Wait" close has no backstop. Agent work that
/// never ends holds the window.
module RecordingCloseNoBackstop {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = false,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 2, SETTLE_STEPS = 20).*
}

/// Counterexample demo: an echo delay (6 s) longer than the deadline (5 s).
/// The deadline fires while a final waits in the echo delay, and the close
/// releases the note without it (`#close-mic-delay`).
module RecordingCloseLongEcho {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 12, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 1, QUIT_ODDS = 8,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*
}

/// The instance that the replay test reads: a close and ⌘Q are rare, so the
/// runs reach the sessions, the finals and the steps of each close. It never
/// goes quiet: the quiet point has no counterpart in the code.
module RecordingCloseReplay {
  import RecordingClose(
    USE_CANCEL_CHECK = true, USE_GENERATION = true, USE_RELEASE = true,
    USE_SHARED_TASKS = true, USE_DEADLINE = true, USE_QUIT_DEADLINE = true, USE_BACKSTOP = true,
    ECHO_DELAY = 3, DEADLINE = 10,
    MAX_WINDOWS = 3, MAX_SESSIONS = 2, MAX_LINES = 4, MAX_AGENTS = 2, CLOSE_ODDS = 6, QUIT_ODDS = 40,
    QUIET_ODDS = 0, SETTLE_STEPS = 20).*

  /// A late end task, cancelled by the close, did nothing while the next session ran.
  observation lateEndSkipped: bool = lateEndSkippedNow
}

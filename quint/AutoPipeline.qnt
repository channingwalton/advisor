// -*- mode: Bluespec; -*-
/**
 * The automatic cards: classify new transcript after a pause, skip the
 * subjects that are covered, and research each trigger on a free lane.
 *
 * Source: sidecar/src/autoPipeline.ts, class AutoPipeline, with the
 * transcript and the classifier cursor of sidecar/src/lanes.ts (Transcript),
 * and the session start and end of sidecar/src/main.ts. The session start
 * includes the warm-up of a research lane (`warmUp`).
 *
 * The code state (`st`) mirrors the private fields `auto`, `sessionActive`,
 * `debounceTimer` (armed or not), `classifying`, `rerunWanted`,
 * `classifyFailStreak`, `covered`, `queue` and `epoch`, and the transcript
 * entries with the classifier cursor. The environment is in `st` too: the
 * research lanes (`busy`, `researching`, `warming`), the classify calls that
 * are not answered yet (`inflight`), and the clock (`now`).
 *
 * Granularity: Node has one thread, so a method runs whole until an `await`.
 * `runClassify` splits at its `await this.deps.classify(...)`: the timer fires
 * (`timerFires`, the part before the await) and the classifier answers
 * (`classifyEnds`, the rest and the `finally`). A research card splits the
 * same way (`drain` starts it; `researchEnds` releases the lane), and so does
 * a warm-up (`sessionStart` starts it; `warmUpEnds` releases the lane).
 *
 * The warm-up holds its lane as a card does (#168). A card on that lane would
 * wait behind the warm-up's turn in the same CLI, and a cancel of the card
 * would interrupt the warm-up's turn: `noCardBehindWarmUp`. The end of the
 * warm-up drains the queue, or a card that waits for that lane waits for the
 * next drain: `queueOnlyWhenLanesBusy`.
 *
 * The `classifying` flag is the lock that serialises the classify passes.
 * USE_LOCK = false removes the check `if (this.classifying)`. That instance
 * finds a violation: two passes overlap, and the same lines go to the
 * classifier twice, or the cursor goes back.
 *
 * The abstract model (`ab`) is the history of lines: the lines that a
 * successful pass judged (`judged`), the lines that 3 failed passes gave up
 * (`givenUp`), and the lines that Auto cards skipped when it came on again
 * (`skipped`, by design: #auto-resume-new-speech), with the research
 * that started (`dispatched`) and counters for the edge cases. `refed` holds
 * the lines whose last pass failed, and that wait for the next pass.
 *
 * Bounded liveness (issue #170; see README.md). At the quiet point
 * (`goQuiet`), the user and the speech engines stop: no session starts or
 * ends, no line comes, and Auto cards stays as it is. Each classify, card and
 * warm-up that runs still ends, because each agent turn has a timeout
 * (the timeout tests of agent.test.ts and codex.test.ts, and CardFrames.qnt).
 * With `failing`, each
 * classify fails. After it only the timer and those ends run, and `tick`
 * fires only when none of them can. Then, within SETTLE_STEPS steps:
 * - every line of a session with Auto cards on was judged, given up or
 *   skipped (`linesSettleInTime`). One kind of line can wait for longer, by
 *   design (DESIGN.md, issue #43): a failed pass is tried again only after a
 *   new line, so in silence its lines wait (`refed`).
 * - the research queue is empty and every lane is free
 *   (`researchSettlesInTime`).
 * Measured: in 60,000 runs of 60 steps (seeds 1, 2 and 3), the longest
 * settle took 10 steps, and SETTLE_STEPS = 12 adds a margin.
 *
 * Three constants take out a guard that these invariants depend on:
 * - USE_RERUN = false removes `rerunWanted`: a line whose timer fires during
 *   a classify waits for ever.
 * - USE_CARD_DRAIN = false removes the `drain()` at the end of a card.
 * - USE_WARMUP_DRAIN = false removes the `drain()` at the end of a warm-up
 *   (#168). Queued research then waits for ever on a free lane.
 *
 * Two more constants take out a guard of the safety invariants:
 * - USE_QUEUE_BOUND = false: `enqueue` never drops the oldest trigger.
 * - USE_WARMUP_HOLD = false: a warm-up does not mark its lane as busy (the
 *   code before #168). A card can then start on that lane.
 *
 * Left out: the text of the lines, the merge of lines into the window and
 * the recap (`mergedLines`, `classifierRecap`), the session prompt, the
 * subject normalisation (the subjects here are already keys), the log lines
 * and their times (`heardAt`, `lastHeardAt`), and the reset of the research
 * pool at a session start (`LanePool.reset`, see LanePool.qnt): here a lane
 * keeps its research or warm-up across a start.
 */
module AutoPipeline {
  /// The trigger lists that a successful classify can return.
  const TRIGGER_LISTS: Set[List[str]]
  /// The number of research lanes.
  const LANES: int
  /// MAX_RESEARCH_QUEUE.
  const QMAX: int
  /// MAX_CLASSIFY_RETRIES.
  const RETRIES: int
  /// COVERED_TTL_MS, in clock ticks.
  const TTL: int
  /// true is the code. false removes the `classifying` check.
  const USE_LOCK: bool
  /// true models `rerunWanted` in the `finally` of `runClassify`.
  const USE_RERUN: bool
  /// true models `drain()` at the end of a card.
  const USE_CARD_DRAIN: bool
  /// true models `drain()` at the end of a warm-up.
  const USE_WARMUP_DRAIN: bool
  /// true models the bound of the research queue in `enqueue`.
  const USE_QUEUE_BOUND: bool
  /// true models a warm-up that marks its lane as busy.
  const USE_WARMUP_HOLD: bool
  /// The run goes quiet on one pick in QUIET_ODDS + 1 (0: never).
  const QUIET_ODDS: int
  /// The bound of the liveness invariants: the steps after the quiet point.
  const SETTLE_STEPS: int

  type Queued = { subject: str, anchor: int }
  type Pass = { id: int, epoch: int, start: int, end: int, window: List[int], covered: Set[str] }
  type ClassifyResult = Failed | Triggers(List[str])

  type State = {
    auto: bool,
    sessionActive: bool,
    timerArmed: bool,
    classifying: bool,
    rerunWanted: bool,
    failStreak: int,
    covered: str -> int,
    queue: List[Queued],
    epoch: int,
    entries: List[int],
    cursor: int,
    busy: List[bool],
    researching: int -> Queued,
    warming: Set[int],
    inflight: List[Pass],
    now: int,
    nextLine: int,
    nextPass: int,
  }

  type Abstract = {
    judged: List[int],
    givenUp: Set[int],
    skipped: Set[int],
    dispatched: List[Queued],
    staleResults: int,
    overflows: int,
    coveredSkips: int,
    expired: int,
    expiredSubjects: Set[str],
    reruns: int,
    // The lines of a failed pass that wait for the next pass.
    refed: Set[int],
  }

  /// The quiet part of a run (`goQuiet`).
  type Quiet = {
    on: bool,
    // After the quiet point, each classify fails.
    failing: bool,
    // The steps after the quiet point.
    steps: int,
    // What waited at the quiet point (for the observations).
    hadLines: bool,
    hadQueue: bool,
  }

  type World = { st: State, ab: Abstract }

  var st: State
  var ab: Abstract
  var quiet: Quiet

  // ---------------------------------------------------------------- functional layer

  pure def listHas(l: List[int], x: int): bool = l.foldl(false, (f, y) => f or y == x)

  pure def dropKey(m: str -> int, k: str): str -> int = m.keys().exclude(Set(k)).mapBy(x => m.get(x))

  /// `schedule()`: arm the debounce timer while Auto cards is on in a session.
  pure def schedule(s: State): State =
    if (s.auto and s.sessionActive) { ...s, timerArmed: true } else s

  /// The `finally` of `runClassify`.
  pure def finallyClassify(w: World): World = {
    val s = { ...w.st, classifying: false }
    if (s.rerunWanted and not(USE_RERUN)) { ...w, st: { ...s, rerunWanted: false } }
    else if (s.rerunWanted) { st: schedule({ ...s, rerunWanted: false }), ab: { ...w.ab, reruns: w.ab.reruns + 1 } }
    else { ...w, st: s }
  }

  pure def lowestFreeLane(s: State): int =
    range(0, s.busy.length()).foldl(-1, (f, i) => if (f >= 0) f else if (s.busy[i]) -1 else i)

  /// One turn of the `drain` loop.
  pure def drainOne(w: World): World = {
    val lane = lowestFreeLane(w.st)
    if (w.st.queue.length() == 0 or lane < 0) w
    else {
      val firstQueued = w.st.queue[0]
      {
        st: {
          ...w.st,
          queue: w.st.queue.slice(1, w.st.queue.length()),
          busy: w.st.busy.replaceAt(lane, true),
          researching: w.st.researching.put(lane, firstQueued),
        },
        ab: { ...w.ab, dispatched: w.ab.dispatched.append(firstQueued) },
      }
    }
  }

  /// `drain()`: dispatch queued research to free lanes.
  pure def drain(w: World): World = range(0, QMAX + 1).foldl(w, (w1, _) => drainOne(w1))

  /// `enqueue(item)`: a bounded push; a dropped trigger is not covered.
  pure def enqueue(w: World, q0: Queued): World = {
    val q = w.st.queue.append(q0)
    if (not(USE_QUEUE_BOUND) or q.length() <= QMAX) { ...w, st: { ...w.st, queue: q } }
    else {
      val oldest = q[0]
      {
        st: { ...w.st, queue: q.slice(1, q.length()), covered: dropKey(w.st.covered, oldest.subject) },
        ab: { ...w.ab, overflows: w.ab.overflows + 1 },
      }
    }
  }

  /// `coveredSubjects()`: drop the subjects older than the TTL.
  pure def pruneCovered(w: World): World = {
    val keep = w.st.covered.keys().filter(k => not(w.st.now - w.st.covered.get(k) > TTL))
    {
      st: { ...w.st, covered: keep.mapBy(k => w.st.covered.get(k)) },
      ab: { ...w.ab, expired: w.ab.expired + w.st.covered.keys().size() - keep.size(),
            expiredSubjects: w.ab.expiredSubjects.union(w.st.covered.keys().exclude(keep)) },
    }
  }

  /// The triggers of a successful pass, after the dedup against `covered`.
  pure def takeTriggers(w: World, triggers: List[str], anchor: int): World =
    triggers.foldl(w, (w1, t) =>
      if (t == "" or w1.st.covered.keys().contains(t)) { ...w1, ab: { ...w1.ab, coveredSkips: w1.ab.coveredSkips + 1 } }
      else enqueue({ ...w1, st: { ...w1.st, covered: w1.st.covered.put(t, w1.st.now) } }, { subject: t, anchor: anchor }))

  pure def linesOf(p: Pass): Set[int] = p.window.foldl(Set(), (s, x) => s.union(Set(x)))

  pure def withoutPass(l: List[Pass], id: int): List[Pass] = l.select(p => p.id != id)

  // ---------------------------------------------------------------- state machine

  pure val initialState: State = {
    auto: true,
    sessionActive: false,
    timerArmed: false,
    classifying: false,
    rerunWanted: false,
    failStreak: 0,
    covered: Map(),
    queue: List(),
    epoch: 0,
    entries: List(),
    cursor: 0,
    busy: List(),
    researching: Map(),
    warming: Set(),
    inflight: List(),
    now: 0,
    nextLine: 1,
    nextPass: 0,
  }

  pure val initialAbstract: Abstract = {
    judged: List(), givenUp: Set(), skipped: Set(), dispatched: List(),
    staleResults: 0, overflows: 0, coveredSkips: 0, expired: 0, expiredSubjects: Set(), reruns: 0, refed: Set(),
  }

  action init = all {
    st' = { ...initialState, busy: range(0, LANES).foldl(List(), (l, _) => l.append(false)) },
    ab' = initialAbstract,
    quiet' = { on: false, failing: false, steps: 0, hadLines: false, hadQueue: false },
  }

  /// The user and the outside world act only before the quiet point.
  action outside: bool = all { not(quiet.on), quiet' = quiet }

  /// A step after the quiet point counts.
  action countStep: bool = quiet' = if (quiet.on) { ...quiet, steps: quiet.steps + 1 } else quiet

  // The guards of the reactions that can run after the quiet point. `tick`
  // then fires only when none of them holds.

  /// The classifier can answer a pass that runs. After the quiet point with
  /// `failing`, the answer is a failure.
  def canClassifyEnd(ok: bool): bool = st.inflight.length() > 0 and not(quiet.on and quiet.failing and ok)

  def anyTaskCanRun: bool = or {
    st.timerArmed,
    canClassifyEnd(false),
    st.researching.keys() != Set(),
    st.warming != Set(),
  }

  /// The lines that no pass judged, gave up or skipped, while Auto cards is
  /// on in a session.
  def waitingLines: Set[int] =
    if (st.auto and st.sessionActive) st.entries.slice(st.cursor, st.entries.length()).foldl(Set(), (s, x) => s.union(Set(x)))
    else Set()

  /// No classify runs or waits, and only the lines of a failed pass wait.
  def linesSettled: bool = and {
    not(st.timerArmed),
    not(st.classifying),
    st.inflight == List(),
    waitingLines.subseteq(ab.refed),
  }

  /// No research waits or runs, and every lane is free.
  def researchSettled: bool = and {
    st.queue == List(),
    st.researching.keys() == Set(),
    st.warming == Set(),
    st.busy.select(b => b) == List(),
  }

  /// `warmUp()`: the warm-up holds a free lane, as a card does (#168).
  pure def warmUp(s: State): State = {
    val lane = lowestFreeLane(s)
    if (lane < 0) s
    else { ...s, busy: if (USE_WARMUP_HOLD) s.busy.replaceAt(lane, true) else s.busy, warming: s.warming.union(Set(lane)) }
  }

  /// main.ts `session_start`: `live.start` clears the transcript, then
  /// `start()`, then `warmUp()`.
  action sessionStart: bool = all {
    outside,
    st' = warmUp({ ...st, entries: List(), cursor: 0, epoch: st.epoch + 1, sessionActive: true,
                   covered: Map(), failStreak: 0, queue: List() }),
    ab' = ab,
  }

  /// The warm-up on `lane` ends: `releaseLane`, then `drain()`.
  action warmUpEnds(lane: int): bool = {
    val w0 = {
      st: { ...st, busy: st.busy.replaceAt(lane, false), warming: st.warming.exclude(Set(lane)) },
      ab: ab,
    }
    val w = if (USE_WARMUP_DRAIN) drain(w0) else w0
    all {
      st.warming.contains(lane),
      st' = w.st,
      ab' = w.ab,
      countStep,
    }
  }

  /// main.ts `session_end`: `end()`, then `live.end` clears the transcript.
  action sessionEnd: bool = all {
    outside,
    st' = { ...st, epoch: st.epoch + 1, sessionActive: false, timerArmed: false, queue: List(),
            entries: List(), cursor: 0 },
    ab' = ab,
  }

  /// main.ts `utterance` (or `note`): push the line, then `heard()`.
  action utterance: bool = all {
    outside,
    st' = schedule({ ...st, entries: st.entries.append(st.nextLine), nextLine: st.nextLine + 1 }),
    ab' = ab,
  }

  /// `setAuto(on)`. The same value is a no-op, so the action is disabled.
  action setAuto(on: bool): bool = all {
    outside,
    on != st.auto,
    if (on) all {
      st' = { ...st, auto: true, epoch: st.epoch + 1, cursor: st.entries.length(), failStreak: 0 },
      ab' = { ...ab, skipped: ab.skipped.union(
        st.entries.slice(st.cursor, st.entries.length()).foldl(Set(), (s, x) => s.union(Set(x)))) },
    } else all {
      st' = { ...st, auto: false, epoch: st.epoch + 1, timerArmed: false, queue: List(), rerunWanted: false,
              covered: st.queue.foldl(st.covered, (m, q) => dropKey(m, q.subject)) },
      ab' = ab,
    },
  }

  /// The debounce timer fires: `runClassify` up to its `await`.
  action timerFires: bool = {
    val s0 = { ...st, timerArmed: false }
    val w0 = { st: s0, ab: ab }
    val w2 =
      if (not(s0.auto and s0.sessionActive)) w0
      else if (USE_LOCK and s0.classifying) { ...w0, st: { ...s0, rerunWanted: true } }
      else if (s0.cursor >= s0.entries.length()) finallyClassify({ ...w0, st: { ...s0, classifying: true } })
      else {
        val w1 = pruneCovered({ ...w0, st: { ...s0, classifying: true } })
        val pass = {
          id: s0.nextPass, epoch: s0.epoch, start: s0.cursor, end: s0.entries.length(),
          window: s0.entries.slice(s0.cursor, s0.entries.length()), covered: w1.st.covered.keys(),
        }
        { ...w1, st: { ...w1.st, inflight: w1.st.inflight.append(pass), nextPass: s0.nextPass + 1 } }
      }
    all {
      st.timerArmed,
      st' = w2.st,
      ab' = w2.ab,
      countStep,
    }
  }

  /// The classifier answers pass `id`: the rest of `runClassify`.
  action classifyEnds(id: int, r: ClassifyResult): bool = {
    val pass = st.inflight.select(p => p.id == id)[0]
    val w0 = { st: { ...st, inflight: withoutPass(st.inflight, id) }, ab: ab }
    val ok = r != Failed
    val w1 =
      if (pass.epoch != st.epoch) { ...w0, ab: { ...w0.ab, staleResults: w0.ab.staleResults + 1 } }
      else match r {
        | Failed =>
            if (st.failStreak + 1 >= RETRIES) {
              st: { ...w0.st, cursor: pass.end, failStreak: 0 },
              ab: { ...w0.ab, givenUp: pass.window.foldl(w0.ab.givenUp, (s, x) => s.union(Set(x))) },
            }
            else {
              st: { ...w0.st, failStreak: st.failStreak + 1 },
              ab: { ...w0.ab, refed: w0.ab.refed.union(linesOf(pass)) },
            }
        | Triggers(ts) =>
            drain(takeTriggers({
              st: { ...w0.st, failStreak: 0, cursor: pass.end },
              ab: { ...w0.ab, judged: w0.ab.judged.concat(pass.window) },
            }, ts, pass.window[pass.window.length() - 1]))
      }
    val w2 = finallyClassify(w1)
    all {
      st.inflight.select(p => p.id == id).length() == 1,
      canClassifyEnd(ok),
      st' = w2.st,
      ab' = w2.ab,
      countStep,
    }
  }

  /// The research on `lane` ends: `releaseLane`, then `drain()`.
  action researchEnds(lane: int): bool = {
    val w0 = {
      st: { ...st, busy: st.busy.replaceAt(lane, false),
            researching: st.researching.keys().exclude(Set(lane)).mapBy(k => st.researching.get(k)) },
      ab: ab,
    }
    val w = if (USE_CARD_DRAIN) drain(w0) else w0
    all {
      st.researching.keys().contains(lane),
      st' = w.st,
      ab' = w.ab,
      countStep,
    }
  }

  /// The clock moves on. After the quiet point, only when no reaction can
  /// run: a hang makes this the only step.
  action tick: bool = all {
    not(quiet.on and anyTaskCanRun),
    st' = { ...st, now: st.now + 1 },
    ab' = ab,
    countStep,
  }

  /// The quiet point: from here on the user and the speech engines do
  /// nothing new. With `failing`, each classify fails.
  action goQuiet(failing: bool): bool = all {
    not(quiet.on),
    st' = st,
    ab' = ab,
    quiet' = {
      on: true, failing: failing, steps: 0,
      hadLines: waitingLines != Set(), hadQueue: st.queue != List(),
    },
  }

  /// `rare` makes some steps less frequent than others: the session and Auto
  /// cards changes, the end of research, the clock and new lines. More runs
  /// then reach a queue, a given-up window and the other edge cases. It
  /// changes no reachable state, only how often a run takes a step.
  action step = {
    nondet quietPick = 0.to(QUIET_ODDS).oneOf()
    nondet failing = Set(true, false).oneOf()
    nondet rare = 0.to(5).oneOf()
    nondet on = Set(true, false).oneOf()
    nondet idx = 0.to(st.inflight.length()).oneOf()
    nondet ok = Set(true, false).oneOf()
    nondet ts = TRIGGER_LISTS.oneOf()
    // The picks that choose a reaction come last: when a pick disables every
    // action, Quint tries each value of the picks after it first.
    nondet lane = 0.to(LANES - 1).oneOf()
    any {
      all { rare == 0 or not(st.sessionActive), sessionStart },
      all { rare == 0, sessionEnd },
      all { rare <= 3, utterance },
      all { rare == 0, setAuto(on) },
      timerFires,
      all {
        idx < st.inflight.length(),
        classifyEnds(st.inflight[idx].id, if (ok) Triggers(ts) else Failed),
      },
      all { rare <= 1 or quiet.on, researchEnds(lane) },
      all { rare <= 1 or quiet.on, warmUpEnds(lane) },
      all { rare <= 1 or quiet.on, tick },
      all { quietPick == 1, goQuiet(failing) },
    }
  }

  // ---------------------------------------------------------------- invariants

  /// No line goes to two successful classify passes.
  invariant noDoubleJudge: bool =
    ab.judged.indices().forall(i => ab.judged.indices().forall(j => i != j implies ab.judged[i] != ab.judged[j]))

  /// The cursor is within the transcript (the condition of `setCursor`).
  invariant cursorInRange: bool = 0 <= st.cursor and st.cursor <= st.entries.length()

  /// No line is skipped: each line before the cursor was judged, given up
  /// after RETRIES failed passes, or skipped when Auto cards came on again;
  /// no line past the cursor was judged.
  invariant linesAccounted: bool = and {
    st.entries.indices().forall(i => i < st.cursor implies
      (listHas(ab.judged, st.entries[i]) or ab.givenUp.contains(st.entries[i]) or ab.skipped.contains(st.entries[i]))),
    st.entries.indices().forall(i => i >= st.cursor implies not(listHas(ab.judged, st.entries[i]))),
  }

  /// A pass of the current epoch started at the cursor, which nothing moved since.
  invariant currentPassAtCursor: bool =
    st.inflight.select(p => p.epoch == st.epoch).foldl(true, (ok, p) =>
      ok and p.start == st.cursor and p.end <= st.entries.length())

  /// With the lock, at most one pass runs, and the flag says so.
  invariant oneClassifyAtATime: bool =
    USE_LOCK implies (st.inflight.length() <= 1 and (st.inflight.length() == 1 implies st.classifying))

  /// The queue is bounded, and each queued subject is covered, unless its
  /// cover expired while it waited (every lane was busy for longer than the
  /// TTL). Then the classifier can trigger the subject again, and the queue
  /// can hold it twice.
  invariant queueBounded: bool = and {
    st.queue.length() <= QMAX,
    st.queue.foldl(true, (ok, q) => ok and
      (st.covered.keys().contains(q.subject) or ab.expiredSubjects.contains(q.subject))),
  }

  /// Research waits only while every lane is busy.
  invariant queueOnlyWhenLanesBusy: bool = st.queue.length() > 0 implies lowestFreeLane(st) < 0

  /// No automatic research waits while Auto cards is off or outside a session.
  invariant noQueueWhenOff: bool = not(st.auto and st.sessionActive) implies st.queue.length() == 0

  /// A lane is busy exactly while research or a warm-up runs on it.
  invariant lanesAgree: bool = st.busy.indices().forall(i =>
    st.busy[i] iff (st.researching.keys().contains(i) or st.warming.contains(i)))

  /// No card runs on a lane whose warm-up runs, where it would wait behind the
  /// warm-up's turn, and a cancel would interrupt that turn, not the card's (#168).
  invariant noCardBehindWarmUp: bool = st.researching.keys().intersect(st.warming) == Set()

  /// The fail streak stays below its bound.
  invariant streakBounded: bool = 0 <= st.failStreak and st.failStreak < RETRIES

  /// The liveness invariants hold from SETTLE_STEPS steps after the quiet point.
  def settleDue: bool = quiet.on and quiet.steps >= SETTLE_STEPS

  /// Each line that waits at the quiet point is judged, given up or skipped,
  /// except the lines of a failed pass, which wait for a new line (#43).
  invariant linesSettleInTime: bool = settleDue implies linesSettled

  /// The research queue drains, and each lane comes back.
  invariant researchSettlesInTime: bool = settleDue implies researchSettled

  // ---------------------------------------------------------------- observations

  observation researchStarted: bool = ab.dispatched.length() > 0
  observation researchQueued: bool = st.queue.length() > 0
  observation coveredSubjectSkipped: bool = ab.coveredSkips > 0
  observation coveredSubjectExpired: bool = ab.expired > 0
  observation windowGivenUp: bool = ab.givenUp.size() > 0
  observation staleResultDropped: bool = ab.staleResults > 0
  observation linesSkippedByToggle: bool = ab.skipped.size() > 0
  observation rerunScheduled: bool = ab.reruns > 0
  observation failedOnce: bool = st.failStreak > 0
  /// Two classify passes at once (only without the lock).
  val twoPassesInFlight: bool = st.inflight.length() >= 2
  observation allLanesBusy: bool = lowestFreeLane(st) < 0
  observation warmUpRunning: bool = st.warming.size() > 0
  /// Research waits for a lane while a warm-up holds one.
  observation researchWaitsForWarmUp: bool = st.warming.size() > 0 and st.queue.length() > 0
  /// A queued subject lost its cover while it waited.
  observation queuedCoverExpired: bool =
    st.queue.foldl(false, (f, q) => f or not(st.covered.keys().contains(q.subject)))
}

/// The code: the `classifying` flag serialises the classify passes. The
/// queue bound is small, so that runs reach an overflow.
module AutoPipelineLocked {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).*

  /// The queue overflowed. AutoPipelineReplay, with the bound of the code, does not reach it.
  observation queueOverflowed: bool = ab.overflows > 0
}

/// Counterexample demo: the same code without the `classifying` check.
module AutoPipelineUnlocked {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = false,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).*
}

/// The instance for the trace replay, with the constants of the code:
/// MAX_RESEARCH_QUEUE = 20 and MAX_CLASSIFY_RETRIES = 3. One clock tick is
/// 5 minutes, so COVERED_TTL_MS (10 minutes) is 2 ticks.
module AutoPipelineReplay {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("c", "d"), List("d", "a")),
    LANES = 2, QMAX = 20, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).*
}

/// The instance of the liveness invariants: runs go quiet, and most of them
/// reach the bound.
module AutoPipelineLive {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 15, SETTLE_STEPS = 12
  ).*

  /// Lines waited at the quiet point, and every one was judged, given up or skipped.
  observation quietLinesSettled: bool = quiet.hadLines and settleDue and waitingLines == Set()
  /// The lines of a failed pass still wait, by design (#43).
  observation refedLinesWait: bool = settleDue and waitingLines != Set()
  /// Research waited for a lane at the quiet point, and the queue drained.
  observation quietQueueDrained: bool = quiet.hadQueue and settleDue and st.queue == List()
}

/// Counterexample demo: a timer that fires during a classify schedules no
/// other pass.
module AutoPipelineNoRerun {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = false, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 15, SETTLE_STEPS = 12
  ).*
}

/// Counterexample demo: the end of a card does not drain the queue.
module AutoPipelineNoCardDrain {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = false, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 15, SETTLE_STEPS = 12
  ).*
}

/// Counterexample demo: the end of a warm-up does not drain the queue (#168).
module AutoPipelineNoWarmUpDrain {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = false,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = true, QUIET_ODDS = 15, SETTLE_STEPS = 12
  ).*
}

/// Counterexample demo: the research queue has no bound.
module AutoPipelineNoQueueBound {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = false, USE_WARMUP_HOLD = true, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).*
}

/// Counterexample demo: a warm-up does not hold its lane (#168). A card starts
/// on that lane, and waits behind the turn of the warm-up.
module AutoPipelineNoWarmUpHold {
  import AutoPipeline(
    TRIGGER_LISTS = Set(List(), List("a"), List("b", "c"), List("d", "e"), List("e", "a")),
    LANES = 2, QMAX = 2, RETRIES = 3, TTL = 2, USE_LOCK = true,
    USE_RERUN = true, USE_CARD_DRAIN = true, USE_WARMUP_DRAIN = true,
    USE_QUEUE_BOUND = true, USE_WARMUP_HOLD = false, QUIET_ODDS = 0, SETTLE_STEPS = 12
  ).*
}

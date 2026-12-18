// -*- mode: Bluespec; -*-
/// Scenario tests for OneShotLanes.qnt. They follow
/// sidecar/src/cancel.test.ts and sidecar/src/guardedRun.test.ts. Runs are
/// numbered in the order of their requests.
module OneShotLanes_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./OneShotLanes"

  /// A reply streams, and ends with one done frame.
  run aReplyEndsWithOneDoneFrameTest =
    init
      .then(request(Reply, 1, true))
      .then(stream(1))
      .then(finish(1, true))
      .expect(runs.get(1).frames == [Pending, Stream, Done] and active.get(Reply) == 0 and lanes.get(Reply) == Set())

  /// A fourth reply while three run fails at once, and takes no slot.
  run aReplyOverTheCapFailsAtOnceTest =
    init
      .then(request(Reply, 1, true))
      .then(request(Reply, 2, true))
      .then(request(Reply, 3, true))
      .then(request(Reply, 4, true))
      .expect(refusals == 1 and active.get(Reply) == 3 and not(runs.keys().contains(4)))
      .then(finish(1, true))
      .then(request(Reply, 4, true))
      .expect(active.get(Reply) == 3 and runs.get(5).going)

  /// A third document task while two run fails at once.
  run aDocumentTaskOverTheCapFailsAtOnceTest =
    init
      .then(request(Document, 11, true))
      .then(request(Document, 12, true))
      .then(request(Document, 13, true))
      .expect(refusals == 1 and active.get(Document) == 2)

  /// A reply that gets no agent fails at once, and takes no slot.
  run aReplyWithNoAgentFailsAtOnceTest =
    init
      .then(request(Reply, 1, false))
      .expect(refusals == 1 and active.get(Reply) == 0 and runs.keys() == Set() and everyRequestAnswered)
      .then(request(Reply, 1, true))
      .expect(active.get(Reply) == 1 and runs.get(2).going)

  /// A summary has no cap.
  run aSummaryHasNoCapTest =
    init
      .then(request(Reply, 1, true))
      .then(request(Reply, 2, true))
      .then(request(Reply, 3, true))
      .then(request(Summary, 21, true))
      .expect(refusals == 0 and runs.get(4).going)

  /// A cancel of a running document task stops its frames, and its end
  /// clears the id (issue #55).
  run aCancelStopsTheFramesAndTheEndClearsTheIdTest =
    init
      .then(request(Document, 11, true))
      .then(cancel(11))
      .expect(cancelledCards == Set(11) and runs.get(1).reached)
      .then(stream(1))
      .then(finish(1, true))
      .expect(runs.get(1).frames == [Pending] and cancelledCards == Set() and noFrameAfterCancel)

  /// A cancel after the end finds no lane, and leaves no id behind.
  run aLateCancelLeavesNoIdTest =
    init
      .then(request(Reply, 1, true))
      .then(finish(1, true))
      .then(cancel(1))
      .expect(cancelledCards == Set() and seen.contains(LateCancel))

  /// A re-summarise after a cancelled summary sends its frames.
  run aResummariseAfterACancelSendsItsFramesTest =
    init
      .then(request(Summary, 21, true))
      .then(cancel(21))
      .then(finish(1, false))
      .then(request(Summary, 21, true))
      .then(finish(2, true))
      .expect(runs.get(2).frames == [Pending, Done] and endedRunAnswered)

  /// A timeout ends a run that wrote text with a done frame, and one that
  /// wrote nothing with a failed frame (`cardOutcome`).
  run aTimeoutSendsWhatTheAgentWroteTest =
    init
      .then(request(Reply, 1, true))
      .then(stream(1))
      .then(timeOut(1))
      .then(request(Document, 11, true))
      .then(timeOut(2))
      .expect(and {
        runs.get(1).frames == [Pending, Stream, Done],
        runs.get(2).frames == [Pending, Failed],
        active.get(Reply) == 0,
        active.get(Document) == 0,
      })

  /// A reply that wrote text, and a document task that a cancel reached, go
  /// on at the quiet point, and every agent hangs. A `.fail()` ends a run, so
  /// each action has its own run.
  action quietWithHungRuns =
    init
      .then(request(Reply, 1, true))
      .then(stream(1))
      .then(request(Document, 11, true))
      .then(cancel(11))
      .then(goQuiet(true))
      .expect(and {
        quiet.on,
        quiet.steps == 0,
        seen.contains(QuietRun),
        seen.contains(QuietCancelled),
      })

  run noRequestAfterTheQuietPointTest = quietWithHungRuns.then(request(Reply, 2, true).fail())
  run noCancelAfterTheQuietPointTest = quietWithHungRuns.then(cancel(1).fail())
  run noTextAfterTheQuietPointTest = quietWithHungRuns.then(stream(1).fail())
  run aHungAgentDoesNotEndByItselfTest = quietWithHungRuns.then(finish(1, true).fail())

  /// F14d, F16a, issue #55: with every agent hung, the timeouts end both
  /// runs. The reply ends with what its agent wrote, the cancelled task sends
  /// nothing more, and its id is cleared. Time passes only after that.
  run hungRunsSettleAtTheirTimeoutsTest =
    quietWithHungRuns
      .expect(and { not(canFinish(1)), canTimeOut(1), canTimeOut(2), anyTaskCanRun })
      .then(timeOut(1))
      .then(timeOut(2))
      .expect(and {
        not(anyTaskCanRun),
        settled,
        quiet.steps == 2,
        runs.get(1).frames == [Pending, Stream, Done],
        runs.get(2).frames == [Pending],
        cancelledCards == Set(),
      })
      .then((SETTLE_STEPS - 2).reps(_ => tick))
      .expect(settleDue and requestsSettleInTime and seen.contains(Ticked))

  /// An agent that does not hang can still end by itself after the quiet
  /// point, and that step counts.
  run aQuietRunEndsByItselfTest =
    init
      .then(request(Summary, 21, true))
      .then(goQuiet(false))
      .expect(canFinish(1) and canTimeOut(1))
      .then(finish(1, true))
      .expect(settled and quiet.steps == 1 and seen.contains(QuietFinished))
}

/// The counterexample instance: a cancel does not search the reply lanes,
/// so a cancelled reply streams on.
module OneShotLanesUnregistered_test {
  import OneShotLanes(
    USE_REGISTRY = false, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./OneShotLanes"

  run aCancelledReplyStreamsOnTest =
    init
      .then(request(Reply, 1, true))
      .then(cancel(1))
      .then(stream(1))
      .expect(cancelledCards == Set() and not(noFrameAfterCancel))
}

/// The counterexample instance: with no cleanup, a re-summarise after a
/// cancelled summary is silent.
module OneShotLanesNoCleanup_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = false,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./OneShotLanes"

  run aResummariseAfterACancelIsSilentTest =
    init
      .then(request(Summary, 21, true))
      .then(cancel(21))
      .then(finish(1, false))
      .then(request(Summary, 21, true))
      .then(finish(2, true))
      .expect(runs.get(2).frames == [Pending] and not(endedRunAnswered) and not(cancelledBounded))

  /// The id of a cancelled summary stays in `cancelledCards` after the quiet
  /// point, so the requests never settle.
  run aCancelledIdOutlivesTheBoundTest =
    init
      .then(request(Summary, 21, true))
      .then(cancel(21))
      .then(finish(1, false))
      .then(goQuiet(false))
      .expect(not(anyTaskCanRun))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(cancelledCards == Set(21) and not(requestsSettleInTime))
}

/// The counterexample instance: a reply that gets no agent keeps its slot,
/// and gets no frame.
module OneShotLanesUnguardedLane_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = false, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./OneShotLanes"

  run aReplyWithNoAgentKeepsItsSlotTest =
    init
      .then(request(Reply, 1, false))
      .then(request(Reply, 2, false))
      .then(request(Reply, 3, false))
      .then(request(Reply, 4, true))
      .expect(silent == 3 and refusals == 1 and active.get(Reply) == 3 and not(everyRequestAnswered))

  /// The slot of a reply that got no agent is never freed, so the requests
  /// never settle.
  run aLostSlotOutlivesTheBoundTest =
    init
      .then(request(Reply, 1, false))
      .then(goQuiet(false))
      .expect(not(anyTaskCanRun))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(active.get(Reply) == 1 and not(requestsSettleInTime))
}

/// The counterexample instance: with no task timeout, a hung reply holds its
/// slot, and a hung document task that a cancel reached holds its slot and
/// its id. Time passes until the bound.
module OneShotLanesNoTimeout_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = false, USE_SLOT_RELEASE = true, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./OneShotLanes"

  run aHungAgentHoldsItsSlotTest =
    init
      .then(request(Reply, 1, true))
      .then(request(Document, 11, true))
      .then(cancel(11))
      .then(goQuiet(true))
      .expect(not(canTimeOut(1)) and not(canTimeOut(2)) and not(anyTaskCanRun))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and {
        settleDue,
        not(requestsSettleInTime),
        active.get(Reply) == 1,
        active.get(Document) == 1,
        cancelledCards == Set(11),
      })
}

/// The counterexample instance: the `finally` does not free the slot, so a
/// reply that ended keeps it.
module OneShotLanesNoSlotRelease_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_LANE_GUARD = true, USE_CLEANUP = true,
    USE_TIMEOUT = true, USE_SLOT_RELEASE = false, USE_CAP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./OneShotLanes"

  run anEndedReplyKeepsItsSlotTest =
    init
      .then(request(Reply, 1, true))
      .then(goQuiet(true))
      .then(timeOut(1))
      .expect(not(runs.get(1).going) and active.get(Reply) == 1 and not(anyTaskCanRun))
      .then((SETTLE_STEPS - 1).reps(_ => tick))
      .expect(settleDue and not(requestsSettleInTime))
}

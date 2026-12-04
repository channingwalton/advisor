// -*- mode: Bluespec; -*-
/// Scenario tests for OneShotLanes.qnt. They follow
/// sidecar/src/cancel.test.ts and sidecar/src/guardedRun.test.ts. Runs are
/// numbered in the order of their requests.
module OneShotLanes_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_CLEANUP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).* from "./OneShotLanes"

  /// A reply streams, and ends with one done frame.
  run aReplyEndsWithOneDoneFrameTest =
    init
      .then(request(Reply, 1))
      .then(stream(1))
      .then(finish(1, true))
      .expect(runs.get(1).frames == [Pending, Stream, Done] and active.get(Reply) == 0 and lanes.get(Reply) == Set())

  /// A fourth reply while three run fails at once, and takes no slot.
  run aReplyOverTheCapFailsAtOnceTest =
    init
      .then(request(Reply, 1))
      .then(request(Reply, 2))
      .then(request(Reply, 3))
      .then(request(Reply, 4))
      .expect(refusals == 1 and active.get(Reply) == 3 and not(runs.keys().contains(4)))
      .then(finish(1, true))
      .then(request(Reply, 4))
      .expect(active.get(Reply) == 3 and runs.get(5).going)

  /// A third document task while two run fails at once.
  run aDocumentTaskOverTheCapFailsAtOnceTest =
    init
      .then(request(Document, 11))
      .then(request(Document, 12))
      .then(request(Document, 13))
      .expect(refusals == 1 and active.get(Document) == 2)

  /// A summary has no cap.
  run aSummaryHasNoCapTest =
    init
      .then(request(Reply, 1))
      .then(request(Reply, 2))
      .then(request(Reply, 3))
      .then(request(Summary, 21))
      .expect(refusals == 0 and runs.get(4).going)

  /// A cancel of a running document task stops its frames, and its end
  /// clears the id (issue #55).
  run aCancelStopsTheFramesAndTheEndClearsTheIdTest =
    init
      .then(request(Document, 11))
      .then(cancel(11))
      .expect(cancelledCards == Set(11) and runs.get(1).reached)
      .then(stream(1))
      .then(finish(1, true))
      .expect(runs.get(1).frames == [Pending] and cancelledCards == Set() and noFrameAfterCancel)

  /// A cancel after the end finds no lane, and leaves no id behind.
  run aLateCancelLeavesNoIdTest =
    init
      .then(request(Reply, 1))
      .then(finish(1, true))
      .then(cancel(1))
      .expect(cancelledCards == Set() and seen.contains(LateCancel))

  /// A re-summarise after a cancelled summary sends its frames.
  run aResummariseAfterACancelSendsItsFramesTest =
    init
      .then(request(Summary, 21))
      .then(cancel(21))
      .then(finish(1, false))
      .then(request(Summary, 21))
      .then(finish(2, true))
      .expect(runs.get(2).frames == [Pending, Done] and endedRunAnswered)
}

/// The counterexample instance: a cancel does not search the reply lanes,
/// so a cancelled reply streams on.
module OneShotLanesUnregistered_test {
  import OneShotLanes(
    USE_REGISTRY = false, USE_CLEANUP = true, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).* from "./OneShotLanes"

  run aCancelledReplyStreamsOnTest =
    init
      .then(request(Reply, 1))
      .then(cancel(1))
      .then(stream(1))
      .expect(cancelledCards == Set() and not(noFrameAfterCancel))
}

/// The counterexample instance: with no cleanup, a re-summarise after a
/// cancelled summary is silent.
module OneShotLanesNoCleanup_test {
  import OneShotLanes(
    USE_REGISTRY = true, USE_CLEANUP = false, REPLY_CAP = 3, DOCUMENT_CAP = 2,
    REPLY_IDS = Set(1, 2, 3, 4), DOCUMENT_IDS = Set(11, 12, 13), SUMMARY_IDS = Set(21),
    MAX_REQUESTS = 12).* from "./OneShotLanes"

  run aResummariseAfterACancelIsSilentTest =
    init
      .then(request(Summary, 21))
      .then(cancel(21))
      .then(finish(1, false))
      .then(request(Summary, 21))
      .then(finish(2, true))
      .expect(runs.get(2).frames == [Pending] and not(endedRunAnswered) and not(cancelledBounded))
}

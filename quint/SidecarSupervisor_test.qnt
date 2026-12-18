// -*- mode: Bluespec; -*-
/// Scenario tests for SidecarSupervisor.qnt. They follow
/// App/Tests/AdvisorTests/AwaitedCardsTests.swift and the crash, restart and
/// authentication tests in SidecarAuthenticationTests.swift.
module SidecarSupervisor_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run budgetAssumptionTest = assert(MAX_RESTARTS > 0)

  /// The crash of the current sidecar, as the OS and the main queue see it.
  action crash(g: int, healthy: bool): bool = processExits(g).then(onTermination(g, healthy))

  /// req_close_awaited_cards_count / _refused: a closed recording's request
  /// is forgotten; its card and an automatic card of its session are refused.
  run closedRecordingRefusesItsCardsTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(sendQuery)
      .expect(m.awaitedCards == List(0))
      .then(closeRecording)
      .expect(m.awaitedCards == List() and a.status.get(0) == GivenUp and not(m.acceptsAutomaticCards))
      .then(cardFrame({ gen: 1, id: 0 }))
      .expect(cardRefused and a.cardsShown.get(0) == 0)
      .then(autoCardFrame)
      .expect(autoRefused and not(autoAccepted))

  /// The next window: a question asked before Listen keeps its card (#104).
  run aQuestionBeforeListenKeepsItsCardTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(cardFrame({ gen: 1, id: 0 }))
      .then(sendSessionStart(true))
      .expect(a.status.get(0) == Answered and a.cardsShown.get(0) == 1 and m.process == Some(1))

  /// req_close_awaited_cards_stop: Stop and Close gives up the request whose
  /// card has not come; its card is refused.
  run stopGivesUpTheAwaitedRequestsTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(sendQuery)
      .then(cardFrame({ gen: 1, id: 0 }))
      .then(abandonAwaitedCards)
      .expect(m.awaitedCards == List() and a.status.get(1) == GivenUp)
      .then(cardFrame({ gen: 1, id: 1 }))
      .expect(a.cardsShown.get(0) == 1 and a.cardsShown.get(1) == 0 and cardRefused)

  /// req_lost_requests_fail_crash: a crash fails the awaited request with a card.
  run aCrashFailsTheAwaitedRequestTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(crash(1, false))
      .expect(and {
        a.status.get(0) == FailedCard,
        a.cardsShown.get(0) == 1,
        m.process == None,
        m.downAfterFailure,
        m.restartAttempts == 1,
        e.backoffs == Set(1),
      })

  /// req_lost_requests_fail_stop / _order: a stop fails the requests in send order.
  run aStopFailsTheRequestsInSendOrderTest =
    init
      .then(start(true))
      .then(sendQuery).then(sendQuery).then(sendQuery)
      .then(stop)
      .expect(a.failBatches == List(List(0, 1, 2)) and m.process == None and not(m.lastSessionId))

  /// req_lost_requests_fail_auth: Listen after an authentication change
  /// replaces the sidecar and fails the question asked before.
  run anAuthenticationChangeFailsTheAwaitedRequestTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(changeAuth)
      .then(sendSessionStart(true))
      .expect(and {
        a.status.get(0) == FailedCard,
        m.process == Some(3),
        m.spawnedAuth == 1,
        a.knowsSession,
        authReplaced,
      })

  /// req_lost_requests_fail_queryAfterACrash: no sidecar runs, so the query
  /// is not sent and shows a failed card at once.
  run aQueryWhileDownFailsAtOnceTest =
    init
      .then(start(true))
      .then(crash(1, false))
      .then(sendQuery)
      .expect(and {
        m.awaitedCards == List(),
        a.status.get(0) == FailedCard,
        a.cardsShown.get(0) == 1,
        notSentFailed,
      })

  /// req_sidecar_crash_failsInFlightCardsAndReplaysTheSessionOnRestart.
  run aRestartReplaysTheSessionTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(crash(1, false))
      .then(onBackoff(1, true))
      .expect(m.process == Some(2) and a.knowsSession and m.lastSessionId)

  /// req_sidecar_crash_exhaustsTheRestartBudgetInACrashLoop (2 restarts here).
  run aCrashLoopExhaustsTheBudgetTest =
    init
      .then(start(true))
      .then(crash(1, false)).then(onBackoff(1, true))
      .then(crash(2, false)).then(onBackoff(2, true))
      .then(crash(3, false))
      .expect(and {
        exhausted,
        m.restartAttempts == 2,
        m.process == None,
        e.backoffs == Set(),
        m.downAfterFailure,
      })

  /// req_sidecar_crash_resumeAfterTheLastRestartStartsTheSidecarAgain.
  run resumeAfterTheLastRestartStartsTheSidecarTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(crash(1, false)).then(onBackoff(1, true))
      .then(crash(2, false)).then(onBackoff(2, true))
      .then(crash(3, false))
      .expect(exhausted)
      .then(restartIfDown(true))
      .expect(m.process == Some(4) and m.restartAttempts == 0 and a.knowsSession)
      .then(crash(4, false))
      .expect(m.restartAttempts == 1)

  /// req_sidecar_crash_resumeStartsNoSidecarWhenOneRunsOrNoSessionIsLive.
  run resumeStartsNoSidecarWithoutADownSessionTest =
    init
      .then(restartIfDown(true))
      .expect(m.generation == 0)
      .then(start(true))
      .then(sendSessionStart(true))
      .then(restartIfDown(true))
      .expect(m.generation == 1)
      .then(stop)
      .then(restartIfDown(true))
      .expect(m.process == None and m.generation == 2)

  /// req_sidecar_crash_aHealthyRunResetsTheBudget.
  run aHealthyRunResetsTheBudgetTest =
    init
      .then(start(true))
      .then(crash(1, false)).then(onBackoff(1, true))
      .then(crash(2, false))
      .expect(m.restartAttempts == 2)
      .then(onBackoff(2, true))
      .then(crash(3, true))
      .expect(m.restartAttempts == 1 and healthyReset)

  /// req_sidecar_auth_generation_ignoresReplacedProcessCallbacksAndPendingRetries:
  /// a session start during the backoff replaces the sidecar, and the
  /// scheduled restart then does nothing.
  run aSessionStartMakesTheScheduledRestartStaleTest =
    init
      .then(start(true))
      .then(crash(1, false))
      .then(sendSessionStart(true))
      .expect(m.process == Some(3))
      .then(onBackoff(1, true))
      .expect(m.generation == 3 and m.process == Some(3) and staleCallback)
      .expect(a.staleCall and m == a.before and staleCallbackChangesNothing)

  /// A spawn that fails at Listen is retried on the backoff, which sends the
  /// session (req_notes_after_restart_aFailedSpawnAtListenSendsTheNotesTypedBefore).
  run aFailedSpawnIsRetriedWithTheSessionTest =
    init
      .then(sendSessionStart(false))
      .expect(m.process == None and e.spawnFailures == Set(2))
      .then(onSpawnFailure(2))
      .expect(m.restartAttempts == 1 and e.backoffs == Set(2))
      .then(onBackoff(2, true))
      .expect(m.process == Some(3) and a.knowsSession)

  /// No session is replayed after the session ends (req_notes_after_restart_noneAfterTheSessionEnds).
  run noSessionAfterTheSessionEndsTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(sendSessionEnd)
      .expect(sessionEndSent and not(a.knowsSession) and noSessionAfterItEnds)
      .then(crash(1, false)).then(onBackoff(1, true))
      .expect(m.process == Some(2) and not(a.knowsSession) and not(m.lastSessionId))

  /// After the quiet point, the user and the outside world do nothing more.
  /// A `.fail()` ends a run, so each action has its own run.
  action quietWithRequest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(sendQuery)
      .then(goQuiet(false))
      .expect(and { a.quiet, a.quietSteps == 0, a.waitingAtQuiet == Set(0), a.backlog == 2 })

  run noQueryAfterTheQuietPointTest = quietWithRequest.then(sendQuery.fail())
  run noStopAfterTheQuietPointTest = quietWithRequest.then(stop.fail())
  run noCloseAfterTheQuietPointTest = quietWithRequest.then(closeRecording.fail())
  run noStopAndCloseAfterTheQuietPointTest = quietWithRequest.then(abandonAwaitedCards.fail())
  run noSessionStartAfterTheQuietPointTest = quietWithRequest.then(sendSessionStart(true).fail())
  run noSessionEndAfterTheQuietPointTest = quietWithRequest.then(sendSessionEnd.fail())
  run noResumeAfterTheQuietPointTest = quietWithRequest.then(restartIfDown(true).fail())
  run noAuthChangeAfterTheQuietPointTest = quietWithRequest.then(changeAuth.fail())
  run noCrashAfterTheQuietPointTest = quietWithRequest.then(processExits(1).fail())
  run noAutomaticCardAfterTheQuietPointTest = quietWithRequest.then(autoCardFrame.fail())
  run noMessageAfterTheQuietPointTest = quietWithRequest.then(sendMessage.fail())
  run noIgnoredCloseAfterTheQuietPointTest = quietWithRequest.then(processIgnoresClose(1).fail())
  run noTickWhileACardCanComeTest = quietWithRequest.then(tick.fail())

  /// The assumption: the running sidecar answers the request that waits at
  /// the quiet point, and ends its card. Then nothing can run, and time passes.
  run aWaitingRequestIsAnsweredAfterTheQuietPointTest =
    quietWithRequest
      .then(cardFrame({ gen: 1, id: 0 }))
      .expect(m.researching == Set(0) and anyTaskCanRun(world))
      .then(cardEnds({ gen: 1, id: 0 }))
      .expect(not(anyTaskCanRun(world)))
      .then(tick)
      .expect(and {
        a.status.get(0) == Answered,
        waitingIds == Set(),
        m.researching == Set(),
        supervisorSettled(world),
        a.quietSteps == 3,
      })

  /// req_lost_requests_fail_crash, req_sidecar_crash: a crash before the
  /// quiet point fails the request when its handler runs, and the backoff
  /// starts a sidecar that gets the session.
  run aCrashBeforeTheQuietPointSettlesTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(sendQuery)
      .then(processExits(1))
      .then(goQuiet(false))
      // The termination handler, and the request: its card, then the end of the card.
      .expect(a.seen.contains(QuietDown) and a.backlog == 3)
      .expect(not(canCardFrame(world, { gen: 1, id: 0 })))
      .then(onTermination(1, false))
      .expect(a.status.get(0) == FailedCard)
      // After the quiet point, the spawn succeeds unless the run is broken.
      .then(onBackoff(1, false))
      .then(tick)
      .expect(and {
        running(world),
        a.knowsSession,
        waitingIds == Set(),
        supervisorSettled(world),
        a.quietSteps == 3,
      })

  /// req_sidecar_crash_exhaustsTheRestartBudgetInACrashLoop: a sidecar that
  /// cannot start spends the budget: a backoff and a failed spawn for each
  /// attempt. Then the status says to press Stop, then Resume.
  run aBrokenSpawnSpendsTheBudgetAfterTheQuietPointTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(goQuiet(true))
      .then(onTermination(1, false))
      .then(onBackoff(1, true))
      .expect(m.process == None and e.spawnFailures == Set(2))
      .then(onSpawnFailure(2))
      .then(onBackoff(2, true))
      .then(onSpawnFailure(3))
      .expect(and {
        a.restartsSpent,
        m.restartAttempts == MAX_RESTARTS,
        supervisorSettled(world),
        a.quietSteps == 1 + 2 * MAX_RESTARTS,
        not(anyTaskCanRun(world)),
      })

  /// A stale callback that waits at the quiet point takes one step, which
  /// the bound adds, and changes nothing.
  run aStaleCallbackTakesOneStepTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(changeAuth)
      .then(sendSessionStart(true))
      .expect(m.process == Some(3) and e.terminations == Set(1))
      .then(goQuiet(false))
      .expect(a.backlog == 1 and not(a.seen.contains(QuietDown)))
      .then(onTermination(1, false))
      .expect(staleCallback and running(world) and supervisorSettled(world))

  /// The backlog: each request that waits at the quiet point takes two
  /// steps, its card and then the end of the card, so the bound grows with
  /// them and does not depend on MAX_REQUEST.
  run theCardsOfTheRunningSidecarAreInTheBacklogTest =
    init
      .then(start(true))
      .then((MAX_REQUEST + 1).reps(_ => sendQuery))
      .then(goQuiet(false))
      .expect(a.backlog == 2 * (MAX_REQUEST + 1))
      .then(cardFrame({ gen: 1, id: 0 }))
      .then(cardFrame({ gen: 1, id: 1 }))
      .then(cardFrame({ gen: 1, id: 2 }))
      .then(cardFrame({ gen: 1, id: 3 }))
      .then(cardFrame({ gen: 1, id: 4 }))
      .expect(waitingIds == Set() and m.researching == Set(0, 1, 2, 3, 4))
      .then(cardEnds({ gen: 1, id: 0 }))
      .then(cardEnds({ gen: 1, id: 1 }))
      .then(cardEnds({ gen: 1, id: 2 }))
      .then(cardEnds({ gen: 1, id: 3 }))
      .then(cardEnds({ gen: 1, id: 4 }))
      .expect(and { m.researching == Set(), a.quietSteps == a.backlog, not(anyTaskCanRun(world)) })
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { settleDue, requestsSettleInTime, cardsSettleInTime, supervisorSettlesInTime })

  /// The stop contract: a sidecar that a session start replaced leaves when
  /// its stdin closes. Its termination handler is stale, and its exit timer
  /// finds it gone.
  run aDiscardedSidecarLeavesAfterItsStdinClosesTest =
    init
      .then(start(true))
      .then(changeAuth)
      .then(sendSessionStart(true))
      .expect(and {
        m.process == Some(3),
        e.stdinClosed == Set(1),
        e.exitTimers == Set(1),
        discarded(world) == Set(1),
      })
      .then(processLeaves(1))
      .expect(discardedLeft and e.terminations == Set(1) and discarded(world) == Set())
      .then(onTermination(1, false))
      .expect(staleCallback and a.staleCall and m == a.before)
      .then(onExitTimer(1))
      .expect(and { not(backstopTerminated), supervisorSettled(world), running(world) })

  /// The exit timer terminates a sidecar that ignores the close of its stdin.
  run theExitTimerTerminatesASidecarThatIgnoresTheCloseTest =
    init
      .then(start(true))
      .then(processIgnoresClose(1))
      .then(stop)
      .expect(and { closeIgnored, not(canLeave(world, 1)), e.exitTimers == Set(1), discarded(world) == Set(1) })
      .then(onExitTimer(1))
      .expect(and { backstopTerminated, discarded(world) == Set(), e.terminations == Set(1) })
      .then(onTermination(1, false))
      .expect(and { staleCallback, m.process == None, noSpawnAfterAStop, supervisorSettled(world) })

  /// After the quiet point, a discarded sidecar still leaves, and the
  /// backlog counts its two steps and its exit timer.
  run aDiscardedSidecarLeavesAfterTheQuietPointTest =
    init
      .then(start(true))
      .then(changeAuth)
      .then(sendSessionStart(true))
      .then(goQuiet(false))
      .expect(a.backlog == 3 and a.discardedAtQuiet == Set(1))
      .then(processLeaves(1))
      .then(onTermination(1, false))
      .then(onExitTimer(1))
      .expect(and {
        discarded(world) == Set(),
        supervisorSettled(world),
        not(anyTaskCanRun(world)),
        a.quietSteps == a.backlog,
      })

  /// The decision for #171: a restart in a live session reads the
  /// authentication setting again, so it can apply a new setting before the
  /// next session. The next session start then keeps that sidecar.
  run aRestartCanApplyANewAuthenticationTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(changeAuth)
      .expect(m.spawnedAuth == 0 and a.expectedAuth == 0 and liveSidecarUsesItsAuth)
      .then(crash(1, false))
      .then(onBackoff(1, true))
      .expect(and { m.process == Some(2), m.spawnedAuth == 1, a.expectedAuth == 1, authAtRestart })
      .then(sendSessionEnd)
      .then(sendSessionStart(true))
      .expect(and { m.process == Some(2), not(authReplaced), liveSidecarUsesItsAuth })

  /// The restart budget resets at a session start that replaces the
  /// sidecar, and not at one that keeps it.
  run aSessionStartResetsTheBudgetOnlyWhenItReplacesTheSidecarTest =
    init
      .then(start(true))
      .then(crash(1, false))
      .then(onBackoff(1, true))
      .expect(m.process == Some(2) and m.restartAttempts == 1)
      .then(sendSessionStart(true))
      .expect(m.process == Some(2) and m.restartAttempts == 1 and not(budgetResetByReplacement))
      .then(crash(2, false))
      .expect(m.restartAttempts == 2)
      .then(sendSessionEnd)
      .then(sendSessionStart(true))
      .expect(and {
        m.process == Some(4),
        m.restartAttempts == 0,
        budgetResetByReplacement,
        budgetResetsForAReason,
      })

  /// req_sidecar_crash (#150): after a crash, a dropped message keeps the
  /// crash status. After a stop, a dropped message shows its own status.
  run aDroppedMessageKeepsTheCrashStatusTest =
    init
      .then(start(true))
      .then(crash(1, false))
      .expect(m.status == CrashStatus and a.crashHeld)
      .then(sendMessage)
      .expect(and { dropKeptCrashStatus, not(messageDropped), m.status == CrashStatus })
      .then(onBackoff(1, true))
      .expect(not(a.crashHeld) and m.status == CrashStatus)
      .then(stop)
      .then(sendMessage)
      .expect(messageDropped and m.status == DroppedStatus)

  /// A write that fails after the crash keeps the crash status: the process
  /// is gone when its task runs.
  run aWriteThatFailsAfterTheCrashKeepsTheCrashStatusTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(sendMessage)
      .expect(e.writeFailures == Set({ gen: 1, id: 0 }))
      .then(onTermination(1, false))
      .then(onWriteFailure({ gen: 1, id: 0 }))
      .expect(and { writeFailureKeptCrashStatus, not(writeFailed), m.status == CrashStatus, crashStatusStays })

  /// A write that fails before the termination handler runs shows its
  /// status, and the crash replaces it.
  run aWriteThatFailsBeforeTheCrashIsHandledShowsTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(sendMessage)
      .then(onWriteFailure({ gen: 1, id: 0 }))
      .expect(writeFailed and m.status == WriteFailedStatus)
      .then(onTermination(1, false))
      .expect(m.status == CrashStatus)

  /// req_sidecar_crash (#49): a crash fails the cards that research, the
  /// answer to a question and an automatic card.
  run aCrashFailsTheCardsThatResearchTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(sendQuery)
      .then(cardFrame({ gen: 1, id: 0 }))
      .then(autoCardFrame)
      .expect(m.researching == Set(0, MAX_REQUEST + 1) and a.cardGen.get(MAX_REQUEST + 1) == 1)
      .then(crash(1, false))
      .expect(and { m.researching == Set(), researchFailedAtCrash, noCardOnAGoneSidecar })

  /// A session start that replaces the sidecar fails the cards that research.
  run aReplacementFailsTheCardsThatResearchTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(autoCardFrame)
      .then(changeAuth)
      .then(sendSessionStart(true))
      .expect(and { m.researching == Set(), researchFailedAtReplacement, m.process == Some(3) })

  /// Output that the app read before the crash comes after the termination
  /// handler: an automatic card, and the card of a request that failed.
  run aFrameAfterTheCrashIsDroppedTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(sendQuery)
      .then(crash(1, false))
      .then(autoCardFrame)
      .then(cardFrame({ gen: 1, id: 0 }))
      .expect(lateFrame and not(autoAccepted) and m.researching == Set() and a.status.get(0) == FailedCard)

  /// A card ends with its terminal frame. After Stop and Close, its frame
  /// changes nothing.
  run aCardEndsWithItsTerminalFrameTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(autoCardFrame)
      .then(autoCardFrame)
      .then(cardEnds({ gen: 1, id: MAX_REQUEST + 1 }))
      .expect(cardEnded and m.researching == Set(MAX_REQUEST + 2))
      .then(abandonAwaitedCards)
      .expect(cardsCancelled and m.researching == Set())
      .then(cardEnds({ gen: 1, id: MAX_REQUEST + 2 }))
      .expect(m.researching == Set() and e.sidecarCards == Set())

  /// A stop leaves the cards that research: the app exits after it.
  run aStopLeavesTheCardsThatResearchTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(autoCardFrame)
      .then(stop)
      .expect(and {
        cardLeftAtStop,
        m.researching == Set(MAX_REQUEST + 1),
        a.leftAtStop == Set(MAX_REQUEST + 1),
        noCardOnAGoneSidecar,
      })
}

/// Each liveness counterexample: time passes until the bound. Without the
/// failure at a crash, the request of the crashed sidecar never settles:
/// the restarted sidecar never got it.
module SidecarSupervisorNoFailOnExit_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = false, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aRequestOfACrashedSidecarNeverSettlesTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(processExits(1))
      .then(goQuiet(false))
      .then(onTermination(1, false))
      .expect(m.awaitedCards == List(0) and m.process == None)
      .then(onBackoff(1, true))
      .expect(running(world) and not(canCardFrame(world, { gen: 1, id: 0 })))
      .then((SETTLE_STEPS + 3).reps(_ => tick))
      .expect(not(requestsSettleInTime) and supervisorSettlesInTime)
}

/// Without the failure at a stop or a replacement, the request of the
/// discarded sidecar never settles.
module SidecarSupervisorNoFailOnDiscard_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = false, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  /// Listen after an authentication change: the new sidecar never got the
  /// question, and the old one's card is dropped.
  run aRequestOfAReplacedSidecarNeverSettlesTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(changeAuth)
      .then(sendSessionStart(true))
      .expect(m.awaitedCards == List(0) and m.process == Some(3))
      .then(goQuiet(false))
      // The discarded sidecar leaves: the exit timer, the exit and its handler.
      .expect(a.backlog == 5)
      .then(processLeaves(1))
      .then(onTermination(1, false))
      .then(onExitTimer(1))
      .expect(not(anyTaskCanRun(world)))
      .then((SETTLE_STEPS + 2).reps(_ => tick))
      .expect(not(requestsSettleInTime) and supervisorSettlesInTime)

  run aRequestAtTheStopNeverSettlesTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(stop)
      .expect(m.awaitedCards == List(0) and m.process == None)
      .then(goQuiet(false))
      .then(processLeaves(1))
      .then(onTermination(1, false))
      .then(onExitTimer(1))
      .then((SETTLE_STEPS + 2).reps(_ => tick))
      .expect(not(requestsSettleInTime) and supervisorSettlesInTime)
}

/// Without the failed card of an unsent request (the code before #161), a
/// query in the backoff is lost: it gets no card.
module SidecarSupervisorNoFailUnsent_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = false,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aQueryWhileDownIsLostTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(onTermination(1, false))
      .then(sendQuery)
      .expect(and { m.awaitedCards == List(), a.status.get(0) == Waiting, a.cardsShown.get(0) == 0 })
      .then(goQuiet(false))
      .then(onBackoff(1, true))
      .then((SETTLE_STEPS + 2).reps(_ => tick))
      .expect(and { not(requestsSettleInTime), supervisorSettlesInTime, running(world) })
}

/// Without the spawn-failure task (the code before #63), a launch whose
/// spawn fails leaves the sidecar down, with no restart.
module SidecarSupervisorNoSpawnRetry_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = false, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aFailedSpawnIsNotRetriedTest =
    init
      .then(start(false))
      .expect(m.process == None and e.spawnFailures == Set())
      .then(goQuiet(false))
      .expect(a.seen.contains(QuietDown) and not(anyTaskCanRun(world)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(supervisorSettlesInTime))
}

/// Without the backoff timer, a crash leaves the sidecar down with its
/// budget unspent.
module SidecarSupervisorNoBackoff_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = false, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aCrashIsNotRestartedTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(goQuiet(false))
      .then(onTermination(1, false))
      .expect(and { m.downAfterFailure, m.restartAttempts == 1, e.backoffs == Set(), not(anyTaskCanRun(world)) })
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(supervisorSettlesInTime))
}

/// Without the restart budget, a sidecar that cannot start is restarted
/// with no end.
module SidecarSupervisorNoBudget_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = false,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aBrokenSpawnIsRestartedWithNoEndTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(goQuiet(true))
      .then(onTermination(1, false))
      .then(SETTLE_STEPS.reps(i => onBackoff(1 + i, true).then(onSpawnFailure(2 + i))))
      .expect(and { anyTaskCanRun(world), m.restartAttempts > MAX_RESTARTS, not(supervisorSettlesInTime) })
}

/// The assumption: a running sidecar that sends no card holds its request,
/// because the app has no timeout of its own.
module SidecarSupervisorSilent_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = false,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aSilentSidecarHoldsTheRequestTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(goQuiet(false))
      .expect(not(canCardFrame(world, { gen: 1, id: 0 })) and not(anyTaskCanRun(world)))
      .then((SETTLE_STEPS + 2).reps(_ => tick))
      .expect(and { not(requestsSettleInTime), supervisorSettlesInTime, running(world) })
}

/// Without the generation checks, a callback of an old generation changes
/// the manager.
module SidecarSupervisorNoGeneration_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = false, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  action crash(g: int, healthy: bool): bool = processExits(g).then(onTermination(g, healthy))

  /// The backoff timer of a crash before the stop starts a sidecar after it.
  run aStaleBackoffStartsASidecarAfterAStopTest =
    init
      .then(start(true))
      .then(crash(1, false))
      .then(stop)
      .expect(not(a.wanted) and e.backoffs == Set(1))
      .then(onBackoff(1, true))
      .expect(and {
        m.process == Some(3),
        a.staleCall,
        not(noSpawnAfterAStop),
        not(staleCallbackChangesNothing),
      })

  /// The termination handler of a replaced sidecar clears the new one.
  run aStaleTerminationClearsTheNewSidecarTest =
    init
      .then(start(true))
      .then(processExits(1))
      .then(changeAuth)
      .then(sendSessionStart(true))
      .expect(m.process == Some(3))
      .then(onTermination(1, false))
      .expect(and { m.process == None, a.staleCall, not(staleCallbackChangesNothing) })
}

/// Without the exit timer, a discarded sidecar that ignores the close of
/// its stdin runs for ever.
module SidecarSupervisorNoExitBackstop_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = false, USE_FAIL_RESEARCHING = true,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aSidecarThatIgnoresTheCloseRunsForEverTest =
    init
      .then(start(true))
      .then(processIgnoresClose(1))
      .then(stop)
      .expect(e.exitTimers == Set() and discarded(world) == Set(1))
      .then(goQuiet(false))
      .expect(a.backlog == 2 and not(anyTaskCanRun(world)))
      .then((SETTLE_STEPS + 2).reps(_ => tick))
      .expect(and { not(discardedLeaveInTime), supervisorSettlesInTime })
}

/// Without `failResearchingCards`, a card of a crashed sidecar researches
/// for ever (#49).
module SidecarSupervisorNoFailResearching_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true,
    USE_GENERATION = true, USE_EXIT_BACKSTOP = true, USE_FAIL_RESEARCHING = false,
    USE_PROCESS_CHECK = true, SIDECAR_ANSWERS = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aCardOfACrashedSidecarResearchesForEverTest =
    init
      .then(start(true))
      .then(sendSessionStart(true))
      .then(autoCardFrame)
      .then(processExits(1))
      .then(onTermination(1, false))
      .expect(m.researching == Set(MAX_REQUEST + 1) and m.process == None and not(noCardOnAGoneSidecar))
      .then(goQuiet(false))
      .then(onBackoff(1, true))
      .expect(running(world) and not(canCardEnd(world, { gen: 1, id: MAX_REQUEST + 1 })))
      .then((SETTLE_STEPS + 2).reps(_ => tick))
      .expect(and { not(cardsSettleInTime), supervisorSettlesInTime })
}

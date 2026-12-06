// -*- mode: Bluespec; -*-
/// Scenario tests for SidecarSupervisor.qnt. They follow
/// App/Tests/AdvisorTests/AwaitedCardsTests.swift and the crash, restart and
/// authentication tests in SidecarAuthenticationTests.swift.
module SidecarSupervisor_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
      .expect(and { a.quiet, a.quietSteps == 0, a.waitingAtQuiet == Set(0), a.backlog == 0 })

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
  run noTickWhileACardCanComeTest = quietWithRequest.then(tick.fail())

  /// The assumption: the running sidecar answers the request that waits at
  /// the quiet point. Then nothing can run, and time passes.
  run aWaitingRequestIsAnsweredAfterTheQuietPointTest =
    quietWithRequest
      .then(cardFrame({ gen: 1, id: 0 }))
      .expect(not(anyTaskCanRun(world)))
      .then(tick)
      .expect(and {
        a.status.get(0) == Answered,
        waitingIds == Set(),
        supervisorSettled(world),
        a.quietSteps == 2,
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
      .expect(a.seen.contains(QuietDown) and a.backlog == 1)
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

  /// The bound: a running sidecar with MAX_REQUEST + 1 waiting requests
  /// needs that many cards, so SETTLE_STEPS is 5, not 4.
  run theCardsOfTheRunningSidecarFillTheBoundTest =
    init
      .then(start(true))
      .then((MAX_REQUEST + 1).reps(_ => sendQuery))
      .then(goQuiet(false))
      .then(cardFrame({ gen: 1, id: 0 }))
      .then(cardFrame({ gen: 1, id: 1 }))
      .then(cardFrame({ gen: 1, id: 2 }))
      .then(cardFrame({ gen: 1, id: 3 }))
      .expect(waitingIds == Set(4) and a.quietSteps == 4)
      .then(cardFrame({ gen: 1, id: 4 }))
      .expect(and { waitingIds == Set(), a.quietSteps == SETTLE_STEPS, requestsSettleInTime })
}

/// Each liveness counterexample: time passes until the bound. Without the
/// failure at a crash, the request of the crashed sidecar never settles:
/// the restarted sidecar never got it.
module SidecarSupervisorNoFailOnExit_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = false, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(requestsSettleInTime) and supervisorSettlesInTime)
}

/// Without the failure at a stop or a replacement, the request of the
/// discarded sidecar never settles.
module SidecarSupervisorNoFailOnDiscard_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = false, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
      .expect(not(anyTaskCanRun(world)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(requestsSettleInTime) and supervisorSettlesInTime)

  run aRequestAtTheStopNeverSettlesTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(stop)
      .expect(m.awaitedCards == List(0) and m.process == None)
      .then(goQuiet(false))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(not(requestsSettleInTime) and supervisorSettlesInTime)
}

/// Without the failed card of an unsent request (the code before #161), a
/// query in the backoff is lost: it gets no card.
module SidecarSupervisorNoFailUnsent_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = false,
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { not(requestsSettleInTime), supervisorSettlesInTime, running(world) })
}

/// Without the spawn-failure task (the code before #63), a launch whose
/// spawn fails leaves the sidecar down, with no restart.
module SidecarSupervisorNoSpawnRetry_test {
  import SidecarSupervisor(
    MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12,
    USE_FAIL_ON_EXIT = true, USE_FAIL_ON_DISCARD = true, USE_FAIL_UNSENT = true,
    USE_SPAWN_RETRY = false, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
    USE_SPAWN_RETRY = true, USE_BACKOFF = false, USE_BUDGET = true, SIDECAR_ANSWERS = true,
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
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = false, SIDECAR_ANSWERS = true,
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
    USE_SPAWN_RETRY = true, USE_BACKOFF = true, USE_BUDGET = true, SIDECAR_ANSWERS = false,
    QUIET_ODDS = 0, SETTLE_STEPS = 5).* from "./SidecarSupervisor"

  run aSilentSidecarHoldsTheRequestTest =
    init
      .then(start(true))
      .then(sendQuery)
      .then(goQuiet(false))
      .expect(not(canCardFrame(world, { gen: 1, id: 0 })) and not(anyTaskCanRun(world)))
      .then(SETTLE_STEPS.reps(_ => tick))
      .expect(and { not(requestsSettleInTime), supervisorSettlesInTime, running(world) })
}

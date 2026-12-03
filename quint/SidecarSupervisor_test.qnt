// -*- mode: Bluespec; -*-
/// Scenario tests for SidecarSupervisor.qnt. They follow
/// App/Tests/AdvisorTests/AwaitedCardsTests.swift and the crash, restart and
/// authentication tests in SidecarAuthenticationTests.swift.
module SidecarSupervisor_test {
  import SidecarSupervisor(MAX_RESTARTS = 2, MAX_REQUEST = 4, MAX_GENERATION = 12).* from "./SidecarSupervisor"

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
}

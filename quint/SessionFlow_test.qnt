// -*- mode: Bluespec; -*-
/// Scenario tests for SessionFlow.qnt: what a user does in one window, step by
/// step, with each message between the app and the sidecar. Questions and
/// cards are numbered in their order.
module SessionFlow_test {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = true).* from "./SessionFlow"

  def card(id: int): Card = app.cards.get(id)

  /// The run of card `id` in the sidecar.
  def runOf(id: int): Run = {
    val wireId = if (app.cards.keys().contains(id)) card(id).runId else id
    side.runs.filter(r => r.card == wireId).getOnlyElement()
  }

  /// The rules of the spec, at the end of a scenario.
  def rulesHold: bool = and {
    nothingWaitsForEver, noCardOnAGoneSidecar, everyAskShows, answersOnOwnCard, noAnswerLost,
    noCardOfAnotherWindow, questionSeesItsSession, closeStopsCards,
  }

  /// Listen, then a question, whose card comes and gets its answer.
  run answeredCard =
    init
      .then(listen).then(sidecarReceives)
      .expect(app.capture == Listening and side.session == 1)
      .then(ask)
      .expect(app.awaited == Set(1))
      .then(sidecarReceives).then(appReceives)
      .expect(app.awaited == Set() and card(1).state == Researching)
      .then(stream(runOf(1))).then(appReceives)
      .then(endRun(runOf(1), true)).then(appReceives)
      .expect(card(1).state == ADone and card(1).settled == [1])

  /// A session from Listen to Resume: a question, its card, a follow-up in the
  /// card, then Stop and Resume, and another question in the same session.
  run aSessionFromListenToResumeTest =
    answeredCard
      .then(followUp(1))
      .expect(card(1).replying and card(1).thread == [1, 2] and card(1).settled == [1])
      .then(sidecarReceives).then(appReceives)
      .then(stream(runOf(1))).then(appReceives)
      .then(endRun(runOf(1), true)).then(appReceives)
      .expect(card(1).state == ADone and card(1).settled == [1, 2] and not(card(1).replying))
      .then(stop)
      .expect(app.capture == Stopped and app.session == 1 and toSidecar == List())
      .then(resume)
      .expect(app.capture == Listening and app.session == 1 and toSidecar == List())
      .then(ask).then(sidecarReceives).then(appReceives)
      .then(endRun(runOf(2), true)).then(appReceives)
      .expect(card(1).settled == [1, 2] and card(2).settled == [3] and not(anyReactionCanRun) and rulesHold)

  /// Stop pauses the capture only: the answer to a follow-up still comes.
  run aFollowUpIsAnsweredWhileStoppedTest =
    answeredCard
      .then(followUp(1))
      .then(stop)
      .then(sidecarReceives).then(appReceives)
      .then(endRun(runOf(1), true)).then(appReceives)
      .expect(app.capture == Stopped and card(1).settled == [1, 2] and rulesHold)

  /// The sidecar crashes during a follow-up, while the session is stopped. The
  /// first answer stands, and Resume gives the session to a new sidecar.
  run aCrashDuringAFollowUpKeepsTheAnswerTest =
    answeredCard
      .then(followUp(1)).then(sidecarReceives).then(appReceives)
      .then(stop)
      .then(crash).then(seeCrash)
      .expect(card(1).state == ADone and card(1).thread == [1] and not(app.up) and rulesHold)
      .then(resume)
      .expect(app.up and toSidecar == [SessionStart(1)])
      .then(followUp(1)).then(sidecarReceives).then(sidecarReceives).then(appReceives)
      .then(endRun(runOf(1), true)).then(appReceives)
      .expect(card(1).settled == [1, 3] and side.session == 1 and rulesHold)

  /// A question that the sidecar had not answered at a crash shows as failed.
  run aCrashFailsAQuestionThatWaitsTest =
    init
      .then(listen).then(ask)
      .then(crash).then(seeCrash)
      .expect(app.awaited == Set() and card(-1).state == AFailed and rulesHold)
      .then(restart)
      .expect(toSidecar == [SessionStart(1)])

  /// A stream frame that the app read before the crash comes after it.
  run aFrameAfterTheCrashIsDroppedTest =
    init
      .then(listen).then(ask).then(sidecarReceives).then(sidecarReceives).then(appReceives)
      .then(stream(runOf(1)))
      .then(crash).then(seeCrash)
      .then(appReceives)
      .expect(card(1).state == AFailed and toApp == List() and rulesHold)

  /// "Stop and Close" while a question waits: its card comes late, in the next
  /// window, which refuses it and cancels it.
  run aLateCardIsRefusedInTheNextWindowTest =
    init
      .then(listen).then(ask).then(sidecarReceives).then(sidecarReceives)
      .then(stopAndClose).then(finishClose)
      .then(appReceives)
      .expect(app.cards == Map() and toSidecar == [SessionEnd, Cancel(1)])
      .then(sidecarReceives).then(sidecarReceives)
      .then(endRun(runOf(1), true))
      .then(appReceives)
      .expect(app.cards == Map() and side.cancelledCards == Set() and not(anyReactionCanRun) and rulesHold)

  /// "Skip this card" ends as cancelled when no answer is there.
  run aSkippedCardIsCancelledTest =
    init
      .then(listen).then(ask).then(sidecarReceives).then(sidecarReceives).then(appReceives)
      .then(skip(1)).then(sidecarReceives)
      .then(endRun(runOf(1), true)).then(appReceives)
      .expect(card(1).state == ACancelled and not(anyReactionCanRun) and rulesHold)

  /// No second follow-up while a card answers one.
  run aBusyCardTakesNoFollowUpTest =
    answeredCard
      .then(followUp(1))
      .expect(not(canFollowUp(1)))

  run skipWhileAnswerInFlight =
    init.then(ask).then(sidecarReceives).then(appReceives)
      .then(endRun(runOf(1), true)).then(skip(1)).then(appReceives)
      .then(followUp(1)).then(sidecarReceives).then(sidecarReceives)

  run lateSkipCannotUnlockTheNextReplyTest =
    skipWhileAnswerInFlight.then(appReceives)
      .expect(card(1).replying and not(canFollowUp(1)) and card(1).thread == [1, 2])
      .then(appReceives).then(endRun(side.runs.getOnlyElement(), true)).then(appReceives)
      .expect(card(1).settled == [1, 2] and canFollowUp(1) and rulesHold)

  run lateSkipCannotUndoCloseTest =
    skipWhileAnswerInFlight.then(stopAndClose)
      .then(appReceives).then(appReceives)
      .expect(closeStopsCards and card(1).thread == [1])
      .then(sidecarReceives)
      .expect(side.cancelledCards.contains(side.runs.getOnlyElement().card))
      .then(appReceives).then(endRun(side.runs.getOnlyElement(), true))
      .expect(toApp == List() and rulesHold)

  run deleteCancelsTheReplyTest =
    skipWhileAnswerInFlight.then(delete(1)).then(sidecarReceives)
      .expect(side.cancelledCards.contains(side.runs.getOnlyElement().card))
      .then(endRun(side.runs.getOnlyElement(), true))
      .then(appReceives).then(appReceives).then(appReceives)
      .expect(app.cards == Map() and toApp == List() and rulesHold)
}

/// Without a fresh id for the follow-up, the follow-up ends in the app
/// when the `cancelled` frame of the skip comes, but goes on in the sidecar.
module SessionFlowNoReplyId_test {
  import SessionFlow(
    MAX_QUESTIONS = 5, MAX_CRASHES = 2, MAX_WINDOWS = 3, QUERY_CAP = 2, REPLY_CAP = 2,
    USE_TIMEOUT = true, USE_REQUEST_CHECK = true, USE_FAIL_AWAITED = true,
    USE_FAIL_RESEARCHING = true, USE_SESSION_REPLAY = true, USE_LOCAL_CANCEL = true,
    USE_REPLY_LOCK = true, USE_PROCESS_CHECK = true, USE_REPLY_ID = false).* from "./SessionFlow"

  run aLateCancelledFrameEndsAFollowUpTest =
    init
      .then(ask).then(sidecarReceives).then(appReceives)
      .then(endRun(side.runs.getOnlyElement(), true))
      .then(skip(1)).then(appReceives)
      .then(followUp(1))
      .then(sidecarReceives).then(sidecarReceives)
      .then(appReceives)
      .expect(app.cards.get(1).state == ADone and not(app.cards.get(1).replying) and side.runs.size() == 1)
}

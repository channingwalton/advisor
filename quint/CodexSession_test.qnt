// -*- mode: Bluespec; -*-
/// Scenario tests for CodexSession.qnt. They follow sidecar/src/codex.test.ts.
module CodexSession_test {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = true, USE_TIMEOUT = true, USE_FINISH_DRAIN = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 10).* from "./CodexSession"

  /// "#codex-session-fifo delayed warm-up retains instructions and real
  /// conversation context": later tasks wait for the warm-up, and only the
  /// first turn of the thread carries the system prompt.
  run warmUpKeepsInstructionsTest =
    init
      .then(runTask)
      .then(runTask)
      .then(runTask)
      .expect(pending == List(2, 3) and active == 1 and turn(1).phase == SettingUp)
      .then(setupEnds(1, true))
      .expect(turn(1).carriedPrompt and thread == 1)
      .then(turnEnds(1, true))
      .expect(and {
        turn(1).outcome == Done,
        active == 2,
        turn(2).phase == Streaming,
        turn(2).onThread == 1,
        not(turn(2).carriedPrompt),
      })

  /// "#codex-session-reset abandons active and queued work before accepting a
  /// fresh conversation".
  run resetAbandonsActiveAndQueuedTest =
    init
      .then(runTask)
      .then(setupEnds(1, true))
      .then(runTask)
      .then(resetSession)
      .expect(and {
        turn(1).outcome == ResetErr,
        turn(2).outcome == ResetErr,
        thread == 0,
        firstTurn,
        client == 0,
      })
      .then(runTask)
      .then(setupEnds(3, true))
      .expect(turn(3).carriedPrompt and turn(3).onThread == 2)

  /// "#codex-session-cancel cancelling a card queued behind warm-up prevents
  /// its dispatch and releases its lane".
  run cancelQueuedBehindWarmUpTest =
    init
      .then(runTask)
      .then(runTask)
      .then(interruptTurn)
      .expect(and {
        turn(1).outcome == Cancelled,
        turn(2).outcome == Cancelled,
        started == List(1),
        queuedTaskTakenOut,
      })

  /// "#classifier-recap a recap goes into the first turn of each Codex thread
  /// only", and "#context-lane-recycle the card after a cancelled Codex card is
  /// sent the whole conversation again".
  run recapOnFirstTurnOfEachThreadTest =
    init
      .then(runTask)
      .then(setupEnds(1, true))
      .then(turnEnds(1, true))
      .then(runTask)
      .expect(turn(2).onThread == 1 and not(turn(2).carriedPrompt))
      .then(interruptTurn)
      .expect(turn(2).outcome == Cancelled and thread == 0)
      .then(runTask)
      .then(setupEnds(3, true))
      .expect(turn(3).carriedPrompt and turn(3).onThread == 2)

  /// "timed-out warm-up retires its thread and releases queued requests".
  run timedOutWarmUpReleasesQueueTest =
    init
      .then(runTask)
      .then(runTask)
      .then(setupEnds(1, true))
      .then(timeout(1))
      .expect(and {
        turn(1).outcome == TimedOut,
        active == 2,
        turn(2).phase == SettingUp,
      })
      .then(setupEnds(2, true))
      .expect(turn(2).carriedPrompt and turn(2).onThread == 2)

  /// "#codex-connectors a task stopped during client setup leaves the next
  /// task a thread with instructions".
  run stoppedDuringSetupTest =
    init
      .then(runTask)
      .then(timeout(1))
      .then(runTask)
      .expect(turn(2).clientId == turn(1).clientId)
      .then(setupEnds(1, true))
      .expect(thread == 0 and staleSetupDropped)
      .then(setupEnds(2, true))
      .expect(thread == turn(2).onThread and turn(2).carriedPrompt)

  /// "#codex-connectors a failed client setup fails its task, and the next task
  /// sets up again".
  run failedSetupSetsUpAgainTest =
    init
      .then(runTask)
      .then(setupEnds(1, false))
      .expect(turn(1).outcome == Failed and client == 0)
      .then(runTask)
      .expect(turn(2).clientId == 2)

  /// "#codex-connectors a failed turn sets the client up again, so a removed
  /// server stops failing turns".
  run failedTurnSetsUpAgainTest =
    init
      .then(runTask)
      .then(setupEnds(1, true))
      .then(turnEnds(1, false))
      .expect(turn(1).outcome == Failed and client == 0 and thread == 0)

  /// "#codex-connectors reset sets the client up again, so a recycled lane
  /// lists the servers again".
  run resetSetsUpClientAgainTest =
    init
      .then(runTask)
      .then(setupEnds(1, true))
      .then(turnEnds(1, true))
      .then(resetSession)
      .then(runTask)
      .expect(turn(2).clientId == 2 and turn(2).phase == SettingUp)

  /// A second task cannot start while the first runs.
  run lockKeepsSecondTaskQueuedTest =
    init
      .then(runTask)
      .then(setupEnds(1, true))
      .then(runTask)
      .expect(pending == List(2) and turn(2).phase == Queued)
      .then(turnEnds(2, true).fail())

  /// A CLI that hangs: each timeout starts the next task, so the queue drains.
  run aHungQueueDrainsTest =
    init
      .then(runTask)
      .then(runTask)
      .then(runTask)
      .then(goQuiet(true))
      .expect(quiet.queued == Set(2, 3) and not(setupCanEnd(1)) and not(timeoutCanFire(2)))
      .then(timeout(1))
      .expect(active == 2)
      .then(timeout(2))
      .then(timeout(3))
      .expect(active == 0 and started == List(1, 2, 3) and not(anyTaskCanRun))
      .then(tick)
}

/// The race that the lock prevents, as a fixed trace.
module CodexSessionRace_test {
  import CodexSession(
    MAX_TASKS = 4, USE_LOCK = false, USE_TIMEOUT = true, USE_FINISH_DRAIN = true,
    QUIET_ODDS = 0, SETTLE_STEPS = 10).* from "./CodexSession"

  /// Without the check, the second task starts on the thread of the first
  /// while the first still runs.
  run twoTurnsOnOneThreadTest =
    init
      .then(runTask)
      .then(setupEnds(1, true))
      .then(runTask)
      .expect(and {
        twoRunning,
        turn(2).onThread == turn(1).onThread,
        not(atMostOneRunning),
      })
}

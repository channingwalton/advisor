// -*- mode: Bluespec; -*-
/// Scenario tests for AgentSession.qnt. They follow sidecar/src/agent.test.ts.
module AgentSession_test {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = false, INTERRUPT_ENDS_WITH_RESULT = false,
    USE_TIMEOUT = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./AgentSession"

  action newTask: bool = runTask(false, false)

  /// "recycles a wedged session on the next run after a timeout (issue #46)":
  /// the stream never emits a result, so the next run spawns again, and the
  /// stale head does not take the new task's result.
  run recyclesWedgedSessionTest =
    init
      .then(newTask)
      .then(timeout)
      .expect(task(1).outcome == TimedOut and session.interrupted == Set(1))
      .then(cliDrop(1))
      .then(newTask)
      .expect(session.current == 2 and stats.recycles == 1)
      .then(cliResult(2))
      .expect(task(2).outcome == Answer(2) and noLostResult)

  /// "streams text on the recycled session, stale head does not suppress it (issue #46)".
  run streamsOnRecycledSessionTest =
    init
      .then(newTask)
      .then(timeout)
      .then(newTask)
      .then(cliText(2))
      .then(cliResult(2))
      .expect(task(2).buffer == List(2) and task(2).outcome == Answer(2))

  /// "does not recycle on success, the warm session is reused (issue #46)".
  run warmSessionReusedTest =
    init
      .then(newTask)
      .then(cliResult(1))
      .then(newTask)
      .expect(session.current == 1 and stats.recycles == 0)
      .then(cliResult(1))
      .expect(task(1).outcome == Answer(1) and task(2).outcome == Answer(2))

  /// "reset() settles an unresolved in-flight task (issue #46)".
  run resetSettlesInFlightTest =
    init
      .then(newTask)
      .then(resetSession)
      .expect(task(1).outcome == ResetOut)
      .then(newTask)
      .expect(session.current == 2)
      .then(cliResult(2))
      .expect(task(2).outcome == Answer(2))

  /// "reset() then immediate run() keeps the new task off the old teardown (issue #57)".
  run oldTeardownKeepsOffNewTaskTest =
    init
      .then(newTask)
      .then(resetSession)
      .then(newTask)
      .then(loopEnds(1))
      .expect(not(task(2).settled))
      .then(cliResult(2))
      .expect(task(2).outcome == Answer(2) and task(2).resolves == 1)

  /// "#classifier-recap a recap goes before the first task of each new Claude
  /// conversation only", and "#classifier-bounded a reset Claude session opens
  /// its next conversation with the recap".
  run recapOnFirstTaskOfEachSpawnTest =
    init
      .then(newTask)
      .then(cliResult(1))
      .then(newTask)
      .then(cliResult(1))
      .then(resetSession)
      .then(newTask)
      .expect(and { task(1).cold, not(task(2).cold), task(3).cold, coldIsFirst })

  /// "#context-lane-recycle a lane whose Claude CLI stopped while idle sends its
  /// next card the whole conversation": a loop that ends drops the input.
  run deadSessionSpawnsAgainTest =
    init
      .then(newTask)
      .then(cliResult(1))
      .then(loopEnds(1))
      .expect(session.current == 0)
      .then(newTask)
      .expect(task(2).cold and session.current == 2)

  /// "#result-error a session that dies names its cause".
  run deathSettlesWaitingTaskTest =
    init
      .then(newTask)
      .then(loopEnds(1))
      .expect(task(1).outcome == Ended)

  /// "creates its working directory before spawning, and reports a failure as a
  /// failed run".
  run startFailureIsFailedTurnTest =
    init
      .then(runTask(false, true))
      .expect(task(1).outcome == StartFailed and session.current == 0)

  /// "#claude-seatbelt a folder change starts a new CLI only when the session is idle".
  run folderChangeRecyclesIdleSessionTest =
    init
      .then(newTask)
      .then(cliResult(1))
      .then(runTask(true, false))
      .expect(session.current == 2 and stats.folderRecycles == 1)

  /// A cancel interrupts the running turn; if it ends without a result, the
  /// task waits for its timeout, and the next run recycles.
  run cancelledTurnWithoutResultTest =
    init
      .then(newTask)
      .then(interruptTurn)
      .then(cliDrop(1))
      .expect(not(task(1).settled) and unsettledTracked)
      .then(timeout)
      .then(newTask)
      .expect(session.current == 2)

  /// The caller assumption: no second task while one waits.
  run secondTaskWaitsTest =
    init
      .then(newTask)
      .then(newTask.fail())

  /// A CLI that hangs: only the timeout can come, and it resolves the task.
  run aHungCliTimesOutTest =
    init
      .then(newTask)
      .then(goQuiet(true))
      .expect(not(canResult(1)) and not(canDrop(1)) and timeoutCanFire)
      .then(timeout)
      .expect(unsettledIds(session) == Set() and task(1).outcome == TimedOut and not(anyTaskCanRun))
      .then(tick)
      .expect(quiet.steps == 2)
}

/// The warm-up overlap of a session start.
module AgentSessionWarmUp_test {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = true, INTERRUPT_ENDS_WITH_RESULT = false,
    USE_TIMEOUT = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./AgentSession"

  action newTask: bool = runTask(false, false)

  /// "#codex-session-fifo"-like start: a warm-up, then the first real task on the
  /// same spawn, which needs no recycle.
  run realTaskQueuesBehindWarmUpTest =
    init
      .then(newTask)
      .then(newTask)
      .expect(session.pendingOf.get(1) == List(1, 2) and unsettledIds(session).size() >= 2)
      .then(cliResult(1))
      .then(cliResult(1))
      .expect(task(1).outcome == Answer(1) and task(2).outcome == Answer(2))

  /// The warm-up times out, and the SDK ends its interrupted turn without a
  /// result. The real task's result then shifts the warm-up's settled place,
  /// and the real task waits until its own timeout with no text: it loses its
  /// answer. This holds only if the SDK can end an interrupted turn without a
  /// `result`, which the code comments assume.
  run warmUpTimeoutLosesNextResultTest =
    init
      .then(newTask)
      .then(newTask)
      .then(timeout)
      .then(cliDrop(1))
      .then(cliText(1))
      .then(cliResult(1))
      .expect(and {
        not(task(2).settled),
        task(2).buffer == List(),
        lost == Set(2),
        not(noLostResult),
      })

  /// A cancel of the real task interrupts the warm-up's turn, because the
  /// warm-up still runs. If that turn ends without a result, the warm-up
  /// resolves with the real task's result. Since #168 no card waits behind a
  /// warm-up, so no cancel comes in this state.
  run cancelHitsWarmUpTurnTest =
    init
      .then(newTask)
      .then(newTask)
      .then(interruptTurn)
      .expect(session.interrupted == Set(1))
      .then(cliDrop(1))
      .then(cliResult(1))
      .expect(task(1).outcome == Answer(2) and not(ownResult))
}

/// The warm-up overlap with the bundled Claude CLI, which ends every
/// interrupted turn with a result. The two scenarios follow
/// sidecar/src/agent.interrupt.sdk.test.ts and the cancel that it explored.
module AgentSessionWarmUpCli_test {
  import AgentSession(
    MAX_TASKS = 4, WARM_UP_OVERLAP = true, INTERRUPT_ENDS_WITH_RESULT = true,
    USE_TIMEOUT = true, QUIET_ODDS = 0, SETTLE_STEPS = 6).* from "./AgentSession"

  action newTask: bool = runTask(false, false)

  /// The warm-up times out. Its interrupted turn ends with a result, which
  /// shifts the warm-up's settled place, and the real task gets its own answer.
  run warmUpTimeoutKeepsNextResultTest =
    init
      .then(newTask)
      .then(newTask)
      .then(timeout)
      .then(cliResult(1))
      .then(cliText(1))
      .then(cliResult(1))
      .expect(and {
        task(1).outcome == TimedOut,
        task(2).outcome == Answer(2),
        lost == Set(),
        noLostResult,
      })

  /// The interrupted turn cannot end without a result.
  run interruptedTurnEndsWithResultTest =
    init
      .then(newTask)
      .then(newTask)
      .then(timeout)
      .then(cliDrop(1).fail())

  /// A cancel of the real task interrupts the warm-up's turn. That turn ends
  /// with a result, so the warm-up keeps its own result, and the real task
  /// runs to its end and gets its own answer. This was the fault of #168: the
  /// card was shown as cancelled, but its turn ran to its end. Now no card
  /// waits behind a warm-up (AutoPipeline.qnt, `noCardBehindWarmUp`).
  run cancelHitsWarmUpTurnTest =
    init
      .then(newTask)
      .then(newTask)
      .then(interruptTurn)
      .expect(session.interrupted == Set(1))
      .then(cliResult(1))
      .then(cliResult(1))
      .expect(task(1).outcome == Answer(1) and task(2).outcome == Answer(2) and ownResult)
}

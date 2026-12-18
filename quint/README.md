# Quint specs

This folder holds executable [Quint](https://quint-lang.org) specs of
components of Advisor. Each spec models the fields of the code and an
abstract model of what the component must do, and its invariants say that the
two agree. Random runs of eighteen of the specs are replayed on the real
code, so that a test fails when the code and its spec disagree.

## Run the checks

Tools: Quint 0.35.0 (`quint`), `jq` for the traces, and Node.js for the
report. Install Quint with `npm install -g @informalsystems/quint@0.35.0`; its
first run downloads its Rust evaluator to `~/.quint`. Run the scripts with
bash. CI pins this version of Quint in
`.github/actions/quint/action.yml`; another version may write other
traces from the same seed.

| Command | What it does |
| --- | --- |
| `bash quint/check.sh` (`mise run quint-check`) | Typecheck every file, run every scenario test, simulate each instance with its invariants and observations, and simulate each counterexample instance |
| `bash quint/generate-traces.sh [SPEC...]` (`mise run quint-traces`) | Write the replay traces from the specs (all of them, or the specs that you name) |
| `mise run quint-trace-test` | Write the traces, then run only the replay tests |
| `mise run quint-live-test` | Generate a separate corpus with a fresh seed and run the same replay tests |
| `mise run quint-report` | Run `check.sh`, write the traces and replay them, then write the report page `build/quint-report/index.html` |
| `devtool check` (`mise run commit-check`) | The commit check: it runs `quint-check` and `quint-traces` first, so that its `swift test` and `npm test` replay fresh traces |

To repeat a live run, set `QUINT_SEED` to the printed seed, for example
`QUINT_SEED=7 mise run quint-live-test`. Live replay uses a temporary folder
and keeps the replay assertions and named scenario active. The fixed corpus
enforces observation coverage so a live seed can explore different paths.
Each live run adds its seed, its time and its result to
`build/quint-report/live-runs.tsv`, and the report shows the last 20.

Each night, `.github/workflows/nightly.yml` does a live replay of `main` in
GitHub Actions, on both sides. The summary of the run shows its seed and the
command that repeats it. To start one by hand, run `gh workflow run
nightly.yml` (with `-f seed=7` for a seed of your choice). When a run fails
because the code and a spec disagree, add a scenario test or a unit test for
the case: the fixed corpus does not contain it.

The settings of the checks are in `settings.sh`: the miss chance, the seed
(1, so that the result does not change from one run to the next), the number
and length of the simulation runs of `check.sh` (`SIMULATION_SAMPLES`,
`SIMULATION_STEPS`), and the length of the replay traces and the limits of
their number (`TRACE_STEPS`, `RATE_SAMPLES`, `MIN_TRACES`, `MAX_TRACES`). An
environment variable of the same name overrides a value for one run, for
example `SEED=7 bash quint/check.sh`. `VERBOSE=1 bash
quint/generate-traces.sh` prints the share of the replay traces that reach
each observation.

`check.sh` fails when a spec has no simulation instance, an invariant or
scenario fails, or a simulation reaches no observation, misses a declared
observation, reaches one too rarely for the miss chance, reaches one at
initialisation, or stops early. An intentionally finished model idles in its
terminal state. Counterexample instances must violate a named invariant.

The report page shows, for each spec, its doc comments, its definitions, the
share of the runs that reached each observation, the instances, and the
results of the last run of each check. Its guide is this README: the
sections *Run the checks*, *What the specs do not cover* and *Work
spec-first* come after the specs (`AFTER_SPECS` in `report.mjs`), and the
other sections before them.

Each spec declares its properties as `invariant` and `observation`
definitions. `quint run` checks every invariant of the instance after every
step, and counts the runs that reach each observation, so `check.sh` lists
only the instances. An observation is a state that the runs must reach: an
action that fires, or an edge state. An observation that only one instance
can reach is declared in the module of that instance, for example
`queueOverflowed` in `AutoPipelineLocked`. A counterexample instance names the
invariants that it must break, and its run checks only those.

CI (`.github/workflows/ci.yml`) installs the same Quint. The `traces` job
writes the traces once, on Linux, and the app and sidecar jobs download them
before their tests. So the replay tests always read traces that agree with the
specs of the commit. The sidecar job also runs `check.sh`.

## How the replay works

`generate-traces.sh` runs `quint run --mbt` with a fixed seed and writes each
run in the Informal Trace Format (ITF). With `--mbt`, each state also holds the
action that made it (`mbt::actionTaken`) and the values that the action picked
(`mbt::nondetPicks`). Quint checks every invariant of the instance while it
writes the runs, so a spec that breaks an invariant gives no traces. The
script removes the creation time, so that a file changes only when its run
changes. Before it writes the traces of an instance, a rate run gives the
number of traces to write (see *The miss chance*). The generated fixed traces
must reach each replay instance's observations. `VERBOSE=1 bash
quint/generate-traces.sh` shows random replay coverage separately from the
larger simulation.

`quitCloseReturned` has an explicit source of coverage. A `scenarios` line
writes `quitSavesTheTailFinalsTest` with `quint test`, and the `generate` line
of `RecordingCloseReplay` maps the observation to it
(`quitCloseReturned=app/RecordingClose-scenarios/quitSavesTheTailFinalsTest`).
`verify-witness.sh` then checks that a Quint run that asserts
`quitCloseReturned` at the end of the scenario gives the same states. The
scenario records each operation and its arguments in `lastCall`, including
the close returning before quit finishes. Generation also checks every
replay instance for early deadlocks and observations already true at
initialisation.

Git ignores the traces (`sidecar/test/traces/`, `App/Tests/Traces/`), because
the specs and the seed define them. The commit check and CI write them before
the replay tests. Before a plain `npm test` or `swift test`, run
`bash quint/generate-traces.sh`. Without traces, each replay suite fails with
that instruction.

A replay test reads the traces in order. For each state, it calls the same
operation on the real object, with the picked values. Then it compares the
private fields of the object, and the value that the call returned, with the
state of the spec. A test that finds no trace files fails. A complete generation
writes a manifest for each of Swift and the sidecar. The commit check, CI and
replay tasks run the tests through `verify-replay.sh`. Each replay leaves one
receipt after its checks. The wrapper uses a new receipt folder on every run
and compares it with the manifest only if the test runner passes. A filtered-out
suite or scenario therefore fails even if the selected tests passed.

```mermaid
flowchart LR
  spec["Spec (.qnt)"] -->|"rate run: how often<br/>each observation is reached"| count["Trace count<br/>(miss chance)"]
  count --> gen[generate-traces.sh]
  spec -->|"quint run --mbt --seed"| gen
  scenario["Named quit scenario"] -->|quint test| gen
  gen --> traces["Traces (ITF JSON)<br/>sidecar/test/traces/&lt;Spec&gt;<br/>App/Tests/Traces/&lt;Spec&gt;"]
  live["quint-live-test<br/>(a new seed)"] -->|"SEED, OUT"| gen
  gen -.->|live run| tmp["Temporary folder<br/>(QUINT_TRACES)"]
  traces --> replay["Replay test<br/>*.trace.test.ts<br/>*TraceTests.swift"]
  tmp -.-> replay
  code["Real code<br/>(TypeScript, Swift)"] --> replay
  replay -->|"for each state: call the action,<br/>then compare fields and results"| verdict{Equal?}
  verdict -->|yes| pass[Pass]
  verdict -->|no| fail["Fail: names the trace,<br/>the state and the action"]
```

- TypeScript: the decoder is `sidecar/src/itf.ts`. A test reads a private
  field as `obj["field"]`. The compiled test in `dist/` finds its traces
  through `import.meta.url`.
- Swift: the decoder is `App/Tests/AdvisorTests/Itf.swift`. A test reads a
  private field through `Mirror(reflecting:)`, with `@testable import Advisor`.
  It finds its traces through `#filePath`. The traces are outside the test
  target, so `Package.swift` does not list them.
- Where a spec models the environment (a clock, a timer, a classifier, an
  agent), the test plays that part with a fake: for example the AutoPipeline
  replay replaces `setTimeout`, answers the classifier by hand, and moves the
  clock by 5 minutes for each `tick`.
- Where the code awaits, a port lets the test hold each task until the
  spec's step for it: the RecordingClose replay replaces `LiveTeardownWaits`
  with tasks that wait at a latch, so that a task that ends does not run the
  next one before the test takes the spec's next step. In the same way, the
  RecorderLifecycle replay replaces `LiveRecorderTasks`, and its scripted
  engines and sources hold each awaited call. The SidecarSupervisor replay
  replaces `LiveSidecarTasks`, and runs a real child process for each sidecar,
  which the test ends when the spec does. A step of such a spec must end
  where the code really suspends: a call that returns without a suspension
  gives the test nothing to hold.

Some instances exist only for the replay. Their constants are the constants of
the code (`AutoPipelineReplay`), or they make a rare state more frequent
(`StallDetectorReplay`, `RecordingCloseReplay`, `RecorderLifecycleReplay`).

## The miss chance

The random traces of each replay instance must reach every observation that
no scenario covers. A new seed, a change to a spec or a new Quint release
draws the traces again. If the new draw misses an observation, the build
fails for a reason that has nothing to do with the change. The miss chance
in `settings.sh` (`MISS_CHANCE`, 1%) is the highest chance of such a miss
that the build accepts.

Each build calculates the number of traces of each `generate` line:

1. A rate run of `RATE_SAMPLES` (5,000) random runs counts the runs that
   reach each observation. The rate of an observation is the lower end of its
   95% Wilson interval, so a rate from few runs asks for more traces.
2. `miss-chance.sh` adds up, for each observation, the chance that a draw of
   N traces misses it, and finds the smallest N whose sum meets the miss
   chance.
3. The line writes that number of traces, but not fewer than `MIN_TRACES`
   (100). It fails when `MAX_TRACES` (1,000) traces do not meet the miss
   chance. Then raise the weight of the branch of the rarest observation in
   the replay instance, or map that observation to a named scenario.

`check.sh` applies the same test to each simulation: its `SIMULATION_SAMPLES`
runs must meet the miss chance for every observation of the instance. The
rate runs are part of `quint-traces`, so the commit check pays their time.

## Bounded liveness

A liveness property says that something good happens: a close ends, a quit
exits. `quint run` has no fairness, so a random run can put off a step for
ever. The checks therefore assume a quiet environment (issue #169):

1. At a point in a run, `goQuiet` fires: the user and the outside world start
   nothing new. Each spec states what "quiet" means for it. In RecordingClose,
   the user acts no more, no speech engine emits a new final, agent work in
   flight never ends, and with `wedged` no speech engine stops again.
2. After the quiet point, only the reactions of the code run: its tasks,
   callbacks and timers. `tick` (time passes) fires only when none of them can
   run. Each reaction has a pure guard (`canX`), which the action uses, and
   which `anyTaskCanRun` combines for `tick`.
3. A liveness invariant says that a settled state holds from SETTLE_STEPS
   steps after the quiet point. A hang leaves nothing to run, so `tick` fires
   until the count passes the bound, and the invariant fails.

The bound is measured: the smallest value that no run breaks in long runs
with several seeds, plus a margin. Each spec's header gives its measurement.
Where a channel has no bound, the bound also counts the messages that wait in
it at the quiet point (`backlog` in CardFrames), so that it does not depend on
the length of the run. LanePool and QueryLanes count the cards that hold a
lane or wait for one in the same way.
A run that needs more steps after a change is a finding: read its trace before
you raise the bound.

Only a `<Spec>Live` instance goes quiet (QUIET_ODDS > 0). The other instances,
and every replay instance, keep QUIET_ODDS = 0, so their runs and their traces
do not depend on the quiet point. A guard that a liveness invariant depends on
is a constant, and an instance without it must break the invariant (see
*Counterexample instances*).

Where a component relies on another one, its spec assumes what the other one
proves: AutoPipeline, LanePool and QueryLanes assume that each card and each
agent turn ends, which CardFrames, AgentSession and CodexSession check.
RecordingControl assumes that each start operation ends, which
RecorderLifecycle checks, and RecorderLifecycle assumes that each call of a
speech engine returns. No timeout covers that last one
(`RecorderLifecycleWedged`): only the deadline of the close does (see
RecordingClose).

Some things can wait for ever by design, and the invariants leave them out:
after a failed classify, the lines wait for the next line (`refed` in
AutoPipeline, issue #43); and when the stream of the session folder does not
start, only the next reload tries again (SessionFolderWatch).

These specs have no `<Spec>Live` instance, because nothing in them waits for a
later step of the component:

| Spec | Why |
| --- | --- |
| AsyncQueue | `push` gives its value to a waiting call in the same step, and `end` releases every waiting call (`noValueAndWaiterTogether`) |
| WriteDebounce | It calculates a delay, and `writeByDeadline` bounds it in time |
| StallDetector | It only answers calls. `stallReportedAtCheck` says that the first check past the threshold reports, and MainThreadWatchdog says that the checks come |
| RestartBudget, Transcript | Each call returns its result at once, and nothing waits |
| SessionFlow | Without the user, its reactions come to an end. `nothingWaitsForEver` says that nothing waits when no reaction can run, so no quiet point is needed |
| ClassifierSession | Each pass is one turn of the agent session, and AgentSession and CodexSession check that the turn ends |
| TranscriptAutoScroll | Its invariants hold after each event, and nothing waits |

SessionWriter has no such instance either, but a write and a refresh of the
browser do wait in it (`pending`, `browserRefreshPending`). Its invariants say
what holds when they are done, not that they come.

In `step`, put the pick that selects a reaction (a lane, a task) last. When a
pick disables every action, Quint tries each value of the picks after it
before it changes the pick. After the quiet point few actions are enabled, so
another order can make a run more than ten times slower. For the same reason,
put the guard of an action first.

A `.fail()` in a scenario test leaves the state unset, so it can only end a
run. In the middle of a run, test a guard with `.expect(not(canX(...)))`.

## The specs

The replayed specs are marked "yes" in the last column.

| Spec | Source | Abstract model | Main invariants | Replay |
| --- | --- | --- | --- | --- |
| AsyncQueue | `sidecar/src/agent.ts` (`AsyncQueue`) | The values pushed and the result of each `next()` call | `fifo`, `noOvertake`, `noValueAndWaiterTogether`, `doneOnlyAfterEnd` | yes |
| Transcript | `sidecar/src/lanes.ts` (`Transcript`) | The conversation, and the entries that each reader's session has had | `cursorsCountReceived`, `resultsAgree`, `recapAndDeltaCoverAll` | yes |
| LanePool | `sidecar/src/lanes.ts` (`LanePool`) | The set of lanes that the caller holds | `namesUnique`, `busyIsClaimed`, `shedOnce`, `freeAgrees`; liveness: `waitersServedInTime`, `poolSettlesInTime` | yes |
| QueryLanes | `sidecar/src/lanes.ts` (`QueryLanes`) | The set of queries in flight | `namesUnique`, `busyIsClaimed`, `shedOnce`, `takeAgrees`; liveness: `lanesSettleInTime` | yes |
| ClassifierSession | `sidecar/src/trigger.ts` (`ClassifierSession`, `classifyOn`) | The session prompt that the agent's conversation holds | `knownContextIsHeld`, `okPassSawContext`, `newConversationHasNoUpdate` | yes |
| AutoPipeline | `sidecar/src/autoPipeline.ts`, with `Transcript` and the session handlers of `main.ts` | The history of lines: judged, given up or skipped, and the research that started | `noDoubleJudge`, `linesAccounted`, `oneClassifyAtATime`, `queueBounded`, `lanesAgree`, `noCardBehindWarmUp`; liveness: `linesSettleInTime`, `researchSettlesInTime` | yes |
| AgentSession | `sidecar/src/agent.ts` (`AgentSession`) | The history of turns: each task and the turn that it sent | `ownResult`, `ownText`, `resolvesOnce`, `noLostResult`; liveness: `tasksResolveInTime` | no |
| CodexSession | `sidecar/src/codex.ts` (`CodexAgentSession`) | The queued tasks in run order, and the turns that started | `atMostOneRunning`, `startsInRunOrder`, `firstTurnCarriesPrompt`, `threadIsLive`; liveness: `tasksResolveInTime`, `queuedTasksStartInTime` | no |
| CardFrames | `sidecar/src/lanes.ts` (`runCard`), `guardedRun.ts`, `cancel.ts`, `Card.apply` in `SidecarManager.swift`, `stopAgents` in `AppServices.swift`, and `onCancelCard` and `onDeleteCard` in `TranscriptView.swift` | The frames that each card sent, with their bodies, the cards that the user stopped, and what the app shows | `openFirst`, `terminalIsFinal`, `terminalHoldsWholeText`, `throttleSpacing`, `textFramedInTime`, `cancelWins`, `localCancelStands`, `activityOnlyWhileResearching`; liveness: `runsEndInTime`, `cardsSettleInTime`, `stoppedRunsEndInTime` | the sidecar's half |
| OneShotLanes | `sidecar/src/oneShot.ts` (`OneShotLanes`), `lanes.ts` (`OneShotSlots`), `cancel.ts`, `guardedRun.ts` | The frames of each request, and the cancels that reached it | `capHolds`, `everyRequestAnswered`, `cancelledBounded`, `noFrameAfterCancel`, `endedRunAnswered`; liveness: `requestsSettleInTime` | yes |
| WriteDebounce | `App/Sources/Advisor/WriteDebounce.swift` | The changes since the last write | `delayAgrees`, `writeByDeadline` | yes |
| RestartBudget | `App/Sources/Advisor/CaptureRecovery.swift` (`RestartBudget`) | The `take` calls, with their times and results | `attemptsAreRecentGrants`, `resultAgrees`, `windowBound` | yes |
| StallDetector | `App/Sources/Advisor/MainThreadWatchdog.swift` (`StallDetector`) | The pings, the answers and the reports | `oneReportPerStall`, `reportsPassThreshold`, `stallReportedAtCheck`, `repliedAgrees` | yes |
| MainThreadWatchdog | `App/Sources/Advisor/MainThreadWatchdog.swift` (`MainThreadWatchdog`) | The main queue: the ping block that waits in it | `mutualExclusion`, `noFalseStall`, `oneReportPerStall`; liveness: `stallReportedInTime`, `stallEndsInTime` | no |
| DocumentRequestHandlers | `App/Sources/Advisor/SidecarManager.swift` (`DocumentRequestHandlers`) | The status of each request, and the frames that it got | `handlersAreOpen`, `noFrameAfterTerminal`, `statusAgreesWithFrames`; liveness: `requestsSettleInTime` | yes |
| SidecarSupervisor | `App/Sources/Advisor/SidecarManager.swift` (`SidecarManager`), `SidecarTasks.swift`, and `stopAgents` and `releaseRecording` in `AppServices.swift` | The history of each request, the live session, the generation that runs each card, and why the restart budget was reset | `oneCardPerRequest`, `noWaitWithoutSidecar`, `liveSessionReplayed`, `noSessionAfterItEnds`, `liveSidecarUsesItsAuth`, `staleCallbackChangesNothing`, `noSpawnAfterAStop`, `noCardOnAGoneSidecar`, `budgetResetsForAReason`, `crashStatusStays`, `noAutomaticCardOutsideASession`; liveness: `requestsSettleInTime`, `supervisorSettlesInTime`, `discardedLeaveInTime`, `cardsSettleInTime` | yes |
| RecorderLifecycle | `App/Sources/Advisor/Recorder.swift` (`Recorder`), `RecorderTasks.swift` | The user's requests: listen or stop | `samplesNeedSinks`, `stoppedIsSilent`, `listeningIsLive`; liveness: `stopCompletesInTime`, `lifecycleSettlesInTime` | yes |
| RecordingClose | `App/Sources/Advisor/AppServices.swift` (the close and ⌘Q), `QuitSequence.swift`, `TeardownWaits.swift`, `Deadline.swift`, `SessionClose.swift` (`WindowCloseGuard`), the close paths of `TranscriptView.swift`, the note lifecycle of `SessionWriter.swift`, and the generation check and the echo delay of `Recorder.swift` | The lines that each session heard, the saved notes and their recovery copies, the notes that a close released, the calls to `writer.end()`, and the finals that wait in the echo delay when a drain starts | `noSilentLoss`, `notesHoldOwnLines`, `endOnlyOwnNote`, `endedOnce`, `keptNoteIsEnded`, `ownedUntilReleased`, `echoLandsBeforeDeadline`, `closeKeepsEchoFinals`; liveness: `closeEndsInTime`, `windowSetsUpInTime`, `quitExitsInTime` | yes |
| RecordingControl | `App/Sources/Advisor/RecordControl.swift` (`RecordingControl`), the timer of `ListeningToolbar.swift` | The time that the design counts as recording | `timerAgrees`, `startingAgrees`, `stoppedTimerStandsStill`; liveness: `startsEndInTime` | yes |
| SessionWriter | `App/Sources/Advisor/SessionWriter.swift` (the title fields), the toolbar's handlers in `TranscriptView.swift`, `renameSession`, `applyTags` | The title that the user gave the session | `writerHoldsIntent`, `diskHasIntent`, `browserAgrees` | yes |
| TranscriptAutoScroll | `App/Sources/Advisor/TranscriptAutoScroll.swift`, and its calls in `TranscriptView.swift` | The user's intent: follow the tail or not, from the cause of each change; whether the user reads a card that they opened or closed | `followAgrees`, `holdAgrees`, `holdIsAwayFromBottom`, `scrollUpStops`, `restAtBottomFollows`, `restAwayKeepsOff`, `fitFollows`, `layoutKeepsFollow`, `contentChangeEndsAtBottom`, `interimChangeEndsAtBottom`, `interimLeavesOpenedCard`, `jumpStaysOnEntry`, `entryKeepsOff` | yes |
| SessionFolderWatch | `App/Sources/Advisor/SessionFolderWatch.swift`, and its use in `SessionsView.swift` | The changes by another app that the browser owes the user | `noLostChange`, `noStopInsideCallback`, `watchesListed`; liveness: `browserSettlesInTime` | no |
| SessionFlow | Both sides: the window's actions in `TranscriptView.swift`, `AppServices.swift` and `SidecarManager.swift`, and `main.ts`, `lanes.ts`, `oneShot.ts`, `guardedRun.ts` and `cancel.ts` in the sidecar | Each question: the card, the window and the session that it belongs to | `nothingWaitsForEver`, `noCardOnAGoneSidecar`, `everyAskShows`, `answersOnOwnCard`, `noAnswerLost`, `noCardOfAnotherWindow`, `questionSeesItsSession`, `closeStopsCards` | no |

SessionFlow is the integration spec. The other specs each check one component
and assume what its neighbours do. SessionFlow models each component in little
detail, and checks that they fit together: Listen, an Ask, a follow-up, Stop,
Resume, the close, and a crash of the sidecar.

Each spec's header gives its full scope. Each test file (`<Spec>_test.qnt`)
follows the unit tests of its component.

### Counterexample instances

These instances must find a violation. `check.sh` fails if one does not.

| Instance | What it removes | Violation |
| --- | --- | --- |
| `AutoPipelineUnlocked` | The `classifying` check | Two classify passes overlap, and a line goes to the classifier twice |
| `MainThreadWatchdogUnlocked` | The `NSLock` | A lost write of `replied` gives a false stall |
| `RecorderLifecycleUnguarded` | The epoch check | A superseded start turns the microphone on after a stop |
| `CodexSessionUnlocked` | The `active` check | Two turns run on one thread |
| `ClassifierSessionLostColdTurn` | The assumption that a lost turn is never the first turn of a conversation | The conversation holds no prompt, but the session thinks that it does |
| `AgentSessionWarmUp` | The assumption that every interrupted turn ends with a `result` | A warm-up that times out can take the next task's result |
| `SidecarSupervisorNoFailOnExit` | `failAwaitedCards` when the process ends | A request that waits for a card waits for ever after a crash |
| `SidecarSupervisorNoFailOnDiscard` | `failAwaitedCards` in `stop()` and when a session start replaces the process | A request that waits for a card waits for ever after its sidecar is replaced |
| `SidecarSupervisorNoFailUnsent` | The failed card of a request sent while no sidecar runs (#161) | That request waits for ever |
| `SidecarSupervisorSilent` | The assumption that a running sidecar answers each request that it got | A request waits for ever: the app has no timeout of its own for it |
| `SidecarSupervisorNoSpawnRetry` | The spawn-failure task (#63) | A sidecar that fails to start is never started again, and nothing says so |
| `SidecarSupervisorNoBackoff` | The backoff timer of `scheduleRestart` | A crashed sidecar is never restarted |
| `SidecarSupervisorNoBudget` | `guard restartAttempts < maxRestarts` | A sidecar that always fails restarts for ever |
| `SidecarSupervisorNoGeneration` | The generation checks of the callbacks (termination, spawn failure, backoff, write failure, frames) | The termination handler of a replaced sidecar clears the new one, and a backoff timer from before a stop starts a sidecar after it |
| `SidecarSupervisorNoExitBackstop` | The exit timer of `discardProcess` | A discarded sidecar that ignores the close of its stdin runs for ever |
| `SidecarSupervisorNoFailResearching` | `failResearchingCards` at a crash and at a replacement (#49) | A card of a crashed or replaced sidecar researches for ever |
| `SidecarSupervisorNoProcessCheck` | `process != nil` in the output handler | A card that comes just after the crash of its sidecar researches for ever |
| `RecordingCloseUncancelled` | The end task's `Task.isCancelled` check | A stop that completes after the close's deadline ends the next session's note (#140) |
| `RecordingCloseNoGeneration` | The generation check of the store write | A late final of the old session reaches the next session's note |
| `RecordingCloseUnreleased` | The reset of `fileURL` and `started` in `releaseNote` | A write after the close puts the cleared store over the saved note |
| `RecordingCloseUnshared` | The join of the shared end, drain and close tasks | A "Wait" close starts two end tasks, and both end the note |
| `RecordingCloseNoDeadline` | The deadline of the drain | A wedged speech engine holds the close, the "Wait" overlay and a reopened window for ever (#140) |
| `RecordingCloseNoDeadlines` | The deadline of the drain and the deadline of ⌘Q | A wedged speech engine holds ⌘Q for ever. Without only the ⌘Q deadline, every invariant holds: the drain's deadline also bounds the close that the quit waits for |
| `RecordingCloseNoBackstop` | `maxPolls` of the "Wait" close | Agent work that never ends holds the window for ever |
| `RecordingCloseLongEcho` | The margin between the echo delay (1.5 s) and the deadline (5 s) | An echo delay longer than the deadline: the deadline fires while a final waits in the echo delay, and the close releases the note without it (#171) |
| `RecordingControlNoStartId` | The `startID == id` check of a start's task | The end of a cancelled start clears `isStarting` while a newer start runs |
| `RecordingControlLateShift` | The shift of the timer when a Resume's capture starts (the code before 2026-12-04) | A Stop as soon as the capture starts makes the timer jump on by the stopped span |
| `SessionFolderWatchUndeferred` | The report on the next turn of the main queue | A report that moves the watch stops the stream inside its own callback |
| `CardFramesNoTimeout` | The task timeout of a run | A hung agent holds its lane, and its card researches for ever |
| `CardFramesNoFailedFrame` | The `failed` frame of a run that fails or times out | The card never reaches a terminal state in the app |
| `CardFramesNoThrottleCancel` | `live.cancel()` at the end of a run | A trailing frame after the terminal frame shows the card as streaming again |
| `CardFramesNoCancelFrame` | The `cancelled` frame of `handleCancel` | A card that the user skipped keeps its spinner |
| `CardFramesNoCleanup` | `cancelledCards.delete(id)` at the end of a run (the code before #55) | `cancelledCards` keeps the id of a run that ended |
| `CardFramesNoInterrupt` | The assumption that an interrupt that the agent answers ends the run (Codex stops the turn; Claude ends it with a `result`) | A card that the user stopped holds its lane until the task timeout |
| `CardFramesStreamAfterCancel` | The check in `Card.apply` of a card that Stop and Close cancelled (the code before 2026-12-08) | A stream frame in flight at Stop and Close shows the card as streaming again |
| `OneShotLanesUnregistered` | The reply and summary lanes in the lists that a cancel searches | A cancelled reply sends frames after its cancelled frame |
| `OneShotLanesNoCleanup` | `cancelledCards.delete(id)` in the `finally` | The set grows (#55), and a re-summarise after a cancelled summary sends no frame |
| `OneShotLanesUnguardedLane` | `OneShotSlots.take`: the lane is made before the slot is taken, and a throw fails the request | A reply or a document task whose lane cannot be made keeps its slot, and gets no frame |
| `OneShotLanesNoTimeout` | The 180 s timeout of an agent turn | A hung agent holds its slot, and its request is never answered |
| `OneShotLanesNoSlotRelease` | `release()` of the slot in the `finally` | The slot stays taken after the run ends, and the cap refuses later requests |
| `SessionWriterUnchecked` | The `sessionStart` check of the toolbar's handlers | The reset of the toolbar at the end of a session blanks the note's title |
| `SessionWriterNoRefresh` | `browserRefreshPending` | A live rename never reaches the Sessions browser |
| `SessionWriterRenameNoRefresh` | The refresh of `renameOwnedNote` (the code before 2026-12-04) | A rename from the Sessions browser whose write fails never reaches the browser |
| `TranscriptAutoScrollNoClampCheck` | The check that a user scroll starts inside the content | The clamp after a card at the bottom gets shorter stops the follow (#109) |
| `TranscriptAutoScrollNoJumpStop` | The stop of the follow at a jump to an outline entry | A jump whose report has a new height keeps the follow, so the next line pulls the view off the entry (#176) |
| `TranscriptAutoScrollNoEntryHold` | The hold of the follow after a jump to an outline entry | A jump, a layout change or a resize that moves the view to the bottom starts the follow (#176) |
| `AutoPipelineNoRerun` | `rerunWanted` | A line that comes during a classify waits for ever when nothing more is said |
| `AutoPipelineNoCardDrain` | The `drain()` at the end of a card | Queued research waits for ever on a free lane |
| `AutoPipelineNoWarmUpDrain` | The `drain()` at the end of a warm-up (#168) | Research that waits for the lane of the warm-up waits for ever |
| `AgentSessionNoTimeout` | The timeout of `run` | A hung CLI holds its task for ever |
| `CodexSessionNoTimeout` | The timeout that `drain` sets | A hung turn holds its task, and the tasks in the queue behind it, for ever |
| `CodexSessionNoFinishDrain` | The `drain()` of `finish` | The tasks behind the one that ended never start |
| `LanePoolNoReleaseTrim` | The `trim()` of `release` | An excess lane keeps its CLI after its card |
| `LanePoolNoReleaseDrain` | The caller's `drain()` after a release | A card waits for ever on the lane that came free |
| `QueryLanesNoReleaseDrop` | The drop of an extra or retired lane in `release` | The lane stays listed, with its CLI, after its card |
| `DocumentRequestHandlersNoFailAll` | `failAll` when the sidecar's process ends | The open requests of a sidecar that ended wait for ever |
| `DocumentRequestHandlersSilent` | The assumption that a running sidecar answers each request that it got | A document request waits for ever: the app has no timeout of its own for it |
| `RecorderLifecycleNoBudget` | The restart budget | A source that cannot start is tried again for ever |
| `RecorderLifecycleWedged` | The assumption that each call of a speech engine returns | The operation holds the lifecycle chain, and a stop behind it never runs (#140) |
| `RecordingControlNoStopMark` | The write of `stoppedAt` at the end of a start that captured nothing | The session shows as idle, and neither Listen nor Resume does anything |
| `RecordingControlWedged` | The assumption that each start operation of the recorder ends | The control shows "starting" for ever |
| `SessionFolderWatchNoReportReload` | The reload for a report of the watch | A change by another app never reaches the browser |
| `SessionFolderWatchNoConfigReload` | The reload for a new session folder (#159) | The browser keeps the old folder |
| `MainThreadWatchdogRepeatedPing` | `guard pending == nil` in `ping` | Each tick measures from a new ping, and no stall is reported |
| `SessionFlowNoTimeout` | The timeout of a run | A hung agent never answers, and its card researches for ever |
| `SessionFlowNoRequestCheck` | `acceptsCard` | A card whose request the close gave up shows in the next window |
| `SessionFlowNoFailAwaited` | `failAwaitedCards` at a crash | A question that waits for its card disappears |
| `SessionFlowNoFailResearching` | `failResearchingCards` at a crash (#49) | A card of the crashed sidecar researches for ever |
| `SessionFlowNoSessionReplay` | The session start that `restart` sends | The new sidecar answers the next question without the session |
| `SessionFlowNoLocalCancel` | `cancelledLocally` in `Card.apply` | A stream frame on its way at the close shows a card as researching again |
| `SessionFlowNoReplyLock` | The hidden reply field while a card answers a follow-up | Two follow-ups run on one card, and the later answer replaces the earlier one |
| `SessionFlowQuickFollowUp` | The assumption that the `cancelled` frame of a skip comes before the user sends a follow-up in that card | The frame ends the follow-up in the app but not in the sidecar, and a second follow-up can replace its answer |
| `SessionFlowNoProcessCheck` | `process != nil` in the output handler | A stream frame that comes just after a crash makes a failed card research again, for ever |
| `RestartBudgetNoLimit` | The limit of `take` | A source that fails at once starts again without end |
| `RestartBudgetCountsRefusals` | The rule that a refusal uses no attempt | Calls that come often keep the window full |
| `WriteDebounceNoMaximum` | The maximum wait | Changes that keep coming put the write off without end |
| `WriteDebounceNoClear` | The reset of `firstChange` in `written()` | The maximum counts from a change that is already written |
| `StallDetectorRepeats` | The `reported` check of `check` | Each check reports the same stall again |
| `StallDetectorNoReset` | The reset of `reported` in `replied` | Only the first stall is reported |
| `AsyncQueueNoHandOver` | The waiting call that `push` serves | A later call takes the value before the call that waits |
| `AsyncQueueNoRelease` | The release of the waiting calls in `end()` | A call waits after the end of the queue |
| `TranscriptClearKeepsCursors` | The reset of the cursors in `clear` | A reader skips the first lines of a new session |
| `TranscriptForgetKeepsCursor` | The reset of the cursor in `forget` | A new agent session never gets the lines that the dropped one had |
| `OneShotLanesNoCap` | The check of the cap | More replies or document tasks run at the same time than the cap allows |
| `CardFramesNoInterval` | The interval of the throttle | A frame goes to the app for each piece of text |
| `CardFramesNoTrailing` | The trailing timer of the throttle | The last text before a pause of the agent does not show |
| `AutoPipelineNoQueueBound` | The bound of the research queue | The queue grows without end |
| `AutoPipelineNoWarmUpHold` | The warm-up that marks its lane as busy (#168) | A card starts on the lane of the warm-up, and waits behind its turn |

`ClassifierSessionLostColdTurn` and `AgentSessionWarmUp` show what goes wrong
without a behaviour of the Claude CLI, not without a guard in the code.
`sidecar/src/agent.interrupt.sdk.test.ts` checks that behaviour on the bundled
CLI: an interrupted turn ends with a `result`, and a first turn that fails or
is interrupted stays in the conversation with its recap.
`AgentSessionWarmUpCli` adds that behaviour to the warm-up overlap of a session
start, and its invariants hold. If a new CLI fails that test, these two
instances show the faults that follow. In the same way,
`SidecarSupervisorSilent` shows what goes wrong without an assumption about
the sidecar: a running sidecar answers each request that it got.

## What the specs do not cover

- The text of prompts, frames and transcript lines, other than which value a
  spec needs. Markdown, normalisation and escapes have their own unit tests.
- Exceptions that the code does not catch, and a session reset that throws.
- Real time. A clock is a small int that a `tick` action moves. Timers can
  fire in any order that the spec allows. Only RecordingClose times its
  timers, in ticks of 0.5 s, and only the echo delay and the two deadlines
  of the close: a debounced write, a stop of the engine and the backstop of
  the "Wait" close can come at any time. Nothing ties the spec's
  `ECHO_DELAY` and `DEADLINE` to the code: the echo delay is a literal in
  `Recorder.swift`.
- The memory model of Swift and the order of the main actor's work, other than
  the steps that each spec names. MainThreadWatchdog models its lock; the
  other Swift specs assume the main actor.
- The SDKs and the CLIs themselves (Claude Agent SDK, Codex SDK): the agent
  specs model them as an environment with stated assumptions.
- I/O: files and the bytes of the session note (RecordingClose and
  SessionWriter model only which lines and which title a note holds), NDJSON
  framing, audio and speech.
- Performance. The checks are bounded random runs (`quint run`), not
  exhaustive model checking.
- Liveness, other than the bounded liveness after a quiet point (see
  *Bounded liveness*) in the specs that have a `<Spec>Live` instance. Without
  a quiet point, no check says that a step happens.
- Real time in a liveness bound: the bound counts steps, not seconds.
- The links between the specs. Where a spec assumes what another one checks,
  only its comments say so. SessionFlow checks the path of a question, not the
  automatic cards, the summary or the audio.
- In RecordingClose, a final that a speech engine emits after the drain
  starts: a slow engine can still miss the deadline with it.
  `#close-mic-delay` covers the finals that already wait in the echo delay.
- In SidecarSupervisor, a write that fails to a sidecar that still runs, and
  the synchronous wait of `stopForExit` on the way out.
- A hang inside AppKit or SwiftUI, such as the close hang of 2026-10-31. The
  specs model the logic of the code, not the frameworks under it.
- In the replay, a constant of the code that is large (for example
  `MAX_RESEARCH_QUEUE = 20`) makes some states hard to reach in a short run.
  The check instances reach them with small constants, but the replay of
  AutoPipeline does not reach a full queue.
- In the replay of CardFrames, the app's half (`Card.apply`, `stopAgents`,
  Skip and Delete) and the real task timeout of a session: the test gives the
  result of a run that timed out.

## Work spec-first

The spec states the behaviour, and the code follows it. A change goes red in
the spec first, then in the code, and the code changes last.

```mermaid
flowchart LR
  prop["1. Find the spec"] --> write["2. Write the property"]
  write --> check{"check.sh<br/>fails?"}
  check -->|"no: model the cause"| write
  check -->|yes| spec["3. Change the spec<br/>until check.sh passes"]
  spec --> red["4. Replay or unit test<br/>fails on the code"]
  red --> code["5. Change the code<br/>until it passes"]
  code --> commit["6. Commit together"]
```

### Quint skills for coding agents

The repository holds Quint skills in `.agents/skills/`. Codex
reads that folder, and Claude Code reads it through the link `.claude/skills`.

| Skill | Use it to |
| --- | --- |
| `quint-lang` | Look up the syntax, an operator or a CLI flag, fix a typecheck error, or read a counterexample trace |
| `quint-modeling` | Write a new spec, or review one |
| `quint-verification` | Plan a check that goes further than simulation: model checking, induction or a Lean proof |
| `quint-mbd` | Choose between a spec and simpler tests for a rule, review the evidence for a rule, or connect a spec to the real code. In Claude Code, only the user can start it, with `/quint-mbd` |

The skills are general. Where they differ from this README, follow this README:

- Declare properties with `invariant` and `observation`, not with `val` and the
  `--invariants` and `--witnesses` flags. An observation here is a witness in
  the skills. `check.sh` uses `--invariants` only for a counterexample
  instance.
- Run `bash quint/check.sh` for the result that counts. Use `quint run` on one
  instance while you work on it, for example `quint run LanePool.qnt
  --main=LanePoolLive --seed=1 --max-steps=30 --max-samples=10000` in `quint/`.
- The checks here are simulations (`quint run`). Do not add `quint verify` or a
  proof to them unless you are asked to.
- For liveness, use a quiet point (see *Bounded liveness*), not a `temporal`
  property.
- The scripts in this folder were adapted to the two sides of Advisor. Do not
  replace them with the templates of `quint-mbd`.

`quint-mbd` is not an official skill: it is a copy of the user's own. The other
three are unchanged copies from
[quint-co/quint](https://github.com/quint-co/quint) at commit `42c827c`, under
the Apache License 2.0 (a `LICENSE` file is in each folder). To update them,
copy the folders `skills/quint-*` and `LICENSE` from a newer commit, and change
the commit here. Do not edit any of the four here, which are all copies.

### Choose the method

Do these steps when no spec covers the behaviour. Start from the claim, not
from the code: a component that holds state does not need a spec for that
reason alone.

1. Write the claim in one sentence, and a sequence or an input that breaks it.
2. Choose the simplest check that can show that fault.
   [DECISIONS.md](../.agents/skills/quint-mbd/DECISIONS.md) compares the
   methods.
   - Add a spec when the claim depends on an order of events that the code
     does not control: concurrent tasks, callbacks, a crash, a late effect or
     a rule over a history. See *Add a spec*.
   - Use unit or property tests when one input gives one result, or when one
     caller makes a sequence of local calls.
   - Use a temporary model when the question is which rule to choose. Keep it
     in `quint/experiments/`, where `check.sh` does not look, and delete it
     when the decision has its tests.
3. Give the method and the reason in the plan, the issue or the commit message.
   If you choose tests for a claim that depends on an order of events, say why
   they are enough.

The specs in the table stay in force, with their replay. To remove one, first
show that other checks cover its invariants, its scenarios and its
counterexample instances.

### Update a spec

Do these steps for a new behaviour and for a bug fix in a component with a
spec.

1. Find the spec of the component in the table above. If the component has no
   spec, choose the method first (see *Choose the method*).
2. Write the property: an invariant, an observation or a scenario test that
   states the intended behaviour. For a bug, the property states what the bug
   breaks. Run `bash quint/check.sh`, and make sure that it fails. If it
   passes, the spec does not model the cause yet: add the missing action, or
   the missing assumption about the environment, until it fails.
3. Change the spec until `check.sh` passes.
4. Make a test fail on the current code:
   - For a replayed spec, write its traces again
     (`bash quint/generate-traces.sh <Spec>`), and run its replay test. It
     fails when the traces reach the changed behaviour.
   - Otherwise, or if the replay passes, write a unit test that fails.
5. Change the code until the replay and unit tests pass. Run the commit check.
6. Commit the spec and the code together. Git ignores the traces.

When a spec seems wrong, find out why before you change it. A spec changes to
agree with the intended behaviour, not with the current code.

### Assumptions about the CLIs

The specs model the Claude and Codex CLIs as an environment. When the code
relies on a behaviour of a CLI:

1. State the behaviour as a `const` of the spec, and make the environment
   actions follow it.
2. Check the behaviour on the real CLI in a `*.sdk.test.ts`.
3. Keep an instance without the behaviour as a counterexample in `check.sh`.
   It shows what goes wrong if a new CLI fails the SDK test.

For example, `INTERRUPT_ENDS_WITH_RESULT` in `AgentSession.qnt` is checked by
`sidecar/src/agent.interrupt.sdk.test.ts`, and `AgentSessionWarmUp` is its
counterexample instance. `INTERRUPT_ENDS_RUN` in `CardFrames.qnt` (an
interrupt that the agent answers ends the run) has the counterexample
instance `CardFramesNoInterrupt`. `agent.interrupt.sdk.test.ts` checks the
Claude part of it; no SDK test checks the Codex part.

### Add a spec

Add a spec only when *Choose the method* leads to one.

1. Write `<Spec>.qnt` and `<Spec>_test.qnt` on the pattern of the others. Take
   the `invariant` definitions from the requirement, not from the code. Keep
   only the state that the claim needs, and include each party that can change
   the result, such as the user, the sidecar or a CLI. Mirror the fields of the
   code only when the claim is about them.
2. Give each important precondition, order, failure and edge state an
   `observation`. Declare an observation that only one instance reaches in the
   module of that instance.
3. Model each lock or guard as a `const`, and add an instance without it. That
   instance must find a violation.
   If the component must reach a state, such as the end of a close, add a
   liveness invariant and a `<Spec>Live` instance (see *Bounded liveness*).
4. Add the instances to `check.sh`, with the invariants that each
   counterexample instance must break, and a row to the table in *The specs*.
   An entry can name several invariants: the instance must break each one.
5. Decide whether to replay the spec, and give the reason in its header.
   Replay it when a change to the code can break the rule across calls, and a
   test can drive the real code. To replay it, add a `generate` line for its
   instance to `generate-traces.sh`, with a folder that starts with `app/` or `sidecar/`,
   and write a `<spec>.trace.test.ts` or a `<Spec>TraceTests.swift` on the
   pattern of the others. The line must meet the miss chance with at most
   `MAX_TRACES` traces (see *The miss chance*).

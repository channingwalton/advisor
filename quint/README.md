# Quint specs

Advisor uses executable [Quint](https://quint-lang.org) specs to explore
orders of events that can change an outcome. For each rule, choose how to
check it before deciding to model it (see *Choose the method*). We simulate
14 specs and replay traces from each of them on the code (for CardFrames, the
sidecar's half). A spec stays only while its traces are replayed: *Retired
specs* lists the specs that direct tests replaced. These are bounded samples.
A replay checks only the actions and effects the test can drive and observe.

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
| `bash quint/if-changed.sh check` or `traces` | Run `check.sh` or `generate-traces.sh` only when its result can change (see below) |
| `devtool check` (`mise run commit-check`) | The commit check: it runs `if-changed.sh check` and `if-changed.sh traces` first, so that its `swift test` and `npm test` replay traces that agree with the specs |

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

The seed is fixed. So the result of `check.sh` and the traces depend only on
the specs, the scripts, the settings and the versions of Quint and `jq`, and
a change to the app or to the sidecar cannot change them. `if-changed.sh`
makes a key from those inputs. When a run passes, it keeps the key in
`build/quint-stamps/`, and the next run with the same key does nothing
(`traces` also runs when a manifest is missing). `FORCE=1` runs the script.
`mise run quint-check`, `mise run quint-traces` and the two scripts
themselves always run. After a change to a spec, the commit check thus takes
10 minutes or more, and after any other change it runs only the builds and
the tests, which still replay the traces.

CI (`.github/workflows/ci.yml`) installs the same Quint, and has the same
rule, with the cache of GitHub Actions. The `traces` job writes the traces
on Linux, or takes them from the cache when no file in `quint/` changed
(the Markdown files do not count), and the app and sidecar jobs download
them before their tests. So the replay tests always read traces that agree
with the specs of the commit. The `quint` job runs `check.sh`, also only
after a change in `quint/`. A job saves its cache only when it passes, so a
failed check runs again on the next push. GitHub removes a cache that no run
used for 7 days, and the next push then runs Quint again.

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

A replay calls the real object with the values picked in each step. Compare
the result and observable effects against the abstract history. For example,
Transcript checks that each reader's previous and unseen entries together
cover the conversation. DocumentRequestHandlers checks which captures are
still alive and the frames they received. Inspect private state only where
the relevant claim would otherwise be invisible, such as a bound on retained
work. A test that finds no trace files fails.

A complete generation writes a manifest for each of Swift and the sidecar.
The commit check, CI and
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
  replay -->|"for each state: call the action,<br/>then compare results and effects"| verdict{Equal?}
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
(`RecordingCloseReplay`, `RecorderLifecycleReplay`).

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

A component can assume a rule that another spec checks under its own
assumptions. AutoPipeline, LanePool and QueryLanes assume that each card and each
agent turn ends. CardFrames checks it for a card, and the timeout tests of
`agent.test.ts` and `codex.test.ts` check it for an agent turn.
RecordingControl assumes that each start operation ends, which
RecorderLifecycle checks, and RecorderLifecycle assumes that each call of a
speech engine returns. No timeout covers that last one
(`RecorderLifecycleWedged`): only the deadline of the close does (see
RecordingClose).

Some things can wait for ever by design, and the invariants leave them out:
after a failed classify, the lines wait for the next line (`refed` in
AutoPipeline, issue #43).

These specs have no `<Spec>Live` instance, because nothing in them waits for a
later step of the component:

| Spec | Why |
| --- | --- |
| AsyncQueue | `push` gives its value to a waiting call in the same step, and `end` releases every waiting call (`noValueAndWaiterTogether`) |
| Transcript | Each call returns its result at once, and nothing waits |
| ClassifierSession | Each pass is one turn of the agent session, and the timeout tests of `agent.test.ts` and `codex.test.ts` check that the turn ends |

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

Each spec is replayed. For CardFrames, the replay drives the sidecar's half.

| Spec | Source | Abstract model | Main invariants | Replay |
| --- | --- | --- | --- | --- |
| AsyncQueue | `sidecar/src/agent.ts` (`AsyncQueue`) | The values pushed and the result of each `next()` call | `fifo`, `noOvertake`, `noValueAndWaiterTogether`, `doneOnlyAfterEnd` | yes |
| Transcript | `sidecar/src/lanes.ts` (`Transcript`) | The conversation, and the entries that each reader's session has had | `cursorsCountReceived`, `resultsAgree`, `recapAndDeltaCoverAll` | yes |
| LanePool | `sidecar/src/lanes.ts` (`LanePool`) | The set of lanes that the caller holds | `namesUnique`, `busyIsClaimed`, `shedOnce`, `freeAgrees`; liveness: `waitersServedInTime`, `poolSettlesInTime` | yes |
| QueryLanes | `sidecar/src/lanes.ts` (`QueryLanes`) | The set of queries in flight | `namesUnique`, `busyIsClaimed`, `shedOnce`, `takeAgrees`; liveness: `lanesSettleInTime` | yes |
| ClassifierSession | `sidecar/src/trigger.ts` (`ClassifierSession`, `classifyOn`) | The session prompt that the agent's conversation holds | `knownContextIsHeld`, `okPassSawContext`, `newConversationHasNoUpdate` | yes |
| AutoPipeline | `sidecar/src/autoPipeline.ts`, with `Transcript` and the session handlers of `main.ts` | The history of lines: judged, given up or skipped, and the research that started | `noDoubleJudge`, `linesAccounted`, `oneClassifyAtATime`, `queueBounded`, `lanesAgree`, `noCardBehindWarmUp`; liveness: `linesSettleInTime`, `researchSettlesInTime` | yes |
| CardFrames | `sidecar/src/lanes.ts` (`runCard`), `guardedRun.ts`, `cancel.ts`, `Card.apply` in `SidecarManager.swift`, `stopAgents` in `AppServices.swift`, and `onCancelCard` and `onDeleteCard` in `TranscriptView.swift` | The frames that each card sent, with their bodies, the cards that the user stopped, and what the app shows | `openFirst`, `terminalIsFinal`, `terminalHoldsWholeText`, `throttleSpacing`, `textFramedInTime`, `cancelWins`, `localCancelStands`, `activityOnlyWhileResearching`; liveness: `runsEndInTime`, `cardsSettleInTime`, `stoppedRunsEndInTime` | the sidecar's half |
| OneShotLanes | `sidecar/src/oneShot.ts` (`OneShotLanes`), `lanes.ts` (`OneShotSlots`), `cancel.ts`, `guardedRun.ts` | The frames of each request, and the cancels that reached it | `capHolds`, `everyRequestAnswered`, `cancelledBounded`, `noFrameAfterCancel`, `endedRunAnswered`; liveness: `requestsSettleInTime` | yes |
| DocumentRequestHandlers | `App/Sources/Advisor/SidecarManager.swift` (`DocumentRequestHandlers`) | The status of each request, and the frames that it got | `handlersAreOpen`, `noFrameAfterTerminal`, `statusAgreesWithFrames`; liveness: `requestsSettleInTime` | yes |
| SidecarSupervisor | `App/Sources/Advisor/SidecarManager.swift` (`SidecarManager`), `SidecarTasks.swift`, and `stopAgents` and `releaseRecording` in `AppServices.swift` | The history of each request, the live session, the generation that runs each card, and why the restart budget was reset | `oneCardPerRequest`, `noWaitWithoutSidecar`, `liveSessionReplayed`, `noSessionAfterItEnds`, `liveSidecarUsesItsAuth`, `staleCallbackChangesNothing`, `noSpawnAfterAStop`, `noCardOnAGoneSidecar`, `budgetResetsForAReason`, `crashStatusStays`, `noAutomaticCardOutsideASession`; liveness: `requestsSettleInTime`, `supervisorSettlesInTime`, `discardedLeaveInTime`, `cardsSettleInTime` | yes |
| RecorderLifecycle | `App/Sources/Advisor/Recorder.swift` (`Recorder`), `RecorderTasks.swift` | The user's requests: listen or stop | `samplesNeedSinks`, `stoppedIsSilent`, `listeningIsLive`; liveness: `stopCompletesInTime`, `lifecycleSettlesInTime` | yes |
| RecordingClose | `App/Sources/Advisor/AppServices.swift` (the close and ⌘Q), `QuitSequence.swift`, `TeardownWaits.swift`, `Deadline.swift`, `SessionClose.swift` (`WindowCloseGuard`), the close paths of `TranscriptView.swift`, the note lifecycle of `SessionWriter.swift`, and the generation check and the echo delay of `Recorder.swift` | The lines that each session heard, the saved notes and their recovery copies, the notes that a close released, the calls to `writer.end()`, and the finals that wait in the echo delay when a drain starts | `noSilentLoss`, `notesHoldOwnLines`, `endOnlyOwnNote`, `endedOnce`, `keptNoteIsEnded`, `ownedUntilReleased`, `echoLandsBeforeDeadline`, `closeKeepsEchoFinals`; liveness: `closeEndsInTime`, `windowSetsUpInTime`, `quitExitsInTime` | yes |
| RecordingControl | `App/Sources/Advisor/RecordControl.swift` (`RecordingControl`), the timer of `ListeningToolbar.swift` | The time that the design counts as recording | `timerAgrees`, `startingAgrees`, `stoppedTimerStandsStill`; liveness: `startsEndInTime` | yes |
| SessionWriter | `App/Sources/Advisor/SessionWriter.swift` (the title fields), the toolbar's handlers in `TranscriptView.swift`, `renameSession`, `applyTags` | The title that the user gave the session | `writerHoldsIntent`, `diskHasIntent`, `browserAgrees` | yes |

Each spec checks one component and assumes what its neighbours do. No spec
checks that the components fit together: direct tests at the boundary between
the app and the sidecar do (see SessionFlow in *Retired specs*).

Each spec's header gives its full scope. Each test file (`<Spec>_test.qnt`)
follows the unit tests of its component.

### Counterexample instances

These instances must find a violation. `check.sh` fails if one does not.

| Instance | What it removes | Violation |
| --- | --- | --- |
| `AutoPipelineUnlocked` | The `classifying` check | Two classify passes overlap, and a line goes to the classifier twice |
| `RecorderLifecycleUnguarded` | The epoch check | A superseded start turns the microphone on after a stop |
| `ClassifierSessionLostColdTurn` | The assumption that a lost turn is never the first turn of a conversation | The conversation holds no prompt, but the session thinks that it does |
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
| `CardFramesNoTimeout` | The task timeout of a run | A hung agent holds its lane, and its card researches for ever |
| `CardFramesNoFailedFrame` | The `failed` frame of a run that fails or times out | The card never reaches a terminal state in the app |
| `CardFramesNoThrottleCancel` | `live.cancel()` at the end of a run | A trailing frame after the terminal frame shows the card as streaming again |
| `CardFramesNoCancelFrame` | The `cancelled` frame of `handleCancel` | A card that the user skipped keeps its spinner |
| `CardFramesNoCleanup` | `cancelledCards.delete(id)` at the end of a run (the code before #55) | `cancelledCards` keeps the id of a run that ended |
| `CardFramesNoInterrupt` | The assumption that an interrupt that the agent answers ends the run (Codex stops the turn; Claude ends it with a `result`) | A card that the user stopped holds its lane until the task timeout |
| `CardFramesStreamAfterCancel` | The check in `Card.apply` of a card that Stop and Close cancelled (the code before 2026-12-08) | A stream frame in flight at Stop and Close shows the card as streaming again |
| `OneShotLanesUnregistered` | The reply and summary lanes in the lists that a cancel searches | A cancelled reply sends frames after its cancelled frame |
| `OneShotLanesNoCleanup` | `cancelledCards.delete(id)` in the `finally` | The set grows (#55). A test run that reuses a cancelled id sends no frame |
| `OneShotLanesUnguardedLane` | `OneShotSlots.take`: the lane is made before the slot is taken, and a throw fails the request | A reply or a document task whose lane cannot be made keeps its slot, and gets no frame |
| `OneShotLanesNoTimeout` | The 180 s timeout of an agent turn | A hung agent holds its slot, and its request is never answered |
| `OneShotLanesNoSlotRelease` | `release()` of the slot in the `finally` | The slot stays taken after the run ends, and the cap refuses later requests |
| `SessionWriterUnchecked` | The `sessionStart` check of the toolbar's handlers | The reset of the toolbar at the end of a session blanks the note's title |
| `SessionWriterNoRefresh` | `browserRefreshPending` | A live rename never reaches the Sessions browser |
| `SessionWriterRenameNoRefresh` | The refresh of `renameOwnedNote` (the code before 2026-12-04) | A rename from the Sessions browser whose write fails never reaches the browser |
| `AutoPipelineNoRerun` | `rerunWanted` | A line that comes during a classify waits for ever when nothing more is said |
| `AutoPipelineNoCardDrain` | The `drain()` at the end of a card | Queued research waits for ever on a free lane |
| `AutoPipelineNoWarmUpDrain` | The `drain()` at the end of a warm-up (#168) | Research that waits for the lane of the warm-up waits for ever |
| `LanePoolNoReleaseTrim` | The `trim()` of `release` | An excess lane keeps its CLI after its card |
| `LanePoolNoReleaseDrain` | The caller's `drain()` after a release | A card waits for ever on the lane that came free |
| `QueryLanesNoReleaseDrop` | The drop of an extra or retired lane in `release` | The lane stays listed, with its CLI, after its card |
| `DocumentRequestHandlersNoFailAll` | `failAll` when the sidecar's process ends | The open requests of a sidecar that ended wait for ever |
| `DocumentRequestHandlersSilent` | The assumption that a running sidecar answers each request that it got | A document request waits for ever: the app has no timeout of its own for it |
| `RecorderLifecycleNoBudget` | The restart budget | A source that cannot start is tried again for ever |
| `RecorderLifecycleWedged` | The assumption that each call of a speech engine returns | The operation holds the lifecycle chain, and a stop behind it never runs (#140) |
| `RecordingControlNoStopMark` | The write of `stoppedAt` at the end of a start that captured nothing | The session shows as idle, and neither Listen nor Resume does anything |
| `RecordingControlWedged` | The assumption that each start operation of the recorder ends | The control shows "starting" for ever |
| `AsyncQueueNoHandOver` | The waiting call that `push` serves | A later call takes the value before the call that waits |
| `AsyncQueueNoRelease` | The release of the waiting calls in `end()` | A call waits after the end of the queue |
| `TranscriptClearKeepsCursors` | The reset of the cursors in `clear` | A reader skips the first lines of a new session |
| `TranscriptForgetKeepsCursor` | The reset of the cursor in `forget` | A new agent session never gets the lines that the dropped one had |
| `OneShotLanesNoCap` | The check of the cap | More replies or document tasks run at the same time than the cap allows |
| `CardFramesNoInterval` | The interval of the throttle | A frame goes to the app for each piece of text |
| `CardFramesNoTrailing` | The trailing timer of the throttle | The last text before a pause of the agent does not show |
| `AutoPipelineNoQueueBound` | The bound of the research queue | The queue grows without end |
| `AutoPipelineNoWarmUpHold` | The warm-up that marks its lane as busy (#168) | A card starts on the lane of the warm-up, and waits behind its turn |

`ClassifierSessionLostColdTurn` shows what goes wrong without a behaviour of
the Claude CLI, not without a guard in the code.
`sidecar/src/agent.interrupt.sdk.test.ts` checks that behaviour on the bundled
CLI: a first turn that fails or is interrupted stays in the conversation with
its recap. If a new CLI fails that test, this instance shows the fault that
follows. The same test checks that an interrupted turn ends with a `result`.
Without that, a warm-up that times out can take the result of the next task
(the retired `AgentSessionWarmUp` showed it). In the same way,
`SidecarSupervisorSilent` shows what goes wrong without an assumption about
the sidecar: a running sidecar answers each request that it got.

### Assumptions across components

A counterexample can expose a real risk even when the script expected it.
For each assumption, identify who enforces it, how to check that boundary
and what happens if it fails. Bring unresolved trade-offs to the developer.

| Claim under pressure | Evidence and decision |
| --- | --- |
| An old Skip can arrive during a follow-up | **Enforced.** The app gives each new turn its own id. `AwaitedCardsTests.swift` drives the message handler and `protocol.test.ts` checks the sidecar's use of the id. Both cover repeated summaries too. |
| A running sidecar eventually answers | **Open.** `SidecarSupervisorSilent` and `DocumentRequestHandlersSilent` show a stuck request. The app handles process exit, but a live, silent process can still leave a request waiting. An app deadline would also have to handle slow, legitimate replies. |
| Each speech engine operation returns | **Open.** `RecorderLifecycleWedged` and `RecordingControlWedged` show what can block. The close deadline limits waiting at close. Ordinary start and stop still depend on the engine. |
| An acknowledged interrupt ends the run | **Partly checked.** `CardFramesNoInterrupt` shows why this matters. The Claude SDK test exercises the real CLI. The equivalent Codex contract still needs independent evidence. |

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
  the steps that each spec names. The Swift specs assume the main actor. No
  check covers the lock of `MainThreadWatchdog` (see *Retired specs*).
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
  the scripts do not check that implication. No spec follows a whole path
  through the app and the sidecar.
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

Start with the behaviour the user needs. For a modelled design change,
check the rule in the model first. A local rule in the same file may need
only a direct test.

```mermaid
flowchart TD
  claim["Claim and failure example"] --> choice{"What could fail?"}
  choice -->|Local rule| direct["Unit or property test"]
  choice -->|External contract| boundary["Integration test"]
  choice -->|Competing actions| design{"Would a model change the decision?"}
  design -->|No| direct
  design -->|Yes| model["Explore the orders in Quint"]
  model --> witness["Replay or targeted regression"]
  direct --> check["Check the real behaviour"]
  boundary --> check
  witness --> check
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
three are copies from
[quint-co/quint](https://github.com/quint-co/quint/tree/main/skills), installed
as its README describes (`gh skill install quint-co/quint --all --pin main`,
with project scope). The `metadata` block in each `SKILL.md` records the source
and the tree SHA. The install adds no licence, so keep the `LICENSE` file
(Apache License 2.0) in each folder. To update them, run `gh skill update`, then
read the diff before you commit. Do not edit any of the four here, which are
all copies.

### Choose the method

Choose for each claim, including changes to components already in the table.
[DECISIONS.md](../.agents/skills/quint-mbd/DECISIONS.md) compares the methods.

1. State the rule in one sentence. Give an input or a plausible history that
   breaks it, who controls each event and what the user would observe.
2. Choose the cheapest check that distinguishes the correct behaviour from
   that fault. Try types or a unit test for a local invariant, generated
   histories for one caller with an explicit clock, and a real integration
   test for an API, file, process or SDK contract.
3. Consider Quint when independent actors can reorder effects and a few
   examples would leave a material question unanswered. Name the competing
   orders, the decision the model informs and the gap in the simpler check.
   Discuss consequential choices and assumptions with the developer before
   settling on the approach. Include the cost of keeping the model and any
   replay in step. Record the decision and reason in the plan, issue or
   change description.
4. For a one-off design question, try a small model in `quint/experiments/`
   (outside `check.sh`). Record the finding, preserve the regression on real
   code and remove the experiment. Retain a spec only when it will keep
   testing a risk as the design evolves, and when a replay can test the
   implementation through an observable boundary. Nothing ties a spec with
   no replay to the code: a change to the code can make it false, and no
   check fails. So a model that cannot be replayed stays an experiment.
5. Reassess an existing model when its rule changes. Keep it in step while
   it carries a distinct claim. Before retiring it, map its invariants,
   scenarios and counterexamples to replacement checks and show those
   checks catch the faults. Name any coverage lost.

### Which histories to keep

Keep a small model where the order of independent actions still matters.
For example, AsyncQueue has producers, waiting readers and an end signal.
Its replay checks which reads resolve and drains the queue to check the
whole sequence. Transcript checks what happens when an earlier read is
acknowledged after a new line arrives. DocumentRequestHandlers checks
delivery and release when cancellation, terminal frames and process exit
compete. Revisit these choices if a direct test covers the same orders at
lower cost.

### Retired specs

Direct tests on the real code took the place of these specs. For each one,
the tables name the tests, the faults that the tests caught in trial changes,
and the coverage that was lost. A trial applied one fault to the code, ran
the tests and removed the fault again.

#### Local timing rules (2026-12-19)

One caller supplies the events and clock to each of these policies. The
Swift tests in `App/Tests/AdvisorTests/TimingPolicyTests.swift` enumerate
all short histories over selected inputs. The existing example tests keep
the named scenarios. The surrounding asynchronous protocols retain their
own checks.

| Retired spec | Swift evidence | Faults caught in trial changes |
| --- | --- | --- |
| WriteDebounce | `writeDelayFollowsThePendingChanges` computes the deadline from the oldest pending change and latest edit. `WriteDebounceTests` covers quiet periods, the cap and a new batch. | Omitting the maximum wait or the reset after a write |
| RestartBudget | `restartGrantsFollowTheSlidingWindow` compares grants and retained attempts with the full history. `CaptureRecoveryTests` covers exhaustion, refill and refusals. | Removing the limit, counting refusals or expiring an attempt one tick late |
| StallDetector | `stallReportsFollowTheUnansweredPings` checks ping admission, first report at or beyond the threshold, suppression and reply duration. `StallDetectorTests` covers healthy and repeated stalls. | Repeating a report or failing to reset on reply |

The trials applied each fault separately to a temporary copy of the Swift
policy. The tests cover the selected inputs through five calls or events
(six for stalls), with an extra deadline probe for writes. For each set of
inputs they also sample 128 reproducible histories of 40 steps. They no
longer compare the internal flag and timestamp layout at every step. The
budget still checks retained storage.

#### One caller, or no replay (2026-12-20)

TranscriptAutoScroll had a replay, but one view supplies all its events on
the main actor, so generated histories check the same rules at a lower cost
(step 2 of *Choose the method*). The other specs had no replay: nothing tied
them to the code (step 4).

| Retired spec | Evidence on the real code | Faults caught in trial changes | Coverage lost |
| --- | --- | --- | --- |
| TranscriptAutoScroll | `theFeedFollowsTheUserThroughEveryHistory` (`TranscriptAutoScrollHistoriesTests.swift`) is the scroll view. It keeps the geometry and the user's intent, calls the real policy as `TranscriptView` does, and visits each state that the events of the spec reach in the spec's instance. After each event it checks the rules of the spec (`layoutKeepsFollow` is part of `followAgrees`), `readsEntry`, and that nothing scrolls while the user types. It must reach each of the 23 observations of the spec. `TranscriptAutoScrollTests` keeps the named scenarios. | No clamp check (#109). No stop at a jump, and no entry hold (#176). No entry check at the end of a scroll. A scroll that does not end the entry hold. No hold at a card toggle. A hold that a change of the content, or a view at the bottom, does not end. A rest tolerance as large as the bottom tolerance. A restart only within the rest tolerance. No follow for content that fits. A scroll while the user types. | None in the model: the test visits every state of the instance, and the runs of the spec were a sample. The assumptions about the reports of SwiftUI are now in the header of the test. |
| MainThreadWatchdog | `stallReportsFollowTheUnansweredPings` (`TimingPolicyTests.swift`) and `StallDetectorTests` check the detector that the class feeds: one ping at a time, a report at the threshold and once for each stall, and the reply. | Each tick sends a ping (`MainThreadWatchdogRepeatedPing`). A stall reported at each check. | A tick and an answer that interleave without the `NSLock` (`MainThreadWatchdogUnlocked`). No test drives the class: its timer, its two `lock.withLock` bodies and the call of `sample`. The rule is local: each use of the detector is in a `lock.withLock` body. |
| SessionFolderWatch | `SessionFolderWatchTests`: the filter (`reports`), a real FSEvents stream (`req_sessions_reload_on_disk`, `theWatchFollowsANewFolder`, `theWatchCanMoveFromInsideABatch`), and two tests that call `receive`: `aReportRunsOnTheTurnAfterTheStreamsCallback` and `aReportAfterTheWatchIsReleasedDoesNothing`. | A report inside the callback (`SessionFolderWatchUndeferred`). A report that keeps a released watch alive. A watch that stays on the old folder. A report of the live note. | The reloads of `SessionsView` for a report and for a new session folder (`SessionFolderWatchNoReportReload`, `SessionFolderWatchNoConfigReload`): view code, which the spec modelled but no test drives. A failed `FSEventStreamStart`, which a test cannot force. |
| AgentSession | `agent.test.ts`: the example tests of #46, #57, #142, `#classifier-recap` and `#result-error`, and one new test that plays every order of 5 events that the callers allow, with 3 tasks at most (run, text, result, timeout, reset, interrupt, the end of the CLI), and compares the session with a model in the test: `each task of a Claude session settles with the first event that reaches it, in every short order of events`. | 17 faults, among them: no timeout of `run` (`AgentSessionNoTimeout`), text or a result that goes to another task, a loop that uses the pending array of a newer spawn, a reset or a CLI end that settles nothing, a recap on each task, no new CLI after a wedged turn. Four of them failed only the new test. | Histories of more than 5 events, and more than one old CLI at a time. What follows when an interrupted turn ends with no `result` (`AgentSessionWarmUp`): only `agent.interrupt.sdk.test.ts` checks that assumption, on the real CLI. The class outside the callers' rule of one task at a time. The fields that the spec compared, which a caller cannot see. |
| CodexSession | `codex.test.ts`: the example tests of `#codex-session-fifo`, `#codex-session-reset`, `#codex-session-cancel`, `#codex-connectors` and the timeouts, and one new test that plays every order of 6 events, with 3 tasks at most (run, the end or the failure of a setup and of a turn, timeout, reset, interrupt): `a Codex session runs one turn at a time, in run order, in every short order of events`. | 12 faults, among them: no `active` check in `drain` (`CodexSessionUnlocked`), no timeout (`CodexSessionNoTimeout`), no `drain()` in `finish` (`CodexSessionNoFinishDrain`), the newest queued task first, a stop that keeps the thread, a cancel that keeps the queue. One of them failed only the new test. | Histories of more than 6 events: three tasks behind a hung turn need 7. The fields that the spec compared. |
| SessionFlow | Each guard of the spec has a direct test at the boundary, in `AwaitedCardsTests.swift` (`#close-awaited-cards`, `#lost-requests`, `#card-run`), `SidecarAuthenticationTests.swift` (`#sidecar-crash`, `#notes-after-restart`) and `CardSettledTests.swift` (`#close-cancel-stands`). The replay of SidecarSupervisor also failed in the trials of the first four faults and of the output after a crash. `protocol.test.ts` checks the sidecar's use of the run id. | A card that no request awaits is taken. A crash that does not fail the awaited requests, or the cards that research. A restart that does not send the session. No local cancel in `Card.apply`. No check of the card's state before a follow-up. Output that is handled after the crash. A follow-up that uses the card id again. The run timeout of the sidecar is in the trials of AgentSession and CodexSession. | Random orders across the app and the sidecar: the tests check the named histories only. The spec's model of the pipes, and of a second window, has no direct test. |

In the SessionFlow trial of the reply lock, the removal of `!replying` alone
from `Card.canReply` failed no test: `state == "done"` already refuses a card
that answers a follow-up, because a follow-up sets the state to `streaming`.
The removal of both checks failed `req_card_run_lateSkipCannotUnlockReply`.

### Update a spec

1. Identify the relevant claim and the parties involved. If the existing
   spec already covers it and the implementation diverges, reproduce that
   divergence directly in a replay or regression test. Leave the correct
   rule intact.
2. For a design change, express the requirement as an invariant or scenario.
   Include the relevant failure or interleaving. Show the old design failing
   and keep a witness that the critical order remains reachable.
3. Change the design and run `bash quint/check.sh`. If a counterexample
   depends on an environment assumption, check whether the real system
   enforces it. If it can occur, fix the design or document the remaining
   risk and decision. A passing negative test alone cannot settle that.
4. Exercise the same fault on the real code. For replay, regenerate with
   `bash quint/generate-traces.sh <Spec>`. If the replay cannot drive that
   order, add a targeted regression at the boundary.
5. Change the code, run the checks and keep the spec, tests and decision
   together. Git ignores the traces.

### Assumptions about the CLIs

The specs model the Claude and Codex CLIs as an environment. When the code
relies on a behaviour of a CLI:

1. State the behaviour as a `const` of the spec, and make the environment
   actions follow it.
2. Check the behaviour on the real CLI in a `*.sdk.test.ts`.
3. Keep an instance without the behaviour as a counterexample in `check.sh`.
   It shows what goes wrong if a new CLI fails the SDK test.

For example, `INTERRUPT_ENDS_RUN` in `CardFrames.qnt` (an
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
3. Add a counterexample instance, or a liveness invariant with a
   `<Spec>Live` instance (see *Bounded liveness*), only for a risk that you
   can name: a guard whose removal a plausible change could make, or a state
   that the component must reach and that a replay or a direct test cannot
   show. Each instance is one more simulation in `check.sh` on each change
   to a spec, and a row to keep in step. The liveness checks and the 18
   instances that #170 added found no fault in the code. Where a fault trial on
   the real code (remove the guard, and see a test fail) shows the same
   thing, prefer the trial, and record it in the change description. For a
   lock or a guard that has an instance, model it as a `const`: the instance
   without it must find a violation.
4. Add the instances to `check.sh`, with the invariants that each
   counterexample instance must break, and a row to the table in *The specs*.
   An entry can name several invariants: the instance must break each one.
5. Replay the spec (see step 4 of *Choose the method*). The replay must
   drive the relevant orders and observe a result that distinguishes a
   faulty implementation. For a part that it cannot drive, name the targeted
   test or the remaining gap in the header. To replay it, add a `generate` line for its
   instance to `generate-traces.sh`, with a folder that starts with `app/` or `sidecar/`,
   and write a `<spec>.trace.test.ts` or a `<Spec>TraceTests.swift` on the
   pattern of the others. The line must meet the miss chance with at most
   `MAX_TRACES` traces (see *The miss chance*).

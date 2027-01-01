# Advisor — Design

**Status:** Living document. The sections down to *Trade-offs made* describe the
system as it is (checked against the code 2026-10-18, v0.4.7). *Milestones* and
the dated sections after it are the decision history. Each entry gives the
decision, the reason, the rejected alternatives and the residual risks. The
issue or commit that an entry names holds the detail (entries compressed
2026-11-01). Where a later change overturned an entry, the entry carries a
forward pointer.

**Input:** [REQUIREMENTS.md](REQUIREMENTS.md)

## Overview

Two processes on one machine:

```mermaid
flowchart LR
  subgraph app["Swift app (App/)"]
    mic["AudioCapture<br/>mic: AVAudioEngine or AVCaptureSession"]
    sys["SystemAudioCapture<br/>ScreenCaptureKit"]
    stt["AppleSpeechEngine ×2<br/>SpeechAnalyzer, on-device"]
    rec["Recorder<br/>clean-up + echo dedup"]
    store["TranscriptStore<br/>utterances · cards · notes"]
    feed["Feed / FeedView<br/>Recording + Sessions windows"]
    writer["SessionWriter<br/>markdown notes"]
    sm["SidecarManager<br/>spawn · supervise · auth"]
  end
  subgraph sidecar["Node sidecar (sidecar/)"]
    main["main.ts<br/>protocol dispatch"]
    auto["AutoPipeline<br/>debounce · classify · dedup · queue"]
    cls["Classifier (trigger.ts)<br/>persistent session"]
    lanes["Card lanes (lanes.ts, oneShot.ts)<br/>research pool · query · transient"]
    backend["Agent backend<br/>Claude Agent SDK or Codex"]
    tools["WebSearch · WebFetch · Read/Grep/Glob<br/>+ the user's own connectors, sandboxed"]
  end
  mic --> stt
  sys --> stt
  stt --> rec --> store
  store --> feed
  store --> writer
  rec -- utterances --> sm
  sm -- cards --> store
  sm <-->|NDJSON over stdio| main
  main --> auto --> cls
  auto --> lanes
  main --> lanes
  lanes --> backend --> tools
```

The Swift app owns everything realtime and visual; the sidecar owns everything that thinks. Only text crosses the boundary.

## Components

Detail and rationale live in the dated sections below; this is the map.

### Swift app

**Capture.** Mic via an `AVAudioEngine` tap on the default input, or an `AVCaptureSession` for a chosen non-default mic (`AudioCapture`; see *Non-default mic selection*). System audio via a `ScreenCaptureKit` audio-only stream (`SystemAudioCapture`, with a permission preflight). Both delivered as 16 kHz mono Float32, tagged `me` (mic) / `them` (system). Apple's echo cancellation is off (see M2).

**Transcription.** Apple SpeechAnalyzer/SpeechTranscriber (macOS 26), on-device, one engine per source (`AppleSpeechEngine`), locale from the `sttLocale` preference. Streaming with built-in endpointing; volatile (in-progress) text shows at the feed tail. `Recorder` takes each final result, drops `um`/`uh`/`er`/`erm` and immediately repeated words (`cleanedTranscript`) and non-speech junk, then dedupes echo: while system audio is captured a mic final is held 1.5 s, and dropped if its distinctive words (>3 chars) overlap ≥0.7 (on the smaller set) with a `them` line from the last 15 s — or, for a short reply with no distinctive word, exactly matches one. A `them` line arriving later also removes a matching mic line from the previous 12 s. Emits `Utterance{id, time, source, text, latencyMs}` (`text` is mutable for corrections). Start, recovery and teardown run on one serial lifecycle queue. (Originally whisper.cpp; see *STT engine switch* and *Whisper removed*.)

**AppServices.** Launch-lifetime owner of the shared `TranscriptStore` (utterances, cards, editorial notes, volatile text, status), `SidecarManager` and `SessionWriter`, started from the Sessions scene so saved sessions can be queried with no recording open. The `Recorder` belongs to the recording window and is held weakly. Scenes (`AdvisorApp.swift`): **Sessions** (the main window, opens at launch), **Recording** (a single-instance SwiftUI `Window`, ⌘N; never auto-opens) and **Settings**. There is no menu-bar item and no `NSPanel`: the recording window's **Float** toggle raises it to `.floating` level on all Spaces.

**Recording window** (`TranscriptView`, `ListeningToolbar`, `ComposerForm`, `RecordControl`). Toolbar: Listen / Stop / Resume with the timer (Stop is resumable), mic mute, audio source, then Ask and Note, the folder indicator, Name, Context and Tags chips, Auto cards, Hide Transcript, Summarise, Float and Export. Ask (⌘K) sends a free-text query and Note (⇧⌘N) an editorial note, each from a popover. Closing the window ends the session; if cards are still researching, `WindowCloseGuard` (`SessionClose.swift`) asks whether to wait for them or stop them. ⌘Q runs the same close through `QuitSequence` (`AppServices.shutdown`, 5 s deadline, then a synchronous save, sidecar stop and `_exit`).

**Feed** (`Feed`, `FeedView`). One model and view for both windows: transcript runs (paragraphs with their time in the margin), cards anchored under the line that triggered them, editorial NOTE cards (`FeedNoteView`) and headings, in chronological order. The live feed follows the tail, also the interim line, unless the user scrolls up away from it. Right-click a line for AI actions (Answer / Context / Fact check), a correction, or Add note. Cards collapse, copy, skip or delete, and take follow-ups. Each window supplies its behaviour through `FeedActions`. A card link opens only an `http`, `https` or `mailto` address: the card renderer, `MarkdownText`, removes every other link (see *A card link opens only a web or mail address*).

**Sessions browser** (`SessionsView`, `SessionArchive`, `SessionDetail`, `TranscriptDoc`, `NoteEdit`, `AnswerPanel`). Master/detail: search (a `#tag` term filters by tag) and a date-grouped list with folders (each folder can hold a default context and tags, and has its own record button); the detail renders the saved note through the shared feed. Ask and Summarise stream into the Answer panel and can be stopped; research actions, follow-ups, corrections and notes work on saved notes too. Edits splice the note's lines (`NoteEdit`) and decline if the note changed underneath; the note still being recorded is read-only there.

**SessionWriter** (with `SessionMarkdown`). One markdown note per session, `yyyy-MM-dd-HHmmssZ.md` (UTC, see *Session filenames and model responses*), in the session folder (the `sessionDir` preference, default `~/Library/Application Support/Advisor/sessions/`) or a folder sub-directory of it. Frontmatter: `name`, `started`, `ended`, `context`, `tags`. Body: an optional `# Summary`, then `# Transcript` with cards and NOTE blocks inline as blockquotes at their place in the conversation; the Sessions browser appends Ask answers under `# Follow-ups`. Each card is written as `Card.persisted`: a finished card as it stands, one mid-follow-up or mid-re-summarise as its last completed answer, one still on its first run not at all. Rewritten 2 s after the last change, and at most 10 s after the first change not yet written (`WriteDebounce`, #141); transcripts only, no audio; the vault is never written. **Export** copies the note byte-identical (`SessionWriter.export`).

**SidecarManager.** Spawns the Node sidecar and supervises it: on a crash it fails every still-researching card and pending document request, restarts with exponential backoff (1/2/4/8 s, capped 8 s, ≤5 attempts; a crash after a >60 s healthy run resets the budget; a session start that replaces the process, because none runs or the authentication changed, resets it too), then replays `session_start` plus the lane/auto config (not the utterance history — the classifier session is gone), and after `session_start` the notes that the session shows (see *A restarted sidecar gets the session's notes*). When the attempts are spent, Resume on the stopped session starts it again with a fresh budget (`restartIfDown`, see *Resume starts a sidecar that is down*). A deliberate `stop()` cancels any pending restart. Authentication: subscription by default; in API-key mode the Keychain key is injected as `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` at spawn (`apiKeyEnv`), and each session start re-reads it, replacing the process if it changed. Saved-session requests route back by request id (`discardDocumentRequest` drops one and cancels it). Sends to a dead sidecar set the status, except after a crash, where the crash status stays (see *A crash status is not replaced by its results*). A question, a right-click action or a summary that is not sent shows as a failed card (see *A request sent while no sidecar runs fails visibly*). Transport: newline-delimited JSON over stdin/stdout — no port management, lifecycle tied to the parent, trivially debuggable. The sidecar's stderr goes into the app's log file.

**Logging.** All app and sidecar diagnostics go through `FileLog` (`Log.swift`) to `~/Library/Logs/Advisor/advisor.log` — the standard macOS user logs folder, so the file shows up under Console.app → Log Reports and survives a packaged run (where stderr goes nowhere). The app is the *sole* writer: its own lines arrive via `appLog.write`, the sidecar's stderr is captured by `SidecarManager` and funnelled in via `appLog.appendSidecar` (lines reassembled across chunk boundaries, each wall-clock-timestamped). One serial queue → no write contention and a single chronological timeline that interleaves app and `[sidecar +Xs]` lines. Mirrored to stderr too for dev runs. Rotates by size (5 MB), keeping one previous file (`advisor.log.1`). Only a process named `Advisor` writes there: any other, such as a test runner, logs to a temporary folder, because test runs once filled both files and pushed the real sessions out (found 2026-12-31). A watchdog (`MainThreadWatchdog.swift`), started in `applicationDidFinishLaunching`, pings the main queue each second from its own queue; when a ping goes unanswered for 5 s it logs the stall and runs `/usr/bin/sample` on the app into `hang-<n>-<UTC time>.txt` beside the log. It measures from the unanswered ping, not from the last answer, so a late tick under App Nap is not a stall, and the logged length counts from the ping, not from the start of the stall. A stall of about 7 s or more is caught: its first ping goes out up to 1 s after it starts, and a ping tick that fires late moves the report one tick later. App Nap can delay ticks more. If `sample` fails, the log gives its exit status or the launch error, and the file can be missing or incomplete. After a sample is saved, it keeps the newest five by `n`, because the clock can go back. The recording window's close guard logs each window's first responder. Both came from a hang on close (2026-10-31) that left no trace in the log and that could not be reproduced.

**Preferences.** `~/Library/Application Support/Advisor/config.json`, mirrored by `Preferences.swift` and `sidecar/src/config.ts` (App-only fields such as `sttLocale`, `authMode`, saved contexts, standard questions and tags never reach the sidecar; `logTranscriptText` does, for the sidecar's utterance line, and `sessionDir` does, for `readPastSessions`). Tabs: Agent (provider, model, effort, authentication, connector actions), Files (the folders that the agents may read, and whether they may read past sessions), Triggers, Transcription, Contexts, Questions, Tags, General (appearance, session folder, transcript text in the log).

### TS sidecar

**main.ts.** Reads NDJSON from stdin and dispatches it; holds the live session prompt (seeded by `session_start`, replaced by `session_context`, prefixed to each task), the lane pools and the one-shot lanes (`oneShot.ts`). Sends `hello` on startup. Stray rejections and exceptions are logged, not fatal (issue #45).

**AutoPipeline** (`autoPipeline.ts`). Each utterance or note restarts a 1.5 s quiet debounce; then the classifier gets only the lines past its cursor, consecutive same-source lines merged. The cursor commits only on a successful classify (a failed window is re-fed, up to 3 times). A pass that starts a new classifier session or thread also carries the last 8,000 characters before its window, as context only (#116). New subjects are deduped for 10 minutes (normalised in any script), queued (≤20) and dispatched to free research lanes, anchored to the last line of the window. At a session start, the warm-up of a research lane holds that lane as a card does, and its end releases the lane and dispatches the queue (`warmUp`, #168). Turning Auto cards off drops the pending classify, queued research and any in-flight classify result.

**Classifier** (`trigger.ts`). A persistent session on the shared provider and model, offered no tools (`noTools`; on Codex, no web search or network) and none of the user's settings; returns triggers of kind `question | context | factcheck` (only the kinds enabled in Preferences, at most 2 per pass) with a subject and query, steered by the sensitivity preference (conservative / balanced / eager) and by the live session prompt, which a conversation gets once and again after each edit. After 30 passes the session starts a new conversation, which opens with the recap (see *The classifier starts a new conversation every 30 passes*). Warmed at session start; 30 s timeout. A `question` becomes an `answer` card.

**Card lanes** (`lanes.ts`, and `oneShot.ts` for the one-shot lanes). Every card-answering session takes `cardLaneOptions`: one system prompt (`buildResearchSystem()`: persona plus fixed operating rules — lead with the answer, notes first then web, no narration, cite, say "couldn't verify", never ask), the tools `WebSearch`, `WebFetch`, `Read`, `Grep`, `Glob` plus the user's own connectors, and the effort preference. The per-task instruction comes from `researchTask` (answer / context / fact-check), `replyTask`, `summaryTask`, `documentQuestionTask` or `documentResearchTask`. Two kinds of lane:

- *Pooled, persistent* — research lanes (3 by default, 1–8 from the app) and the query lane (`QueryLanes`; a session start retires one still answering rather than aborting it — see *Ask and Note from the toolbar*; a query while it answers gets an extra lane — see *A second Ask runs beside the first*). `Transcript` keeps a cursor per lane, so each task carries only the conversation that lane hasn't seen. `runCard` opens a `pending` card, then streams into it. A failed turn resets the lane and forgets its cursor, so its next card replays the conversation. A turn that loses the conversation with no error (`TaskResult.contextLost`, a cancelled Codex turn) forgets the cursor with no reset (#112). Each card also gives the session the lines before the cursor as its `recap`, which the session sends only to a new conversation, such as a Claude CLI that stopped between cards (#126).
- *Transient, one-shot* — card follow-ups (≤3 at once), the live summary, and saved-session tasks (ask, research, follow-up, summarise; ≤2 at once). Created per request, disposed after, never holding a pool slot. `OneShotSlots` takes a slot only after the lane is made: a request over the cap, or whose lane cannot be made, fails at once with a frame and takes no slot (2026-12-04, `quint/OneShotLanes.qnt`). `OneShotLanes` holds the slots and the lanes in flight, and takes every cancel, so that the replay of its spec covers them (2026-12-16).

**Query lane.** The Ask box (a `query` card with no anchor, so it sorts in at the time of asking) and right-click actions (the action's kind, anchored under the clicked line). One at a time on the lane. A query that comes while it answers runs on an extra lane (`QueryLanes.take`), up to three busy query lanes; past that it gets a failed card that holds the question (#110). Gets its conversation through its own cursor, like a research lane.

**guardedRun / cancel** (`guardedRun.ts`, `cancel.ts`). One run skeleton for every card, reply, summary and document task: stream, then a terminal frame, all suppressed once the id is cancelled. Streaming frames go out at most every 150 ms (`throttle.ts`); before any text a card stays `pending` and carries the agent's current `activity` (see *Card text streams as it is written*). `cancel` interrupts whichever lane holds the id and answers on the right channel (`card_update` or `document_answer`).

**Agent backends** (`agent.ts`, `codex.ts`, `providers.ts`). One `Agent` interface (`run` / `reset` / `interrupt`) behind a provider registry; one provider and model serve every lane. `AgentSession` is a long-lived Claude Agent SDK session fed by streaming input, with `includePartialMessages` so text reaches a card delta by delta, loading the user's own Claude configuration (`settingSources: ["user"]` — where personal context such as notes locations belongs), `maxTurns` 40, 180 s per task. `CodexAgentSession` wraps `@openai/codex-sdk` (measured far slower for cards — see the 2026-06-13 sections).

**Sandbox.** Claude: one policy, `toolDecision` (`toolPolicy.ts`) — web, `ToolSearch`, connector reads/searches, and reads by absolute or `~` path inside the folders that the user lists as readable, outside the credential denylist; connector actions only with the preference on, unknown connector tools denied. Enforced by the `sandboxGate` PreToolUse hook and repeated in `canUseTool`. On macOS the Claude CLI and its stdio connectors also run under a Seatbelt profile built from the readable folders (`claudeSandbox.ts`). Codex: a Seatbelt profile built from the readable folders and the same denylist, the CLI running under `sandbox-exec` (`codexSandbox.ts`); connectors all or none, by the same preference, and no shell (`codexClientOptions`); local files through Advisor's own read-only Read, Grep and Glob (`localFiles.ts`), which apply `toolDecision`. Both profiles share their read rules (`seatbelt.ts`). With `readPastSessions` on, the session folder is one more readable folder (*Past sessions in cards*). See *Agent sandboxing*, *Readable folders*, *The Claude CLI runs under a Seatbelt profile*, *Codex runs under a Seatbelt profile*, *Codex reads local files through Advisor's file tools* and *Codex connectors follow the actions toggle*.

## IPC contract (NDJSON, one object per line)

Types live in `sidecar/src/protocol.ts`; `protocol/examples.json` holds one
example frame per type in each direction, and both test suites hold their
side to it (see *Protocol contract test*). Swift → sidecar:

```json
{"type":"session_start","sessionId":"...","ts":...,"context":"..."}
{"type":"session_context","text":"<live edit of the session prompt>"}
{"type":"utterance","id":"<utterance uuid>","source":"me|them","text":"...","ts":...}
{"type":"note","id":"...","text":"<editorial note>","ts":...}
{"type":"query","id":"q7","text":"...","action":"answer|context|factcheck","triggerId":"<utterance uuid>"}
{"type":"config","auto":true,"lanes":3,"logTranscriptText":true}
{"type":"cancel","cardId":"<current run or document request id>"}
{"type":"card_reply","cardId":"<fresh run id>","kind":"answer","title":"...","base":"<card's current body>","replyText":"...","transcript":"them: ...\nme: ..."}
{"type":"summarise_live","id":"s2","cardId":"s2","transcript":"..."}
{"type":"ask_document","id":"d3","question":"...","document":"<the whole saved note>"}
{"type":"research_document","id":"d4","action":"answer|context|factcheck","text":"<selected passage>","document":"<the whole saved note>"}
{"type":"reply_document","id":"d5","kind":"answer","title":"...","base":"<card's current body>","replyText":"...","document":"<the whole saved note>"}
{"type":"summarise_document","id":"d6","transcript":"<the whole saved note>"}
{"type":"session_end"}
```

`action`/`triggerId` on `query` are set by right-click actions and absent for the Ask box; `config` may carry either field alone. A card that a `query` or a new `summarise_live` opens carries that request's `id` as `request`; an automatic card has none (*A card cannot cross into the next recording*).

Sidecar → Swift:

```json
{"type":"hello","version":1}
{"type":"card","id":"...","request":"<query or summarise_live id>","trigger":"<utterance uuid>","kind":"answer|context|factcheck|query|summary","title":"...","body":"...","state":"pending|streaming|done|failed|cancelled"}
{"type":"card_update","id":"<run id>","body":"...","state":"pending|streaming|done|failed|cancelled","activity":"Searching the web for “…”"}
{"type":"document_answer","id":"d3","body":"...","state":"pending|streaming|done|failed|cancelled"}
```

The sidecar sends `hello` once at startup; the app ignores it — there is no version handshake. Card frames carry no separate `sources` or `verdict`: a fact-check's verdict and every card's citations are in the body markdown (removed 2026-10-18, see *Card sources and verdict removed*). Card ids are opaque: they carry a random per-process prefix, so a restarted sidecar cannot collide with cards the app still holds.

## Latency

The aspiration is ≤5 s from utterance to a useful card. As measured, it is not met (figures from the M4 note, the 2026-06-13 latency investigation and the 2026-10-07 *Effort preference* log):

| Stage | Now |
|---|---|
| Final transcript | SpeechAnalyzer endpointing; mic finals held 1.5 s more while system audio is captured (echo dedup) |
| Quiet before classify | 1.5 s debounce |
| Classify (warm persistent session) | ~1–1.5 s; the 5–10 s cold spawn is paid by a warm-up at session start |
| Speech → trigger | ~2 s |
| Placeholder card | at dispatch, as soon as a research lane is free |
| Trigger → first card text | median 30.5 s (p90 52.7 s) |
| Trigger → finished card | 33.4 s |

The placeholder-then-stream pattern keeps the card visible early. Until 2026-10-09 text streamed per assistant block, and the model mostly writes its answer as one block at the end, so cards filled in one go. Text now streams as it is written, and a card shows what the agent is doing until then — see *Card text streams as it is written*.

## Error handling

- **Sidecar crash** → in-flight cards fail and pending document requests fail; supervised restart with backoff and session replay (above); the status line shows the crash and each attempt; until the next spawn, a write that fails after the crash and a message dropped while no sidecar runs do not replace the crash status; once the budget is spent it asks the user to press Stop, then Resume, which starts a new sidecar in the same session. Inside the sidecar, a stray rejection or exception is logged rather than killing the process.
- **Apple STT result-stream failure** (for example a Speech helper disconnect, `NSCocoaErrorDomain` 4099) → the status line shows recovery, audio sources drain before both speech engines restart, then sources resume; simultaneous mic/system failures coalesce, and a failure during that restart stops listening with the error.
- **Lost microphone or system-audio stream** (a device change, a capture-session error, a ScreenCaptureKit stop) → only that source starts again, up to three times a minute; past that, the status line keeps a warning and the session continues. See *A lost capture source starts again*.
- **Agent failure or timeout** → the card flips to `failed` with the reason, never silently; a failed pooled lane is reset and replays the conversation on its next card; a failed classify is re-fed (bounded), and a classifier that starts again gets the recent conversation as context.
- **Authentication** → no blocking banner. An API key is checked when entered in Preferences (`AuthValidator`), and re-read at each session start; a key that later fails surfaces as a failed card.

## Trade-offs made

| Decision | Alternative | Why |
|---|---|---|
| Standalone app; MCP only as the client protocol for sources | An Advisor MCP server | MCP is request/response from a host: it cannot capture audio continuously or push cards. The agent SDKs reach Jira, Confluence and Slack as MCP clients, so the sources come with the user's connectors |
| stdio NDJSON | WebSocket/gRPC | Simplest; lifecycle coupling is a feature here |
| Apple SpeechAnalyzer, on-device | whisper.cpp (removed 2026-06-14) | Streaming endpointing, no hallucination from noise, far less echo, no native build or model to ship |
| Classifier on the shared model, persistent session fed only new lines, a new conversation every 30 passes | A dedicated Haiku call; local heuristics | One provider/model knob; ~1–1.5 s warm; quality over cost (cost tracking was removed 2026-06-14) |
| Persistent pooled lanes with per-lane cursors | A fresh agent per card | Skips the 5–10 s cold spawn; follow-ups resolve referents from session memory |
| Placeholder + stream cards | Wait for complete answer | The card is visible at dispatch, even though the answer isn't |
| Float toggle on an ordinary window | Non-activating `NSPanel` overlay | Simpler and behaves like any window; revisit if focus-stealing annoys |
| The user's own Claude config and connectors | Built-in vault/Jira/Slack integrations | Keeps the app generic: personal context lives in `~/.claude`, not in Advisor |
| Markdown session files | SQLite | Human-readable, greppable, matches "local markdown" decision; revisit if search over history gets slow |

## Milestones

- **M0 — Spike (benchmark): ✅ 2026-06-11.** whisper.cpp with Metal on the M4
  Max transcribed an 11 s sample in 130 ms (`small`) and 395 ms
  (`large-v3-turbo`). (Superseded 2026-06-14: see *Whisper removed*.)
- **M1: ✅ 2026-06-12.** Mic capture to a live transcript. The system default
  input was BlackHole, a silent virtual device, so the app chooses a real mic.
  See *Non-default mic selection*.
- **M2: ✅ 2026-06-12.** System audio (ScreenCaptureKit), `me`/`them` tags and
  echo dedup by text overlap. Apple's echo cancellation was rejected: it fails
  (-10875) on the multichannel Studio Display output, and it mutes the mic when
  it does start. The dedup is imperfect, but attribution is cosmetic here, and
  trigger-level dedup catches the duplicates.
- **M3: ✅ 2026-06-12.** Sidecar, NDJSON over stdio and on-demand query (F14).
  A global npm `omit=dev` setting makes `npm install --include=dev` necessary.
- **M4: ✅ 2026-06-12.** Trigger detection and automatic cards (F8–F10). A
  persistent streaming-input session classifies in about 1 s after the first
  call. A cold spawn for each call took about 10 s, so the original 0.5 s
  budget was not possible through the SDK. Subjects dedup for 10 minutes.
- **M5: ✅ 2026-06-13.** Persistent research and query sessions with a
  transcript cursor for each lane, so follow-ups resolve referents from session
  memory. Session notes as markdown on a debounced rewrite. A Float toggle on
  an ordinary window, not an `NSPanel` overlay. Revisit that if focus stealing
  annoys. The cost ticker went on 2026-06-14 (commit `f663cf3`). (Superseded
  2026-06-18: the Sessions button that opened the folder; see *Sessions browser
  (master/detail) + ask-and-append*.)

Commit: `b208cfb`.

## Post-M5 tuning (2026-06-13, after first real-meeting test)

- The classifier prompt says that it reads messy live STT. It reassembles
  fragments and ignores echo near-duplicates. Consecutive lines from one source
  merge before classification.
- The brief is explicitly proactive: "trigger every minute or two in
  substantive conversation".
- Research runs in 3 persistent lanes, plus the query lane (and extra query lanes while it answers, #110).
- `sidecar/test/replay.sh` and `fragments.txt` replay real transcripts for
  tuning.

Commit: `b208cfb`.

## STT tuning findings (2026-06-12/13)

The whisper settings (model, beam size, temperature fallback, vocabulary bias)
went with whisper. (Superseded 2026-06-14: see *Whisper removed*.) Two findings
still hold:

- **Echo dedup** compares distinctive words (more than 3 characters) pair by
  pair, with an overlap of at least 0.7 of the smaller set. A pooled match on
  common words suppressed genuine speech, so it was rejected.
- **Known limit:** no single-stream STT can recover overlapping speakers on a
  mixed mono feed. Do not engineer against it.

User-specific vocabulary from the vault was kept out of the app on purpose.

Commit: `b4cb67f`.

## STT engine switch (2026-06-12)

Apple SpeechAnalyzer/SpeechTranscriber (macOS 26) became the default engine. It
streams with built-in endpointing (complete, punctuated sentences), does not
hallucinate from noise, and removes most of the echo problem. Whisper kept two
advantages: vocabulary bias and a choice of offline model. Apple's first Listen
can download model assets. Volatile results show in grey at the feed tail. The
mic echo delay is 1.5 s (4 s for whisper), because both Apple streams finalise
at nearly the same time. (Superseded 2026-06-14: see *Whisper removed*.)

Commit: `3a637f0`.

## Agent sandboxing (2026-06-13)

Claude agents run under a tool policy, not `bypassPermissions`. Web tools are
allowed. Read, Grep and Glob reach only non-sensitive paths under `$HOME`; the
denylist holds `.ssh`, `.aws`, `.claude`, `.codex`, keychains and more. All
other tools are refused.

- **Grep and Glob are stricter than Read**, because they recurse. A search root
  may not be at or above a denied path, so a search over all of `$HOME` is
  refused.
- **Comparisons fold case**, because the default macOS volume is
  case-insensitive: `~/.SSH` is the same folder as `~/.ssh`. The separator
  guard keeps siblings such as `.ssh-notes` allowed.

Deferred: a hard OS boundary, such as a container that the app starts with
`docker run -i`. The OAuth credentials would be inside any such boundary. The
first check (`/etc/passwd` refused) used a path outside the working directory,
which is the only case that reached `canUseTool`. See *Enforced by a PreToolUse
gate*.

Commit: `658694f`.

### Symlinked credential roots (2026-09-21, issue #77)

A symlinked credential root was open: when `~/.ssh` points to
`~/dotfiles/.ssh`, neither path matched the lexical denylist. The Claude read
and search policies now compare against each denied root and its resolved
target, so a search rooted at `~/dotfiles` is refused too. `deniedPaths()`
stays lexical. Codex resolves its own policy paths.

### Enforced by a PreToolUse gate (2026-10-06, code review)

`canUseTool` was not the whole boundary. The SDK resolves a tool call in this
order: hooks, deny rules, ask rules, permission mode, allow rules, then
`canUseTool`. The allow-rules step approves two things on its own:

- reads inside the working directory, which was `$HOME`;
- allow rules from the user's settings, which `settingSources: ["user"]`
  imports. A real `~/.claude/settings.json` allowed `Read(~/.claude/**)`.

Also, the CLI's Glob searches the base directory of an absolute pattern, not
`path`. All three holes were reproduced against the bundled CLI.

One policy, `toolDecision`, now applies in two places:

- **`sandboxGate`, a PreToolUse hook.** A hook runs before every other step, and
  a hook deny holds in every permission mode. The gate only denies, and it
  fails closed. `canUseTool` repeats the same check.
- **An allowlist.** Web tools, ToolSearch (the CLI loads deferred connector
  tools through it), the MCP resource tools, `mcp__*` through `mcpPermission`,
  and Read/Grep/Glob. Skill, Task, Team, Workflow, Cron, ScheduleWakeup,
  AskUserQuestion, worktrees and all other tools are refused.
- **Paths are absolute or `~`-based.** The CLI expands `~` in a Read path before
  the gate, but passes a Glob or Grep `path` unexpanded. A relative path
  resolves against the CLI's working directory, so the policy could judge a
  different file. A search must name its `path`. Glob patterns and Grep `glob`
  filters must be relative: no leading `/`, `~`, `..` or absolute brace
  alternative. (Since 2026-11-14, also no other spelling of these: *Search
  patterns are judged in each spelling*.)
- **The agents' working directory is an empty folder**,
  `~/Library/Application Support/Advisor/agent-cwd` (`agentCwd()`), so the
  implicit approval inside it reaches nothing. Codex keeps `$HOME`; its
  boundary is the Seatbelt profile.

Reads that the user's allow rules permitted (`~/.claude/**`, `~/dotfiles/**`)
are now refused. `sandbox.sdk.test.ts` proves the boundary against the real CLI
with a local fake model endpoint. Rejected: a move of the working directory
alone (the settings allow rules still bypass), and a check of the effective
root of a Glob pattern (it copies the CLI's internal pattern split, which can
change between versions).

Commit: `a21dd2e`.

### Folded spellings and more credential stores (2026-11-10, GHSA-6xc8-f55f-jxqr)

The GitHub Security Advisory (GHSA) reports three ways past the read denylist
of the Claude backend.
With `WebFetch`, an agent under prompt injection could then send a credential
out. This change fixes two of them: folded spellings and missing credential
stores. It also fixes a fault that a code review found, with `..` after a
symlink.

- **Spellings that APFS folds.** The Apple File System (APFS) folds more than
  ASCII case: `~/.ſsh` (long s), `~/.ßh` and `~/.conﬁg` (fi ligature) open
  `~/.ssh` and `~/.config`. The JS `fs.realpathSync` of Node keeps the given
  spelling, so the lower-cased compare passed these paths. The real CLI
  returned a synthetic key for `Read ~/.ſsh/…`. The policy now resolves with
  `fs.realpathSync.native`, which returns each name as the filesystem stores
  it. The lower-cased compare stays for paths that do not exist. `$HOME` is
  compared in its given and its stored form: an accented home name can be
  stored in Unicode Normalisation Form D (NFD) while `$HOME` holds
  Normalisation Form C (NFC), and the stored form alone refused every read.
- **A symlink followed by `..`.** A `..` after a symlink gives a path two
  forms. The kernel follows the symlink first: with `~/Documents/k ->
  ~/.ssh/keys`, `~/Documents/k/../id` opens `~/.ssh/id`. A caller that
  normalises first applies the `..` first: with `~/deep -> ~/work/sub`,
  `~/deep/../.ssh/id` opens `~/.ssh/id`. The policy judged only the
  normalised form. It now judges both forms, and denies when either is denied.
  The bundled CLI normalises a Read path before the PreToolUse hook, and a
  Glob path before it searches, so it opens the normalised form. The check of
  the kernel's form is a second layer, against a CLI that stops normalising.
- **More credential stores.** The denylist adds shell and REPL history; cloud,
  deploy and password-manager credentials; package-registry and database
  credentials; the configuration of other MCP clients, which holds server
  tokens; browser profiles; and the profiles of Electron apps (Slack, Discord,
  VS Code, Cursor), which hold session cookies.

The fault with connector arguments stayed open in this change (closed on
2026-11-11 for the connectors that the Claude CLI starts: see *The Claude CLI
runs under a Seatbelt profile*). `toolDecision` judges a
connector tool by its name only, so the read verb of a local filesystem
connector passes `read_file {path: "~/.ssh/id_rsa"}`, and `ReadMcpResource`
passes a `file:` URI. Rejected for it:

- A check of each argument string as a possible path. Three code reviews each
  found new argument forms: other URI schemes, percent-encoding, and a path
  inside a larger string. The check refused ordinary text such as
  "Progress: 50% done". One of its fixes let a string such as `ab:ab:ab:…`
  take exponential time, which can stop the sidecar.
- A refusal of connector tools that have a file word in the name. A name rule
  misses tools, and it refuses useful tools such as a Drive file search.

Next: a denylist fails open, because a credential store that it does not name
is readable. An allowlist of readable folders, set in Preferences, follows as
the boundary for both backends. The denylist will then only refuse an allowed
folder that is at, under or above a denied path. The Claude CLI, and the stdio
connectors that it starts, will run under a Seatbelt profile built from the
allowlist. Only a local stdio connector can read files, and the kernel then
refuses each read outside the allowed folders, whatever form the argument has.
The cost: a stdio connector that reads its own credentials outside the allowed
folders stops working, and `~/.claude` must stay readable for the CLI.

Limits:

- The Codex Seatbelt profile gets the new entries too. A Codex connector (with
  actions on) that reads its own credentials from, for example,
  `~/.config/gcloud` fails.
- The Codex profile builder still resolves with the JS `fs.realpathSync`, but
  Seatbelt matches the name as the filesystem stores it. Under a rule for
  `.ssh`, `sandbox-exec` refused reads through `.ſsh`, `.ßh` and `.SSH`, and a
  rule spelled in NFC refused a folder stored in NFD, while an ordinary file
  stayed readable (checked 2026-11-10). So the Codex profile has neither
  fault.
- Until the allowlist is in place, a credential store that the denylist does
  not name is readable, and so is each file that a local connector reads.

### Readable folders (2026-11-10, GHSA-6xc8-f55f-jxqr)

A denylist fails open: the real CLI returned a synthetic secret from
`~/.config/rclone/rclone.conf`, which no entry names. Read, Grep and Glob of
the Claude backend now reach only the folders that the user lists as readable:
`readableFolders` in `config.json`, mirrored in `Preferences.swift` and
`config.ts`. The default is none, so a new install reads no local file. Both
mirrors keep only the string entries of the list, so a save from the app does
not drop a folder that the sidecar uses.

- **The denylist refuses a readable folder.** `readableRoots` drops a folder
  that is at, under or above a denied path. So `~` and `~/Library` give
  nothing, while `~/Library/Mobile Documents` is used. A folder outside the
  home folder is dropped too: reads outside it were refused before, and this
  change narrows the boundary, not widens it.
- **A folder is judged in its listed and its resolved forms.** A symlink into
  `~/.ssh`, or a folded spelling such as `~/.ſsh`, gives nothing. A folder
  named in the NFC form of `$HOME` matches paths that the disk stores in NFD.
- **Both layers apply to each call.** The denylist comes first, because its
  refusal names the reason. Then each judged form of the path must be inside a
  used folder, so a Read through a symlink that leads out of a readable
  folder is refused, and so is a search root there.
- **A search inside a readable folder does not follow symlinks**, because the
  CLI's search does not follow them (seen 2026-11-10). The policy checks the
  search root only, so it relies on this. `sandbox.sdk.test.ts` pins it, and
  the planned Seatbelt profile for the Claude CLI would refuse such a read in
  the kernel.
- **The inside test does not fold case.** The denylist folds case, which
  only denies more. For an allow, a fold would let `~/public` pass for a
  listed `~/Public` on a case-sensitive volume. The resolved paths hold the
  stored names, so on the default volume a folder listed in another case still
  matches (code review 2026-11-10).
- **The list is read from `config.json` at each call** (`loadReadableFolders`),
  and the folders are judged at each call. A folder that the user removes is
  refused at once, also in a session that is running. A folder that later
  becomes a symlink into a store is dropped at once. Before the code review,
  a lane kept the list of the config that made it, until the next recording
  session. A decision takes about 1 to 1.5 ms (measured 2026-11-10), mostly
  the realpath of each denied path.
- **The agent is told the folders** (`readableFoldersNote`, 2026-11-11). Each
  task of a Claude session that reads files starts with the folders that the
  policy honours at that moment, and each refusal of a local path ends with
  them. Before this, nothing told the agent: with `~/Documents/Notes` listed,
  an agent tried twelve other paths, such as `~/Documents/Obsidian` and
  `~/vault`, and then said that no notes were readable. The list goes in the
  task, not in the system prompt, because a warm session outlives a change to
  it. Codex got no note until 2026-11-14, when it got file tools of
  Advisor's own (*Codex reads local files through Advisor's file tools*).
- **The note says how to call Glob** (2026-11-12). With a notes folder in
  `path`, the CLI's Glob found nothing for a pattern that started with folder
  names (`A/B/*.md`), with or without the Seatbelt profile. With `A/B` in
  `path`, `*.md` found the folder's 12 notes. A card then decided that the
  notes did not exist, and searched for a minute. So the note tells the
  agent to put the folder in `path` and to start the pattern with `*` or
  `**`. In one run with the note, the same question took one Glob and 8 s.

The rest of the Preferences window never writes the list (see *Readable
folders in Preferences*), so it cannot add back a folder that the user
removed. The sidecar reads no folders from a file that cannot be read or is
not a JSON object.

Rejected: a default list, such as `~/Documents`. A store that the denylist does
not name can be in any folder, and only the user knows where the notes are.

Cost: after the upgrade, an agent reads no local note until the user lists the
note folder in Preferences → **Files**. `sandbox.sdk.test.ts` checks the unnamed store, an empty list, a list of
only `~`, a folder removed in a live session and a search past a symlink
against the real CLI.

Limits:

- Codex applies the list in its Seatbelt profile since 2026-11-11: see
  *Codex reads only the readable folders*.
- Connector arguments: since 2026-11-11 the kernel holds the Claude CLI's
  stdio connectors to the readable folders (see *The Claude CLI runs under a
  Seatbelt profile*). The tool gate still judges a connector by its name only.

### The Claude CLI runs under a Seatbelt profile (2026-11-11, GHSA-6xc8-f55f-jxqr)

Decision: on macOS, `AgentSession` starts each Claude CLI through the SDK's
`spawnClaudeCodeProcess` as `sandbox-exec -p <profile> claude …`
(`claudeSandbox.ts`). The profile has the read rules of the Codex profile
(`seatbelt.ts`). The home folder is refused. Then these are allowed, each only
when `readableRoots` honours it: the readable folders, the CLI's folder, its
working folder, a `TMPDIR` in the home folder and a `CLAUDE_CONFIG_DIR`. Also
allowed is the CLI's own state: `~/.claude`, `~/.claude.json` with its backup
and lock, and in subscription mode the login keychain. The parent folders
give metadata only, and the credential denylist comes last. Writes are
confined (decided 2026-11-14): see the bullet below. On Linux (CI) the CLI
starts as the SDK starts it.

Reason: fault 2 of the advisory. The tool gate judges a connector tool by its
name only, and a stdio connector reads with the rights of its own process. So
`read_file {path: "~/.config/rclone/rclone.conf"}` returned the file. A stdio
connector is a child of the CLI, so it inherits the profile.

- **The login keychain** (decided 2026-11-11). The subscription login is in
  the login keychain. Under a profile without `~/Library/Keychains`,
  `claude auth status` said `loggedIn: false`. The CLI reads and writes its
  login through `security`. In subscription mode the profile allows
  `login.keychain-db`, the metadata of its folder, and the lock files that
  `security` keeps beside each keychain (`.fl` and a hash, empty). The lock
  files have no fixed name, so a regular expression allows them. Without
  them a write failed (exit 161), so the CLI could not save a refreshed
  login. Since writes are confined, the profile also lets the CLI write
  `login.keychain-db`, its lock files, and the temp files that `security`
  renames over it (`login.keychain-db.` and a suffix). Without the temp files
  a save failed with exit 161 again (2026-11-14). The other files in
  `~/Library/Keychains` stay refused. With an API
  key in the environment (API-key mode), the CLI needs no keychain, and the
  profile keeps it refused. In subscription mode, the CLI and its connectors
  can query the login keychain, as before. A connector that can run a
  command can read, without a prompt, each item whose access list trusts
  `/usr/bin/security`: the CLI's own login, and the tokens that other
  command-line tools save through `security`. It can also overwrite or move
  the keychain file. The profile cannot tell these calls from the CLI's own,
  which use the same program (code review 2026-11-14). The tool gate still
  refuses the agent's own reads there.
- **The profile is fixed when the CLI starts.** A Claude session is
  long-lived, and the profile goes inline (`-p`), so each CLI has the policy of
  its own start and no file is shared. After a change to the readable folders,
  an idle session starts a new CLI at its next task: about one cold start for
  each lane. The recap replays the transcript, but not the lane's own earlier
  answers, as after any recycle (*Recycled lanes replay the conversation*). So
  an Ask that refers to an earlier answer of that lane loses its referent once.
  A busy session keeps its CLI until it is idle. Meanwhile the note at the
  start of a task, the tool gate and its refusals use only the folders that
  the running CLI's profile also allows (`readableNow`), so they never name or
  pass a folder that the kernel refuses (code review 2026-11-11). Before
  2026-11-14 the gate used the new list: it passed an added folder, the kernel
  refused it with `EPERM`, and the refusals named it (code review 2026-11-14).
  The tool gate refuses a removed folder at once, but a connector can read it
  until the session is idle at the start of a task, when a new CLI starts. A
  session that always has a task waiting keeps its CLI longer.
- **The kernel refuses some calls before the gate.** Glob checks its folder
  with `stat` before the PreToolUse hook. The kernel now refuses that `stat`
  for a folder outside the readable folders (`EPERM`). So the agent no longer
  learns whether such a folder exists, and that refusal does not name the
  readable folders. The note at the start of each task still names them.
- **Writes are confined** (decided 2026-11-14, replacing "writes are not
  confined" of 2026-11-11). The code review of 2026-11-14 found that open
  writes defeat the read rules. A `rename` needs a write of its source only,
  so a connector with "Allow connector actions" could move `~/.ssh`, or
  `~/Library` with the keychain in it, into a readable folder and read the
  files there. A hard link and a clone copy were refused, because they read
  the source. The user decided that the CLI and its connectors only read,
  except for the CLI's transcripts and logs. So the profile lets them write
  only these:
  - the temp folders and `/dev`, as for Codex (`TEMP_ROOTS` in
    `seatbelt.ts`). A temp folder in the home folder only when the policy
    honours it as a listed folder (`writableTemps`);
  - the CLI's transcripts for its working folder
    (`<config folder>/projects/<name>`);
  - its connectors' logs (`~/Library/Caches/claude-cli-nodejs/<name>`);
  - in subscription mode, the login keychain (see above).

  `claudeWriteFolders` gives the two folders. The CLI names them after its
  resolved working folder, with each character other than a letter or a digit
  as `-` (CLI 2.1.173). A name of more than 200 characters gets a hash that
  Advisor does not compute, so such a folder gets no allowance. The CLI cannot
  create the folders under the profile, so the session creates them before
  it starts the CLI. Every other write is refused: the readable folders,
  `~/.claude.json`, `~/.claude/settings.json`, and the rest of the home
  folder. In a run on a synthetic home with no write in the home folder, the
  CLI still answered and called a connector, and kept only no transcript,
  connector log or config update. So the CLI needs none of the refused writes
  to answer.

Verified: `claudeSandbox.test.ts` checks the policy, and processes started
through the spawn hook on a fake home. A readable folder, the state and the
CLI folder are read. An unlisted folder, a store, and (with an API key) the
keychain are refused, also for a child process. With a subscription login,
the login keychain and its lock files are read, and another keychain file
and a listing of the folder are refused. On a throwaway keychain under the
profile, `security add-generic-password -U` wrote and updated an item, as
without a profile. `sandbox.sdk.test.ts` against
the real CLI 2.1.173: each earlier case still holds. A filesystem connector
reads a file in a readable folder, and gets `EPERM` for an unnamed store and
for the keychain. A folder added during a session is read at the next task.
Since 2026-11-14, with confined writes: in `claudeSandbox.test.ts`, a process
writes the temp folder and the two write folders, and cannot write a
readable folder, `~/.claude/settings.json`, `~/.claude.json` or the home
folder. It cannot move a store, an unlisted folder or `Library` into a
readable folder. A subscription login can save the login keychain as
`security` does, and an API-key login cannot. In `sandbox.sdk.test.ts`, a
connector's `move_file` of `~/.ssh` gets `EPERM` with connector actions on,
and the real CLI writes its transcript in its folder. With open writes, the
connector moved the store. On a throwaway keychain under the confined
profile, `security` added, updated, found and deleted an item. On the real
home folder, a real card read the notes, called a claude.ai connector, and
wrote its transcript and connector logs. The CLI wrote nothing to stderr.
On the real home folder, with no model call: `claude auth status` gave
`loggedIn: true`, `claude mcp list` connected the claude.ai connectors and a
local one, and `~/Desktop` and `~/.ssh` were refused.

Cost (accepted 2026-11-11, as for Codex): a stdio connector that reads its own
code or data in the home folder fails, unless that folder is readable. A
connector that searches its working folder finds nothing there, because it is
the empty agent folder. Since 2026-11-14, a connector also cannot write, move
or delete a file in the home folder, outside the temp folders, and the CLI
that Advisor starts no longer updates `~/.claude.json` (its start counters,
tips and project settings).

Residual: the CLI and its connectors can read `~/.claude` and `~/.claude.json`,
which hold MCP server settings and their tokens, and in subscription mode
read and write the login keychain, with the items that trust `security`
(see *The login keychain*). They can write the CLI's transcript and
connector-log folders for Advisor's working folder, which Advisor does not
read back. A local connector that runs as its own server (HTTP or SSE)
is not a child of the CLI, so the profile does not hold it, and the tool gate
still judges its tools by name only. The profile applies on macOS only, the
one platform that Advisor runs on.

### Readable folders in Preferences (2026-11-10)

Preferences has a **Files** tab: the list, a Remove button on each folder, and
**Add folder…**, a folder panel that takes several folders. The tab does not
bind the window's copy of the config. Each edit goes through
`ReadableFolders.update`, which reads the list from `config.json` at that
moment, applies the edit and saves. So a copy that the window loaded earlier
never writes the list. The tab reloads the list when it appears and on each
`advisorConfigChanged`.

**Every save writes only the settings that changed** (`ConfigFile`). The
window's save writes the keys in which its copy differs from the copy that it
last read or wrote (`AdvisorConfig.saveChanges`, through `PreferencesFile`),
never `readableFolders`. The recording window's context save
(`AdvisorConfig.saveContext`) applies the new context to the library that the
file holds at that moment and writes only `contexts`. Every other key stays as
the file holds it, also a key that this version does not know. Before this, the window saved its whole copy on each
change. Three code-review rounds found a new way for a copy that was older
than the file to write old values over it: a context saved from the
recording window, a reload after the file was deleted, and the window's own
sync of the contexts. A field-level save closes the whole class. Limits: a key
is the unit. A library edit in Preferences (**Contexts**, **Tags**, a trigger)
writes the window's whole value for that key, so a hand edit of the same key
while the window is open is lost. Nothing watches the file. A written key gets
the app's value whole, so a field inside it that this version does not know
is lost. A file with two top-level keys that differ only in Unicode normal
form counts as unusable, because Swift's dictionary merges them.

- **The tab reads and writes the list in the raw JSON object**, by the
  sidecar's rule (`mergeConfig`: the string entries of a list, else none), not
  through the `AdvisorConfig` decode. A key that the app cannot decode then
  neither hides the list nor blocks an edit, and an edit leaves every other
  key as the file holds it. Before this, one mistyped key made the tab show no
  folders while the sidecar still used them. A tolerant decode of every key
  was rejected: a default in place of a bad value reaches the file at the next
  save, and one bad entry would empty the context library.
- **A file that cannot be read or is not a JSON object** is left as it is by
  the tab. The tab says so in red and disables **Add folder…**.
- **JSON that the sidecar reads in another way counts as unusable**
  (`ConfigFile.readsAsTheSidecar`). Swift's parser takes UTF-16 and UTF-32
  text, a leading byte-order mark and a trailing comma, which the sidecar
  refuses (it reads the file as UTF-8 for Node's `JSON.parse`), and keeps the
  first of two equal keys where Node keeps the last (checked 2026-11-10). The
  tab would show folders that the sidecar does not use, or hide one that it
  uses. The reverse case remains: Node takes a lone surrogate escape, and
  the sidecar reads a byte that is not UTF-8 as U+FFFD, where Swift refuses
  both. The tab then calls the file unusable while the sidecar uses its list,
  so the tab does not say that agents read nothing.
- **A file that the `AdvisorConfig` decode refuses** is left as it is by the
  window's save and by `saveContext`. The window then shows the settings that
  the app's readers take from it (`load()`, below), with the default for each
  value that does not decode, so the controls for the file's settings take no
  edits, and it offers **Reload** (issue #153). A change there would show
  a value that the file does not hold, and a library edit would replace the
  file's list. The parallel-agent count and system-audio capture
  (UserDefaults) and the API key (Keychain) stay editable, and so does the
  Files tab. **Reload** posts `advisorConfigChanged`, so the Files tab and the
  other windows take the corrected file. A context that the recording window
  cannot save shows in its status line and not in the popover.
- **A reader that never saves takes the keys that decode** (2026-11-15, issue
  #137). `AdvisorConfig.load()` serves the session folder, the recorder, the
  appearance at launch, and the libraries and trigger flags that the recording
  window and the Sessions browser show. `load()` decodes in a lenient mode: a key that does not
  decode keeps its default and the others keep the file's value, as the
  sidecar does (`mergeConfig`). For a file that decodes as a whole, the result
  is the same as the strict decode. The trigger flags are merged one by one, as
  there. Before, one value of the wrong type gave the default for every
  setting, so a recording went to the default session folder. This does not
  reverse the rejection above: the reason for it was a default that reaches
  the file at the next save, and no save uses `load()`. For a save the file
  stays unusable (`fileState`), and the window's save and `saveContext` leave
  it as it is. So Preferences shows its notice and locked settings. Until
  issue #153 those were the defaults or an older copy, and could differ from
  the ones in use. The lenient mode is one decode with the same
  parser. A first version wrote each key out again to decode it alone, and
  that write raises an exception that Swift cannot catch for a number out of
  range (code review 2026-11-15). In `contexts` and `tags`, one bad entry
  drops that entry only: the windows filter the tags of the notes by the
  library, so an empty library would hide them all. Limits: a file that is
  not a JSON object gives the defaults. A partial library still hides the
  tags that it does not hold. Until issue #152, an edit of a folder's tags
  in the Sessions browser wrote the list without a tag whose entry was
  dropped; it now keeps the hidden tags (`TagLibrary.folderTagsAfterEdit`). For a file that Swift's decoder reads and Node
  refuses (a trailing comma for example), the app uses the file's values and
  the sidecar its defaults, also for the keys that both sides read
  (`triggers`, `logTranscriptText`). That was so before this change for a
  file that decodes as a whole.
- **The API key for the sidecar has its own read** (2026-11-15,
  `loadForSidecarKey`), because the key must match the provider that the
  sidecar runs. A file that decodes as a whole gives its settings, as before.
  A file with a key that does not decode gives the keys that decode only when
  the sidecar reads the file as the app does (`ConfigFile.read`), and no key
  for any other such file: the sidecar then runs on its defaults, or on
  values that the app cannot know. Residual, as before this change: a file
  that decodes as a whole is not checked against the sidecar's read, so a
  trailing comma or two equal `provider` keys can give the sidecar the key of
  a provider that it does not run. The next entry changes this rule and
  closes the residual.
- **The sidecar key's read checks every file** (2026-11-29, issue #151),
  also one that decodes as a whole, so a file that the sidecar reads in
  another way gives no key. For a file that the sidecar refuses, the key for
  its default provider was rejected: `ConfigFile.read` does not tell a
  refused file from one that the sidecar reads to other values, and for two
  equal `provider` keys the sidecar does not run its default. So a trailing
  comma with `authMode` `apiKey` now gives no key, where it gave the
  Anthropic key: the sidecar runs on the CLI login, and Preferences shows the
  file as unusable. Each such read writes one line to the app log, because a
  user with no CLI login sees only the cards fail.
  - **Every file that Preferences calls unusable gives no key**, also one in
    which the sidecar runs the file's provider: a repeated key that is not
    `provider`, at any level, or two top-level keys that differ only in
    Unicode normal form. Before this change, such a file that decodes as a
    whole gave the correct key. A narrower check was rejected: it would
    withhold the key only when Node refuses the file or the file repeats
    `provider`, and so needs `readsAsTheSidecar` to give its reason. That
    adds a second rule for the key beside the one that Preferences shows,
    and the case needs a hand edit, which Preferences already tells the user
    to correct.
- **A view that reloads on `advisorConfigChanged` keeps what it shows** when
  the file cannot be used (`loadIfUsable`). The Files tab posts the notice for
  such a file, and the defaults would reset the appearance, the triggers and
  the libraries.
- **Opening the window or a reload writes only a change that failed.** The
  window takes the file's settings on appear and on each
  `advisorConfigChanged`. After the file is deleted, a reload shows the
  defaults. A provider that the user picks clears the model; a provider that a
  reload sets keeps the file's model (an `onChange` of the provider cleared
  it, and the save wrote that).
- **A change that could not be written stays in the window** (2026-11-11).
  Each setting in which the window differs from `saved` is such a change. A
  reload keeps the window's value of it over the file's newer settings
  (`reload(keeping:)`), and writes it again. The "not saved" notice stays until
  a write succeeds, or until the user undoes the change. A write that finds the
  file unusable keeps the change too, and the reload after the user corrects
  the file writes it. Before, a reload showed the file's value, and the
  `commit` of that value cleared the notice, so the change was lost with no
  notice. A key is the unit here too: a failed change to one context, written
  after a reload, replaces a context that another writer added meanwhile.
- **A failed write** shows the list that the file still holds, with a red
  line, so a removed folder never looks removed while agents can still read
  it.
- **Remove takes the folder out in every spelling** (`~/Notes`,
  `/Users/x/Notes/`, a symlink to it, another letter case), because the
  sidecar grants each entry at its resolved path. An entry goes when any
  folder that the sidecar grants for it is one of the removed folder's: with
  `Link -> a/Real`, `Link/../Notes` grants both `Notes` and `a/Notes`. The
  compare folds case as APFS does (`Noteſ` opens `Notes`), because the
  sidecar resolves a folder that does not exist yet once it exists. A
  relative entry, which the sidecar ignores, matches only itself.
- **An entry is stored as the panel gives it**, an absolute path, and shown
  with `~` for the home folder. Add skips a folder whose resolved path is on
  the list already. A folder that does not exist yet keeps the letter case
  that it was given, so two spellings of it can both be added; the sidecar
  grants the same folder for each.
- **The tab does not mark a folder that the sidecar refuses**, such as `~` or
  `~/Library`. Its caption gives the rule. A mark needs the denylist on the
  app side, through the protocol or a copy of the list, and a copy could
  differ from the rule that the sidecar enforces.

### Search patterns are judged in each spelling (2026-11-14, GHSA-6xc8-f55f-jxqr)

Decision: `patternStaysInRoot` (`toolPolicy.ts`), which judges a Glob pattern
and a Grep `glob` for Claude and for Advisor's own file tools, judges the
pattern and each of its brace alternatives. It refuses one that starts with
`/`, `\` or `~`, or that has a segment that a glob program can read as `..`:
two characters that can each be a dot, as a literal, an escape or a class
(`[.][.]`, `\.\.`, `[[=.=]]`), or an extglob with a dot, a class or an escape
in its brackets at any depth (`+(.)`, `@(@(x)|.)`). The whole check runs on
two readings of the pattern: with `\` as an escape, as the Claude CLI reads
it, and with each `\` as a `/`, as Node reads it before it expands braces.
It also refuses a pattern longer than 256 characters, and one with more than
64 alternatives. Braces must be plain, because glob programs group other
braces in different ways: each `{` closed, each `}` closing one, a comma at
the level of each group, and in a group no escape and no class with a comma,
a brace or a leading `]` in it. A plain class in a group passes
(`*.{[Mm][Dd],txt}`). The refusal names each of these rules, so the agent
can see what to change.

Reason: the check looked only for the text `..` and a leading `/` or `~`.
Probed on 2026-11-14:

- `fs.globSync`, which Advisor's own Glob runs, reads `[.][.]` and `{.,x}.` as
  `..`, `{x,}/etc` as `/etc`, and `\` as `/`, so `\/etc` and `\.\etc` are
  absolute. Advisor's Glob listed nothing through them, because of two other
  guards: it leaves out a match with a `..` segment, and it joins an absolute
  match to the root.
- The real Claude CLI 2.1.173, with no policy, left `path` only for a pattern
  that starts with `/`. In Glob and in Grep's `glob`, `../B/*`, `[.][.]/B/*`,
  `{.,x}./B/*`, `\.\./B/*`, `{x,}` or `\` before an absolute path, and
  `~/B/*` listed nothing.

So no spelling read a file outside the readable folders. The policy now
refuses them itself, so a later CLI or Node version that reads a spelling
another way meets the refusal. Since 2026-11-15 Advisor's Glob walks its
folder itself, so no pattern can take it out (*Advisor's Glob walks its
folder*).

The code review of the first version (2026-11-14) found two more spellings:
`{x,\}` before an absolute path, and `sub\{.,x}.\{.,x}.\Other/*`. That
version expanded braces only with `\` as an escape, and judged the `/`
reading of `\` only segment by segment. It also scanned each class to the
end of its segment: a 1020-character pattern took 1.2 s on the sidecar's
only thread. Now each segment costs linear time, and the worst pattern under
the limits takes about 2 ms. The second review found that the rule missed
its own cases: a nested extglob, and the POSIX equivalence and collating
classes, which Node does not read as `..` but bash does. It also refused
`{[Mm][Dd],txt}`, a safe pattern that passed before. The fourth review found
that Node pairs braces again: it reads `.{},.}` as `.` with the group `{},.}`,
so as `.}` or `..`, and `{x},}` before an absolute path as that path. The
policy had paired the first `{` with the first `}`. So braces must now be
plain, as above.

The rule judges on the safe side. A `*`, `?` or `!(...)` matches only names
that a folder listing gives, and no listing gives `..`, so `.*` and `*` pass.
A negated class can match anything but `/` and its own members, and a POSIX
class other than the letter, digit and space ones can match any punctuation.
Cost: a few safe patterns are refused, such as a leading `\` (`\[draft\]*`),
`[.x][.x]`, `{[.,]x,y}`, and an extglob with a dot in it (`+(.)`, and also
`@(*.md|*.txt)`, which the Claude CLI does not read as an extglob), and
braces that are not plain, such as `{md}` or a name with a brace in it
(`notes {draft}.md`). The old textual refusal of a `/` or `~` after any `{`
or `,` stays as a second check.

Verified: `sandbox.test.ts` refuses each spelling above and passes ordinary
patterns (`*.{md,txt}`, `.obsidian/*`, `[!.]*`, `**/*(1).md`), and judges
each of six slow patterns in under 50 ms. The limits are the guard there: a
scan of each class to the end of its segment takes about 40 ms under them,
and the linear scan 2 ms. `localFiles.test.ts` runs `fs.globSync` on every
pattern of up to two characters from 16 glob characters, of up to four from
eight of them, and of up to five from `.{},\x`, before a relative and an
absolute path: the policy refuses each one that leaves the folder. A run to
four characters from all 16 (139,808 patterns) found only `{,\}`, the
review's spelling, against the first version, and none against the next
two; it was too short for `.{},.}`, which has five. A run to five
characters from `.[]{},\x` (74,896 patterns) found none against the rule
with plain braces. `sandbox.sdk.test.ts`:
through the real CLI, the gate refuses `[.][.]/.ssh/*` and `{x,}` before an
absolute path; with the old rule the test fails. A build without each part
of the rule (the start, the `/` reading, the braces, plain braces and their
comma rule, the textual check after `{` or `,`, the classes, the limits, the
nested extglob, the POSIX classes, the plain class in a group) failed a
test.

## Connector tools (2026-06-13)

The user's MCP connectors, loaded through their Claude settings, pass the
sandbox. Read and search tools are allowed. Action tools are refused unless the
`allowMcpActions` preference is on, which is off by default: a prompt-injected
agent must not post to Slack during a meeting. The research prompt names the
connectors as valid sources. (The name rule changed 2026-10-17: see *Code
review batch*.)

Commit: `82ec06a`.

## Preferences & de-vaulting (2026-06-13)

Advisor knows nothing about the vault. The agents load the user's own Claude
configuration (`settingSources: ["user"]`, so `~/.claude/CLAUDE.md`), which
holds personal context such as note locations. A vault query worked with no
vault path in Advisor. The sidecar reads `config.json` again at each
`session_start` and rebuilds its sessions, so prompt and model changes apply.

The research system prompt is fixed in code (`sidecar/src/prompts.ts`): a
persona and a protected core of two-pass answers, no narration and citation
rules. A prompt edit therefore cannot break the latency or the format of a
card. Rejected:

- an editable persona preference: the session prompt covers the need, and a
  persona edit put the card contract at risk;
- a max-triggers-per-pass preference: a pass is an internal cadence that a user
  cannot see, and the knob duplicated sensitivity. It is now
  `MAX_TRIGGERS_PER_PASS = 2` in `trigger.ts`.

The session prompt goes into each task (`sessionContextPrefix`), not into the
system prompt. The persistent lanes fix their system prompt at session start,
so this way a live edit reaches the next card with no lane rebuild. The app
keeps the latest text, so a sidecar restart replays it.

Commit: `5d17ad3`.

## Right-click transcript actions (2026-06-12)

Answer, Context and Fact check on selected text are the auto-classifier's own
kinds, behind the same `config.triggers` toggles, so the manual and automatic
paths cannot diverge. The prompt templates live once in `trigger.ts`
(`researchTask`, `cardKind`). An action uses the `query` lane with optional
`action` and `triggerId`; `triggerId` anchors the card under the line.

SwiftUI `Text` with `.textSelection` hides the selected span from
`.contextMenu`, so each line is an `NSTextView` (`SelectableTranscriptText`)
whose `menu(for:)` reads `selectedRange`. Build it with `NSTextView(frame:)`. A
hand-built TextKit stack does not retain its storage and layout manager, so they
deallocate and the line goes blank.

Rejected: a dedup of a manual action against the equivalent in-flight auto
card. Auto cards anchor to the last line of the classifier window, and subjects
are fuzzy, so the match missed most real duplicates and added protocol and
state. A dedup that fires only sometimes gives false confidence. The occasional
duplicate is accepted; a reliable dedup needs semantic matching, which is out
of scope.

Commit: `6f1fb70`.

## In-card follow-up replies (2026-06-13)

A finished card takes a follow-up, and the answer is appended in place after
`---` and `**You:**`. The sidecar keeps no card state: `card_reply` carries the
card's current body, the `replyText` and the last ~15 transcript lines (for
referents such as "she" or "that"). `replyTask` in `trigger.ts` builds the
prompt.

A transient one-shot session answers each follow-up, not a research lane. The
pool is shared, so replies would drain it, and a reused lane's context drifts
off topic. The cost is one cold spawn for each reply, which is acceptable for
an action that the user starts. The reply takes no pool slot and no `busy`
gate. The sidecar repeats the exact `base + **You:**` prefix that the app shows
before the answer arrives.

The app-only `replying` flag hides the reply box and the cancel button while a
follow-up runs. The app changes the card only when the `card_reply` send
succeeds. Otherwise a dead sidecar leaves a card that spins with no answer and
no cancel.

Commit: `3b11429`.

### A completed card keeps its answer (2026-10-06, code review)

Only finished cards reach the note. A quit, a close or Stop and Close during a
follow-up or a re-summarise therefore dropped the previous answer, and a failed
re-summarise replaced the summary with its error. `Card.settledBody` now holds
the last completed answer:

- The note writes a running or cancelled card from `settledBody`
  (`Card.persisted`). The `# Summary` section does the same.
- A cancel, from the sidecar or from Stop and Close (`Card.apply`, `cancel`),
  restores it and sets the card back to `done`.
- A failed re-summarise keeps the old summary with a "Couldn't update the
  summary" line, state `failed`. The note keeps the summary without the line.
  A failed reply stays as it is, because its body holds the thread.
- A sidecar crash (issue #49) fails in-flight cards with no body. A re-summarise
  keeps its summary with the line. A follow-up goes back to its last answer,
  `done`.

Commit: `88722c4`.

## Packaging as a distributable .app (2026-06-13)

`App/package.sh` assembles a self-contained `Advisor.app`. `AppResources`
resolves resources from `Bundle.main` in the bundle, and from `repoRoot` (from
`#filePath`) in a dev checkout. The bundle carries the arm64 Node runtime
(about 127 MB) in `Contents/Resources`, so the target Mac needs no Node; the
SDK's child processes reuse it through `process.execPath`. `package.sh` signs
with a Developer ID, else a self-signed `Advisor Dev` identity, else ad hoc.
The target is a few machines for one user, not the App Store. The bundle has no
model files or native libraries. The sidecar needs the user's CLI login, or an
API key (see *Optional API-key auth*).

Commit: `e9d1195`.

## DMG distribution (2026-06-24)

The shared artefact is `App/dist/Advisor-<version>.dmg`, not a raw `.app`.
Recipients of the old local-only DMG got this Gatekeeper error: "Apple could
not verify "Advisor" is free of malware that may harm your Mac or compromise
your privacy." `dmg.sh` runs `sign.sh` (Developer ID, hardened runtime). Then it
builds the DMG, signs it, notarises it, staples and validates the ticket, and
runs `spctl -t open --context context:primary-signature`. All of this happens
under `Advisor-<version>.partial.dmg`, which gets the release name only after
the last check. A signed but unnotarised image therefore never carries the
release name. The exit trap deletes the partial file; only SIGKILL or a power
loss can leave one. The app has no notary round of its own: see *Notarisation:
nested entitlements + one notary round*.

Commit: `e02e23f`.

## Codex as an alternative provider (2026-06-13)

Every lane runs on Claude (Agent SDK) or Codex (`@openai/codex-sdk`), from one
provider and model in Preferences. Both sit behind the `Agent` interface (`run`,
`reset`, `interrupt`): `AgentSession` for Claude, `CodexAgentSession`
(`codex.ts`) for Codex. Both are long-lived, FIFO sessions that keep context.
Codex is unfit for the research and query lanes: see *Latency investigation —
progressive answers, warming, Codex unfit for research*.

- **Provider registry.** `providers.ts` holds `PROVIDERS`, and `createAgent`
  resolves through it (an unknown id gives Claude). A new provider needs one
  registry entry, one `Agent` class and one `AgentProvider.all` entry in
  `Preferences.swift`. The two lists are mirrored by hand, because Swift cannot
  import the TypeScript registry.
- **Authentication.** Codex uses the user's CLI login (`~/.codex/auth.json`).
  Its binary ships through `@openai/codex-sdk`, `@openai/codex` and
  `@openai/codex-darwin-arm64`. Codex has no system-prompt parameter, so
  Advisor puts its system prompt in the first turn of each thread.
- **Sandbox.** At first `sandboxMode: "read-only"` and `approvalPolicy:
  "never"`, which is coarser than Claude's policy. (Superseded 2026-08-10: see
  *Codex runs under a Seatbelt profile*; and 2026-10-09: see *Codex connectors
  follow the actions toggle*.)
- **One shared backend.** Three choices for each lane became one `{provider,
  model}`. Nobody used the split, and a separate classifier knob gave no
  benefit. `model` `""` is the provider default, and a provider change resets
  the model. Accepted: the classifier follows the shared model (default
  Sonnet), not Haiku. There is no config migration: unknown keys are ignored
  and missing keys take defaults (`mergeConfig()`, Swift `init(from:)`).

Commit: `353d590`.

### Codex session ordering (2026-09-21, issue #81)

Each Codex session queues warm-ups and requests first in, first out (FIFO). A
request selects its SDK thread and first-turn instructions only when it reaches
the head of the queue. The next turn waits for completion, not for
`thread.started`, and a timeout starts when its turn begins. Reset and cancel
settle active and queued work, and dispatch nothing from the queue. An internal
timeout advances the queue. Cancel and timeout retire the active thread, so the
next request gets fresh instructions. Late events from abandoned streams cannot
change the context or a card. Separate sessions still run concurrently.

## Latency investigation — progressive answers, warming, Codex unfit for research (2026-06-13)

The first complaint was 60 s or more from a question to a useful card. The
latency log of each stage stays on, on one `[sidecar +Xs]` timeline. Findings:

- **Codex is unfit for research and query.** The same question took about 170
  s on Codex and 25–34 s on Claude. Codex sends nothing until the turn ends.
  It is still selectable, and it is acceptable for the classifier, whose output
  is one JSON object.
- **Claude must be told to answer progressively.** With no instruction, it ran
  every tool and wrote one block about 24 s into the run. The system prompt
  requires two passes in one turn: a short `From your notes:` answer from the
  local search first, then a revision from the web and connectors. Useful text
  arrives about 9 s into the run, 15 s earlier, for about 5 s more in total.
  The prompt forbids narration, so the first block is content.
- **Rejected: a separate local-only card.** It started sooner (first text at
  about 5 s) but finished later (about 38 s). One instructed agent gives the
  same progressive effect with one card and one model.
- **Warm-ups.** The SDK starts a CLI subprocess on the first `run()` of each
  session (5–10 s; a cold Haiku classifier took 5.7–9.4 s). `session_start`
  warms the classifier (`warmClassifier()`) and the lead research lane, so the
  first question does not wait for either. (This holds for a question that
  comes after the warm-ups end. Since 2026-12-04, a card that comes while the
  research warm-up runs takes another lane or waits for that lane: see *The
  research warm-up holds its lane*.)

The remaining floor is STT finalisation (about 8–12 s, in the app) and the time
to gather local data. The ≤5 s aspiration is not met for agentic answers.

Commit: `1773607`.

## Whisper removed (2026-06-14)

Apple SpeechAnalyzer is the only STT engine. It won on each point that
mattered: streaming endpointing, no hallucination from noise and almost no
echo. Whisper cost a vendored CMake/Metal build, a C shim, about 6 native
libraries in the bundle, a 1.5 GB model and a VAD segmenter with a decode
queue. The vocabulary dictionary went too: its only purpose was to bias
whisper's `initial_prompt`, and the Apple engine has no equivalent hook.

Commit: `f4ee9d9`.

## Optional API-key auth (2026-06-14)

The CLI subscription login stays the default. A machine with no CLI login can
use a provider API key, as an opt-in fallback; a key is never required. The key
is kept in the macOS Keychain (`Keychain.swift`), never in `config.json`. At
spawn the app injects it as `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`
(`SidecarManager.apiKeyEnv`), so the sidecar never reads a secret from config.

- **Claude** needs no sidecar change. The CLI inherits `process.env`, and an
  environment key takes precedence over a stored OAuth login.
- **Codex** needs an explicit key. `codexConstructorOptions(process.env)` gives
  `{ apiKey }` only when `OPENAI_API_KEY` is set, because a leftover ChatGPT
  login otherwise wins. `env` stays unset, so the CLI inherits the rest of the
  environment.
- `authMode` is app-side only.

An invalid key at first surfaced only as a research error during a session.
`AuthValidator` now checks a key against the provider's models endpoint when
the user enters it.

Commit: `44036d3`.

### Authentication refresh at session start (2026-09-21, issue #82)

The sidecar outlives each recording, so a read of the authentication at launch
alone left changes unapplied. `sendSessionStart` reads the current Keychain key
and compares the effective overrides with those of the spawn. When they match,
the process stays. When they differ, the app replaces the process before it
sends the new session, and cancels any in-flight saved-document request.

Both key variables are removed from the inherited environment before the
selected key is applied, so subscription mode leaves neither. The dev launch
finds Node through a login shell, which can export keys, so the app applies the
selection again after the shell profile. Keys never go into arguments, config
or NDJSON. Each spawn has a generation, and callbacks from a retired generation
cannot affect its replacement.

A restart after a crash spawns with the setting that it reads then
(`apiKeyEnv` in `spawn`), so a change can apply before the next session, and
that session start then keeps the process (2026-12-08, #171). The guide says
so; the SidecarSupervisor spec states it as `liveSidecarUsesItsAuth`.

## Listening view redesign (2026-06-14)

The Listening view got the app's first design-token layer, `Theme.swift`:
semantic light and dark colours as dynamic `NSColor`s, plus spacing, radius and
type metrics. Card-model fields from this change remain: `isExpanded`
(fact-checks start collapsed) and `triggerQuote`. A dismissed in-flight card
cancels its research. The note is written again only when a card change alters
its output. The rest is superseded:

- `ListeningCardView`: replaced 2026-10-06, see *One feed for both windows*.
- `AskBar`: replaced 2026-10-20, see *Ask and Note from the toolbar*.
- Pause: removed 2026-06-19, see *Resume after stopping; Pause removed*.
- Summarise: removed here, back 2026-06-22, see *Summarise a conversation*.
- Card `sources` and `verdict`: removed 2026-10-18, see *Card sources and
  verdict removed*.

Commit: `63fc787`.

## Markdown export + one session format (2026-06-18)

A session note has one format, the inline layout (`SessionMarkdown.inline`).
Utterances and finished cards merge in time order, a card after an utterance at
an equal time, as in the live feed. Each card is a `>`-quoted block, so the
note reads like the window. Export flushes the note and copies the file
(`SessionWriter.export`). Rejected: the footnote format, with `[^card-N]`
backlinks for Obsidian and GitHub and an "Other cards" section. One format is
much less code than backlink navigation. Old notes keep their old format, with
no migration.

Commit: `b20ac12`.

## Sessions browser (master/detail) + ask-and-append (2026-06-18)

A master/detail browser shows the saved notes (`SessionsView`; `SessionArchive`
lists notes by their `yyyy-MM-dd-HHmmss.md` name). (Changed 2026-06-19: see
*Sessions as the main window*.)

- **Scope.** Layout and real data only. The design handoff's AI-derived fields
  (category, topic chips, summary, people, action items) and star were not
  built: they need new generation, protocol changes and storage for each
  session.
- **Titles.** `SessionDetail` uses the `name:` frontmatter, else `context:`,
  else the date. A note that the live writer still owns is renamed through the
  writer (`renameOwnedNote`): the next debounced rewrite overwrites a direct
  frontmatter edit. Other notes use `SessionArchive.setName`.
- **Rendered like the live window.** `TranscriptDoc` is the inverse of
  `SessionMarkdown.inline`: lines join into paragraphs (a gap of more than 2 s
  starts a new one), and blockquotes become cards. `SessionDetail.parse` splits
  surfaced cards from questions (`Q ·`).
- **Ask on its own path.** The query lane holds live-session state (cursor,
  session prompt, `busy` gate). A question about a saved note through it would
  pollute the live context and wait behind live queries (since #110, it would
  take an extra lane instead). `ask_document` carries
  the whole note to a transient one-shot session, and `document_answer` returns
  by request id. A crash, a spawn failure or a stop fails every outstanding
  request. Two document questions can run at once. A finished answer is
  appended under `# Follow-ups` (`SessionMarkdown.followUpBlock`).
- **Two writers.** `SessionWriter` rewrites its whole note 2 s after a change (10 s at most) and keeps
  its file after the session ends. The detail pane therefore edits no file that
  the live writer owns (`writer.currentFileURL`). `TranscriptWindowContext`
  carries the sidecar and the owned file across scenes.

Residual: the list refreshes when it opens and on `.advisorSessionsChanged`.
(Changed 2026-11-27: also on a change by another app. See *The Sessions
browser reloads a note that changes on disk*.)

Commit: `d235d06`.

## Appearance preference (2026-06-18)

A light, dark or system preference (issue #3). `config.appearance` is app-side
only. `AppDelegate` sets `NSApp.appearance` at launch and on each
`.advisorConfigChanged`, so a change needs no relaunch. The theme colours are
dynamic `NSColor`s, so the app appearance drives the whole UI with no
`.preferredColorScheme` on each view.

Commit: `c82f50e`.

## Sessions as the main window (2026-06-19, issue #4)

The app opens on the **Sessions** browser. The recording window
(`TranscriptView`) is a separate `Window(id: "recording")`, opened with ⌘N. A
`Window`, not a `WindowGroup`, gives one recording window at a time: ⌘N brings
the existing one forward.

`AppServices` owns the app-lifetime store, sidecar and writer, and the Sessions
scene starts them. Reason: the Sessions browser must answer questions about
saved notes before a recording window opens. The `Recorder` belongs to the
recording window, and `AppServices` holds it weakly.

**Close = clean stop.** A close of the recording window ends that session and
clears the store. It never stops the shared sidecar, so the Sessions browser
continues to work.

**Close guard for in-flight agents (2026-06-19, issue #7).** Agents that a
session dispatched continue after its window closes. `WindowCloseGuard`
(`SessionClose.swift`) proxies the window's `NSWindowDelegate`. If a card is
still researching, it asks the user to **Wait**, **Stop and Close** or
**Cancel**. The single-instance `Window` has two traps:

- It keeps the view's `@State` across a close and a reopen. Reset the
  `finishing` flag in `onDisappear`, or a stale overlay covers the next session.
- `NSWindow.close()` does not fire SwiftUI's `onDisappear`. The wait closes
  through `dismissWindow(id:)`, or the clean stop does not run.

**⌘Q saves the recording's tail (2026-10-06, code review).** Quit runs the same
close path as the window, through `QuitSequence`.
`applicationShouldTerminate` answers `.terminateLater`. `shutdown` runs
`releaseRecording` and stops after **5 s**, so a wedged SpeechAnalyzer cannot
block quit. `finishQuit` always follows: a synchronous save, `sidecar.stop()`,
then `_exit(0)`. Reason: before this change, quit lost the microphone text in
the 1.5 s echo delay and the finals that the engines emit as they stop.
In-flight agents are not waited for. This replaced the `onTerminate` cleanup.

**Trailing-STT bleed across sessions (2026-06-19).** `AppleSpeechEngine.stop()`
flushes buffered audio as trailing finals, and the echo delay holds `me` finals
for up to 1.5 s. These finals reached the shared store after the window closed.
The fix is a session token, `TranscriptStore.sessionGeneration`. Each result
carries the token from capture, and the store write on the main actor drops a
result with an old token. The generation increases at each store reset that
starts a blank view (start, and the window's `onDisappear`), but not at a plain
Stop. Rejected: a "stopped" flag. A reused recorder re-armed it before a
delayed final fired, and a queued callback had no late check.

**Auto-classifier outliving the session (2026-06-19).** A `sessionActive` flag
in the sidecar stops new automatic work after `session_end`, and
`session_end` drops queued research. The check repeats after the classify
await. Research lanes already running continue. User queries (Ask,
right-click) are not gated, so they work after Stop.

**Cancel now reaches reply agents (2026-06-19).** The `cancel` search includes
the transient reply lanes (`replyLanes`), so Stop and Close interrupts a
follow-up agent too.

**The store-clear hazard, guarded.** `SessionWriter` rewrites its note from the
store, so a clear of the shared store could overwrite the saved note.
`SessionWriter.releaseNote()` runs on window close, after the last flush, and
makes every later rewrite a no-op. After that, `SessionArchive` manages the note
on disk.

### Recording ownership and finalisation (2026-09-21, issues #78/#79)

The writer owns its note until the Recording window closes, also while stopped
or while agent cards finish. Folder rename and delete reject a folder that
holds that note, and the command checks again when the user confirms.

A window close starts a close task that the app owns. The task stops capture
and awaits both speech-result consumers. Then it drains pending transcript
lines through the mic echo delay and the main-actor store writes. Only then
does it save, release the note and advance the session generation. A reopened
window awaits this task, and late callbacks from the old generation are
ignored. The Wait path drains speech first, keeps the writer while cards
finish, and starts no new agent work.

**The close has the quit deadline (2026-11-15, issue #140).** The close task
waits at most 5 s for the recorder to stop, the same deadline as ⌘Q. Both use
`Deadline.wait`. After the deadline, the task ends the session if it is still
active, saves, releases the note and advances the generation, so a reopened
window can start. The stop that was cut off does not call `writer.end()` when
it completes, because the writer may hold the next session by then. Late
results from that recorder carry the old generation and are dropped. Reason:
before this change, a wedged SpeechAnalyzer held the close task with no limit,
so a reopened window did not start, and the note was saved only at ⌘Q.

**The Wait close has the deadline too (2026-11-29, code review).** The Wait
path waited for the recorder with no limit before it polled the cards, so a
wedged SpeechAnalyzer held the finishing overlay, and the close guard refused
every other close. Now both paths wait through `AppServices.drainRecording`,
which waits at most 5 s. The Wait path and the close task share that one
task, so a wedged engine costs one deadline, not two.

**The close and quit tasks start through ports (2026-12-04).** `AppServices`
starts its end, drain and close tasks through `CloseWaits`, and
`QuitSequence` starts its task through `QuitWaits` (`TeardownWaits.swift`).
`LiveTeardownWaits` is the code from before: tasks on the main actor, with
`Deadline.wait`. `shutdown` now starts the close and returns it in the quit
task's first turn, and the quit's deadline starts after that. Before, a racer
task of `Deadline.wait` ran `shutdown`, so the deadline could come before
`shutdown` ran. Reason: the replay of `quint/RecordingClose.qnt` holds each
task until the spec's step for it. With plain tasks, a task that ended let the
next task run before the test could take the spec's next step.

**The recorder's tasks start through a port (2026-12-17).** `Recorder` starts
its lifecycle operations, the callbacks of the engines and sources, and the
retry of a failed source restart through `RecorderTasks`
(`RecorderTasks.swift`). `LiveRecorderTasks` is the code from before: tasks on
the main actor. Reason: the replay of `quint/RecorderLifecycle.qnt` holds each
task until the spec's step for it. With plain tasks, the next operation ran as
soon as the one before it ended, so the test could not put a Stop or a new
Listen between them.

**The sidecar's callbacks and timers start through a port (2026-12-17).**
`SidecarManager` starts the callbacks of its process (output, exit, a failed
spawn, a failed write), the backoff of a restart and the exit timer of a
discarded process through `SidecarTasks` (`SidecarTasks.swift`).
`LiveSidecarTasks` is the code from before: tasks on the main actor, and
timers on the main queue. The restart budget is a parameter, 5 by default.
Reason: the replay of `quint/SidecarSupervisor.qnt` holds each callback until
the spec's step for it, so that a callback of an old sidecar can come after a
new one started. No test did that for a failed spawn or a failed write, so a
fault in the generation check of either one passed all the tests.

**The ⌘Q deadline is a second layer (2026-12-06, issue #169).** The bounded
liveness checks of `quint/RecordingClose.qnt` show that the drain's deadline
alone bounds the close, so ⌘Q exits in time also without its own deadline:
the instance without only the ⌘Q deadline breaks no invariant. Only an
instance without both deadlines shows a quit that never exits. The ⌘Q
deadline stays. It costs nothing, and it bounds the quit if the close can
hang somewhere that the spec does not model.

**A card cannot cross into the next recording (2026-11-29, code review).**
The close guard counted only the cards that research. An Ask whose first
`card` frame had not come was invisible to it, so the window closed with no
prompt. If that frame came after the close cleared the store, the app added
the card. `beginSession` keeps cards (#104), so an answer built from the old
conversation could be saved into the next note. The race is narrow (one round
trip over stdio), and opens when the recorder is already stopped.

- A `card` that a `query` or a new `summarise_live` opens carries the
  request's `id` as `request`. `summarise_live` gained an `id` for this.
- `SidecarManager` records the requests whose card has not come
  (`awaitedCards`). `AppServices.agentsInFlight` counts them with the cards
  that research, for the close guard and the Wait poll.
- Stop and Close (`AppServices.stopAgents`) gives up the awaited requests. The
  close gives them up too (`closeRecording`), and stops accepting automatic
  cards until the next `session_start`.
- A card for a request that is not awaited, or an automatic card outside a
  session, is refused, and the app sends `cancel` for it, so its agent stops.
- A sidecar that crashes, stops or is replaced (an authentication change) can
  no longer answer the awaited requests. Each one gets a failed card with the
  reason, as a refused query does (`failAwaitedCards`). Before, such a
  question disappeared with no word.
- A summary whose agent cannot start still sends its card, failed
  (`openSummary`), as a refused query does, so the app does not await it.
- A re-summarise opens no new card. The app marks the summary card pending
  at the send, as the sidecar's first frame does, so the close guard counts it
  and Stop and Close cancels it.
- Summarise is off while `AppServices.summaryInFlight`: a new summary awaits
  its card, or the summary card researches. This replaced the view's
  `summarisingLive` flag, which a card that came already failed never
  cleared, so Summarise stayed off until the window closed. The close forgets
  the awaited requests, so a summary in flight at the close does not hold
  Summarise off in the next window (#144).
- When the close clears the store, it sends `cancel` for each card that still
  researches, because that card can land nowhere. Before, such a card (for
  example an automatic card that came during the 5 s drain) ran on to its
  timeout.

Rejected: a session id on automatic cards. An automatic card is sent only
while a sidecar session is active, and the sidecar sends it before it
handles `session_end`. So a stale one can arrive only before the next
`session_start`, which needs the user to open a window and press Listen.
Rejected: an acknowledgement frame for `session_end` as a fence. It needs a
deadline of its own, and it cannot tell the close guard about an Ask.

**A failed final save keeps a recovery copy (2026-11-29, code review).**
`SessionWriter.write` reported a failure only on the status line, and the
close then released the note and cleared the store, so a full disk or a
session folder on a volume that went away lost the content. Now the close and
`finishQuit` save through `saveFinal`. When the note cannot be written,
`saveFinal` writes it under its own file name to
`~/Library/Application Support/Advisor/Recovered`, outside the session
folder. After a window close, an alert names the folder that failed and the
copy, with **Show in Finder**, or says that the copy failed too. ⌘Q only logs
it, because an alert cannot outlive the exit. `finishQuit` stamps the end of a
live session with `markEnded` and saves once. Rejected: a save panel in place
of the copy, which loses the content at ⌘Q. Rejected: keep the store when the
save fails, which carries the old session into the next window.

## Delete sessions (2026-06-19, issue #8)

**Delete** is in the detail pane's `…` menu, behind a confirmation. A trash icon
on each row was tried first and rejected: it crowded the row. The live session
cannot be deleted, because its `SessionWriter` would write the note again.

## Resume after stopping; Pause removed (2026-06-19, issue #6)

Pause and Stop overlapped, so Pause was removed. Stop releases the audio
engines (the mic and the ScreenCaptureKit stream) but keeps the session live:
no `session_end`, no `writer.end()`, no new note. **Resume** restarts audio into
the same session with no generation change, so the classifier keeps its
context. A session ends only when the recording window closes or the app quits.
A new session therefore needs a new recording window. The toolbar states and
the timer arithmetic are in the pure `RecordControl` helper.

### Short replies and recording retries (2026-09-21, issues #80/#83)

A line with no distinctive word is not evidence of echo. The app suppresses a
short mic reply only when its token sequence exactly matches recent system
speech. Longer lines keep the overlap rule.

`RecordingControl` holds the start, stop and resume state and the timer for the
toolbar and the Space shortcut. A failed start or a failed automatic recovery
leaves a stopped session with Resume, and keeps the note, the context and the
generation. A start in progress blocks duplicate retries. A close cancels the
bookkeeping of that start.

**Esc goes through the Space key monitor (2026-11-15, issue #138).** The Stop
button had `.keyboardShortcut(.escape)`. A probe in the dev build posted Esc
while the reply field of a card had the focus, and the shortcut fired Stop.
`.keyboardShortcut` cannot exempt a text field, so Esc now goes through the
same local key monitor as Space, and `RecordingSpaceKey` applies the same
rules: the recording window only, no modifier, not while an editable text
field has the focus, and a key repeat does nothing. Esc acts only while
recording; otherwise the event goes on to the window.

## Pre-canned contexts (2026-06-19, issue #10)

Saved contexts (`SavedContext {id, name, text}`) are in `config.json` as
`contexts`. They are App-side only: the sidecar receives only the resolved
context text. `ContextLibrary` holds the pure list operations. Preferences and
the recording window both edit the list. `AdvisorConfig.saveContext` applies a
save to the list that the file holds and writes only the `contexts` key, so it
cannot overwrite preferences that it does not hold. On `advisorConfigChanged`,
the recording window takes the list, and the Preferences window takes the
file's settings and writes nothing, so no save loop occurs (2026-11-10:
before, the context save wrote the whole config, with the window's list). Accepted limit: Preferences adds by id, so a duplicate
name there gives two entries that the by-name **Save…** cannot tell apart.

## Cmd-N, no Sessions title panel (2026-06-19, issue #11)

The Sessions window's custom title panel and its **New** button were removed.
⌘N starts a recording through `RecordingCommands`, which replaces `.newItem`,
because the shortcut belongs in the menu bar. It is a `Commands` type because it
reads `openWindow` from the environment, and the `App` struct cannot. (The
sidebar padding for the window controls was superseded 2026-06-21: see
*Floating sidebar*.)

## Session tags (2026-06-20, issue #15)

The tag library (`tags: [SavedTag]`, name and colour) is in `config.json`,
App-side only, with pure operations in `TagLibrary`. Tags are created and
coloured only in Preferences. The Tags chip on the recording toolbar and on the
session detail only picks from the library. Reason: creation and colour belong
in one place.

A note stores its tags by name in frontmatter (`tags: ["a", "b", "c"]` since
2026-11-19, formatted by `SessionArchive.tagsFrontmatter`; see *The
frontmatter is valid YAML*), and the colour comes from the library at render
time. Consequences:

- A delete in Preferences rewrites no note: rows show only tags that the
  library knows.
- A rename rewrites every saved note (`SessionArchive.renameTag`), and the live
  note through its writer (`advisorTagRenamed`). The rewrite is synchronous;
  revisit if the archive becomes large. A rename to an existing name is
  blocked.
- `TagPill` draws colour text on a low-opacity capsule, so one stored hex value
  reads in light and dark.

The live note is tagged through `SessionWriter.setOwnedNoteTags`, so a late card
rewrite cannot overwrite the tags. `endSession` clears `sessionStart` before it
clears the staged tags, or empty tags overwrite the saved note. In search, a
`#tag` term filters by tag (`SessionSearch`).

## Choosable transcript folder (2026-06-20, issue #16)

The `sessionDir` preference (`""` is the default folder; App-side only until
issue #154, see *Past sessions in cards*) sets
where notes are saved. `SessionArchive.directory` reads it at each access, and
`SessionWriter` resolves it at each `start()`, so a change applies with no
relaunch. Reason: the config file is small, and a fresh read is simpler than a
cache with invalidation.

A change offers **Move / Leave Them / Cancel**. `SessionArchive.move` never
overwrites a name, ignores files that are not sessions, and returns
`(moved, skipped)`. If nothing moves, the old folder stays; a partial move
reports what stayed behind. The live note does not move. Accepted limit: a
recording that continues across the change writes to the old folder, and the
browser does not show it. Rejected: a block on the change during a recording,
as more scope than the problem needs.

## Session list right-click menu (2026-06-21, issue #20)

Each list row has a context menu with the detail pane's actions, applied to the
right-clicked row, not to the selection. Both surfaces call the same functions
(`renameSession`, `deleteSession`, `exportSession` in `SessionsView.swift`), so
the live-note rules cannot diverge. An export failure shows an `NSAlert` on both
surfaces.

## Share a session (2026-06-21, issue #23)

**Share…** is a `ShareLink` over the note's file URL, with
`SharePreview(detail.title)` so the sheet shows the title, not the file name.
Export copies the markdown to a chosen path; Share gives the same file to a
share service.

## Session folders (2026-06-21, issue #25)

A folder is a real sub-directory of the storage folder, and a session is in one
folder or in none. Rejected: a `folder:` frontmatter key. Real directories show
in Finder and need no registry in `config.json`. Empty folders stay.

- `SessionArchive` owns the layout. `list` descends one level and ignores
  deeper and dot-prefixed directories. (Superseded 2026-11-19: folders nest,
  see *Nested session folders*.)
- Each change is a `moveItem` behind a check for an existing file, so nothing
  is overwritten.
- `deleteFolder` never deletes sessions. It moves them back to the root and
  removes the directory only when it is empty. (Superseded 2026-11-19: they
  move to the parent, all or nothing; see *Nested session folders*.)
- `sanitiseFolderName` is the one name check. It rejects empty and dot-prefixed
  names, `/` and `:`. (Superseded 2026-11-19: a folder path goes through
  `sanitiseFolderPath`; see *Nested session folders*.)
- The live note cannot be filed, because its writer owns the path.
- The storage move (issue #16) keeps the folder structure.

A folder header is a plain row, not a `Section` header: a sidebar `Section`
header flattens nested controls and hides the folder's record button
(issue #35). A drop ignores URLs that are not current sessions, such as a file
from Finder. Folders are managed in the sidebar, not in Preferences.

## Card text via AppKit, link cursor (2026-06-21, issue #26)

Card text renders through **`MarkdownText`** (`MarkdownText.swift`), a
read-only, selectable `NSTextView`. Reason: SwiftUI `Text` shows no
pointing-hand cursor over a link on macOS, because a link has no view of its
own; `NSTextView` gives the cursor and the click. The renderer is inline-first:
it splits blocks on blank lines and parses each with
`AttributedString(markdown:.inlineOnly)`, with fonts and colours from `Theme`.
The `MarkdownUI` dependency was removed. (Superseded in part: nested lists
2026-10-04, see *Sessions window restyle*; tables 2026-10-15, see *Card
tables*; the source links 2026-10-18, see *Card sources and verdict removed*;
the link schemes 2026-11-15, see *A card link opens only a web or mail
address*.)

## Floating sidebar (2026-06-21)

`SessionsView` uses `NavigationSplitView`. On macOS 26 its sidebar renders as a
floating Liquid Glass panel over the detail. Rejected: the hand-made
`HStack` of two opaque columns, which cannot float. The float needs a real
`.sidebar` `List`, so the sidebar became a `List`, and `plainSidebarRow()` keeps
the row style. **Record** moved into the sidebar toolbar, on the row of the
window controls. Accepted: the sidebar is resizable (320–420 pt), and section
headers no longer stay at the top. A screenshot verified the layout. Row click,
drag and collapse need a manual check, because synthetic clicks need an
Accessibility grant. Commit: `8d7f472`.

## Mic capture wedge + stable signing (2026-06-21)

Two faults that are easy to mistake for each other:

- **The silent mic was an AVAudioEngine bug, not permissions.** On macOS 26, if
  `kAudioOutputUnitProperty_CurrentDevice` on the input node is set to the
  device that is already the system default input, the input wedges. The
  engine runs, and the format is valid, but the tap never fires, and no error
  occurs. Tap-callback logging found it. `AudioCapture` sets the device only
  when it differs from the default (`defaultInputDeviceID()`). The symptom is
  "system audio transcribes but the mic is silent", because system audio uses
  ScreenCaptureKit. The cause is not the Studio Display, echo cancellation or
  STT. See *Non-default mic selection* for the follow-up.
- **TCC grants resetting was the ad-hoc signature.** An ad-hoc signature
  changes the code hash at each build. macOS then treats each build as a new
  app and drops the Microphone and Screen Recording grants, but System Settings
  still shows them as on. `package.sh` and `install.sh` sign with a stable
  identity (a Developer ID or the self-signed `Advisor Dev` certificate), so the
  Designated Requirement stays the same. See docs/development.md.

Commit: `7588806`.

## System-audio permission preflight (2026-06-23)

`SystemAudioCapture` checks and requests Screen & System Audio Recording
through CoreGraphics before it calls ScreenCaptureKit. Reason: a direct call to
`SCShareableContent.excludingDesktopWindows` made a missing permission look like
a capture failure ("The user declined TCCs for application, window, display
capture"). Without the permission, recording continues with the mic only, and
the status line tells the user to grant it and relaunch. A ScreenCaptureKit TCC
error gives the same instruction, in case the check and `SCStream` disagree.
Commit: `c4e7a46`.

## Non-default mic selection (2026-06-24)

`AudioCapture` uses `AVAudioEngine` only for the default input. A selected
non-default mic goes through `AVCaptureSession`, matched by CoreAudio device
UID, then by name. Reason: the built-in MacBook Pro Microphone, selected as a
non-default device while the Studio Display mic is the default, also wedges:
STT starts, but no mic samples arrive. This keeps the app's mic picker and does
not change the macOS default input. Commit: `26fa3f7`.

## Correct a transcription word/phrase (2026-06-22, issue #32)

Right-click a selection for **Correct "…"** (this occurrence) or **Replace all
"…"** (every occurrence in the session). The user chooses the scope for each
correction, as asked. `TranscriptCorrection` holds the pure logic for both
surfaces.

- Live: the correction changes the utterance `text` in `TranscriptStore`. It is
  text-only: nothing goes to the sidecar, and no card is generated again.
- Saved: `SessionArchive.correctOccurrence` and `correctAll` change only the
  transcript lines. Frontmatter, cards and follow-ups stay byte-identical. The
  browser cannot correct the live note, because two writers would overwrite
  each other.

(Superseded: a saved correction now edits the block that the pane showed, see
the issue #91 entry. The menu refuses a selection across two transcript lines
for both scopes, see the issue #92 entry.)

## Summarise a conversation (2026-06-22, issue #30)

Issue #30 added an on-demand **Summarise** to the recording toolbar and to the
saved-session detail. It replaced the summarise control removed 2026-06-14. A
session has one summary: a `# Summary` section before `# Transcript`, written as
one `> **SUMMARY**` card. Summarise again updates it in place.

The summary covers the whole transcript, not the classifier's delta, so it runs
on a transient one-shot session (`prompts.summaryTask`).

- Live (`summarise_live`): the app sends the transcript and, on a repeat, a
  fresh run id in `cardId`. The sidecar answers with a `card_update` on that id.
  `SessionMarkdown.inline` writes the section from the done card.
- Saved (`summarise_document`): the answer comes on the `document_answer`
  channel, and `SessionArchive.upsertSummary` replaces the section. It is
  disabled while the writer owns the note.

Both paths write a byte-identical section, so a summary made live and repeated
from the browser replaces the section and does not duplicate it. Summary cards
take no follow-ups.

## Transcript runs in their own card (2026-06-22)

Each run of transcript paragraphs between two cards showed in one recessed card
(`surfaceCardInset`), so that answer cards stood out by fill. (Superseded
2026-10-04 and 2026-10-06: plain text with times in the margin, see *Sessions
window restyle* and *One feed for both windows*.) Commit: `19382f0`.

## Editorial notes injected into the transcript (2026-06-24, issue #34)

The user can add a note at a transcript line, for context that the audio
missed. It shows as a green **NOTE** card. Notes can be added and deleted, not
edited. A delete does not take back what the agents already read. (Since
2026-11-30, a restarted sidecar gets the notes that the session still shows,
so not a deleted note: see *A restarted sidecar gets the session's notes*.)

The note goes to the agents in the transcript stream, not on a separate
channel. The app sends a `note` frame (`SidecarManager.sendNote`), and the
sidecar adds it to the same `transcript[]` that the classifier and the lanes
read. `prompts.transcriptLine` labels it `[note from the user] …`, and the
classifier prompt treats that line as authoritative. A note schedules a
classify and can trigger research, as the user chose.

The note takes the time of the line under the right-click (`NoteAnchor.time`).
At one time, the sort order is utterance, note, card, so the note sits under its
line and above a card that it triggers. The sidecar adds the note in arrival
order. The note is saved as a `> **NOTE**` block (`SessionMarkdown.noteBlock`),
and `TranscriptDoc` reads it back as a `.note` block. Notes do not count as
cards or questions. Known gap: browser search does not include notes. (Since
2026-10-20 the toolbar's Note popover takes the text, see *Ask and Note from
the toolbar*. Rendering superseded 2026-10-06: see *One feed for both
windows*.)

## Start a recording in a folder (2026-06-25, issue #35)

The red record button on a folder header starts a recording whose note is
written straight into `<root>/<folder>/`. The target goes through `pendingFolder`
on `TranscriptWindowContext`, because `openWindow(id:)` cannot pass a value to a
single-instance `Window`. Session start and the window's `onDisappear` clear it,
so ⌘N starts a recording outside any folder. `SessionWriter.start(…, folder:)`
applies `sanitiseFolderName`; an unusable name falls back to the root.

The folder is fixed at session start and shows read-only in the toolbar.
Rejected: a folder picker during the recording. It would move the note that the
writer owns, which the issue #25 rule forbids. **Move to Folder** after the
session does the job.

## Folder-level context (2026-06-25, issue #36)

A folder can hold a default context that seeds the session prompt of each
recording started in it. It is a hidden `.context.md` in the folder
(`SessionArchive.folderContext`, `setFolderContext`), not a config entry.
Reason: folders stay pure file system, and the context moves with a folder
rename. `list` and `folders` ignore the dot-prefixed file.

- `deleteFolder` removes it only when nothing else remains, so an incomplete
  delete keeps the folder and its context.
- The storage move (issue #16) carries it.
- A blank save removes the file.

**Load** copies a saved context's text into it; it is not a link.
`seedDefaultsFromPendingFolder` seeds the recording draft through
`pendingFolder` (`RecordingDraft.seedFromFolder`, `FolderRecordingDefaults`;
since issue #76 it seeds the folder's tags too). It is a seed, not a lock: the
user can edit it, and it does not apply once `sessionStart` is set.

## Failed classify no longer drops its window (2026-07-03, issue #43)

Decision: the classifier cursor moves only when a classify succeeds. A
timeout (30 s), empty output or unparseable JSON gives `{ok:false}`
(`ClassifyResult`, `parseClassifierResponse`), and the next pass sends the same
window again.

Reason: the classifier session is persistent and gets only the transcript
delta, so each line must be judged once. Before this fix, one timeout moved the
cursor past 4–5 utterances that nothing then judged. No card and no error
showed.

Limits: after 3 consecutive failures (`MAX_CLASSIFY_RETRIES`), the pipeline
moves on, so a failed classifier cannot stall the pipeline. A retry needs a new
utterance, so in silence a failed window waits. A re-fed window can show lines
to the session twice; the classifier prompt already treats near-duplicates as
one. (A failed classify can also start a new classifier session. Since
2026-11-02 that pass carries the recent conversation: see *A restarted
classifier gets the recent conversation*.)

## Pooled lanes recycle on failure, never wedge (2026-07-03, issue #46)

Decision: a pooled lane (research or query) resets its session after a failed
turn (timeout or error). A successful turn keeps the warm session and its
context. Transient lanes already reset after each turn.

Reason: when `interrupt()` failed after the 180 s timeout, the SDK turn never
sent a `result`. The settled task stayed at the head of the queue, and each
later card on that lane waited 180 s with no output, or got the stream of the
wrong task.

Each spawn has its own `pending` array, so an old stream loop cannot take
tasks from a new one. As a backstop, `run()` recycles when it finds a settled
task at the queue head, which also recovers a wedged classifier or warm-up
turn.

Cost and limits: a failed card pays one cold spawn. (The cursor rule changed
2026-10-06: see *Recycled lanes replay the conversation*.)

Update (2026-11-15, issue #142): for a Claude session, `reset()` now closes
the SDK query as well as its input. Ending the input was not enough: the CLI
stayed until the sidecar exited when a turn never produced a `result`, and the
one-shot reply, document and summary lanes reset through the same path. The
SDK's `close()` ends the CLI's stdin, sends SIGTERM after 2 s and SIGKILL 5 s
after that, and ends the stream, so the old loop finishes without an error.
Verified against the real CLI (`agent.close.sdk.test.ts`): after a reset
during a blocked turn the CLI process is gone, and without the `close()` call
it stays. The unit test is in `agent.test.ts`. Codex sessions are unchanged:
they abort their turn through the Codex SDK. `interrupt()` stays best-effort,
but a wedged subprocess no longer stays until the sidecar restarts, as long as
something resets its lane (a failed pooled card does).

### Recycled lanes replay the conversation (2026-10-06, code review)

Decision: a recycled lane forgets its cursor (`Transcript.forget` in
`lanes.ts`), so its next card gets the whole conversation once.

Reason: with the cursor kept, the fresh session saw only the newest lines.
Automatic cards mostly survived, because each research query stands alone. The
query lane did not: after one timed-out card, an Ask such as "who owns it?"
lost its referent.

Cost: one larger prompt per failure. A one-hour meeting is about 10–15k
tokens, small beside the web fetches of a research turn. A lane added
mid-session already gets the same replay.

Rejected: resend a bounded tail. It keeps short-range referents but loses
earlier topics. Commit: `53b80af`.

## Auto cards off means off (2026-10-06, code review)

Decision: Auto cards off clears the classify timer, discards the result of a
running classify, and drops queued research. The dropped subjects can come up
again. Cards that already research finish. The reason: the toggle only set a
flag that `scheduleClassify` checked, so cards still came.

Auto cards on moves the classifier cursor to the end of the transcript, because
topics from the time it was off are stale. This was chosen over catch-up.

An epoch, bumped on each toggle and on session start and end, discards a stale
classify result. Thus an old classify cannot move the cursor back or write into
the next session (`AutoPipeline`). Commit: `f42231f`.

### Subjects in any script (2026-10-06)

Decision: the dedup key (`normalise`) keeps the letters, marks and digits of
every script and drops punctuation. It folds only case and whitespace. Turkish
İ maps to I first, because otherwise it lower-cases to i plus a combining dot.
It uses NFC.

Reason: the old key kept only `a-z0-9`, so a subject in a non-Latin script
(東京, Ελλάδα) gave an empty key, and an empty key gives no card. Accented
subjects also collided (café and caf).

The rule: a wrong merge loses a card silently, but a missed merge only
duplicates one, and the classifier's covered list catches many. So marks stay
(año/ano, мой/мои, Vietnamese tones, がっこう/かっこう), ß does not fold to ss
(Maße/Masse), and NFKC is rejected because it makes ½ and 12 one key. A first
version that dropped Latin, Greek and Cyrillic accents and folded ß was
reverted for these wrong merges.

Accepted duplicates: Greek capitals with no accents (ΕΛΛΑΔΑ, Ελλάδα),
full-width letters, vocalised and unvocalised Arabic or Hebrew, Straße and
STRASSE. Not attempted: symbols still drop (C# and C++ both key `c`), and a
translation (東京, Tokyo) cannot share a key. Commit: `8b9e35a`.

## Versioning and the release cut (2026-07-04)

Decision: the repo-root `VERSION` file is the single source of truth for the
version. `package.sh` writes it to `CFBundleShortVersionString`.
`CFBundleVersion` is the commit count (`git rev-list --count HEAD`, or 1 with
no git), which increases with no bookkeeping.

Rejected: a version from git tags. Work lands on main between releases with no
tags, so untagged builds get noisy `git describe` versions, and a forgotten tag
silently reuses the previous version.

`mise run release` refuses to run when the tag already exists, which forces a
`VERSION` bump. (Its website sync was superseded 2026-10-17: see *Website
removed*.) Commit: `f9120c0`.

## Beta time limit, removed (2026-09-17; added 2026-07-04, issue #67)

Packaged betas expired one month after packaging (`AdvisorBetaExpiry` in
Info.plist, `BetaExpiry.swift`), and then blocked recording and all AI work.
All of it was removed on 2026-09-17. If a time limit is wanted again: it was a
courtesy gate, not DRM, and licence servers and signed timestamps were rejected
because the architecture has no server.

## Terms of use + first-run acceptance (2026-07-05)

`TERMS.md` held the terms of use, and a first-run sheet (`TermsSheet`) asked
the user to accept each version (`acceptedTermsVersion`). (Superseded
2026-10-18: see *Terms of use removed*.) Commit: `2b7a524`.

## Review-suggestion batch: hardening + de-duplication (2026-07-04, issues #55–66)

The lower-severity half of the 2026-07-03 review. The closed issues and git
history hold the mechanical fixes. These decisions stay:

- **`cancelledCards` is bounded (#55).** A `cancel` marks an id only while a
  lane runs it, and each run clears its own id in `finally`, so the set holds
  at most one id for each live lane. Cancellation answers on the channel of its
  pool: `document_answer` for a document task, `card_update` for a card
  (`cancel.ts`).
- **One run skeleton (`guardedRun`, #66).** Every card, reply, document and
  summary run streams, sends a terminal frame and suppresses output after a
  cancel through `guardedRun`. It returns whether the turn failed, so that a
  pooled lane can recycle (#46).
- **One intrinsic-height text view (#66).** The transcript and the card
  renderer subclass `IntrinsicHeightTextView`, so the #12 height fix exists
  once.
- **`maxTurns` is 40 (#58).** The 180 s task timeout is the real limit.
  `maxTurns` only stops a tight loop or a prompt injection inside it.
- **#57 is prevented, not fixed.** The per-spawn `pending` array from #46
  makes the reset-then-run hazard unreachable, and a regression test pins it.
  Do not add a guard.

Won't fix at the current scale:

- Memoise `SessionsView.filtered` (#61). The recompute takes microseconds for
  one user.
- Share the view scaffolding of cards and tag pills (#66 tail). CPD flags the
  overlap, but shared views cost clarity on UI that needs a live session to
  verify.
- A crash and restart harness for `SidecarManager`, and streaming tests for
  `codex.ts` (#65). The return is poor for the fake-process scaffolding. Thus
  the #63 restart fix was verified by build and inspection only.

## Notarisation: nested entitlements + one notary round (2026-07-05)

Decision: `sign.sh` signs every nested Mach-O binary with `entitlements.plist`
(the JIT set that `node` gets).

Reason: in the v0.2.0 DMG, each SDK lane died in about 70 ms with "Claude
Code process exited with code 1". The agent SDK (2.1.x) bundles a
Bun-compiled `claude` binary, and JavaScriptCore without `allow-jit` loses
`SharedArrayBuffer`, so the CLI crashed at start. Unsigned dev builds did not
show the fault. `AgentSession` now logs the CLI's stderr line by line, not by
chunk, so a crash dump keeps the error at its end.

Decision: one notary round, in `dmg.sh`. `sign.sh` (formerly `notarize.sh`)
only builds and signs. Apple scans nested content in one submission, so the
app needs no round of its own, and a second upload of about 220 MB goes.
Accepted: the app has no stapled ticket, so its first launch needs the network
for the Gatekeeper lookup. Commit: `2ce18da`.

## Live-feed tail following (2026-07-10, issue #70)

The live feed scrolls automatically only while it follows the bottom. A user
scroll away from the bottom stops it. A viewport within 24 pt (about one line)
of the bottom starts it again. It stops only when the visible bottom moves up
while the container size stays the same. Thus it does not depend on the
delivery of SwiftUI scroll phases, and content growth alone never stops it.
(Changed by #175, below: the end of a user scroll is a scroll phase.)

Change (2026-11-02, issue #109): the trigger for the scroll is a change of
the content that the speech engine and the sidecar supply
(`TranscriptAutoScroll.Content`): the lines, the notes, and the text, state and
activity of each card. Before, it was the count of lines, cards and notes. So a
card that streams in place, which adds no item, grew below the visible area,
and the feed did not follow it. The scroll has no animation now: two animated
scrolls that overlapped moved the visible bottom back up, which read as a user
scroll.

A probe in the dev build showed both faults. Streamed cards grew the content
to 1595 pt below the visible bottom, and an animated scroll moved the visible
bottom up by 54 pt with no input. With the change, each content change scrolls
to the bottom, a mouse-wheel or trackpad-like scroll up stops the follow while
cards stream, and a scroll back to the bottom starts it again.

- **The follow pins the bottom.** While the feed follows, each content change
  keeps the bottom of the feed at the bottom of the view. A streamed card is
  content, also a card above the bottom, such as a follow-up answer: its new
  text stays where it is on the screen, and the text above it moves up. To
  read a card in place, scroll up, which stops the follow.
- **An expand does not scroll by itself.** An expand, a collapse or a window
  resize changes no content. So the feed stays on a card that the user opened
  until the next content change, which scrolls as a new line did before. While
  a card streams, that is less than a second. Rejected: a trigger on any
  growth of the content height. It scrolled on an expand also when no content
  came.
- **No scroll animation**, also for a new line or card, which now moves into
  place at once. Each new item can come while an earlier scroll still
  animates, so an animation only for new items did not prevent the overlap.
- **The interim line is not a trigger**, as before (changed by #175, below).
  It changes several times a second, and the feed then scrolled away from a
  card that the user opened almost at once.
- **No scroll while the user types** in an editable field (#37). The scroll
  that was skipped is not made later: the feed follows again at the next
  content change.
- **A user scroll is a move up with fixed sizes.** The visible bottom moves up
  while the container and the content keep their sizes, from a visible bottom
  inside the content. Such a move stops the follow at once, also within the
  24 pt tolerance. While cards stream, each update scrolls the feed back to the
  bottom, so a slow trackpad scroll (3 pt a step) never left the tolerance in
  the probe. A layout change is no user scroll: a card that gets shorter, or a
  correction of the lazy stack's height estimates, changes the content size.
  The scroll view then clamps the visible bottom to the new end in a later
  update, from a visible bottom past the end, which the probe also showed.
- **Only a move down starts the follow again**, to within the tolerance. Growth
  alone does not: after a scroll up of a few points, the next card update can
  leave the view within the tolerance. (Changed by #175, below: the end of a
  user scroll within the tolerance, and content that fits in the window, also
  start it.)
- **Residual:** a user scroll in the same update as a content change is not
  seen. The next update of the scroll is. If the lazy stack changes its height
  estimates in each update of a fast scroll, the scroll is not seen; the probes
  scrolled only through rows that were laid out. SwiftUI scroll phases
  (`onScrollPhaseChange`) can tell a user scroll from a layout change, but the
  #70 decision does not depend on them. (Changed by #175, below: the end of a
  user scroll is a scroll phase.)

Change (2026-12-07, issue #175): the feed stopped following in four cases. A
probe in the dev build put lines and interim text into the recording window,
and logged each geometry report and scroll phase.

- **The interim line ran below the view.** While a person spoke, the grey line
  grew below the visible bottom, by up to three lines in the probe, until its
  final text came. A change of the interim line now scrolls a following feed,
  as new content does. After the user opens or closes a card, the interim line
  does not scroll until the next change of the content, or until the view is
  at the bottom again (`interimHeld`). So an opened card stays in place as
  before, and a scroll back to the bottom follows the interim line again. A
  collapse at the bottom, or an expand of less than one line there, leaves the
  view at the bottom, so it holds nothing.
- **A small scroll up stopped the follow, but the view still looked as if it
  was at the bottom.** A scroll up of 3 pt stopped it (#109), and new lines then
  went below the view. Now a user scroll that ends within 8 pt of the bottom
  (`restTolerance`) starts the follow again: the end is the scroll phase that
  goes idle. This is a dependency on scroll phases, which #70 avoided. The
  move down to the bottom still starts the follow if no phase comes. In the
  probe, wheel events gave phases with and without gesture phases, and
  `proxy.scrollTo` gave none.
- **8 pt, not the 24 pt tolerance, for the end of a scroll.** Each wheel event
  ends a scroll: the probe saw the phase go idle after each one. With 24 pt, a
  wheel notch up of less than one line would start the follow again, and the
  next change would undo it. The grey line changes several times a second, so
  a mouse user could not scroll up one notch at a time while a person speaks:
  the #109 fault again. AppKit scrolls 10 pt for a wheel line, so 8 pt is less
  than one notch. The probe could not measure a real notch: SwiftUI did not
  move for a synthetic line event. Unverified: a notch at a low Scrolling
  speed, or on a high-resolution wheel, can be shorter than 8 pt, and is then
  undone. A slow trackpad scroll up while cards stream still stops the
  follow: the content grows below the view during the gesture, which ends
  further from the bottom. Channing chose 8 pt (2026-12-07).
  Rejected: 24 pt, for the notch above; no restart at the end of a scroll,
  which leaves the 3 pt case.
- **A stopped follow stayed stopped after a close.** The recording window is a
  single `Window`, which keeps its state across a close and a reopen. A feed
  that the user scrolled up stayed stopped in the next session. Its content
  first fits in the window, so no scroll could start the follow again. Now a
  feed whose content fits in the window follows: nothing can scroll, so the
  user cannot be away from the tail.
- **A scroll can stop at the old bottom.** In one probe run, each content
  change after a card came scrolled to the bottom of the content before the
  new line, so the view stayed one line short. Seven later runs, with about 150
  content changes and the app active and inactive, did not show it again. As a
  guard, the feed scrolls again on the next turn of the main queue, if it still
  follows. This guard is not verified against the fault.
- **Rejected: an at-bottom test as the condition for the interim scroll**,
  instead of the hold after an open or a close. In the probe, the report of a
  new height came before `onChange` in some updates and after it in others. A
  new line of interim text could then read as a view that is not at the
  bottom.
- **Kept: a field with the focus holds the scroll** (#37). A sent follow-up
  does not hold it: its field goes while the answer comes, and the window
  takes the focus, which the probe showed.
- **Accepted:** a layout change that makes the content fit in the window
  starts the follow, such as a correction of the lazy stack's height estimates
  in a short feed. The whole feed then shows, so the next scroll to the bottom
  is short.
- **Residual:** a card toggle that does not change the height, such as a card
  with no text yet, gives no geometry report, so its hold stays until the next
  change of the content. Such a card gets its text soon, and before #175 the
  interim line did not scroll at all.
- **Residual:** the #109 residual, a user scroll in the same update as a
  content change, applies to the interim line too, and the interim line
  changes more often. If SwiftUI puts the first step of a scroll up and a new
  line of interim text in one report, the next interim change can scroll the
  view back by that step. The next step of the scroll stops the follow. The
  probe did not show this. Only a change of the content scrolls a second time
  on the next turn, and it checks the follow again first. The interim line
  scrolls once: it changes several times a second, so a second scroll could
  undo the first step of a scroll up that has no report yet.
- **Residual:** the second scroll after a change of the content can undo the
  first step of a scroll up, if that step has no report before the next turn
  of the main queue. The next step stops the follow, so the user loses one
  step at most. Channing kept the second scroll (2026-12-07): it guards against
  a new final line that stays below the view, which is the fault of #175.

## Transcript disfluency cleanup (2026-07-13, issue #40)

`Recorder.cleanedTranscript` removes `um`/`uh`/`er`/`erm` and collapses
immediately repeated words, case-insensitively. Repeats that are not adjacent
stay, because they can carry meaning. Cleanup runs on each final result before
echo matching, so the UI, the note and the sidecar get the same text. Volatile
text does not change.

## Folder tag defaults (2026-07-30, issue #76)

Decision: the default tags of a folder live in `<root>/<folder>/.tags` (the
comma-separated form from `SessionArchive.tagsLine`), beside `.context.md`.

Reason: hidden files in the real directory keep the folder model simple. A
rename carries them, a storage move moves them, and a delete ignores them in
its emptiness check.

Library renames and deletes update the defaults. The recording seed also
filters against the current library, so a stale `.tags` file cannot put an
unknown tag on a new note.

## Codex runs under a Seatbelt profile (2026-08-10)

Decision: the Codex CLI runs under a macOS Seatbelt profile. `codexSandbox.ts`
builds the profile from the same `deniedPaths()` list as the Claude backend.
(Since 2026-11-11, reads in the home folder are an allowlist: see *Codex reads
only the readable folders* below.) A
wrapper that runs the vendored CLI under `sandbox-exec -f` goes to the SDK as
`codexPathOverride`. Children inherit the profile, so MCP servers and shell
commands are covered with no help from the CLI. Writes are denied except to
the state folders of Codex, the temp roots and `/dev`. `/dev` is writable
because processes write to `/dev/null`, `/dev/fd/*` and pseudo-terminals. Unix
permissions keep the disks root-only, so the worst case is text in one of the
user's terminal windows. (Since 2026-11-02, no
shell command runs under the profile, because the CLI's `read-only` mode
cannot apply inside it: see *Codex shell stays closed*. Since 2026-11-27, no
Codex session is offered a shell: see *The Codex shell is off on purpose*.)

Reason: the `sandboxMode: "read-only"` of Codex limits writes, not reads. Its
documentation says that the agent "can inspect files". No CLI or SDK option
denies reads of given paths (`ThreadOptions` has none; openai/codex#4410 asks
for one). Thus the whole home directory, `~/.ssh` included, was readable while
`networkAccessEnabled` was on for web tools. Read access plus egress is
exfiltration. Also, openai/codex#4152 reports that MCP tools bypass both the
sandbox mode and the approval policy.

Residual risks:

- `~/.codex` (`auth.json`, `config.toml`, sqlite state, sessions, logs, locks)
  must stay readable and writable, or the CLI cannot log in or keep threads.
  So Codex can read its own provider credentials. The in-process denylist of
  the Claude backend covers this case, and this profile cannot. (Its input
  files are write-denied: see *Code review batch (2026-10-17)*.)
- Seatbelt matches resolved paths. When `~/.codex` is a symlink into
  `~/dotfiles`, a rule that names the link matches nothing. This happened in
  development in the harmless direction: Codex could not log in. The same miss
  on `~/.ssh` would leave the keys readable. `sandboxPolicy()` resolves both
  lists, and `codexSandbox.test.ts` covers a symlinked layout.

If the sandbox install fails, the backend fails. There is no fallback, because
an unsandboxed Codex is the defect that this closes. Commit: `6aec82b`.

### Codex reads only the readable folders (2026-11-11, GHSA-6xc8-f55f-jxqr)

Decision: the profile refuses reads in the home folder, then allows only these:
the readable folders that `readableRoots` honours, the Codex state (`~/.codex`
and `~/.codex-global-state.json`, in the listed and the resolved form), the
platform package of the CLI, the agent working folder, and each writable root
in the home folder (what the CLI writes, it reads back). Each of these except
the state is a read root only when `readableRoots` honours it as a listed
folder, so a `TMPDIR` of `~/Library` does not open the stores in it that the
denylist does not name (code review 2026-11-11). Since 2026-11-14 such a
`TMPDIR` is not writable either (`writableTemps` in `seatbelt.ts`): a process
could move a store out of it to `/tmp`, which it can write and read (code
review 2026-11-14). From 2026-08-10 to then it was writable. It allows the
metadata of each folder on the way to these, by exact path, because the CLI
resolves its paths (`canonicalize`). The denylist stays as the last read
rule. The CLI now runs in the agent working folder, not in `$HOME`.

Reason: a denylist fails open for each store that it does not name, and the
Claude agents moved to an allowlist on 2026-11-10 (*Readable folders*). Codex
has no file tool of its own (*Codex shell stays closed*), but its connectors
and `view_image` read with the rights of the CLI, and MCP tools bypass its
own sandbox mode (openai/codex#4152).

- **The profile follows the list at each turn.** Each turn starts a new
  `codex exec` process, which reads the profile as it starts.
  `CodexAgentSession` calls `refreshCodexSandbox` before each turn, which
  writes the profile from `config.json` (a new file, then a rename). So a
  folder that the user removes is refused from the next turn on. A profile
  that cannot be written fails the turn. The write is synchronous, so one
  session cannot write an older list after another session wrote a newer one.
- **Seatbelt matches the file, not its spelling** (checked 2026-11-11). A rule
  for `.codex` holds for `.Codex`, for another Unicode normal form, and for
  `.ſsh`. So the paths in the profile need their symlinks resolved, but not
  the native realpath that the Claude policy uses.
- **Seatbelt lets a program start when it refuses reads of its file**
  (checked 2026-11-11). A connector program in `~/.local/bin` starts, and then
  reads only what the profile allows. A script cannot start, because its
  interpreter must read it.

Verified: `codexSandbox.test.ts` on a fake home, in both home layouts: reads
in a readable folder, in the state, in the CLI folder and in the working
folder; refusals of an unlisted folder, of a listing of the home folder, and
of a removed folder after the profile is written again. `codex.sdk.test.ts`
against the real CLI 0.166.0: each turn still runs, a connector whose script
is in no readable folder fails at startup, and in the real sidecar a
connector folder that is removed between two questions fails at the second.
(The fake model there now reads the last prompt and the last probe output of
a request, because a resumed thread sends its earlier turns too. Before, the
second turn's result was the first turn's.) On the real home folder,
with no model call: `codex mcp list` ran under the profile, the two readable
folders were read, and `~`, `~/Desktop` and `~/.zshrc` were refused.

Cost (accepted 2026-11-11): with "Allow connector actions" on, a Codex
connector that reads its own code or data in the home folder fails at
startup, unless the user lists that folder as readable. That also lets the
agents read the folder. On the development machine, one of five connectors
failed (its database is in the home folder), and a connector program in
`~/.local/bin` saw only the readable folders.

Rejected: an allowance for the folder of each configured connector program.
It helps only a connector that is a script, not one whose data is elsewhere in
the home folder, and it opens more of the home folder.

### Codex reads local files through Advisor's file tools (2026-11-14, issue #120)

Decision: a Codex card lane gets Advisor's own stdio MCP server, `advisor`,
with three read-only tools that have the names and inputs of Claude's: Read,
Grep and Glob (`localFiles.ts`). Each call goes through `toolDecision`, the
Claude policy, before it opens a file. So a Codex card reads what a Claude
card reads, and a refusal names the readable folders. The Codex CLI starts the
server as one of its stdio connectors, so the server runs under the CLI's
Seatbelt profile too. `codexClientOptions` adds it with `--config` overrides
(`mcp_servers.advisor.command` and `.args`) to each session with
`readableFolders` (the card lanes), with "Allow connector actions" on and off.
The classifier does not get it. Each task of a card lane starts with the
readable folders and the tool names (`codexFilesNote`), as each Claude task
does. The shell stays closed (*Codex shell stays closed*), and since
2026-11-27 it is off (*The Codex shell is off on purpose*).

Reason: since #118 a Codex card read no local note. Only a connector could,
and only with connector actions on. The alternative in the issue, shell
commands under the CLI's own sandbox, would need the outer wrapper changed.

- **The folder list.** Before each turn, `writeCodexProfile` writes
  `readable-folders.json` from `config.json` beside the profile, then the
  profile. Each tool call reads the list. So the tools and the kernel use the
  list of the last turn start: a folder that the user removes is refused from
  the next turn on, as for the rest of Codex. The list is written first, so a
  CLI that starts between the two writes reads only what both allow.
- **The server's own files.** The server is the sidecar's Node on
  `dist/localFilesMcp.js`. A dev checkout, and an app in `~/Applications`, are
  in the home folder, so the profile lets the server read `sidecar/dist`, the
  `package.json` beside it, and the folder list (`filesServerReads`). Node
  reads `package.json` to load the modules as ES modules: without it, the
  import fails (checked 2026-11-14). Node itself needs no rule. The server
  loads only `localFiles.js` and `toolPolicy.js`, which load only Node's own
  modules, so the profile does not open `node_modules`. For this, the policy
  moved out of `agent.ts` into `toolPolicy.ts`, which also ended the
  `seatbelt.ts` and `agent.ts` import cycle.
- **Two layers.** The profile lets the CLI read `~/.codex`, and the policy
  refuses it, so a Read of `~/.codex/config.toml` is refused. A Read of
  `~/.ssh` is refused by both.
- **Grep is JavaScript**, not ripgrep: it needs no program path in the CLI's
  package, and it gives the same results on Linux CI. As ripgrep does, it
  skips hidden files and does not follow symlinks. So its patterns are
  JavaScript regular expressions. Glob used `fs.globSync`. A pattern can go
  through a symlink (`link/*`), so a match that Read would refuse was left
  out. The full judgement resolves each store's path: for 10,000 notes it
  took 20 s. So only a match whose resolved path was not itself was judged in
  full, and the 10,000 notes took 0.1 s. A match with no symlink is in the
  folder that the policy allowed, and a readable folder holds no store.
  Since 2026-11-15 Glob walks the folder itself (*Advisor's Glob walks its
  folder*).
- **The tools work from the resolved path, judged again** (code review
  2026-11-14). With `A/k -> B/sub` in two readable folders, a `path` of
  `A/k/..` is `B` to the kernel and `A` to a lexical join: the first Grep
  listed `B` and opened `A/n.txt`, a symlink out of the folders, as if it
  were `B/n.txt`, and printed what it led to. Now each tool resolves its
  path, and judges it again when it differs, so a symlink that changed after
  the policy judged the call is judged too. So Glob and Grep give resolved
  paths: under `~/Library/Mobile Documents/...` for a `~/Notes` that is a
  symlink there. Glob left out a match with a `..` in it: `fs.globSync`
  takes `[.][.]` as `..`, which the policy's check of the pattern's text did
  not see then, and the first Glob listed files beside the folder that way.
  The policy now refuses such spellings too (*Search patterns are judged in
  each spelling*), and Glob no longer runs `fs.globSync`. Read and Grep open
  the resolved path with `O_NOFOLLOW` and `O_NONBLOCK`, and judge what they
  opened (`fstat`): a symlink swapped in at the end of the path is refused,
  and a pipe gives an error, where the first Read waited on it for ever. A
  tool error is the call's error result: the first server ended at an
  uncaught throw, and with it each later call of the turn.
- **A server of the user's named `advisor` fails the session**, with a message
  that says to rename it: an override merges into that server's settings and
  does not replace them. To find such a name, a session with connector actions
  on now lists the user's servers too (about 0.5 s, once for each session).

Found against the real CLI 0.166.0 (`codex.sdk.test.ts`): the CLI starts a
server that only `--config` overrides define. MCP tools are deferred. A
code-mode model calls `tools.mcp__advisor__Read` from `exec`. A classic model
finds the namespace `mcp__advisor` through `tool_search`, whose description
names `advisor` as a source, and then calls `Read` in it. The calls ran under
the approval policy `never`, with each tool annotated as read-only.

Verified: `localFiles.test.ts`, on real files: reads in a readable folder, and
refusals of a store, an unlisted folder, a symlink out of a readable folder, a
relative path and patterns that leave the folder (`[.][.]` too); Glob leaves
out a match through a symlink into `~/.ssh`; Grep does not follow a symlink,
nor a `..` after one; a pipe gives an error; a tool failure is an error
result; the server process reads the list at each call.
`codexSandbox.test.ts`: the server, copied with only its three modules into
`~/Applications` in a fake home, starts under the profile, reads a note, and
refuses `~/.ssh`, `~/.codex` and an unlisted folder; without its read rules it
does not start. `codex.sdk.test.ts`, against the real CLI: on a code-mode and
on a classic model, with connector actions on and off, a card reads a note and
is refused the key and Codex's config; in the real sidecar, a question after
the user removes the folder is refused. A build without the server in the
client options, and one without the policy in the server, each failed these
tests.

Residuals and limits:

- Every connector of a Codex card can read the server's own files: in a dev
  checkout, `sidecar/dist` and `sidecar/package.json`. They hold no secrets.
- A folder on the way to a file that another process swaps for a symlink
  between the resolve and the open is followed, as by the Claude CLI's own
  Read. The profile still refuses what is outside it, but it allows
  `~/.codex`.
- Grep runs on the server's only thread, with no time limit, and does not
  skip `node_modules` (ripgrep honours `.gitignore`). A pattern that
  backtracks without end, or a very large folder, keeps the server busy, and
  the turn's later calls wait. Not fixed (code review 2026-11-14).
- `codex mcp list` runs with plugins off, so a plugin's server named
  `advisor` is not found, and with connector actions on it would meet the
  overrides. Not checked.

### Advisor's Glob walks its folder (2026-11-15)

Decision: Advisor's own Glob (`globFiles` in `localFiles.ts`) walks the
resolved folder itself, and follows no symlink that it finds: a symlink is
neither listed nor entered. It keeps each regular file whose path from the
folder matches the pattern (`path.matchesGlob`). Grep shares the walk,
without hidden entries, and the matcher for its `glob`. Glob no longer runs
`fs.globSync`, so it needs no `..` filter, no join of a match to the root,
and no judgement of a match through a symlink.

Reason: `fs.globSync` takes the pattern as a path to follow, and four code
reviews found spellings that take it out of the folder (*Search patterns are
judged in each spelling*). The policy refuses those it knows, but no pattern
can take a walk of the folder out of it, whatever a later Node reads in a
pattern. Asked for by Channing on 2026-11-15.

Consequences:

- Like Grep and the Claude CLI's search, Glob lists no symlink, even one
  that stays in the folder. A symlinked note or folder of a vault drops out
  of Glob, and its description says so. Read still follows such a symlink.
- As `fs.globSync` did, the walk reads each `\` as a `/` (`sub\*.md`), as
  `path.matchesGlob` does, drops `.` and `[.]` names and the empty names
  after the first, other than a last one (`./*.md`, `.//*.md`, `[.]/*.md`;
  `*/.` names folders), and matches each brace alternative without such
  names too (`{./a,x}.md`, `{s/[.],x}/c.md`). It enters a hidden folder only
  for a pattern that can match a hidden name, goes no deeper than the
  pattern can match (`*.md` reads only the folder), and on macOS matches a
  name in any letter case and Unicode form (NFC or NFD). There it matches in
  Unicode NFC, so `!(café).md` leaves out a name in NFD too, or else in
  lower case, which takes `[R]`: `path.matchesGlob` reads it as the literal
  `R` in its exact case. A class of more than one character it matches in
  any letter case itself, where lower case turns `[Z-a]` into an empty
  range. It gives each path in the letter case on disk, where `fs.globSync`
  gave a literal name in the case of the pattern. On a case-sensitive macOS
  volume, `a.md` then lists `A.md` too.
- Where a pattern can match is judged for each brace alternative, with the
  policy's expansion (`{x,}.git` is `.git`, `{*,}*` is `**`), each without
  its `.`, `[.]` and empty names (`{./a,x}.md` is one name deep), on the safe
  side, which costs only folder reads. `path.matchesGlob` matches a hidden
  name only for a name in the pattern that starts with a dot, with `[.]`,
  or with an extglob that holds a dot (`@(x|.git)`) or can be empty before
  one (`?(x).git`); not with `[0-9]` or `[!x]`. The walk enters a hidden
  folder for a name that starts with a dot, a class with a dot, or any
  extglob. Its depth has no limit for `**` or an extglob with a `/` in it.
  A pattern with more alternatives than the policy expands is walked
  everywhere.
- Grep's `glob` reads `\` and `.` segments in the same way. As ripgrep does
  with a glob without a `/`, it matches the file name when no brace
  alternative has a `/` after its `.` names are dropped (`./b.md`,
  `{./a,b}.md`), and otherwise the path from the folder. Grep reads each
  file during the walk, and keeps the lines only in content mode. It folds
  neither letter case nor Unicode form, as ripgrep does not (an NFC glob
  misses a name in NFD), but on macOS `path.matchesGlob` itself ignores
  letter case in wildcard parts (`*.MD` matches `a.md`), where ripgrep,
  Claude's Grep, is exact.
- It starts at the folder of the pattern's leading names (`sub` for
  `sub/**/*.md`). It finds each name in its folder's listing, in the letter
  case on disk, and on macOS in any letter case. Several folders that match,
  as a case-sensitive volume can hold (`sub` and `SUB`), give the folder that
  holds them. A leading folder that is missing or a symlink gives no files at
  once: the walk enters no symlink, so nothing can match. A start through a
  symlink would list another folder: a build that did so listed `link/*` from
  `~/.ssh`. A build that found the start with `realpath` found no folder for
  `SUB/*.md` on a case-sensitive macOS volume, where the match folds case.
- The walk lists a folder, then stats each file in it for Glob or reads it
  for Grep, and then checks that the folder's resolved path is still itself.
  When it is not, it drops what it found there: another process swapped the
  folder, or one above it, for a symlink, so the listing, the stat or the
  read can be of another folder. The old Glob judged each match for this;
  Grep read each file after the whole walk. A swap that is undone before the
  check is not seen, as for Read (the residuals of #120 above). Node has no
  `readdir` of an open folder, so the walk cannot open a folder with
  `O_NOFOLLOW` and list that.
- The code reviews of 2026-11-15 found each of these missing or wrong.
- The same files as `fs.globSync` for 50 sample patterns (for two, in the
  letter case on disk), and for each of 95,429 patterns of up to four
  characters from `*?./{},[]!@()|asmdg\` that the policy allows, on a tree
  with hidden, deep and mixed-case names. On 30,000 files (notes, `.git` and
  `node_modules`): `**/*.md` takes 63 ms, against 29 ms, with the stat of
  each match; `notes/d5/*.md` takes less than 1 ms; `notes/**/7.md` 25 ms,
  against 11 ms. `node_modules` is walked, as by `fs.globSync`.
- Known limits, accepted by Channing on 2026-11-15 (final code review): on
  macOS, a pattern with both a one-character class and a range across letter
  case (`[R][Z-a]x.md`) finds nothing, as the NFC match reads `[R]` in its
  exact case and lower case empties `[Z-a]`. NFC joins a combining mark in a
  class with the letter before it, so `caf[e\u0301]*` is `caf[é]*` and no
  longer finds `cafe.md`. Neither takes a pattern out of the folder.
- A `path` that is a file gives an error. A folder that the walk cannot read
  is left out without an error, as before.

Verified: `localFiles.test.ts`: without the policy, the short patterns that
take `fs.globSync` out of the folder, and the reviews' spellings, list no file
outside it; Glob and Grep do not list a symlink in the folder, and Read reads
it; `\`, `./`, `*/.`, letter case, Grep's `glob`, the hidden folder, the
depth, brace alternatives, empty names, `[.]`, `./` and `[.]` in a brace
alternative, the start folder, a missing or symlinked leading folder, and a
file as `path`, with a spy on the folders that the walk opens; a leading
folder in another letter case on a case-sensitive volume (Linux CI; on macOS,
run on a case-sensitive APFS disk image); a name in NFD for a pattern in NFC;
and a folder that is swapped for a symlink before its listing, before Glob's
stat of a file in it and before Grep's read, with a spy that makes the swap.
`codexSandbox.test.ts`: under the Codex profile, Glob and Grep list the note
in a readable folder. A build with `fs.globSync` in place of the walk failed
these tests, also with the old `..` filter, and so did a build without each
part above.

## DMG built with `diskutil image` (2026-10-02)

Decision: `dmg.sh` stages `Advisor.app` and an Applications link in a folder,
and builds the compressed image in one step with
`diskutil image create from --format ULFO`.

Reason: on macOS 27, `hdiutil` warns that `create -size … -volname` and
`convert -format` are deprecated in favour of `diskutil image`.

Consequences: `diskutil` cannot make HFS+, so the volume is APFS (readable on
macOS 10.13+, below the macOS 26 floor of the app). It has no option for the
compression level, so the image is LZFSE, not zlib-9: about 2% smaller in
practice. The staging folder removes the size estimate that a blank image
needed. Commit: `8eb388c`.

## Sessions window restyle (2026-10-04)

Decision: the Sessions window uses space, not outlines; two weights and no
capitals; and one accent, used rarely. The restyle came from an approved HTML
mockup and keeps every feature. The reason: the window looked dated, with
outlines, bold capitals, blue on most elements, and card bodies as a wall of
text.

These decisions stay:

- `Theme.accent` follows the macOS accent colour
  (`NSColor.controlAccentColor`), not a fixed periwinkle.
- The transcript is plain text in a centred reading column
  (`Theme.Metric.readingWidth`), with paragraph times in the left margin.
- `MarkdownText.lines(from:)` lays out card bodies as prose, leads, nested
  lists, headings and rules. It replaces the flattened lists of *Card text via
  AppKit, link cursor*.
- Folder rows show their buttons on hover by opacity, so an open popover stays
  anchored.

(The saved-card view was superseded 2026-10-06: see *One feed for both
windows*.) Commit: `f35ac60`.

## Website rebuilt as plain HTML (2026-10-04)

The `www/` site was a design-tool export with a generated React runtime and no
`@media` rules. It was rebuilt as three plain HTML pages with one stylesheet,
real window captures and no pricing section. (Superseded 2026-10-17: see
*Website removed*.) Commit: `d3ad3d5`.

## MIT licence (2026-10-04)

Advisor is free and open source under the MIT licence (`LICENSE`, copyright
Monoidal Ltd). Before this, the terms granted a personal licence that forbade
redistribution and modification. The terms went on 2026-10-18: see *Terms of
use removed*. Commit: `d3ad3d5`.

## One feed for both windows (2026-10-06)

Decision: both windows render one feed. `Feed` builds `FeedItem`s from the
live store (`Feed.live`) or from a saved note (`Feed.saved`). `FeedView`,
`FeedCardView` and `FeedNoteView` replace `ListeningCardView`,
`EditorialNoteView` and `SessionCardView`. Each window supplies `FeedActions`.
A nil handler hides its control, which keeps the note still being recorded
read-only in Sessions.

Reason: saved cards were display-only, and the paragraph grouping existed
twice.

Decisions inside it:

- **Saved cards are `Card`s** (`SavedCard.card(from:id:)`, the inverse of
  `SessionMarkdown.cardBlock`). Only the writer's own footer forms count, so a
  body that ends in italics or links keeps that line.
- **Saved cards have content ids.** A saved block has no id in the file, and
  its offset changes when other blocks change. `Feed.savedIds` uses an FNV-1a
  digest of the markdown plus the count of identical blocks before it.
  `hashValue` is rejected because each run seeds it. Paragraph ids stay block
  offsets, which corrections key on.
- **Saved-note edits splice lines** (`NoteEdit`). Each edit names the block
  that it expects, and declines when the note no longer has it there, so a
  stale view cannot edit the wrong block.
- **Saved-note writes follow a moved note.** All four saved-note writes go
  through `SessionArchive.save(to:)`, which tries again at the new path. Before,
  a note filed during an Ask or Summarise lost the answer.
- **Research on saved transcripts** (`research_document`) runs on a transient
  document lane. The card goes under the last line of its paragraph, found
  again by text, else by its `- HH:MM:SS` stamp, else at the transcript end.
  It is not anchored by heading, because a user heading can sit inside the
  transcript. Skip and Delete drop the request handler
  (`discardDocumentRequest`), so a late finish cannot save the card.
- **Redraws do not lay out text again.** SwiftUI calls `updateNSView` on each
  row redraw (hover, each interim-speech update), and the re-render made
  scrolling stutter. `IntrinsicHeightTextView.renderedContent` skips an
  unchanged update, and only `HoverReveal` reads `HoverState`, so hover redraws
  the buttons, not the text.
- **Detail actions at the trailing edge.** On macOS 26, `.primaryAction` (and
  `.automatic`, as measured) puts them beside the sidebar, where users missed
  them. A `ToolbarSpacer` pushes them to the trailing edge.

Commit: `5a888f7`.

**Stopping Ask and Summarise in Sessions (2026-10-06).** The Answer panel has a
✕ while an Ask or Summarise runs. It calls `discardDocumentRequest`, so no late
frame can save, and it interrupts the document lane. A stopped question returns
to the field. The panel header is outside the scroll view, so the ✕ cannot
scroll away. Commit: `2b3996e`.

## Effort preference (2026-10-07)

Decision: Preferences ▸ Agent has an **Effort** picker (`effort` in
`config.json`): Default (inherit) or low, medium, high, xhigh, max. It applies
to every card lane through `cardLaneOptions` in `lanes.ts`, not to the
classifier. Claude only until 2026-12-16 (see *Effort applies to Codex*).

Reason: card latency is the main complaint. Over 184 research cards since
2026-09-01, the time from trigger to first card text had a median of 30.5 s
(p90 52.7 s), and to a finished card 33.4 s. Speech to trigger was about 2 s.
Card lanes load the user's settings (`settingSources: ["user"]`), so they
inherit the user's `effortLevel`. `effort.sdk.test.ts` verified this against
the real CLI: with `effortLevel: "xhigh"` in settings and no SDK `effort`, the
request carries `output_config.effort: "xhigh"`. An explicit `effort` overrides
it.

The classifier is excluded: it does not load user settings, it answers in
about 1.5 s, and more thought would delay every card. Every level is offered
for every model, because the CLI lowers an unsupported level and does not fail
the turn (Sonnet 4.6 gets xhigh as high; Haiku 4.5 gets no effort). Each run
logs its level on its `run start` line.

The two-pass prompt of 2026-06-13 ("From your notes:" first) mostly fails: 155
of 184 cards came as one block at the end. Effort is a measurement knob, not
the whole fix (see *Card text streams as it is written*). Commit: `d5f5325`.

## Card text streams as it is written (2026-10-09)

Decision: card text streams by token delta, and a card shows what the agent
does until text arrives.

Reason: cards showed nothing until the agent finished. Over 183 research cards
since 2026-09-01 (Sonnet, medium effort), the medians were: run start to the
last tool call 11.8 s, the last tool call to the first text 15.7 s, and the
first text to done 0.1 s. 163 of 183 cards came as one text block at the end
of the turn, so a stream for each block streamed nothing.

Changes:

- **Text deltas.** `AgentSession` sets `includePartialMessages`. A finished
  `assistant` message repeats the streamed text, so it adds nothing when its id
  was streamed. `streaming.sdk.test.ts` verified that the real CLI gives the
  finished message the id of its `message_start`. A message still open when
  another starts is dropped from the card, because the CLI tries again under a
  new id.
- **Cut-short answers** keep their text and add "*Stopped early: <reason>.*"
  (`cardOutcome`).
- **Activity lines** (`activity.ts`) come from the allow path of the sandbox
  gate, not from the model's `tool_use`, so a denied call never shows as if it
  ran. The saved note never holds them.
- **Rate limit.** At most one streaming frame per 150 ms (`throttle.ts`),
  because each frame resends the whole body and the app renders it again.
- **Note writes** are keyed on what the note holds (`Card.writerKey`), so
  streaming no longer holds back the 2 s transcript write.

Limits: the time to a finished answer is still the search and the thought.
Codex reports no activity yet; its SDK has `item.started` events that could
feed it. The two-pass "From your notes:" prompt rule can now cost more than it
gives. Measure it before you remove it. Commit: `3d3a520`.

## The classifier is offered no tools (2026-10-09)

Decision: the classifier sets `AgentSessionOptions.noTools`: `tools: []` (no
built-ins), and `mcpServers: {}` with `strictMcpConfig` (no MCP servers from
the user or from claude.ai). `tools: []` alone still lets the user's MCP
servers through. The classifier also keeps `settingSources: []`, because a tool
that the user's settings switch on still comes through (`ENABLE_LSP_TOOL` adds
LSP even with `noTools`). Card lanes do not set `noTools`.

Reason: `allowedTools: []` only skips the permission check. The CLI still
offered every built-in tool (29 on the real login), and the sandbox let reads
and web searches through. 46 classifies in the log used a tool (AskUserQuestion
23 times, WebSearch 13, ToolSearch 5, Grep 4). They took a median of 10.2 s
against 1.9 s, and classifies run one at a time, so every later trigger waited.

Verified: `classifier.sdk.test.ts` checks the request that the real CLI sends.
On the real login, the classifier went from 29 built-ins plus the claude.ai
connectors to no tools and no servers. The claude.ai connectors join after the
init message, so call `mcpServerStatus()` after a turn to see them. Codex has
its own entry: see *Codex connectors follow the actions toggle*.
Commit: `d287eef`.

## Codex connectors follow the actions toggle (2026-10-09)

Decision: `codexClientOptions` decides the connectors for each session. With
"Allow connector actions" on, a Codex session has all connectors, as on Claude.
With it off (the default), and always for the classifier (`noTools`), a session
has none: `features.apps` and `features.plugins` are off, and each server in
the user's config is disabled by name (`mcp_servers.<name>.enabled=false`). The
classifier also loses the shell (`shell_tool`, `unified_exec`), goals, image
generation and sub-agents (`multi_agent`). (Since 2026-11-14 a card lane also
gets Advisor's own file tools, with the toggle on or off: *Codex reads local
files through Advisor's file tools*. Since 2026-11-27 every session loses the
shell: *The Codex shell is off on purpose*. "All connectors" includes ones that
control apps and browsers or run code: *Connector actions include connectors
that control the Mac*.)

Reason: Codex has no per-call hook, so it cannot allow reads and refuse
actions as `mcpPermission` does on Claude. Before, every Codex lane, the
classifier too, had all the user's connectors whatever the toggle said: the MCP
servers in `~/.codex/config.toml`, the servers of its plugins, and ChatGPT
apps.

The server names come from `codex mcp list --json -c features.plugins=false`
when the session first runs (about 0.5 s; one-shot lanes pay it on each card).
If the listing fails, the card fails and the next card tries again.

Found against the real Codex CLI 0.139.0, with a fake Responses endpoint and a
synthetic `~/.codex` (`codex.sdk.test.ts`):

- `config: { mcp_servers: {} }` does nothing: `--config` overrides merge into
  the user's tables and do not replace them.
- `codex exec --ignore-user-config` drops the servers, but also the user's
  model. Preferences has no Codex model, so on a ChatGPT login the default of
  the CLI (`gpt-5.4`) was refused. Rejected.
- A plugin's server disabled by name becomes a server with no command, which
  the CLI rejects. `features.plugins=false` drops those servers, so the listing
  runs with plugins off.
- The tools offered depend on the model. `gpt-6.1-sol` gets sub-agents
  (`multi_agent_v1`) and no `apply_patch` or `tool_search`. The CLI default for
  an API key gets the reverse.
- No setting removes `update_plan`, `request_user_input`, `view_image` and, for
  some models, `apply_patch` and `tool_search`. Each is inert for the
  classifier: `update_plan` has no effect, `request_user_input` fails in exec
  mode, read-only mode and the Seatbelt profile refuse `apply_patch`,
  `view_image` reads only what the profile allows, and `tool_search` has no
  connectors to find. The test fails if a CLI upgrade offers anything else.

On the real ChatGPT login, one classify turn was offered no shell, no MCP
servers and no apps. The sub-agent tools that it was offered are now off too,
verified on the fake endpoint only. That run had no control run, so it does not
prove that apps would otherwise appear. The turn itself was refused: CLI
0.139.0 cannot use the `gpt-6.1-sol` model of the user's config on a ChatGPT
login. The Codex backend needs a newer CLI before it runs here. (Resolved
2026-11-02, with changes to the classifier settings: see *Codex CLI 0.166.0*.)

Limits:

- A server name that is not a valid dotted key (only letters, digits, `-` and
  `_`) fails the session, so that the server does not run.
- The CLI reads `config.toml` on each turn, but a lane lists servers only at
  its first run and after a reset. So a server added mid-recording runs in
  older lanes until they reset. Rejected: a listing before each turn, which
  adds 0.5 s to every card and classify.
- A server removed mid-recording makes one turn fail. The failure makes the
  session list again, so the next turn runs.

Commit: `2081ad6`.

## Node and dependencies pinned (2026-10-10)

Decision: Node is pinned once, in `.tool-versions` (`node 26.11.1` since
2026-10-15). mise reads it, CI reads it through `node-version-file`, and
`package.sh` refuses to bundle any other version. npm dependencies are exact in
`sidecar/package.json`, and `sidecar/.npmrc` sets `save-exact`.

Reason: `package.sh` bundled any `node` on `PATH`, so v0.4.5 shipped Node
26.10.0 while CI tested on Node 22. A test passed locally and failed in CI: it
waited on an unref'd timer, and the test runner of Node 22 ended the test
before the timer fired. The test now uses mock timers. The pin makes CI test
what ships.

Node 26 was chosen because the app already shipped it and it became LTS in
October 2026. `@types/node` follows the runtime, because older types would
type-check calls to removed APIs. The line must say `node`, not asdf's
`nodejs`, because `package.sh` reads the `node` line. Commit: `11a1feb`.

## Card tables (2026-10-15)

Decision: `MarkdownText` renders a GitHub-flavoured pipe table as an AppKit
text table (one `NSTextTableBlock` for each cell). Every view that shows
markdown goes through `MarkdownText`, so tables are handled once. The parse
follows GFM, with one difference: rows end at the first line with no pipe, not
at a blank line, because a line straight after a table is more likely prose.

Rejected:

- Tab stops. A cell longer than its stop breaks the columns and does not wrap.
- A SwiftUI `Grid`. It splits the card into several views, so one selection
  cannot span the table and the text around it.

Text tables need TextKit 1, which the view already forces for height
measurement. TextKit 1 table behaviour, measured against the real layout
manager, and the workaround for each:

- The automatic layout gives every column the same width and ignores minimum
  and maximum widths; fixed widths are scaled down when they do not fit.
  `FittedTextTable` sets fixed widths in `rect(for:layoutAt:in:…)`, as a
  browser does: natural widths when they fit, else narrow columns first at
  natural width and the rest by slack, else widest words kept for narrow
  columns. One point stays spare, because a full-width table overhangs by half
  a point and its right border was clipped.
- Table and cell margins are ignored, so a spacer line follows a table that is
  not last.
- Translucent borders double where cells meet, so cells draw only their top
  and left edges.
- Cells align by their top edge, and `.baselineAlignment` has no effect, so
  cell lines get the body line height as a minimum.

Commit: `e6387f5`.

## Website removed (2026-10-17)

The `www/` site (on Cloudflare, with the DMG in an R2 bucket) was removed,
because nobody kept it in step: its DMG link returned 404 for the last three
releases. `mise run release` now only builds the DMG and tags `HEAD`. This also
fixed an off-by-one: the sync commit landed after the DMG build, so the tag
pointed one commit past the source that `CFBundleVersion` counted. (Superseded
2026-10-19 for the DMG: see *DMG published to GitHub Releases*.)
Commit: `6b83f0e`.

## Code review batch (2026-10-17)

A review of the whole codebase found no release blocker. Each fix is one commit,
in order of risk.

**A flagged `success` result is a failure.** The Claude SDK reports some
failures as a `success` result with `is_error` set. A logged-out CLI answers
"Not logged in · Please run /login" in this way, at once and with no API call,
and echoes the text as an assistant block with `message.model` `<synthetic>`.
Now `AgentSession` skips synthetic messages, and `resultOutcome` reports a
flagged result as a failure with the CLI's message, so the lane forgets its
cursor and the card says why. `auth.sdk.test.ts` proves the logged-out shape
against the real CLI. A 401 from the API is different: the CLI retries it ten
times, longer than a task lives, so it ends as the lane timeout. The session is
kept after a flagged result. With no credentials the CLI exits in about 100 ms
anyway, but after an API 400 ("prompt is too long", probed) it answers the next
prompt, so a drop would cold-spawn the classifier on each recoverable error.
Residual: a task in the short gap between a fatal flagged result and the process
exit fails, with the cause named. Commit: `b704ae9`.

**Codex may not write its own inputs.** `~/.codex` stays writable, because Codex
writes all over it. But the CLI reads its inputs again on every turn, so a write
there can undo the sandbox: a connector block in `config.toml` or
`managed_config.toml` re-enables a connector, `hooks.json` runs commands, `.env`
can redirect the token (`OPENAI_BASE_URL`), and `AGENTS.md`, `instructions.md`,
`agents/`, `skills/`, `rules/`, `prompts/` and `plugins/` instruct every later
session. The profile denies those inputs (`sandboxWriteDenials`) with `subpath`
rules after the folder allowance. Each input is denied by its name resolved
through its folder and, for a symlink, by its target, dangling or not; either
rule alone was bypassable. Verified against the kernel: a hard link cannot give
a denied file an allowed name, and a case variant (`HOOKS.JSON`) matches on a
case-insensitive volume. `auth.json` stays writable for the OAuth refresh.
Codex's own `read-only` mode stays, but Advisor does not rely on it for these
writes. (Since 2026-11-02, Advisor relies on it to keep the shell closed: see
*Codex shell stays closed*. Since 2026-11-27 it is the second layer: *The
Codex shell is off on purpose*.) Rejected: an allowlist of the state that the CLI
writes. That set is large and changes with releases, so an allowlist breaks the
backend at the first unexpected write.
Residuals: a symlink inside a denied folder is not followed; a resumed thread's
rollout under `sessions/` and the CLI's memories are read back but stay
writable; and the CLI's own writes to denied folders fail with EPERM. Turns
still complete (`codex.sdk.test.ts`), but a Codex upgrade that re-syncs its
bundled skills while Advisor runs needs a carve-out. Commit: `20bac19`.

**The connector gate judges names by structure, not only by verb list.** A verb
list alone failed in both directions: `find_and_replace` passed on its read
verb, but many action verbs (`comment`, `patch`, `commit`) are also nouns in
read tool names (`get_commit_patch`). `mcpPermission` now normalises the name
(camelCase split, separators folded to `_`, the `mcp__<server>__` prefix
stripped) and applies layers in order. A conjunction (`_and_`, `_or_`, `_then_`)
denies; this fails closed, and a refused read tool is the accepted cost. An
unambiguous action verb denies. An ambiguous verb denies unless a read verb
comes before it (`jira_get_issue_comment` reads, `gmail_mark_as_read` acts). A
whole-word read verb allows. A read noun (`history`, `info`) allows only as the
whole name or the last word. Residual: a verb on no list ahead of a read verb
passes; the lists are the defence, and actions off by default are the backstop
(see #87 below). `sandbox.sdk.test.ts` proves through the real CLI that tool
names reach the hook in the shape that the gate assumes. Commit: `a9f6ac6`.

**One shutdown contract.** The sidecar ends itself when its stdin closes: it
resets every lane, which aborts the in-flight turn, then exits (`main.ts`). Only
this path cleans up its CLI children, because the Codex SDK kills its CLI only
on abort and the Agent SDK only from Node's `exit` handlers, which a SIGTERM
skips. `SidecarManager.discardProcess` closes stdin and terminates only a
sidecar that still runs after `exitGrace` (2 s), as a backstop. On ⌘Q, a
synchronous `_exit` follows, so `stopForExit` waits at most 1 s. `finishQuit`
calls it after the 5 s shutdown deadline, so a wedged sidecar adds at most 1 s
to ⌘Q. On an authentication change, two sidecars can run for up to 2
s. A deliberate stop bumps the generation, which every crash, spawn-failure and
backoff callback checks first, so the `stopping` flag is gone. Commit:
`c8b8010`.

**Transcript text stays out of the log by default.** The log held up to 10 MB of
verbatim conversation, visible in Console.app, wherever the `sessionDir`
preference put the transcripts. Now both sides log the length of a line, not its
text (`Recorder.utteranceLogLine`). The `logTranscriptText` preference (off by
default) turns the text back on, also mid-recording, to debug echo dedup and
disfluency cleanup. Not covered, by choice: card bodies and the classifier's
triggers still reach the log for the diagnosis of cards, and a trigger's `query`
restates what was said. (Superseded 2026-10-20: the sidecar's utterance line
follows `logTranscriptText` too — see *Utterance text and decision time in the
sidecar log*.) Commit: `5fa0507`.

**Hardening batch.** Three smaller findings. *Lane shrink:* the research pool is
a `LanePool` (`lanes.ts`) that sheds an excess lane when the lane is idle (at
the resize, or through `releaseLane` when its card finishes), so a lower
parallel-agents preference no longer leaves warm CLI subprocesses alive. A shed
lane's cursor is forgotten, so a new lane with the same name gets the whole
conversation. *Session folder path:* `SessionArchive.directory(for:)` expands
`~` in a hand-edited `sessionDir`, and a relative path falls back to the default
folder; before, a relative path resolved against `/` in a packaged app and every
save failed. *Apple Events and launchers:* the Codex profile denies
`appleevent-send` and the `process-exec` of `osascript`, `open`, `launchctl` and
`shortcuts`, because each can run a program outside the profile, behind at most
a TCC prompt. Nothing that the CLI or an MCP server does needs them. The Apple
Events rule is pinned in the profile text only, because a live test raises the
TCC prompt. Residual: other routes to launchd (see #88 below). Commit:
`5fa0507`.

**The crash path is tested at the manager.** Tests drive the recovery in
`SidecarManager` directly: failed cards, the restart budget, the reset after a
healthy run, and the replay to the new sidecar. The backoff delay and the
healthy-run threshold are injectable, so the tests take under a second.
(2026-11-15, issue #149: the time is injectable too. With the real time and a
0.5 s threshold, a slow CI runner put a crash after the threshold, and the
budget reset too early in the test.) (2026-11-30, issue #150: the write queue
is injectable too, so a test can hold a frame in it across a crash. See *A
crash status is not replaced by its results*.) Commits:
`5fa0507`, `5efbe83`.

**Two files became seven.** `AdvisorApp.swift` (1,200 lines) and
`SessionsView.swift` (1,630 lines) are split along their seams, as moves. The
only behaviour change: the two Export save panels share
`exportDestination(suggestedName:)`, because only one offered the `.md` content
type. Commits: `6181c2b`, `ac7cb94`.

**Add note on a stale row reloads (issue #84).** On a saved session, "Add note
here…" for an id that is not a block offset of the detail now fails: the pane
says that it could not update the note, and reloads. Before, it could trap. The
guard is defensive, because `FeedView` builds each row and its action from the
same `detail`. A note is text that the user just typed, so a failure gets a
message, not a silent return. Commit: `5c46598`.

**Correct transcription on a stale row reloads (issue #90).** The three
paragraph actions resolve a row's id through one helper,
`SessionDetailPane.blockOffset(of:in:)`, so a new action cannot miss the check.
It accepts only a paragraph block: a heading or card offset would select the
wrong paragraph without a trap. An id that the pane cannot place means that its
rows are out of step, so the action takes the edit-failed path and reloads. The
guard catches ids that the detail cannot place, not a detail that is behind the
file. Commit: `baf9e4a`.

**Corrections on a saved session check the paragraph, report a failure and
follow a moved note (issue #91).** `NoteEdit.correctingOccurrence` takes the
paragraph that it expects at the row's block offset, as `insertingNote` and
`anchor` do, refuses a mismatch, and edits that block's lines. Before, it edited
the paragraph with the same ordinal in the file on disk, so a changed note got a
silent edit in another paragraph. The ordinal came from a second grouping of the
note that had drifted from `TranscriptDoc`; it is gone. Both scopes go through
`rewrite`, so a vanished note is never recreated (issue #41), and through
`SessionArchive.save(to:)`, so a note filed elsewhere is corrected where it is
now. A correction that does not apply shows the edit-failed message and reloads.
A correction that changes nothing also takes that path. On an unchanged note,
its only cause was a selection across a line join, so the shared message says
that the note *may* have changed. Rejected: a separate message, because it needs
a three-way result through `NoteEdit`, `rewrite` and `save`. The entries below
close the three gaps that this one left (#92, #93, #94). Commit: `d286921`.

**Corrections count the paragraph as shown, and the menu refuses a selection
across a line join (issue #92).** The menu counts the selected occurrence over
the paragraph's lines joined by single spaces. The edit now counts in the same
way: `TranscriptCorrection.location(ofOccurrence:of:in:)` finds the n-th match
over the joined text and maps it back to its line, live and saved. Before, the
edit counted line by line, so "This occurrence" could rewrite a later match and
report success. A match across a join lies in no one line, so the menu shows one
disabled item, "Can't correct “…” — it spans two lines", and offers no "Replace
all" either. Rejected: a correction across the two lines. Each line carries its
own stamp, and a replacement has no correct split, so a word's spoken time could
move. For this check, saved paragraphs now carry their lines
(`TranscriptDoc.TimedBlock.texts`). The menu also says when a selection overlaps
an earlier copy of itself (the second `aa` of `aaa`). Residual: "Replace all"
still leaves any other copy that straddles a join, but the selected copy is
always within a line, so success is not misreported. `ActionTextViewMenuTests`
build the real menu, because an agent cannot right-click in the running app.
Commit: `aa890db`.

**The live note is renamed only through its writer (#85, 2026-10-18).**
`renameSession` refuses to rename a live note when no writer is published.
Before, it wrote the frontmatter on disk, and the writer's next debounced
rewrite put the old name back. That state cannot occur today, but the invariant
now lives in one `guard`, not in the launch order. Residual, closed by #114
(see *Live-note checks see through symlinks*): the live check compared
`file.url == liveFileURL` without symlink resolution, and the browser's rows
come from `contentsOfDirectory`, which resolves symlinks. So under a
`sessionDir` that went through a symlink, every live-note check in the browser
missed, and a rename was clobbered after all. The default folder under
`~/Library` has no symlink. Commit: `7b66d74`.

**A session start mid-card retires the lane (#86, 2026-10-18).**
`LanePool.reset()` aborts a busy lane and moves it to a `retired` list. `all`
still lists it, so `cancel` and the stdin-close exit find it, and `nextName`
counts its name as taken until `release()`. Before, a new lane could take the
name of a lane still mid-card, whose late failure path would forget the new
lane's cursor. This is not reachable today, because both backends settle the
pending task synchronously on reset. But no backend contract promises that
timing, and the pool already never re-mints a name in use (the hardening batch
above). Rejected: cursors keyed by lane instance, because that touches
`Transcript`, `runCard` and `main.ts` and still leaves the lane unlisted. The
query lane got the same rule later (see *Ask and Note from the toolbar*).
Commit: `8584121`.

**The connector gate keeps its read-verb-anywhere rule (#87, 2026-10-18).** No
code changed. A first-word rule was assessed against the residual (`nuke_list`
passes) and rejected. It must skip a service prefix, and the only prefix that it
can skip without a list is the server's name. That denies reads that pass today:
`ddsql_query` under `claude_ai_Datadog`, `jira_get_issue_comment` under
`claude_ai_Atlassian_Rovo`, and every entity-first name (`channels_list`,
`logs_search`). A list of prefixes is the verb list again, with a worse failure
mode: an unlisted verb opens one adversarially named tool, but an unlisted
prefix closes every read of a new connector and silently removes its sources.
The read-noun rule also still passes `nuke_history`. The user's connectors have
verb-first names, so the gain is only on invented names. A connector that ships
such a name goes on the action list when it is found. Commit: `14c06a9`.

**The launcher denial reaches LaunchServices, not just the binaries (#88,
2026-10-18).** The Codex profile denies `(mach-lookup (global-name-regex
"^com\.apple\.lsd"))`, so the LaunchServices daemon is unreachable and nothing
can resolve a handler or launch through it. Found with a prototype under
`sandbox-exec` on macOS 27: macOS already kills a copy of a launcher run from
`TMPDIR` or `~/.codex` (`Launch Constraint Violation`), sandboxed or not, so the
copied-binary bypass is closed. The real gap was a direct `LSOpenCFURLRef` call,
which still resolved a handler under the old profile. The rule must be a regex,
because a denial of the names `com.apple.lsd` and `launchservicesd` still
resolves through the `lsd.*` sub-services. The backend needs none of it: node,
DNS, `git` and HTTPS work, and the real CLI completes its turns.
`codexSandbox.test.ts` proves the rule with a compiled probe. The exec denial
stays as defence in depth. Residual: a route to launchd that does not go through
LaunchServices stays open under `(allow default)`. Commit: `9b56576`.

**Replace all reads a transcript line as `TranscriptDoc` does (#93,
2026-10-18).** "All in session" now works over `TranscriptDoc.timedBlocks` and
splices through `TranscriptDoc.replacingMemberText`, which
`NoteEdit.correctingOccurrence` also uses, so a transcript line has one reading
and one splice. Before, an indented line in a hand-edited note read as all text,
so a replacement could move its stamp. Advisor never writes an indented line.
Unchanged by design: a match across a line join is still left (issue #92).
Commit: `a08c113`.

**Add note and Delete follow a moved note (#94, 2026-10-18).**
`SessionDetailPane.addNote` and Delete go through `SessionArchive.save(to:)`, as
corrections, research cards, follow-ups, Ask and Summarise do. So a note moved
in Finder while its pane is open is edited where it is now, and a typed note is
not lost. The expected-block checks still apply, so a different note with the
same name is refused. Rejected: a `rewrite` that follows a move. `rewrite` is
the file-level primitive (read, transform, write back, never recreate), and a
move needs an archive scan, which would hide a dependency on
`SessionArchive.directory` in ten setters. A setter says what it writes, and
`save(to:)` says where. Left as they are: a rename (`setName`) of a note moved
outside the app is lost with no message, and after such a reload the browser
selects the first session. Residual: Summarise, Ask, a research card's anchor
and a follow-up read the note at the old path first. After an outside move, a
Summarise or Ask got an empty transcript, and its answer was saved into the
real note. (Closed by #115: see *Ask, Summarise and follow-ups read a moved
note*.) Also, `relocated` takes the first note with the name, so with a copy in
another folder an edit can follow the copy. Commit: `10d017a`.

## Terms of use removed (2026-10-18)

Advisor is open source under the MIT licence (*MIT licence*), so it has no
terms of its own to accept. `TERMS.md`, the first-run sheet (`TermsSheet`),
`TermsAcceptance` and requirement F19 are deleted. The recording-consent and
AI-accuracy disclaimers went with the terms. An old `config.json` that has
`acceptedTermsVersion` still decodes, because unknown keys are ignored, and the
next save drops the key. Commit: `69bcd3c`.

## Card headings need not stand alone (2026-10-18)

A `#` line at the margin is a heading, also when text, a list or a paragraph
touches it (issue #96). `MarkdownText.lines(from:)` cuts each blank-line block
around its heading lines (`splittingAtHeadings`). As in CommonMark, the heading
ends the paragraph or list above it.

These lines keep the earlier rendering:

- An indented `#` line stays joined to the list item above, because CommonMark
  nests it there. Alone between blank lines, it is still a heading.
- A `#` header row directly above a table's delimiter row stays a table. A body
  row that starts with `# ` ends the table, as in GitHub-Flavoured Markdown
  (GFM).
- Closing hashes (`## Heading ##`) stay text.

The entry also tracked code fences, so that a `# comment` in a fence did not
become a heading. (Superseded 2026-10-31: see *Card code blocks and block
quotes*.) Commit: `66f3eba`.

## Protocol contract test (2026-10-18)

The NDJSON protocol has two definitions: `Inbound`/`Outbound` in
`sidecar/src/protocol.ts`, and string-keyed dictionaries in `SidecarManager`.
Neither side checks shape at runtime. A field renamed on one side gave empty
cards or ignored frames while both test suites passed (issue #97).

`protocol/examples.json` is now the one contract. It holds one full-form frame
for each message type in each direction, and for each type the fields that a
frame may omit (`optional`).

`sidecar/src/protocol.test.ts` holds the types to the examples through field
descriptors that the compiler checks. `ProtocolContractTests.swift` holds each
`SidecarManager` send and each `handle` path to the examples. The dispatcher in
`main.ts` is exhaustive, so a new `Inbound` variant does not compile until it
is handled.

Rejected: a version handshake. `package.sh` builds the sidecar into the app from
the same checkout, so a release never pairs mismatched halves. The drift occurs
inside one checkout.

Not covered: the values of the literal unions (`source`, `action`, `kind`,
`state`), which both sides check only as strings. Open: a decoder built from the
same descriptors could replace the `as Inbound` cast and reject a malformed
frame with a logged reason. Commit: `9a7a2c3`.

## Card sources and verdict removed (2026-10-18)

The app accepted optional `sources` and `verdict` fields on card frames and
rendered them, but the sidecar never sent either (issue #89). Decision: delete
the fields, do not implement them. The verdict and the citations already travel
in the card body by prompt design. The fact-check task asks for a verdict first
(`trigger.ts`), and the research prompt asks for inline Markdown links
(`prompts.ts`).

Rejected: a structured channel. Both backends would have to produce fields
beside the streamed body. The body starts before research ends, so the verdict
is not known when the card opens. No saved note carried the fields (checked
against 11 real notes). A structured verdict later needs a field in
`protocol.ts`, an example in `protocol/examples.json`, and a label that the
note parser reads back. Commit: `3c1e083`.

## Saved-card footer: one shape, both ways (2026-10-19)

`SessionMarkdown.cardBlock` writes a card, and `SavedCard.card(from:id:)` reads
it back. Three drifts between them are fixed (issues #99, #100 and #101):

- The writer had no `Q` label for a question card. `followUpBlock` now goes
  through `cardBlock`, so one writer serves both, and a round-trip test pins the
  label map.
- The footer is one line by contract. `cardBlock` collapses the newlines in a
  trigger quote, which otherwise broke out of the blockquote.
- The parser reads an italic `↳ …` line as the footer only after a blank line,
  or directly after the header. The writer puts it only there.

Residual: an italic arrow line that is its own last paragraph still reads as a
footer. A fix needs the transcript at parse time, which was not worth it for a
P3. Commit: `9d104c3`.

## DMG published to GitHub Releases (2026-10-19)

`mise run release` pushes `main` and the tag, then runs `gh release create` with
the DMG and notes generated from the commits since the previous tag. GitHub
Releases replaces the website as the home of the DMG. The task runs locally, not
in CI, because signing and notarisation use the local keychain. Rejected:
GitHub Actions, which needs those credentials in repository secrets.
`--verify-tag` makes `gh` fail, so that it does not create a missing tag from
the remote default branch. The repository is private, so only collaborators see
the release. Residual: if `gh` fails after the push, a re-run refuses the
existing tag. To finish, run the `gh release create` line by hand.
Commit: `a7ac0ec`.

## Tooltips while in the background (2026-10-19)

Tooltips did not show while Advisor was in the background (issue #105). That is
its usual state, over a meeting app. The `.help` texts were present. The cause
was read from the disassembly and confirmed in a probe app: SwiftUI tooltips go
through `NSViewDynamicToolTipManager`, which refuses unless `NSApp.isActive` or
the window's `allowsToolTipsWhenApplicationIsInactive` is true. The flag is
false by default.

`showsToolTipsWhenInactive()` sets the flag on the window of each scene
(Sessions, Recording, Preferences), and again on each new `NSWindow`. Popovers
do not need it: SwiftUI transient popovers close when the app resigns active
(seen in a probe). Commit: `5944ab4`.

## Ask and Note from the toolbar (2026-10-20)

A note needed a right-click on the transcript. That is not possible when the
transcript is hidden, and it is awkward while the feed scrolls (issue #104).
Toolbar **Ask** (⌘K) and **Note** (⇧⌘N) buttons now open popovers
(`ComposerForm`) in both windows, and the bottom Ask bar is gone. Popovers, not
sheets, keep the feed visible while the user types. Rejected: a `/note` prefix
in the Ask bar. One popover serves both entry points, frees the space of the
bar, and replaces the modal prompt of the right-click.

- **Drafts.** A draft survives a click away, and clears only when its note is
  added (`NoteDraft.submit`). The draft dot is a badge, so it cannot widen the
  toolbar and close the popover.
- **One note editor.** "Add note here…" opens the same popover with a
  `NotePlacement`. A saved session finds the paragraph again by its text and
  margin time, because a card saved meanwhile shifts the block offsets.
- **Notes and Asks before Listen.** `TranscriptStore.beginSession` keeps them,
  and `SidecarManager.sendSessionStart` sends each note after `session_start`.
  (When that spawn fails, the restart sends them since 2026-11-30: see *A
  restarted sidecar gets the session's notes*.)
  `session_start` no longer aborts a busy query lane: `QueryLanes` retires it
  and gives the session a new lane, `query<n>`, because names key the transcript
  cursors. `session_end` clears the transcript and the session prompt of the
  sidecar (`LiveSession.end`, #113) and resets the query lane, so a question
  before the next Listen does not use the last conversation.
- **Narrow window.** Hide transcript, Summarise, Float and Export fold into a
  More (…) menu before the chips lose their labels
  (`ListeningToolbar.Layout.narrowing`). The minimum width of the recording
  window rose from 420 pt to 850 pt (`Theme.Metric.recordingWindowMinWidth`),
  and a test holds the toolbar to it. Rejected: fold Name, Context and Tags too,
  which needed a new anchor for their popovers.

No protocol change: a button note is the same `note` frame. Commit: `176c70b`.

## Utterance text and decision time in the sidecar log (2026-10-20)

The utterance line of the sidecar follows **Include transcript text in the
log** (`utteranceLogLine`). By default it logs the length. With the switch on,
it logs the text, JSON-quoted. Before, the switch covered only the app's
`apple(...)` line, so the log did not show the text that the classifier
received. The sidecar reads `logTranscriptText` from `config.json` at launch and
at each `session_start`, and a mid-session change arrives in a `config` frame.
The app keeps no copy of the value, because the sidecar reloads it at
`session_start` and a copy goes stale. Notes are still logged as lengths.

The classify line also gives the delay that the user sees:
`classify 984ms → 0 trigger(s), decided 2486ms after the last line`. The second
figure runs from the receipt of the last line of the window to the verdict. It
includes the 1.5 s pause and any wait behind a classify that runs. It excludes
speech recognition and the app's hold on mic lines. Commit: `2362eda`.

## Token usage and time to card in the log (2026-10-20)

Classify calls took 1–8 s in a live session, nearly all before the first text.
The log did not show whether the model thought in that time. Each Claude
`run done` line now carries the tokens of the turn
(`tokens in=… out=… cache_read=… cache_write=…`). The `usage` of the result is
for one turn, but its cost and API time accumulate over the session (checked
against the SDK). `out` includes thinking, so a `{"triggers":[]}` that costs
hundreds of output tokens means that the classifier thought first. Codex runs
log no usage yet.

Each automatic card also logs when it reached the user, from the same reference
as `decided`: `card "Cedar" shown 3457ms, text 7074ms after the last line`.
"Shown" is the dispatch to a lane, and "text" is the first frame with answer
text. Manual cards have no reference line, and log nothing new.
Commit: `2362eda`.

## Xcode pinned (2026-10-20)

CI built with the default Xcode of the `macos-26` image (26.6, Swift 6.3.3), but
releases used the Xcode selected locally (27.0, Swift 6.4). Thus CI did not test
the toolchain that shipped. `.xcode-version` now pins 26.6, the newest Xcode 26
on the CI image. Every swift step (commit check, `package.sh`, `install.sh`, CI)
runs through `App/xcode.sh`. The script finds the Xcode in
`/Applications/Xcode*.app` whose `CFBundleShortVersionString` equals the pin. It
sets `DEVELOPER_DIR` for the one command, and refuses to run without that Xcode.
A lookup by version, not by path, works with the CI layout and the local
layout, and leaves `xcode-select` alone for other projects.

Residuals: the macOS versions still differ (CI has no macOS 27 image), so text
metrics can differ. A `swift` earlier on `PATH` or a `TOOLCHAINS` setting
bypasses the pin. The short version cannot tell a 26.6 beta from the release.
A plain `swift build` outside the script uses the selected Xcode.
Commit: `fe419fb`.

## About panel (2026-10-29)

The About panel shows credits and a copyright line, in addition to the default
icon, name and version of AppKit (issue #106). `AboutCredits` builds the
credits: one sentence on what Advisor does, then Node.js (MIT), the Claude Agent
SDK and the Codex SDK (Apache-2.0). The Claude Agent SDK declares "SEE LICENSE
IN README.md", so its line links to the legal agreements of Anthropic. Each run
of text carries a system colour, because text with no colour draws black on the
dark panel.

Rejected: a full list of the about 100 bundled npm packages, because it buried
the rest of the panel. The hand-written list stops at the runtime and the direct
dependencies of the sidecar. Tests hold it to `sidecar/package.json` and the
lock file, and the copyright line to LICENSE. There is no repository link,
because the repository is private. Commit: `d839682`.

## Licence texts in the bundle (2026-10-29)

The app redistributes Node and about 100 npm packages, and their licences ask
that copies carry the licence text. Release 0.4.12 did not carry all of them.
Node's `LICENSE` and Advisor's own `LICENSE` were missing. Three packages ship
with no licence file: `@openai/codex`, `@openai/codex-darwin-arm64` and
`standardwebhooks`.

- **In place.** `package.sh` copies Advisor's `LICENSE` and Node's into
  `Contents/Resources`, and each package keeps its licence in its own folder.
  Rejected: one generated `THIRD-PARTY-NOTICES.txt`, which needs more code that
  nothing uses.
- **Supplied texts.** `sidecar/licences/` holds the upstream texts, with their
  sources in its `README.md`. The Codex packages also get the `NOTICE` that
  Apache-2.0 §4(d) asks for, and the texts for the ripgrep and zsh that the
  Codex binary package bundles. The licences apply to the shipped copies,
  whether or not those programs run.
- **The check.** `App/licences.sh` fails the build for each bundled package
  that still has no licence file, so a dependency bump that adds one stops the
  release. A supplied text that is no longer necessary only gives a warning.
- **Residual.** The check cannot see another program that a package bundles,
  as with `rg` and `zsh`. A Codex bump that adds one needs a manual look at
  `vendor/`. The Codex binary links Rust crates, and upstream ships no texts for
  them. The bundle carries what upstream distributes, and no more.

Commit: `84c608c`.

## Card code blocks and block quotes (2026-10-31)

Card bodies render fenced code blocks and block quotes (issue #107). Before, a
fence laid out as prose, and lost its line breaks and indentation.
`MarkdownText.lines(from:)` first cuts the card into prose, fences and quotes
(`segments`), so no fence line reaches the prose rules.

- **Fences.** A fence follows CommonMark: three or more backticks or tildes,
  closed only by at least as many of the same mark. These rules differ:
  - A fence may be indented any amount, so a fence under a list item is still a
    fence. Cards have no indented code blocks.
  - A fence ends only at its closing line, so a line indented less than the
    fence stays code. Model output often indents code less than its fence.
  - An unclosed fence runs to the end of the card, also in a list item, so a
    code block that streams in shows as code. Rules that ended the fence with
    the item were tried and dropped. Each one broke a more common case: a closed
    fence with under-indented diff or YAML lines, or a streaming fence with an
    under-indented `# comment`. GitHub renders an unclosed fence the same way.
- **Code block layout.** One `NSTextBlock`. The corners are square, because
  TextKit 1 has no rounded blocks. TextKit ignores text block margins, so a
  spacer line follows a code block or a quote, as it follows a table.
- **Block quotes.** A run of lines that start with `>`, laid out as a card body
  of its own. Unlike CommonMark, a line without `>` ends the quote (no lazy
  continuation).

Rejected: the Textual library (0.5.0) in place of `MarkdownText`. The evidence
is in a comment on issue #107. Textual broke tables with an empty first header
cell, laid out about four times slower, and added a 7.1 MB math-font bundle
that `package.sh` does not package. Its parser, Foundation's, does not nest the
two-space sub-lists that model output uses.

Not supported: strikethrough, task-list check boxes and images. Commit:
`6b56428`.

Inline code and the fallback font (2026-11-02, issue #108): `inline` removes
the parser's `inlinePresentationIntent` after it sets the fonts of the runs.
The text view gives no fallback font to a run that has the code intent, so a
character that the monospaced font does not have, such as `∘`, showed as a
blank in inline code. Fenced code blocks never had the intent.

## A cancelled Codex turn resends the conversation (2026-11-02)

Decision: a session that discards its conversation with no error says so in
`TaskResult.contextLost`, and `runCard` then forgets the lane's cursor without
a reset (issue #112). The Codex session sets it when a stop with no error (a
cancel) drops the thread, and on queued work that a cancel discards.

Reason: a Codex cancel discarded the thread but resolved with no error, so the
cursor stayed. The next card started a new thread with only the newest lines,
and an Ask such as "who owns it?" lost its referent. A Claude cancel does not
have this fault. A real interrupted Claude turn resolves as
`error_during_execution`, so `runCard` already resets that lane. But a cancel
can stop a different turn. On the real CLI, a task queued behind an
interrupted Claude turn still runs to success, and the session keeps it
(checked 2026-11-02). So a Claude card queued behind the warm-up keeps the
conversation. (Since 2026-12-04, no card waits behind the research warm-up:
see *The research warm-up holds its lane*.)

Rejected:
- Forget the cursor on every cancelled card. It resends the conversation into
  a Claude session that already has it, as in the queued case above.
- An error from the Codex `interrupt()`. The lane then resets, and the next
  card lists the MCP servers again.
- A method on `Agent` that reports a fresh session. It changes the interface
  and every fake. An optional result field changes neither.

Cost: one larger prompt for the card after each cancelled Codex card, as for a
failed card (*Recycled lanes replay the conversation*). Not verified against
the real Codex CLI: the pinned CLI (0.139.0) rejects the model in the user's
Codex configuration. The test drives the SDK's `Thread` with a controlled
event stream. (The CLI is now 0.166.0, which accepts that model: see *Codex
CLI 0.166.0*. The cancel is still not verified on it.)

## Codex CLI 0.166.0 (2026-11-02)

Decision: `@openai/codex-sdk` goes from 0.139.0 to 0.166.0, which bundles
Codex CLI 0.166.0 (issue #117). The classifier also sets
`[agents] enabled = false`, `features.multi_agent_v2 = false` and
`features.sleep_tool = false`.

Reason: CLI 0.139.0 refused the current models. The catalogue of the new CLI
gives `gpt-6-astra` a `minimal_client_version` of 0.153.0. With 0.166.0, a
real card turn and a real classifier turn on the user's ChatGPT login and
`gpt-6-astra` succeeded through `CodexAgentSession` and the Seatbelt wrapper.

Changes in the CLI that the tests found:

- **Tools move into the input.** A request has no `tools` field for current
  models. The tools are namespaces in an `additional_tools` input item.
  `codex.sdk.test.ts` read only `tools`, so the classifier tests passed with
  no check. It now reads both.
- **Code mode.** Each model in the catalogue except `gpt-5.5` has
  `tool_mode: "code_mode_only"`. The model gets `exec`, which runs JavaScript
  in a V8 isolate (`codex-code-mode-host`, a new binary) with no file system
  or network. Most tools, the shell included, are reachable only from inside
  that JavaScript. The isolate runs under the Seatbelt profile.
- **MCP tools are always deferred.** No request lists them. So the fake model
  in `codex.sdk.test.ts` now probes. In code mode, it calls `exec` to list
  `ALL_TOOLS`. In both modes, it reads a resource from the stub server: a
  disabled server fails as "unknown MCP server", and an enabled one is asked.
  The tests run on a code-mode model (`gpt-6.1-sol`) and on the one classic
  model (`gpt-5.5`).
- **Sub-agents come from the model.** A model with
  `multi_agent_version: "v2"` gets the `collaboration` tools, and
  `features.multi_agent = false` does not remove them. Only
  `[agents] enabled = false` does, and `features.multi_agent_v2 = true` in the
  user's config would win over it, so the classifier sets both. Without them,
  the classifier was offered `spawn_agent`.
- **New inert tools for the classifier.** `exec`, `wait`,
  `request_user_input_async` (it only posts its questions as a message),
  `clock__curr_time`, and the MCP resource tools, which reach no server when
  each server is disabled. `clock.sleep` has a setting, so it is off.

Bundle: the binary package adds `codex-code-mode-host` (81 MB) and a voice
runtime (20 MB), and drops `zsh`. The voice runtime ships its own licence
texts. `sidecar/licences` drops `zsh.LICENSE` and cites ripgrep 15.2.0.

Found and not fixed (issue #118, also on 0.139.0): under the Seatbelt
wrapper, each shell command of the CLI fails with
`sandbox-exec: sandbox_apply: Operation not permitted`. The CLI applies its
own Seatbelt profile to the command, and a process in a sandbox cannot apply
another one. The fault fails closed. But a Codex card cannot read notes
through the shell, which the user guide says it can. (Decided 2026-11-02:
the shell stays closed, and the guide says so. See *Codex shell stays
closed*.)

## Codex shell stays closed (2026-11-02)

Decision: each Codex session keeps `sandboxMode: "read-only"`, so no shell
command of a Codex card runs under Advisor's Seatbelt profile (issue #118). The
user guide now says that Codex cards cannot run shell commands, and so cannot
read local notes. `codex.sdk.test.ts` (`#codex-shell`) asserts that a command
fails with `sandbox_apply: Operation not permitted` and prints nothing it read.
(Since 2026-11-27 the shell is also off, and the test turns it on again to
check this layer: *The Codex shell is off on purpose*.)

The fault: in `read-only` mode the CLI runs each shell command under
`sandbox-exec` with its own profile, and under Advisor's profile
`sandbox_apply` fails (exit 71). Measured with `sandbox-exec` alone: a nested
profile applies under a bare `(allow default)`, but one deny rule of any kind
in the outer profile refuses it. The allow rules tried (`system-mac-syscall`,
`sandbox-check`) do not help. The `sandbox_mode` setting of CLI 0.166.0 has
only three values. The CLI has an "external sandbox" policy inside, but no
setting selects it. `workspace-write` was not tried.

Rejected: `danger-full-access` for card lanes, which the issue suggested. It
was built and tested on 2026-11-02. It made the shell work: against the real
CLI, on a code-mode model and on the classic model, a card lane read a note
through `exec_command`, and `cat ~/.ssh/id_test` failed in Advisor's profile.
A real card on a ChatGPT login did the same. But the shell then runs under the
same profile as the CLI, which needs the network and its login, so the profile
cannot confine it. A code review found three paths, and a probe under
Advisor's profile confirmed each precondition:

- **The login leaves.** `~/.codex/auth.json` is readable, because the CLI
  reads it, and a shell command reaches the network (`curl` reached
  `https://example.com`). So a prompt injection could send the ChatGPT token
  out. On Claude, `~/.claude` is denied, so this has no Claude equivalent.
- **The connector toggle fails.** The vendored CLI runs from the shell, and
  `codex mcp list` there lists the user's servers. So a command could start
  `codex exec` with none of the `enabled = false` overrides, or read the
  server commands and tokens in `~/.codex/config.toml`.
- **Codex state is written.** A command can write where the profile allows,
  for example `~/.codex/shell_snapshots`. The review says that the user's own
  Codex, outside the sandbox, reads such files back. That read was not
  verified.

Other facts found on the way, for a later design:

- The CLI's default model depends on the mode: `gpt-6.1-sol` in `read-only`
  and `gpt-6-astra` in `danger-full-access`. A model from Preferences or from
  `~/.codex/config.toml` wins in both.
- In `danger-full-access` the CLI trusts the working directory and loads
  `<cwd>/.codex/config.toml` as a project layer, which `codex mcp list` does
  not load. A session there gets MCP servers that no listing disables. The
  override `projects.<cwd>.trust_level = "untrusted"` does not help: the SDK
  writes the key as a bare dotted path, so it has no effect for a folder with
  a `.` in its name, quoted or not.

Follow-ups:

- #119: turn the shell off on purpose for card lanes (`features.shell_tool`
  and `features.unified_exec` off, as for the classifier). Today the shell is
  closed only because the nested profile fails. Done 2026-11-27: *The Codex
  shell is off on purpose*.
- #120: an Advisor MCP server with read-only file tools (read, grep, glob)
  that applies `deniedPaths()` and `toolDecision`, with the shell still
  closed. Its alternative: shell commands under the CLI's own sandbox, with
  the outer wrapper changed. The 0.166.0 binary names a
  `permissions.filesystem.deny_read` setting among its managed requirements,
  but whether a user config can set it was not checked. Done 2026-11-14:
  *Codex reads local files through Advisor's file tools*.

## A second Ask runs beside the first (2026-11-02)

Decision: a query (Ask or a right-click action) that comes while the query
lane answers runs at once on an extra lane, `query<n>`, beside the current one
(issue #110). The extra lane has its own session and transcript cursor, so its
first task carries the whole conversation. It is dropped when its card is over,
as a retired lane is. When three query lanes are busy (lanes that a session
start retired included), or when the extra lane cannot be made, the query gets
a card in the `failed` state, with the question as its title and the reason as
its body (`claimQueryLane`). The current lane runs whenever it is free, so the
questions of a new session run while lanes that its start retired still answer
(#104). So a session start can add one busy lane past the cap.

Reason: the sidecar refused the second query with a non-fatal `error` frame,
and the app hid it, because the status line shows only some words. The Ask box
had already cleared and closed, so the question was lost with no message. A
card cannot be hidden. The cap, three as for follow-ups, stops a burst from
starting unbounded agent processes.

Rejected:
- A queue on the one lane. The second answer then waits for the first, which
  can take a minute in a live meeting, and a queued question needs its own
  card and cancel path before it starts.
- A refusal in the app (disable Ask, or keep the text and show the error). The
  app does not know when the sidecar's lane is busy, and the user still does
  not get the answer.

Cost: an extra lane starts a new agent session, and sends the whole
conversation once.

Change (2026-11-03): the `error` frame (sidecar → app) is removed from the
protocol. The busy refusal was its only sender, so after #110 no code sent it.
The app read only its `message` into the status line and ignored `fatal`. A
later sidecar error that the user must see gets its own place at that time: a
card, the status line or an alert.

## Live-note checks see through symlinks (2026-11-02)

Decision: the app names each session folder and note as `contentsOfDirectory`
does, with its symlinks resolved (issue #114).

- `SessionArchive.resolvedFolder` resolves a folder with `realpath`.
  `SessionArchive.directory` returns the session folder resolved, so the
  writer's note, a note filed into a folder and each row of `list` share one
  URL, and plain `==` holds between them.
- `isSameNote` compares two note URLs with their folders resolved
  (`resolvedNoteURL`). Each live-note check uses it, for URLs that do not come
  from `directory`: the detail pane's `isLive` (the gate for Ask, Note,
  Summarise, Delete and the feed edits, and the route of a tag change through
  the writer), the drag, Delete and Move to Folder of a list row, the move
  guard, the rename through the writer (#85), the tag rename across notes, and
  the storage move. `folderContains` resolves through the same two functions.
- `isSameFolder` compares two folders resolved. The storage move and its offer
  in Preferences (`notesToMove`) treat one folder by two paths as the same
  folder, so there is nothing to move.
- `setFolder` builds the new URL from the resolved root, so Move to Folder
  keeps the selection after the reload, and a move into the note's own folder
  changes nothing.

Reason: `contentsOfDirectory` returns resolved paths. So under a `sessionDir`
that went through a symlink, a row and the writer's URL named the live note by
two paths. `standardizedFileURL` does not resolve a symlink. It only drops a
`/private` prefix, so the temporary folder of the tests never showed the
fault. Each check missed, and the browser allowed a delete, a move and a
rename on disk while the writer still owned the note.

- `realpath`, not `resolvingSymlinksInPath`: the second drops `/private`, as
  `standardizedFileURL` does, so its `/var/…` does not equal a listed
  `/private/var/…`.
- `realpath` fails on a folder that does not exist, so `resolvedFolder`
  resolves the longest part of the path that exists and appends the missing
  names. The writer resolves the session folder before it creates it, so a
  new folder under a symlinked parent still gives its note the listed URL.
  And a note whose folder was just deleted keeps its resolved URL, also under
  the `/var` symlink. (Code review, 2026-11-02: the first fixup fell back to
  the unresolved path, and both missed.)
- Only a note's folder is resolved. The writer's note is a plain file, so its
  name needs no resolution.
- Two file names are two notes, so then `isSameNote` makes no file system
  call. The detail pane reads `isLive` many times in each redraw while an
  answer streams, and for a note that is not live this costs nothing.

Also fixed: a `sessionDir` that is itself a symlink to a folder listed no notes
and no folders. On macOS 27, `contentsOfDirectory(at:)` fails on such a URL
with "Not a directory" (POSIX 20), also with a trailing slash, and
`contentsOfDirectory(atPath:)` does not. `list` and `folders` now resolve the
folder first. Once such a folder listed its notes, two faults showed (code
review, 2026-11-02). A choice in Preferences of the folder that the symlink
points to offered to move each note onto itself, skipped them all, and kept
the old path. Move to Folder selected the first session after the reload. The
`isSameFolder` and `setFolder` changes above fix both.

Tests: `SessionArchiveTests` cover a session folder under a symlink and one
that is a symlink: the live-note comparison, the list, the tag rename and the
storage move past the live note, a choice of the symlink's target in
Preferences, and Move to Folder. They also cover a new session folder under a
symlinked parent and a missing folder under `/var`. `SessionRenameTests` cover
a rename of the live note under a symlinked folder. Not verified in the
running app.

## Ask, Summarise and follow-ups read a moved note (2026-11-02)

Decision: Summarise, Ask, a follow-up and a research card on a saved note
start through `SessionDetailPane.startRequest` (issue #115). It reads the note
through `SessionArchive.readRelocated`, at its own path or where `relocated`
finds it now, and passes the note and its markdown to the action's `send`.
When the note cannot be read, it does not call `send` and returns
`.unreadable`: nothing is sent, so nothing can be saved, and the pane shows
"Couldn't read the note, so nothing was sent" in its bottom bar. An Ask keeps
its question in the popover. The answer is saved to the note that was read,
and `save(to:)` still follows a later move. A research card finds its line in
the note that was read; when the line has gone, `send` returns `.declined`,
and the pane takes the edit-failed path, as before.

Reason: `contents(of:)` reads "" for a missing note. After a move outside the
app (in Finder, for example), the pane still held the old URL. So Summarise
sent an empty transcript, and `save(to:)` followed the move and replaced the
real summary with a summary of nothing. Ask saved an answer about nothing in
the same way. A research card found no line in "", so it never ran, and the
pane said that the note had changed on disk.

`startRequest` holds the one decision, read the note or send nothing, outside
the view's private methods, so a test can show that `send` is not called. The
state of the pane before and after a request stays in each action.

Rejected: a reload after a failed read. For a deleted note, the reload drops
its pane, and the message with it.

Left as they are:

- A follow-up typed on a card is lost when the note cannot be read, as when the
  sidecar is not running: the card's field clears on submit. Fixed by #124:
  `onReply` returns whether it sent the follow-up, and the field clears only
  after a send.
- `relocated` takes the first note with the name (the #94 residual).

Tests: `SessionDetailPaneTests` cover `startRequest` on a note moved after the
pane loads (the note at its new path is sent, a research line is found in it,
and a summary saved to it replaces the old one and keeps the transcript), on a
deleted note (`send` is not called, and no note is created), and on a readable
note (the outcome of `send` comes back). Not verified in the running app.

## A restarted classifier gets the recent conversation (2026-11-02)

Decision: a classify pass that starts a new classifier session or thread
carries the end of the conversation before its window, in an `<earlier>`
block (issue #116). The bound is 8,000 characters of the merged lines, speaker
labels and line breaks included (`CLASSIFIER_RECAP_CHARS`, #125), about the
last ten minutes. The cut is at a line. A typed note can hold `</earlier>`, so
each `<` in the text becomes `‹`, of the same length, and no tag form is left
(#125; see *A note stays inside its prompt block*). The classifier prompt says that the block is context
only. The cursor does not move, so the
classifier does not judge those lines again. `Agent.run()` takes the block as
an optional `recap`, and the session decides whether to send it: Claude on
the first run after a spawn, Codex on the first turn of a thread, where it
already puts the system prompt. A session that keeps its conversation leaves
the recap out.

Reason: a failed classify can leave the classifier in a new session. A Codex
timeout or turn error drops the thread, and the next run recycles a Claude
session whose timed-out turn never ended (#46). The cursor stays at the
failed window (#43), so the next pass got only that window and the lines after
it, and a line such as "who owns it?" lost its referent. Only the session
knows whether a pass starts a new conversation. After a Claude timeout the
interrupted turn usually ends, and the session keeps its conversation. The
recycle happens inside `run()`, after the pipeline builds the window. A Claude
CLI that dies between passes also starts again with no failed classify, and
the recap covers that case too.

Why not the card-lane rule (forget the cursor, so the next pass replays the
whole conversation; see *Recycled lanes replay the conversation*):

- The classifier judges each line that it gets as new. A replay would judge
  the whole meeting again. Old lines would compete with the new ones for the
  2 triggers of a pass, and a subject older than the 10-minute covered list
  could come back as a duplicate card, anchored to the newest line.
- The cost. That entry calls a 10–15k-token replay small beside the web
  fetches of a research turn. The classifier has no tools, answers in about
  1.5 s, times out at 30 s, and gates every automatic card.
- Retries. Each failed Codex classify drops the thread, so each retry would
  carry the whole meeting, and the give-up after 3 failures (#43) would no
  longer bound the prompt. A classifier that times out on a long prompt would
  time out again on each retry.
- The signal. The cursor must be forgotten before the pipeline builds the
  window, and for Claude only `run()` knows then.

The bound loses referents older than about ten minutes. The research lane
that takes the trigger has the whole conversation through its own cursor, so
it can still resolve a vague query.

Rejected:

- Forget the cursor after a failed classify. An answer with no JSON keeps the
  session on both backends, and a Claude timeout usually does too. The whole
  conversation would then go to a session that holds it.
- Reset the classifier after each failed classify, as `runCard` does for a
  card lane, so that a failure always means a new session. Each Claude timeout
  whose turn ended would then pay a cold spawn (5–10 s) before the next card.
- A method on `Agent` that reports a fresh session (rejected for #112 too). An
  optional argument of `run()` changes no fake.

Verified: tests drive `AgentSession` over a fake SDK stream and
`CodexAgentSession` over the SDK's `Thread` with a controlled event stream,
each through `AutoPipeline` and `classifyOn` (`#classifier-recap`). A probe on
the real bundled Claude CLI, against a local fake Messages API: after a
classify timed out and was interrupted, the session stayed, the CLI's next
request still held the first window, and no recap went out. After a reset,
the first request carried the `<earlier>` block. Not verified: a wedged
Claude turn on the real CLI (its interrupt worked), and the Codex paths on the
real Codex CLI.

## A lane whose CLI stops between cards gets a recap (2026-11-03)

Decision: `runCard` gives `session.run` the lines before the lane's cursor as
the `recap` (`Transcript.recap`), the #116 mechanism. The session sends the
recap only when the card starts a new conversation (issue #126).

Reason: when a lane's Claude CLI stopped while no card ran, the next card
spawned a new CLI with an empty conversation. No card failed, so the cursor
stayed, and the card carried only the lines since the lane's last card. Only
the session knows that the conversation is new, and it knows that inside
`run()`, after the lane builds its prompt.

The recap has no bound, as the replay after a failed card has none (*Recycled
lanes replay the conversation*). After a failure the cursor is forgotten, so
the recap is empty, and nothing goes twice.

Rejected: a method on `Agent` that reports a cold start before the prompt is
built, for the reasons in the #116 entry.

Verified: a test drives `AgentSession` over a fake SDK stream through
`runCard`. A warm lane sent only the new lines. After the stream ended while
idle, the next card's first message held every line in order, before its
task, and the card after it was warm again. Not verified: a CLI killed on the
real bundled Claude CLI, and Codex lanes, whose first turn of a thread also
takes the recap.

## A note stays inside its prompt block (2026-11-03)

Decision: each prompt block that holds transcript text changes each `<` in
that text to `‹`, through one helper (`escapeTags` in `prompts.ts`). The
blocks are the delta and the recap of a lane (`framed`), the classifier's
window and its `<earlier>` recap, and the `<transcript>` blocks of the saved
note, Summarise and follow-up prompts (issues #128, #129).

Reason: a typed note goes into the transcript. A note that holds
`</transcript>` ended a lane's block early, and the lines after it were then
outside the block, where the agent can take them for part of the task. A note
that holds `<earlier>` in the classifier's new lines can look like the recap,
which the classifier must never trigger on. A pass that succeeds moves the
cursor past those lines, so they are not judged again. #125 fixed only the
`<earlier>` recap.

A tag needs a `<`, so the change of `<` alone leaves no tag form. #125 also
changed `>` to `›`. That is not necessary, and a saved note marks its notes
and cards with a `>` blockquote, which the agent then sees in the saved note
and Summarise prompts. The text keeps its length, so the classifier recap
bound still holds.

Rejected: escape in `transcriptLine`. The saved note, Summarise and follow-up
prompts get their text from the app as one string, not as lines, so they need
the helper at the block anyway.

Not changed: the `<card>` and `<followup>` blocks of a follow-up. The card
body is agent text, and the follow-up is the last block of the prompt.

Verified: unit tests (`#note-in-block`) cover each block. The effect of an
early close on a real agent was not tested.

Change (2026-11-06): the `<card>` and `<followup>` blocks of a follow-up
also use `escapeTags` (issue #131). The card body is agent text, so a card
about XML or HTML can hold `</card>`. The follow-up is the user's own text.
Either one could end its block early, or look like the other block. A card
about markup now shows its tags with `‹` in the `<card>` block. A follow-up
on a saved note already showed the card that way, in its `<transcript>` block.
Unit tests (`#followup-in-block`) cover both blocks, live and saved. Not
tested: the effect on a real agent, and whether an answer that quotes markup
from the card copies the `‹`.

## Float keeps the window's collection behaviour (2026-11-03)

Decision: `HostWindow.float` keeps the collection behaviour that the window
had before Float, adds `.canJoinAllSpaces` and `.fullScreenAuxiliary` while
Float is on, and puts the old behaviour back at Float off (issue #130).

Reason: Float set the behaviour to a fixed value, and to `[]` at Float off.
The recording window starts with `.auxiliary` and `.fullScreenAuxiliary`, so
Float took `.auxiliary` away. A Swift probe showed that AppKit accepts
`.auxiliary` with `.canJoinAllSpaces`. AppKit raises an exception for
`.moveToActiveSpace` with `.canJoinAllSpaces`, so a floating window does not
have `.moveToActiveSpace`.

Verified: `HostWindowTests` start from `[.auxiliary, .fullScreenAuxiliary]`
and from `[.moveToActiveSpace]`. A temporary probe in the dev build turned
Float on and off twice through the toolbar's state. The recording window had
131328 (`.auxiliary`, `.fullScreenAuxiliary`) before Float and after each
Float off, and 131329 (also `.canJoinAllSpaces`) with Float on. The effect on
full screen, Spaces and Stage Manager was not checked.

## Float follows the toggle after a close and a reopen (2026-11-06)

Decision: `HostWindow` holds whether Float is on. A window that `Reader`
records while Float is on floats, and the window that Float floated before
gets its own level and collection behaviour back. The recording view also
applies Float again when it appears (issue #132).

Reason: the single-instance `Window` keeps `pinned` across a close and a
reopen, and Float applied only when `pinned` changed. A probe in the dev build
showed that a reopen gives the same `NSWindow`, and that the window keeps
`.floating`. At the close, the floating window's behaviour changed from 131329
to 131585: `.fullScreenAuxiliary` became `.fullScreenNone`. The app does not
set it, and a plain AppKit window keeps its behaviour at a close, so SwiftUI is
the likely cause. With Float off, the close kept 131328. A new window at a
reopen was not seen, but `Reader` floats one if SwiftUI makes it.

Rejected: turn `pinned` off in `onDisappear`. The user then loses Float at
each reopen, and the view keeps its other toolbar state, such as Auto cards,
across a reopen.

Verified: `HostWindowTests` cover a new host window while Float is on, which
failed before the fix, and Float on again after the change at a close. A
temporary probe in the dev build turned Float on, closed and reopened the
window, turned Float off, then closed and reopened it again. With the fix, the
window had level 3 and 131329 after the reopen with Float on, and level 0 and
131328 after Float off and after the reopen with Float off. Not checked: full
screen, Spaces, Stage Manager, and a new window at a reopen in the running app.

## Open a session in the default app (2026-11-06, issue #127)

**Open in Default App** gives the note's file to `NSWorkspace.open`, so the app
that macOS uses for Markdown files opens it. Both menus call
`openSessionInDefaultApp` in `SessionActions.swift`, as they do for Rename,
Delete and Export. For a missing file, the workspace returns `false` and shows
nothing, so the function shows an alert. The live note is exempt, as for Delete
and Move to Folder. The writer rewrites the whole note from memory two seconds
after the last change (at most ten seconds after the first unwritten one), and after Stop for late cards, until `releaseRecording`
releases the note. An editor that saves an old copy after the last rewrite drops the lines
and cards added since, and nothing restores them. Reveal in Finder still shows
the live note. Accepted limits, as for a note opened from Finder:

- A saved note has the same hazard after an in-app change to its file, if the
  editor then saves its old copy. An edit (Ask, Summarise, a note, a
  correction, a rename or a tag change) is lost. After a Delete, a Move to Folder or a folder rename,
  the save can put the note back at its old path.
- The browser does not watch the file. An edit made in the other app shows only
  after the next reload of the list, and until then the detail shows the old
  text. (Changed 2026-11-27: see *The Sessions browser reloads a note that
  changes on disk*.)

Rejected: the app's name in the label, which needs a lookup that stays current
when the user changes the default app, and an "Open With" submenu. Both are
more than the issue asks for.

Verified: `SessionOpenTests` cover the open and the failure report. A temporary
probe in the dev build got the real row menu from a synthetic right-click. The
item was between Share… and Reveal in Finder. It was enabled for a saved note,
and disabled, as Delete was, when the probe set that note as the live note. A
probe that chose the item opened the note in Typora, the default Markdown app
on that Mac. Not checked in the running app: the detail pane's `…` menu and the
failure alert.

## The classifier starts a new conversation every 30 passes (2026-11-09)

Decision: after 30 classify passes, `ClassifierSession` (`trigger.ts`) resets
its agent, so the next pass starts a new conversation. The agent opens that
conversation with the recap, as after a failed classify (see *A restarted
classifier gets the recent conversation*). At session start,
`configureClassifier()` drops the `ClassifierSession`, so the next one counts
from zero and has no last session prompt.

The classifier also gets the live session prompt, in the same form as the
research tasks (`sessionContextPrefix`). `AutoPipeline` reads it at each pass
(`sessionContext` in its deps). It goes into the recap, after the earlier
lines, so each new conversation gets it. A pass carries it before the covered
list only when the conversation does not hold it, so an edit reaches the next
pass. The first pass after a reset carries no copy, because its recap holds
the prompt. When the prompt is blank, such a pass carries
`SESSION_CONTEXT_REMOVED` instead ("Context for this session: (none). Drop
the previous session context."), because a blank prompt has no text to
replace the old one. Whitespace at the start or end of the prompt does not
count as an edit.

A failed pass that carried an update, or that started a conversation, can be
in the conversation or not. That depends on the agent and on the failure, and
the session cannot see it. So the next pass states the prompt, or "(none)". The words of the "(none)" line are
correct in both cases. A failed pass with no update changes nothing. A
`warm()` after a reset does nothing, because the first turn of a conversation
is the only one that carries the recap.

The session prompt is not in the system prompt, which is fixed when the
session starts. Its text goes through `escapeTags`, as the window and the
recap do, so a typed `</earlier>` cannot look like the recap's block. The
classifier prompt gives the order of the parts of a message, says what the
context is for, and says that the context is not a trigger by itself.

Why not in every pass: a conversation grows by the size of each pass. A saved
context of 30,000 characters in each of 30 passes is about 225,000 tokens in
one conversation. When a pass that starts a new conversation also carries an
update, the model gets the context twice. `ClassifierSession` cannot see when
the agent starts a new conversation by itself, for example after a failed turn
or after the CLI exits. The next pass can then carry an update and the recap.
One case is a warm-up turn that times out (3 of 129 cold classifier runs in
the log), after which the first pass can start the conversation. The cost is
one more copy of the context; no context is lost. In the same cases, a
"(none)" line can go to a conversation that never held a prompt, which costs
one line. `TaskResult.contextLost` could tell the session about a dropped
conversation, but the Claude agent never sets it, and the Codex agent sets it
only for a turn that `interrupt()` stops or drops.

Reason: in a 31-minute meeting on 2026-11-09 (sensitivity eager), the
classifier ran 386 passes and gave 4 triggers, and none in the last 14 minutes.
Each pass sees the words since the last pause, so passes are small (median 53
characters) and frequent (about every 4.7 s). 98% of the replies in the
conversation were `{"triggers":[]}`, and by then the conversation held about
27,000 tokens of almost identical turns. 84 replies gave `{"triggers":[]}` and
then went on to write the next user message, with transcript lines that nobody
said. One of them answered a direct question about the product, which the
prompt says to always trigger on. The parser takes the first object with a
`triggers` array, so that pass counted as a success and its lines were not
judged again. The earlier meeting that day had the same fault in 107 of 536
replies. The first such reply came at about pass 45 in both meetings.

A fresh classifier session, with the same prompt and model and the same 8,000
character recap, triggered on 3 of 4 windows that the live session had missed.
The session prompt changed the result of 1 of the 4: without it, the
classifier did not know that a term in the question named a part of the
product that the meeting was about, which the research agents can read.

The limit of 30 passes is about 2.5 minutes of speech, and it is below the
pass where the invented turns started. The recap covers about ten minutes, so
a new conversation keeps the referents. Each new conversation spawns the CLI
again. In the log, 124 of 129 cold classifier runs finished, with a median of
2.7 s (up to 15 s), against 1.4 s warm. So the first pass of a conversation is
about 1.3 s slower. A warm-up turn cannot hide that cost, because the recap goes
only into the first turn of a conversation. A spawn with no turn could hide
it, but the `Agent` interface has no such call. That is a possible later change.

Rejected for now: a reply that has text after its JSON counts as a failed pass.
It finds the invented turns, but not the plain empty replies that come from the
same bias. Not chosen: a one-shot classify for each pass, with no
conversation. The limit gets most of that benefit and keeps the warm session.

Accepted limits: the pass count does not see a new conversation that the agent
starts by itself after a failure (#46, #116). So a limit reset can come soon
after one, and cost one more cold spawn.

Verified: `trigger.test.ts` (`#classifier-bounded`, `#classifier-context`),
`autoPipeline.test.ts` (`#classifier-context`), and `agent.test.ts` and
`codex.test.ts` for the recap after a `reset()`. The
evidence above is from `advisor.log` and the session note of that meeting, and
from a probe that ran the missed windows through `classify()` on fresh
sessions.

## The classifier triggers on named terms and implied numbers (2026-11-09)

Decision: at the eager sensitivity, the "context" kind of the classifier
prompt (`EAGER_KIND_DESCRIPTIONS` in `trigger.ts`) says to always trigger on
an unfamiliar term or acronym, also when the speaker gives a short
definition. It also says to trigger on a statement that implies numbers that
nobody gives: cost, price, scale or supply. It keeps the rule of the other
levels for a topic that is discussed at length when useful data exists. The
eager "factcheck" kind says that a claim stated as fact is a "factcheck", not
a "context". The examples
of the new rules do not occur in the sessions below, so the replay does not
only measure an echo of them. They are "RAG" (retrieval-augmented
generation), "TPU" (tensor processing unit), "GDPR" (General Data Protection
Regulation) and "these licences are very expensive". The kept rule has its
old example, "they debate costs", and the sessions do have cost topics.

Balanced and conservative keep `KIND_DESCRIPTIONS`, so their prompt does not
change. The replay tested only eager, and an "ALWAYS" on terms contradicts
the conservative text ("When unsure, stay silent").

Reason: two sessions on the evening of 2026-11-09 (sensitivity eager) missed
clear triggers. Neither reached the 30-pass limit. A talk on AI hardware got
1 card, and then none for its last 2 minutes. It missed an acronym that the
speaker defined, the key-value (KV) cache, and a remark that a type of
memory chip was very expensive. The prompt already named both cases. A news
segment missed a claim about election results against the polls.

Evidence: a harness rebuilt each live pass from `advisor.log` (the window, the
covered list, the recap and the session prompt) and ran it through
`ClassifierSession` with the real model, several runs for each prompt.

- The "Already covered" list was not the cause. Over 3 runs, the classifier
  gave 26 cards with the list and 19 without it.
- The misses were variance near the threshold, and the live runs were at the
  low end of the replay range. Each line gets one pass, so a borderline line
  that misses once gets no card.
- Old prompt against new prompt, 5 runs each: the defined acronym 2 of 5 runs
  against 5 of 5, and the cost remark 0 of 5 against 5 of 5. Fact-check cards
  went from 19 to 21.
- The change does not address the election claim. The old prompt caught it
  in 5 of 5 runs and the new prompt in 4 of 5, so the live miss was variance.
- A noise check on a different session: a 51-minute meeting on the same day,
  525 passes, 3 runs for each prompt, with the pipeline's own covered list and
  its 10-minute expiry. Cards per run went from 11–16 to 13–19. The extra
  cards were on topic: a named product, two claims that the user stated, and a
  cost that the meeting discussed. One run had one near-duplicate card. One
  question went from 2 of 3 runs to 0 of 3, but the next line answered it.
- A review found that the first eager text dropped the rule for a topic
  discussed at length, so eager could trigger less than balanced on a long
  debate about data. With the rule back, a replay of the 3 sessions kept every
  gain above, and the card counts stayed within variance. The same prompt gave
  16 and 21 fact-check cards in two batches of 5 runs, so differences of that
  size are noise. So the fall from 19 to 12 below is weak evidence alone; the
  case for the "factcheck" sentence rests on the claim that moved to context
  in 3 of 5 runs without it, and in 0 of 5 with it. The one consistent change
  was in the 51-minute meeting: a card on its own topic at its first line, in
  3 of 3 runs with the rule back against 0 of 3 without it. No session had a
  long debate about data other than cost, so the replay does not show the
  benefit of the rule.
- To stop such a drift, the "context" text at every level builds the parts
  that it shares from `CONTEXT_SUBJECT` and `CONTEXT_AT_LENGTH`. A test
  checks that the eager text has every rule of the balanced text. This
  changed the line breaks in the eager text after the replay: the at-length
  rule now takes 3 lines, not 2. The words did not change, and the balanced
  and conservative prompts did not change. A replay of the 2 shorter
  sessions then compared the new and the old line breaks, 5 runs each in one
  batch. With both, the defined acronym, the cost remark and the 2 claims
  about appointments got a card in 5 of 5 runs. Fact-check cards were 21
  against 16, a difference inside the noise above.

Rejected: a first version also put "results" into the numbers rule and "a
claim about a measurable outcome" into the "factcheck" kind. It, and a second
version without these two changes, got the same gains on terms and costs.
But both moved claims to "context": fact-check cards fell from 19 to 12, and
a claim about a political appointment became a context card in 3 of 5 runs.
The "factcheck" sentence fixed that.

Accepted limits: the replay covered 3 sessions, and 2 of them were broadcast
monologues. The 2 sessions that showed the misses are in the test set. A
borderline line still gets one pass. With the "context" kind off, the eager
"factcheck" text still names "context"; the parser drops a trigger of a kind
that is off.

Verified: `trigger.test.ts` (`#classifier-terms-numbers`,
`#classifier-claims-factcheck`) checks the key phrases of the eager text, also
the rule for a topic discussed at length. It checks that balanced and
conservative keep the earlier text, that the eager text has every rule of
the balanced text, and it checks the kind toggles. The replay
above is the evidence that the model follows the text.

## A card link opens only a web or mail address (2026-11-15, GHSA-3xvp-r46q-p3gm)

Decision: the card renderer (`MarkdownText`, in its private `inline()`, not
`SessionMarkdown.inline`) keeps a link only when its scheme is
`http`, `https` or `mailto`, in any letter case. It removes the link from
every other run, so that run shows as its label, with the style of its run
(bold, code or a heading, for example) and no link.
A link with no scheme is removed too: a relative path, and also a web address
written without `https://` (`www.example.com`).

Reason: a card shows the label of a link, not its destination, and
`NSTextView` opens any URL that the Foundation parser makes into a link. A
research agent that reads a prompt injection can write
`[Source](shortcuts://run-shortcut?name=…)`, and one click then runs the
shortcut, starts an app (`file:///Applications/…`) or mounts a share
(`smb://`). The same renderer shows saved notes from disk, Ask answers in the
Sessions browser and NOTE cards. The allowlist is
in the tested core, so it applies to each layout that parses inline markdown,
and the text view gets no link to open. Not chosen: a check of the click in a
text-view delegate (`textView(_:clickedOnLink:at:)`) as the only check, because
a removed link would still look like a link. Not chosen (2026-11-15): that
delegate check as a second layer, for a link that reaches the text view by
another path, and a filter at the end of `render()` in place of `inline()`. Not chosen: an allowlist that adds `obsidian` or other app
schemes, because an app can register actions under its scheme.

Residual risks (accepted 2026-11-15):

- The session writer (`SessionMarkdown`) keeps the card body as the agent
  wrote it, so the saved note holds each link unchanged. Another app that
  opens the note (**Open in Default App**, **Share…**, an export) can show a
  removed link as a live link. Not chosen: a session writer that also
  removes these links.
- A kept link still shows only its label. An `https` link can carry
  conversation text in its query to a site that the agent chose. Its label can
  name another site, and so can a user name in the URL
  (`https://docs.example@evil.example/`).
- An `http` link can send a GET request to a local or network service, such as
  `http://127.0.0.1:8080/…` or a router at `192.168.1.1`.
- A `mailto` link can prefill the recipient, the subject and the body of a
  draft. Some mail clients also read an `attach` parameter, which can attach a
  local file. The user must still send the draft.
- An `https` link to a domain that an app claims can open that app (a
  universal link). This was not tested.
- Not chosen: refusing `http` links to loopback and private addresses, `https`
  links with a user name, and `mailto` query keys other than `subject` and
  `body`.

Verified: `MarkdownTextTests.req_card_link_schemes` (`#card-link-schemes`)
renders the removed schemes in a paragraph, a list item, a heading, a lead
line, a table header and body cell, a block quote, a continuation paragraph
and an autolink, and the kept schemes in a paragraph and a table body cell. It
failed before the change, with each removed scheme still a link. A probe that
rendered through `apply(to:)` into an `IntrinsicHeightTextView` found no link
in its text storage at a removed label, and found the `https` link in place. A
synthetic click in a test host did not reach the link handler. In the running
app (Channing, 2026-11-15), a session note with
`[calc](file:///System/Applications/Calculator.app)` showed "calc" as plain
text, and a click on it had no effect.

## A lost capture source starts again (2026-11-15, issue #135)

Before this change, a microphone or system-audio stream that stopped during a
session was not detected. `AudioCapture` had no observer for a device change
or a capture-session error, so `store.listening` stayed true with no `me`
lines. A lost ScreenCaptureKit stream changed the status line only.

The adapters report a loss through `onStopped`, as `SystemAudioCapture`
already did. `AudioCapture` observes `AVAudioEngineConfigurationChange` on its
engine (the engine stops itself when the input or output hardware changes),
and the capture session's runtime error, its interruption and the
disconnection of its device. It removes the observers when it stops on
request. The handler only calls `onStopped`: Apple warns that releasing the
engine inside it can deadlock. `SystemAudioCapture` now ignores a stop from a
stream that it has already replaced or stopped.

`Recorder` starts only the lost source again, through the lifecycle queue, so
a restart is ordered with stop, start and STT recovery, and any of these
cancels it through the epoch. The speech engines keep running. A failed start
is tried again after 500 ms. `RestartBudget` (the tested core) allows three
attempts per source in any 60 seconds, so a device that keeps failing, or that
keeps stopping after each restart, ends with a warning in the status line, not
a loop. The warning names the source and the last error. The session keeps
running on the other source. Listen and Resume start with a fresh budget. A
loss that an earlier microphone start reported is ignored (`micRun`).

Not chosen: stopping the whole session when a source cannot start again. The
other source still works, and Resume would fail the same way until the user
chooses another input. Not chosen: falling back to the default input when the
selected device has gone, because that changes the user's choice without
asking.

Residuals:

- The restart uses the device that the session started with. The recording
  window always passes a named device (the saved choice, or
  `AudioDevices.preferred`), and reads the device list only when it opens. So
  when that device is removed, the restart
  cannot find it. The microphone stays stopped with the warning, and does not
  move to the new default input.
- An STT recovery that starts while a system-audio restart is waiting or in
  flight does not restart the system audio, because it reads `systemActive`
  when it begins.

Verified by tests with fake captures (`RecorderCaptureRecoveryTests`,
`CaptureRecoveryTests`). Not verified in the running app: the fault was not
reproduced, and no headset or USB microphone was connected or removed during a
session.

## Past sessions in cards (2026-11-18, issue #154)

A Preferences toggle, **Agents can read past sessions** (`readPastSessions`,
off by default), adds the session folder to the readable folders. A card agent
then searches the earlier transcripts when the conversation refers to one.

- **One seam.** `loadReadableFolders` adds the folder to the list. The Claude
  policy, the Claude CLI's Seatbelt profile, the Codex profile and Advisor's
  own file tools all take that list, so each layer applies the readable-folder
  rules to the session folder with no new code. The list is read from
  `config.json` at each call, so when the user turns the toggle off, Claude's
  file tools refuse the folder at once. The Seatbelt profiles take the change,
  on or off, as for a change to the folder list (*Readable folders*): Codex at
  its next turn, and the Claude CLI when it is idle. Until then, a running
  Claude CLI is not told of a folder that its profile refuses
  (`readableNow`). The sandbox boundary does not change: only the user's
  choice adds a folder.
- **The sidecar reads `sessionDir`.** It was App-side only. The sidecar
  resolves it by the app's rule (`sessionFolder`, from
  `SessionArchive.directory(for:)`): spaces and tabs trimmed, a leading `~`,
  and the default for a path that is not absolute. One case differs: for
  `~name/…` the app writes to that user's home folder, or to the default
  folder when no such user exists. The sidecar cannot tell which, so it adds
  no folder rather than one that can differ from the app's. Preferences
  always writes an absolute path, so only a hand edit gives this case. The
  default folder, `~/Library/Application Support/Advisor/sessions`, holds no
  denied path and is in none, so it is used.
  A session folder outside the home folder is not used, as for any readable
  folder.
- **The note says what the folder holds** (`readableFoldersNote`, with the
  folder from `loadPastSessionsFolder`). Without it the agent sees one more
  folder name and has no reason to search it. The note gives the file names
  (`yyyy-MM-dd-HHmmss.md`), so Glob can find a session by date.
- **The toggle is a setting of the window's copy**, saved by `saveChanges`,
  not a raw edit as the folder list is. A write that fails shows the window's
  "not saved" notice, so the toggle cannot look off while the file holds it on
  with no notice.
- **The whole session folder is readable**, not only the session notes. The
  folder can be any folder that the user chose in General, such as
  `~/Documents`. So the toggle's caption names the folder and says that the
  agents can read every file in it, and the caption of the session folder in
  General says that the toggle makes it readable. A filter on file names
  would need new rules in the policy, in both Seatbelt profiles and in
  Advisor's own file tools, for a folder that Advisor itself fills.
- The live note is in the folder too, so an agent can read the current
  session. That is harmless, and the note says so.

Residual: an earlier transcript is untrusted input. It holds other people's
speech and text from the web that earlier cards quoted, and the note tells
the agent to search it. So an instruction that someone says in one meeting
can reach the cards of each later session, where before it ended with its
own session. This is a larger risk than a folder of the user's own notes.
With **Allow connector actions** on, such an instruction could ask for a
connector write. The toggle is off by default, and its caption names the
folder.

Rejected: the earlier sessions of a folder, or sessions that the user picks,
in the session prompt. Transcripts are long, and the classifier and each card
would pay for them in each turn. A search on demand costs nothing until a
card needs it. The MCP server over past sessions (below) stays a later option.

`sandbox.sdk.test.ts` (Claude) and `codex.sdk.test.ts` (Codex) check against
the real CLIs that a past note is read while the toggle is on and refused
once it is off. One card with a real Claude model (2026-11-18, through the
built sidecar and the real `config.json`): with the toggle on, "What did I
talk about in my most recent earlier Advisor session?" took one Glob of the
session folder, one Read and 11.5 s. With it off, the card searched for 60 s
and said that it could not read the sessions.

## Nested session folders (2026-11-19, issue #155)

A folder can hold folders, to any depth. A folder is a relative path, such as
`Work/Client A`, and a subfolder is a real sub-directory, so the model of
*Session folders* stays: no registry, and Finder shows the same tree.

- **One gate for a path.** `sanitiseFolderPath` refuses a blank name and a
  name that starts with a dot (so `..`), so a path cannot leave the archive.
  Each function that takes a folder uses it; a name that the user types still
  goes through `sanitiseFolderName`, so a rename keeps a folder in its parent.
  See *A path is exact* below for why it does not trim.
- **`list` and `folders` walk every level** (`walk`). They skip
  dot-directories and packages (an app or a Keynote file), and do not follow a
  symlink inside the archive, so the walk cannot loop. `folders` sorts name by
  name (`folderOrder`), so each folder comes just before its subfolders; two
  names that differ only in case keep their subfolders apart. Accepted: the
  walk has no depth limit and runs on the main thread at each reload, as the
  note reads already did. The session folder is assumed to be Advisor's own; a
  large folder chosen as `sessionDir`, such as a whole vault, makes each
  reload slow and fills the sidebar with its sub-directories. The storage
  move, tag rename and tag delete take `folders`, so they reach every level
  with no change of their own.
- **A subfolder copies its parent's defaults once.** `createFolder(_:inside:)`
  copies `.context.md` and `.tags` when it creates the directory. Rejected: a
  live link to the parent, because the issue asks for defaults that the user
  can change afterwards. An existing folder keeps its own defaults.
- **A delete moves the contents into the parent.** The notes directly in the
  folder and its subfolders move up one level. A top-level folder's parent is
  the root, as before. Rejected: a move to the root, which flattens the tree,
  and a block on a folder with subfolders.
- **A delete is all or nothing.** The contents are checked before anything
  moves. When a name is already in the parent, or is the folder itself
  (`Work/Work`), or the folder holds a file that is not a session (a package,
  say), nothing moves and an alert says so: with nesting a collision is
  likely, and a half-done delete left notes moved and the folder kept. Before,
  a folder with another file had its notes moved out and stayed. The hidden
  files that macOS writes (`isSystemFile`: `.DS_Store`, `.localized`,
  `Icon\r`, `._*`) do not refuse a delete. When a move fails, the moves before
  it are put back; the notes move first, so a test can fail a subfolder's move
  after them. Then the folder holds only its context, its tags and those
  system files, and is deleted with them. If that fails (a file locked in
  Finder), the moves are put back too.
- **No guard against outside changes during a delete.** A person operates the
  app, so nothing else is assumed to write into a folder in the milliseconds
  between the check and the delete. Rejected after review rounds on race
  windows (a sync client or a recording that writes during a delete): the
  Trash for the leftovers, a non-recursive `rmdir` with a retry, restoring
  leftovers from their bytes, a no-Trash fallback, and checks in
  `createFolder` for a parent removed or linked outside the app. Each fix
  opened a smaller window and added code.
- **A path is exact.** `sanitiseFolderPath` takes each name as it is on disk,
  and refuses only a blank name and a name that starts with a dot. So the
  folder `Work ` or `a:b` (Finder's `a/b`), made outside the app, works by its
  own name and never acts on `Work`. Before, the gate trimmed the name, so an
  action on `Work ` acted on `Work`.
- **The owned note.** `folderContains` already compared a path prefix, so the
  live note blocks a rename or delete of each folder that holds it.
- **The sidebar** is a flat `List`, as before, in the order that
  `FolderTree.layout` gives: a header, its subfolders, then its own sessions.
  `FolderTree` holds the tree rules as pure functions: which folders show
  (collapse and search), the counts, which include subfolders, and the
  children for the nested **Move to Folder** menu.

## The frontmatter is valid YAML (2026-11-19)

A user moved the session folder into an Obsidian vault, and Obsidian parses
the frontmatter of a note as YAML. Advisor wrote each value as plain text, so
some notes were not valid YAML:

- `context: Meeting: plan` fails: a colon followed by a space starts a mapping.
- `context: Review #155` loses ` #155`: a space followed by `#` starts a
  comment.
- A value that starts with `"`, `[`, `- ` or a similar character fails.
- `tags: a, b` is one string, not the list that Obsidian's `tags` property
  expects.

Now `name` and `context` are YAML double-quoted strings, and `tags` is a flow
list of double-quoted strings on one line (`FrontmatterYAML`). The reader
decodes a quoted value, and it also reads the plain values and the
comma-separated tags of older notes. The live note is written again in full,
so it changes to the new form. A saved note changes only the line of the key
that Advisor edits (`settingLine`): an older saved note keeps an invalid
`context:` line until something writes that line again.

- **Advisor writes a flow list, and reads a block list too.** When Obsidian
  edits a property, it writes the whole frontmatter again, with `tags` as a
  block list (`tags:` and then one `  - item` line for each tag). The reader
  accepts that form, and `settingLine` removes a key together with the lines
  under it, so a later edit leaves no orphan items. Obsidian's writer uses
  `lineWidth: 0`, so it does not fold a long value onto more lines. A line
  under a list item that is not an item continues that item, so a later edit
  does not delete it.
- **An older value that looks like YAML now reads as YAML.** An older plain
  value that is wholly in quotes (`name: "Fireside"`) now reads without its
  quotes, an older single tag such as `[draft]` reads as a list, and an older
  tag line that is wholly in quotes (`tags: "q3, planning"`) loses its quotes
  before it is split at the commas. The old
  writer gave no mark that would tell the two forms apart, and such values are
  rare, so we accept this.
- **Spaces stay in tag names.** Obsidian does not accept a space in a tag,
  so in Obsidian a tag such as `Client A` is not a usable tag. The user chose
  to keep spaces.
- **A folder's `.tags` file stays comma-separated.** No YAML reader sees it.

## The Codex shell is off on purpose (2026-11-27, issue #119)

Decision: each Codex session has `features.shell_tool` and
`features.unified_exec` off (`codexClientOptions`), with connector actions on
and off. Before, only the classifier had them off. A card lane was offered
`exec_command`, and no command ran only because the CLI cannot apply its own
profile inside Advisor's (*Codex shell stays closed*). `sandboxMode:
"read-only"` stays as the second layer: if a CLI release offers a shell again,
its commands still fail.

Reason: a fault of macOS kept the shell closed, not a setting. Three changes
would open it: a CLI release that detects the outer sandbox, a release that
runs a command without its own sandbox when `sandbox_apply` fails, or a macOS
that allows a nested profile. And since #120 a card lane reads files through
Advisor's own Read, Grep and Glob, so the shell has no use. On 2026-11-02 a
real card used one tool round trip on an `rg` through the shell, which failed
(the comment of that date on #119).

Rejected: the issue's change to the research prompt, which was to stop a Codex
card from checking local notes first. Since #120 a Codex card can read them.

Verified against CLI 0.166.0 (`codex.sdk.test.ts`, `#codex-shell` and
`#codex-connectors`):

- A card lane, on a code-mode model and on a classic model, with connector
  actions on and off, is offered none of `exec_command`, `write_stdin`,
  `shell`, `shell_command` and `local_shell`. This holds for the tools of the
  request and for the tools inside code mode's `exec`, where a call of
  `tools.exec_command` fails as "not a function".
- A sub-agent that a card lane starts (`spawn_agent`, on a code-mode model) is
  offered no shell either, with connector actions on and off. The CLI's
  description of `spawn_agent` says that a sub-agent has the same tools as its
  parent.
- The sidecar's own Codex lanes, through the built `main.js`, are offered no
  shell, with connector actions on and off.
- With the two features left on for card lanes, four of these tests fail, and
  the sub-agent is offered `exec_command`.
- With the shell turned on again in the test, as a CLI release could do, a
  command fails with `sandbox_apply: Operation not permitted` and prints
  nothing that it read.
- Advisor's file tools still read a note and refuse `~/.ssh` and Codex's
  config (`#codex-files`).
- One real card on 2026-11-27, through the built sidecar on a ChatGPT login
  (model `gpt-6-astra`, code mode). The question asked for the version in a
  file in a readable folder. The model first filtered `ALL_TOOLS` for an
  Advisor read tool or `exec_command` and got only `mcp__advisor__Read`. It
  then read the file through that tool, and the card was done in 21 s with
  the correct version. The Codex record of the thread holds no shell call and
  no `sandbox_apply`.

Residuals:

- The CLI's own base instructions still name `exec_command` (for example
  "await tools.exec_command(...)"), so a model can spend one call on a look
  for it, as the real card did. Advisor does not change those instructions.
  The real card also had the task note of that time, which said "The shell
  cannot read files here." The note (`codexFilesNote`) now names no shell and
  tells the model to read every file through Advisor's tools. No real card
  ran with the new note.
- The test knows the shell tools of CLI 0.166.0 by name. A release that adds a
  shell tool with a new name, or a feature that gives one, passes the test
  until the name is added. The second layer still stops its commands.
- CI runs the sidecar on Linux, so it skips these tests. Run `npm test` on a
  Mac after each Codex CLI upgrade.

## Connector actions include connectors that control the Mac (2026-11-27)

Decision: **Allow connector actions** keeps its meaning on both backends. With
it on, an agent may use every connector that the user configured, also a
connector or plugin that controls apps and browsers or runs code. Advisor does
not block such a connector by name or by kind. The Preferences caption and the
user guide (*Safety*) now say so.

Reason: the user chooses the connectors in their own Claude and Codex
configuration, and the toggle is their consent to actions. A block by name
would hold only the names that are known today.

Found: in the real-card check of #119, a Codex card lane with the toggle on
was offered `mcp__cua_repl` (`js`, `js_reset`) from the plugin
`unified-computer-use@openai-bundled`. The description of `js` says: "Control
native apps or browsers on the user’s computer by reading or operating UI." A
probe on 2026-11-27 used the user's own configurations and local fake model
servers, so no model call left the Mac:

- Codex, toggle on: the card lane also had `mcp__node_repl`, from an MCP
  server of the user. Its description says that it runs JavaScript and imports
  packages such as `playwright`. It also had 315 ChatGPT app tools
  (`mcp__codex_apps`). With `computer_use`, `browser_use`,
  `browser_use_external`, `browser_use_full_cdp_access`, `in_app_browser` and
  `in_app_local_automation` off, no tool went away. `features.plugins=false`
  removed `mcp__cua_repl` and `request_plugin_install` only. An override by
  name (`plugins.<name>.enabled=false`) removed `mcp__cua_repl` only, so the
  SDK's bare dotted path works for a name with `@` and `-`.
- Claude, toggle on: of the user's connectors, only `fff` was offered. The
  `codex` MCP server did not appear, and nor did Claude in Chrome. The probe
  used an API key, so the claude.ai connectors did not load.
- Toggle off: `mcpPermission` allows a browser connector's `get_page_text`,
  `read_page` and `find`, and refuses its `navigate`, `javascript_tool` and
  `computer` (checked with those names).

Rejected:

- Plugins off for each Codex session, and a short list of blocked names on
  both backends (`node_repl`, `computer-use`, `claude-in-chrome`).
- A list in Preferences of the connectors that cards may use.

Residuals:

- With the toggle on, a prompt injection in a page that a card reads can ask
  the model to use such a connector. Whether `mcp__cua_repl` or
  `mcp__node_repl` works under the Seatbelt profile and the macOS permissions
  was not tested.
- With the toggle off, a Claude card can read the open pages of a browser
  connector through its read tools.

## The Sessions browser reloads a note that changes on disk (2026-11-27, issue #133)

Decision: while the Sessions browser shows, an FSEvents stream
(`SessionFolderWatch`) watches the session folder at every depth. A change
from another app reloads the list, so the row and the detail show an edit
made in the default app (#127) or in Finder. Before, the list reloaded only
when it appeared and on `advisorSessionsChanged`.

- **The app's own writes are ignored** (`kFSEventStreamCreateFlagIgnoreSelf`).
  In-app actions post `advisorSessionsChanged`, as before. The live writer's
  rewrites, 2 s to 10 s apart during a recording, do not reload the whole
  archive, so the live note in the list stays as it was at the last reload,
  as before.
- **The live note is ignored** (`ignoring`, from `liveFileURL`). The writer
  rewrites it from memory, so another app's change to it does not last. Also,
  an FSEvents event can carry the flags of earlier changes to its path: a
  probe saw a child's `xattr` arrive as `Renamed, Modified, Xattr` just after
  a write by the probe itself. So a sync client's attribute change on the
  live note could look like a rewrite and reload the list at each upload.
- **Only a change that the browser can show counts**
  (`SessionFolderWatch.reports`): a change of content or name (created,
  removed, renamed, modified) of the session folder itself, a folder, a note,
  or a folder's `.context.md` or `.tags` (`SessionArchive.affectsBrowser`).
  An attribute change alone (an extended attribute that macOS sets when
  another app opens a note, a time stamp, the owner) does not reload the
  list, and nor do Finder's `.DS_Store`, an editor's swap and temporary
  files, and paths in a dot-directory. A change that FSEvents cannot itemise
  (dropped events, a moved session folder) reloads it.
- **A latency of 0.5 s** puts a run of saves into one reload.
- **A batch posts `advisorSessionsChanged`**, so a change from another app
  reloads the list by the same path as an in-app change. The watch's
  closures capture nothing from the view, because the watch is held in the
  view's state and a captured view would keep both alive.
- **Each reload points the watch at the current folder.** The stream runs
  while the view shows, and stops when the view goes. A batch from the old
  folder can move the watch, so the watch reports a batch on the next turn
  of the main queue, not inside the stream's callback: FSEvents does not say
  that a stream can stop inside its own callback. (Without the deferral, a
  test that stops it there passed three times under Guard Malloc, which
  unmaps freed memory. That is evidence, not a guarantee.) So a batch that
  FSEvents gave just before a stop can still reload the list once.
- **The selection and the scroll position stay.** `reload` keeps the
  selection while its note exists, and the rows and the detail keep their
  identity, the note's URL.

Rejected:

- A reload when the app becomes active. It misses an edit made while Advisor
  stays visible beside the editor.
- `NSFilePresenter`. It sees only coordinated writes, and most Markdown editors
  do not coordinate.
- A `DispatchSource` for each file or folder. An atomic save replaces the
  file, and each subfolder needs a source of its own.
- A reload of only the changed notes. Changes from another app are rare, and
  a full reload already runs after each in-app action.

Accepted limits:

- A note renamed or moved outside the app loses the selection: the reload
  selects the first session, as before.
- An editor that saves an old copy after an in-app change still undoes it.
  See *Open a session in the default app*.
- A session folder changed in Preferences is watched from the next reload of
  the list. (Superseded 2026-11-27: the change reloads the list, and the
  reload moves the watch; see *A session folder change reloads the Sessions
  browser*.)
- Each reload reads every note on the main thread, as before (see *Nested
  session folders*). An editor that saves every few seconds reloads the list
  as often.
- Because of the flags that FSEvents carries over, an attribute change soon
  after an in-app write to the same note can still reload the list once.
- A save inside a package in the session folder (an app, or a document that
  is a folder) reloads the list, although the list shows no package. The
  path alone does not show which folder is a package.
- A change of folder while the view shows can leave the old folder's notes
  in the list until the next reload, because the `advisorConfigChanged`
  handler does not reload the list. This was so before the watch.
  (Superseded 2026-11-27, issue #159: see *A session folder change reloads
  the Sessions browser*.)

Verified: `SessionFolderWatchTests` cover the rules with set flags, and three
tests use the real file system. A note written by a child process is
reported; an earlier write by the test process, the live note and a
`.DS_Store` are not (`req_sessions_reload_on_disk`). After a change of
folder, the old folder is not reported. A batch that moves the watch to a
new folder is followed by reports from the new folder. With `IgnoreSelf`, the live-note
check, the content-change check or the path filter removed, a test failed.
A real-file-system test for an attribute change was dropped: its result
depended on the flags that FSEvents carried over.

Verified in the running dev build, with a scratch home folder
(`CFFIXED_USER_HOME`) and two notes. A temporary probe drew the Sessions
window to a PNG after each `advisorSessionsChanged`, because the agent's
permissions refused `screencapture`. A shell changed one note's name and
first line by a rename save (`sed -i`), and another note's name by a write in
place. One reload followed, and both rows, the detail title and the changed
transcript line showed the new text, with the selection kept. An `xattr` on
both notes gave no reload in 6 s, and a later content edit did.

## A session folder change reloads the Sessions browser (2026-11-27, issue #159)

Decision: when `advisorConfigChanged` gives a config that names a session
folder other than the folder of the list, the Sessions browser reloads the
list from the new folder, and the reload moves the folder watch there.
Before, the handler refreshed the tag library, the saved contexts, the
triggers and the folder tags, but not the list. So after a change in
Preferences, the list showed the old folder until something else reloaded
it, and the watch stayed on the old folder.

- **The folder of the last reload is the reference** (`ListedFolder`). Each
  reload records the folder that it lists (`list`), and the handler asks
  whether its config names another folder (`changes(to:)`). Both resolve the
  folder as `SessionArchive.directory` does
  (`SessionArchive.resolvedDirectory(for:)`). So the same folder by another
  path (a symlink, a trailing `/`) is not a change, and a Preferences edit
  that keeps the folder does not read every note again. Such an edit
  refreshes what it refreshed before.
- **The reload uses the handler's config.** `reload(_:)` takes a config. It
  lists and watches the folder that the config names, and reads the folder
  contexts and tags from it. Before, it read `config.json` again for the
  folder (`SessionArchive.directory`), and again for each folder's context
  and tags.
- **Each read keeps its rule.** The handler keeps `loadIfUsable()`, so a file
  that cannot be used leaves the browser as it is. A reload on appearance
  and on `advisorSessionsChanged` keeps the lenient `load()` (issue #137).
  The in-app actions and the writer use `SessionArchive.directory`, which
  reads `load()`, so the list shows the folder that they use. Rejected: the
  handler's rule for every reload, with the last folder kept for a file that
  cannot be used. The list could then show a folder other than the one that
  a rename, a filing or a new recording uses. For a usable file, the two
  reads give the same config.
- **The selection stays while its note is in the new list.** After **Move**,
  the selected note has a new URL, so the reload selects the first session,
  as after a folder rename outside the app.

Accepted limits:

- For a `config.json` that is not a JSON object, a reload on
  `advisorSessionsChanged` lists the default folder with an empty tag
  library, as before. The writer then uses the default folder too.
- A recording that continues across the change writes to the old folder, and
  the browser does not show that note. See *Choosable transcript folder*.
- For a file that cannot be used, a config change leaves the list as it is,
  as before (`loadIfUsable`). Preferences cannot change the folder then, but
  a hand edit can, and **Reload** posts the change. Until the next reload (an
  in-app action, a change on disk, or the next time the window shows), the
  list can show a folder other than the one that `load()` gives to the
  in-app actions.
- The view state stays across the change: the search text, and the set of
  collapsed folders, which is keyed by folder path. So a folder of the new
  session folder that has the path of a folder collapsed in the old one
  shows collapsed.

Verified: `aConfigNamesItsSessionFolderResolved` and
`aConfigChangeReloadsTheListOnlyForAnotherFolder` cover the comparison. A
symlink and a trailing `/` give the same folder, another folder does not,
and a config before any reload counts as a change. With the comparison
inverted, the second test failed.
In the running dev build, with a scratch home folder (`CFFIXED_USER_HOME`), a
temporary probe changed the folder as the Preferences window does (a save of
`sessionDir`, then `advisorConfigChanged`). It wrote notes from a child
process, logged each reload, and drew the Sessions window to a PNG after each
step. The drawn list, selection and detail agreed with the log:

1. A change to a second folder (**Leave Them**) listed only that folder's
   note, and selected it.
2. A config change that kept the folder did not reload the list.
3. A write in the old folder did not reload the list. A write in the new
   folder did.
4. A **Move** (`SessionArchive.move`) to a third folder, and the change to
   it, listed the moved notes at their new paths, and selected the first.
5. A write in the folder that the notes left did not reload the list. A
   write in the third folder did.

## A crash status is not replaced by its results (2026-11-30, issue #150)

Decision: after a sidecar crash or a failed spawn, two results of the crash
no longer replace the crash status, until the next spawn or a stop:

- **A write that fails after the crash.** `send` writes each frame on
  `writeQueue`, so a frame queued before the crash can be written to the dead
  sidecar after the manager handled the crash. That write failed, and
  "sidecar write failed: …" replaced "restarting (n/5)…". The generation
  check did not stop it, because the generation changes at a spawn and at a
  stop, not at a crash. The report now also needs `process != nil`, so a
  write failure shows only until the manager handles the crash. This was
  seen in a test (#149). By the same code, it could replace "restart attempts
  exhausted" and stay, but that case was not seen.
- **A message dropped while no sidecar runs.** Each spoken line goes to
  `sendUtterance`, so the first line after a crash replaced the crash status
  with "sidecar not running — message dropped". The status line hides that
  text, because it has none of the words that `shouldShowStatus` looks for.
  So the first spoken line after a crash removed the status line, and after
  the last restart the user lost "stop and start listening again". Found in
  the review of the first fix. `downAfterFailure` is true from a crash or a
  failed spawn until the next spawn or a stop, and `send` then drops the
  message without a status.

Reason: the crash status says why no sidecar runs and, after the last
restart, what to do. A write failure or a dropped message after a crash is a
result of the crash, and adds nothing to it.

Rejected: adding "— message dropped" to the crash status. The status line
has one line, so the note is cut off after a long status, such as the one
after the last restart. And each spoken line adds it, so it shows even when
the user sent nothing.

Accepted limits:

- A question, a right-click action or a summary that is not sent gives no
  visible sign, with or without a crash: the Ask box clears, and the status
  line hides "message dropped". After a crash, the crash status at least
  shows that no sidecar runs. This is as before. (Superseded 2026-11-30: see
  *A request sent while no sidecar runs fails visibly*.)
- Other code that sets the status, such as capture recovery and the session
  writer, can still replace the crash status. A dropped message does not
  bring it back.
- A write that fails after the sidecar exits, but before the manager handles
  the exit, shows for a moment. The crash status then replaces it.
- After a successful restart, the status line still shows the crash status
  until another status replaces it, as before.

Verified: in `SidecarAuthenticationTests`, a test holds the write queue
across a crash. Before the fix, the status became "sidecar write failed: The
file couldn’t be saved.", and after it the restart status stays. Two tests
send a line after a crash, in the restart window and after the last restart.
Before the fix, each status became "sidecar not running — message dropped".
Two more tests keep the other side: a write failure shows while the sidecar
runs, and a message dropped before the first start or after a stop sets the
old status. A mutation that drops every write failure, one that removes the
flag check, and one that keeps the flag after a stop each failed a test. Not
seen in the running app: the faults need a crash with frames in the queue,
or a line spoken after a crash.

## Resume starts a sidecar that is down (2026-11-30, issue #160)

Decision: Resume on a stopped session starts the sidecar again when none
runs. `resumeRecording` calls `SidecarManager.restartIfDown`. That method
acts only when no sidecar runs and a session is live (`lastSessionId`). It
resets the restart budget, then calls `restart`, which sends the lanes, the
auto setting and `session_start` again, as a backoff restart does.

Reason: when the restart attempts were spent, the status line said "stop and
start listening again". Before, Resume started only the audio, into the same
session. No code path started the sidecar again, except a new session from
the idle state and a relaunch. So the session continued with no cards, and
questions were lost. A Resume that starts the sidecar keeps the session, its
note and its transcript.

Details:

- The budget is fresh, because the user asked for the restart. A sidecar
  that crashes again after Resume gets five more attempts.
- In the backoff after a crash, Resume starts the sidecar at once. The spawn
  changes the generation, so the restart that the backoff scheduled does
  nothing.
- While a sidecar runs, Resume does not touch it.
- The status now says "press Stop, then Resume". It names the two
  controls, because in the stopped state the button says Resume, not Listen.

Rejected: a change of the status text only, to name a step that works, such
as closing the window and starting a new session. The user would lose the
session.

Accepted limits:

- The new sidecar knows only the conversation after the restart, as after a
  backoff restart. Utterances are not sent again (see *SidecarManager*), and
  notes were not sent again either. (Since #162 the restart sends the notes:
  see *A restarted sidecar gets the session's notes*.)
- The status line keeps "restart attempts exhausted" until another status
  replaces it. When the audio starts, the recorder sets its own status.

Verified: in `SidecarAuthenticationTests`, a test spends the budget in a
crash loop, calls `restartIfDown`, and checks that a new child gets the lanes,
the auto setting and `session_start` with the same session id and context.
It then crashes that child and checks for "restarting (1/5)". A second test
checks that the call starts no sidecar while one runs, before a session, or
after a stop. Three mutations each failed a test: no budget reset, no check
for a live session, and no check for a running sidecar. In the running app,
the user stopped the sidecar six times in a minute (`pkill -P` on the app's
`dist/main.js` child), then pressed Stop and Resume. A new sidecar started,
and a question got its card.

## A request sent while no sidecar runs fails visibly (2026-11-30, issue #161)

Decision: a question, a right-click action or a new summary that `send`
cannot send, because no sidecar runs, opens a failed card at once.
`awaitCard` opens the same card as `failAwaitedCards` (`openFailedCard`): the
request's kind, its title (the question, the selected text or "Summary"),
its trigger line, the state "failed" and the body "failed: sidecar not
running". A re-summarise opens no card, so `sendSummariseLive` fails the
summary card, as the sidecar does for a re-summarise that cannot run. The
card keeps the summary, with the line "*Couldn't update the summary: sidecar
not running*".

Reason: no sidecar runs in the backoff after a crash (1 to 8 s), after a
failed spawn, after the restart attempts are spent, and after a stop. Before,
a request sent then was lost with no sign. The Ask box cleared. `send` set
"sidecar not running — message dropped", which the status line hides, and
after a crash it set no status (#150). The guide already said that a question
that cannot start shows as a failed card with the reason. A failed card
shows the question, so the user can send it again. It needs no status text,
so the crash status stays.

Details:

- The reason names the sidecar, as the other reasons do ("sidecar crashed
  (n)", "sidecar stopped"). It does not repeat the crash status: the status
  line says why no sidecar runs and what to do.
- `sendQuery` and `sendAction` still return nil, and `sendSummariseLive`
  false, when the message was not sent. No view reads the result now.
  Summarise follows `AppServices.summaryInFlight` (#144), and a failed card
  neither awaits nor researches, so Summarise is on again at once.
- The Ask box still clears at the send, because the failed card holds the
  question. A follow-up typed into a card is not sent, and its text stays in
  the box (#124). That path is unchanged.
- With no crash before it, `send` still sets "sidecar not running — message
  dropped". The status line hides it, as before.

Rejected: a status text that the status line shows, for example "message
dropped" with one of the words that `shouldShowStatus` looks for. It would
replace the crash status, which #150 keeps. It would also not say which
request was lost, and the next status would replace it.

Rejected: the question stays in the Ask box, as a follow-up stays in its
card. The Ask box closes at the send, and the guide says that a question
that cannot start shows as a failed card.

Accepted limits:

- A failed card is not sent again when a sidecar runs again. The user sends
  the request again.
- The Sessions browser's requests on a saved session are not part of this
  change. They report a sidecar that is down in that window.

Verified: in `SidecarAuthenticationTests`, four tests crash the child and
keep the sidecar down, in the backoff or after the last restart. They send a
question, a right-click action, a new summary and a re-summarise. Before the
fix, the first three opened no card, and the re-summarise left the summary
card as it was. After it, each one shows its failed card with the reason, no
request awaits a card, the action's card is under its line, and the crash
status stays. Not seen in the running app: the fault needs a request sent in
the seconds after a crash, or after the last restart.

## A restarted sidecar gets the session's notes (2026-11-30, issue #162)

Decision: when the sidecar restarts during a session, `restart` sends the
notes that the session shows, after `session_start`, in the order that the
user added them. This applies to a backoff restart after a crash or a failed
spawn, and to Resume (`restartIfDown`). The manager reads the notes from
`TranscriptStore.notes` at the restart.

Reason: a note is context that the user typed on purpose, and a restarted
sidecar starts with an empty transcript. Before, the notes typed before Listen
reached the sidecar only when the spawn at Listen worked. When that spawn
failed, `sendSessionStart` returned before it sent the notes, and the restart
sent `session_start` with no notes. So no agent read them. A crash later in
the session lost the notes that the old sidecar had read in the same way, and
a note added while no sidecar ran was dropped.

Details:

- **Which notes.** The notes in the store: the ones typed before Listen
  (`beginSession` keeps them), and the ones added during the session. `send`
  drops a note that is added while no sidecar runs, but the store keeps it,
  so the next sidecar gets it.
- **A deleted note is not sent again.** A delete
  (`TranscriptStore.dismissNote`) removes the note from the store only. The
  protocol has no delete message, so the old sidecar keeps the note (see
  *Editorial notes injected into the transcript*). A restarted sidecar starts
  empty, so it gets only the notes that are still in the store. Listen does
  the same with a note deleted before Listen, because `beginSession` returns
  the notes in the store.
- **When.** Only while a session is live (`lastSessionId`). The Stop button
  keeps the session live, so a restart while stopped sends the notes.
  `sendSessionEnd` (at the window close) and `stop()` (at quit) clear the
  session, so a restart after them sends no `session_start` and no notes.
  The window shows its notes until the close clears the store. A new session
  start replaces the session, and the store then holds the notes typed
  before that Listen.
- Each note keeps its id, text and time. Utterances are still not sent again
  (see *SidecarManager*).

Rejected:

- A copy of the notes in the manager, as it keeps `lastSessionContext` (the
  direction in the issue). The store already holds the session's notes in the
  order that the user added them, with the deletes applied. A copy needs a
  call from the view at each delete, so that it stays the same as the store.
  The manager keeps the context because only the view's draft holds it.
- Send a deleted note again, so that the new sidecar has the same notes as the
  old one. The new sidecar does not have the old one's utterances either, and
  the user took the note out of the session.

Accepted limits:

- Each replayed note schedules a classify on the new sidecar, as a note sent
  at Listen does. The new sidecar has no record of the subjects that the old
  one researched, so a note can start an automatic card again, for a subject
  that already has a card.
- Before Listen no session is live, so a restart sends no notes. A question
  asked before Listen, after such a restart, does not read the notes typed
  before it. Listen sends them.

Verified: four tests in `SidecarAuthenticationTests`
(`req_notes_after_restart_*`, tag `#notes-after-restart`). A spawn at Listen
fails once, and the restarted child gets `session_start` and then the note
typed before Listen. A crash later in the session: the restarted child gets
the note typed before Listen and the note added during the session, in
order. A note added in the backoff reaches the child that Resume starts, and
a deleted note does not. After the session end, a restart sends no notes.
Before the fix, the first three failed. A mutation that sends the notes
outside the check for a live session failed the fourth. Not seen in the
running app: the faults need a failed spawn or a crash with notes in the
session.

## The composer field binds no selection (2026-12-02, issue #164)

Decision: the Ask and Note popovers' field (`ComposerForm`) has no
`selection:` binding. It puts the caret at the end of the draft once, when it
takes the focus, through AppKit (`ComposerCaret.moveToEnd`), on the field
editor of the popover's window.

Reason: SwiftUI puts a bound selection back into the field each time the view
updates. The recording window updates on each store change, and its toolbar
holds the popovers, so the field updated while the user typed. When the
binding's selection lagged the typing, the update moved the caret. The user
saw it when a line was copied into the transcript body: that update is the
largest, so the lag is longest. The binding was there only to put the caret
at the end on opening (issue #104): focusing a field selects all of it, and
the first key typed would replace a draft kept from a click away.

Rejected:

- Keep the binding and stop the recording window's updates from reaching the
  popover. The toolbar reads the store, and the popovers' closures make each
  update a new view, so any later change could bring the fault back.

Related: issue #163 (the transcript goes blank on long transcripts) has the
same trigger, the update when a line is copied into the body, which rebuilds
and re-sorts the whole feed. This change does not fix it: see *Each
paragraph is its own lazy row (2026-12-03, issue #163)*.

Verified: two tests in `ComposerCaretTests`. Not seen in the running app: the
fault needs a recording and typing at the moment a line is copied.

## Preferences shows the settings in use for a file it cannot save (2026-12-03, issue #153)

Decision: for a `config.json` that the strict decode refuses,
`PreferencesFile.reload` takes the file's settings from the lenient read
(`AdvisorConfig.loadNamingSkipped`, the read behind `load()`), and the window
shows them, locked. The notice names each setting whose value does not
decode: a key, or `triggers.question` for a trigger flag. A change that the
window could not write is kept over those settings, as over a usable file.
An edit of a folder's tags in the Sessions browser keeps the folder's tags
that the library does not hold (issue #152, closed into #153).

Reason: since issue #137 the readers (the session folder, the recorder, the
appearance at launch) take each key that decodes, but the window kept what it
showed for such a file: the defaults at its first open, or an older copy. With
`sessionDir` set and `tags` of the wrong type, a recording went to the file's
folder while Preferences showed the default folder. Nothing named the bad
key, because the lenient decode drops each failure. The names come from the
same decode, so they cost no second read, and `load()`, which runs at each
`SessionArchive.directory` read, logs nothing.

The window still takes no edits for such a file: a save of the shown copy
would write the defaults in place of the bad values, which the entry *A file
that the `AdvisorConfig` decode refuses* rules out.

Rejected:

- A log line for the bad key. The notice is where the user looks when the
  window is locked, and a line per `load()` would flood the log.

Limits: the windows that reload on `advisorConfigChanged` with
`loadIfUsable` (the appearance, the recording window, the Sessions browser)
still keep what they show for such a file, so they can differ from
Preferences until the app reopens them. A recording that starts in a folder
still filters the folder's tags by the library (`FolderRecordingDefaults`),
so its note does not carry a hidden tag. For a file that the sidecar reads in
another way (a trailing comma), the notice names no setting, and the agents
use their defaults, as before.

Verified: `preferencesFileShowsTheSettingsInUseForAFileWithABadValue`,
`preferencesFileReloadReplacesAnOlderCopyWhenTheFileBreaks`,
`loadNamesTheSettingsThatKeepTheirDefault` and
`folderTagsAfterEditKeepTheTagsThatTheLibraryDoesNotHold`.

## Each paragraph is its own lazy row (2026-12-03, issue #163)

Decision: the recording window's lazy stack shows each transcript paragraph
as its own row (`Feed.filtered`), with the id of its first line. It no longer
merges the paragraphs between two cards into one run (`Feed.grouped`). A row
that follows a transcript row closes the gap above it to the gap between the
paragraphs of a run (`Feed.continuingTranscript`), so the page looks as
before. The Sessions detail keeps `Feed.grouped`: its stack is not lazy.

Reason: all the transcript between two cards was one row. With few cards,
most of a session was one row of hundreds of text views. When a line was
copied into the body, that row changed, and the lazy stack removed it and did
not put it back until the next update. So the transcript went blank for
seconds. A probe in the dev build appended a line every 2.5 s to 600 short
paragraphs. Before the change, the row's text views went to none after a
line, and the window drew no transcript for up to 4.3 s (rendered from the
window's layer every 50 ms). The blank was not a stall: the main thread
answered again within 1.0 s each time, and `advisor.log` (27 November to 3
December) has no watchdog stall near a recording. After the change, no frame
was blank in ten runs, with and without cards and at 3,000 paragraphs, only
the visible paragraphs had text views (15 or fewer, not 600), and the main
thread answered within 38 ms.

Rejected:

- Split a long paragraph into rows. A paragraph is a run of lines with no
  pause over 2 s, and the real sessions in the log have none over 500
  characters. The probe's paragraphs of 100 unbroken lines next to a card
  still blank when a new paragraph starts: for 250 to 300 ms in four runs,
  and for 2.4 s in one. Before the change, one run of that case blanked for
  250 ms.
- A plain `VStack`. It lays out the whole session on each line.

Verified: three tests in `FeedTests`, and the probe above, which was removed
before the commit. Not seen in a real recording.

## The research warm-up holds its lane (2026-12-04, issue #168)

Decision: at a session start, the warm-up of a research lane holds the lane
as a card does (`AutoPipeline.warmUp`). A card that comes after the warm-up
ends takes the warmed lane, as before. A card that comes while the warm-up
runs takes another lane, or waits in the research queue. The end of the
warm-up, with an answer or an error, releases the lane and dispatches the
queue.

Reason: the warm-up did not mark lane 0 busy, so the first card could take
lane 0 while the warm-up ran. The card's task then waited behind the
warm-up's turn in the same Claude CLI. A cancel of that card interrupted the
CLI's current turn, which was the warm-up's turn. The app showed the card as
cancelled, but the card's turn ran to its end: it sent its model requests and
held the lane. No card showed a wrong answer, because the bundled CLI ends an
interrupted turn with a `result` (`agent.interrupt.sdk.test.ts`). Codex did
not have the fault: its `interrupt()` discards the queued card with the
active turn (*Codex session ordering*). There, the change keeps the two
providers alike.

```mermaid
sequenceDiagram
  participant S as Sidecar
  participant L0 as research0 CLI
  participant L1 as research1 CLI
  Note over S,L1: Before: the card waits behind the warm-up
  S->>L0: warm-up turn
  S->>L0: card turn (queued in the CLI)
  S->>L0: cancel: interrupt()
  L0-->>S: warm-up turn ends (error_during_execution)
  L0-->>S: card turn runs to its end
  Note over S,L1: After: the warm-up holds research0
  S->>L0: warm-up turn (research0 busy)
  S->>L1: card turn
  S->>L1: cancel: interrupt()
  L1-->>S: card turn ends (error_during_execution)
  L0-->>S: warm-up ends: release research0, drain the queue
```

Rejected:

- Keep lane 0 free, and interrupt the card's turn again when it starts. It
  changes `AgentSession`, which must then know which turn belongs to which
  card, and the card's turn still starts after the cancel.
- Hold the lane, with no drain at the end of the warm-up. A card that waits
  for that lane then waits for the next drain: the end of another card, the
  next classify pass, or a change to the number of lanes. The spec finds this
  (`queueOnlyWhenLanesBusy`).

Cost: only a card that comes while the warm-up runs. It no longer uses the
warm-up's CLI. With more than one lane (3 by default), it starts a cold CLI
on another lane (5–10 s). With one lane, it waits for the end of the
warm-up, as it waited behind the warm-up's turn before. If a Claude warm-up
times out (15 s), that waiting card also pays a cold start. The drain starts
it at the timeout, while the timed-out task is still at the head of the
session's queue, so its `run()` recycles the session (issue #46). Before this
change, the card ran in the same CLI when the interrupted turn ended. The
first card comes only after a line, the 1.5 s pause and a classify pass.

Verified: `noCardBehindWarmUp` in `AutoPipeline.qnt` failed on a model of the
old code, and `queueOnlyWhenLanesBusy` failed on a model with no drain. Four
unit tests in `autoPipeline.test.ts` cover the change. The AutoPipeline
replay failed on each trace before the change. With the drain removed, the
replay and one unit test failed. A script, not in the repo, ran the real
`LanePool`, `AutoPipeline`, `AgentSession` and `handleCancel` on the bundled
CLI against the fake Messages API (`fakeModel.ts`), with two lanes. With the
old warm-up, the card ran on research0, the cancel interrupted the warm-up's
request, and the card sent its own request after the cancel. With the
change, the card ran on research1, and the cancel interrupted the card's own
request. With one lane and a warm-up that timed out, the waiting card
recycled the session, as *Cost* says.

## A stream frame does not reopen a card that Stop and Close cancelled (2026-12-08, issue #171)

Decision: `Card.cancel()` sets `cancelledLocally`. Until a terminal frame
(`done`, `failed` or `cancelled`) clears it, `Card.apply` ignores a `pending`
or `streaming` frame. An answer that arrives after the cancel is kept, as
before.

Reason: Stop and Close (`stopAgents`) marks each card that researches as
cancelled at once, and sends a cancel. A `pending` or `streaming` frame that
the sidecar sent before the cancel arrived went through the default case of
`Card.apply`, so the card showed as researching again until the sidecar's
`cancelled` frame came. A blind review of the Quint specs found it (#171).
`handleCancel` always sends a `cancelled` frame, and only Stop and Close calls
`cancel()`, at the close, so no follow-up or re-summarise starts on the card
before the mark clears.

Rejected: ignore every non-terminal frame for a card that does not research.
That would also hide a sidecar that streams after its terminal frame
(`CardFramesNoThrottleCancel`), and Skip, which only sends the cancel, has no
local state to protect.

Verified: `localCancelStands` in `quint/CardFrames.qnt` failed on the old
`applyFrame`, and the counterexample instance `CardFramesStreamAfterCancel`
keeps that failure. `req_close_cancel_stands` and
`aStreamFrameAfterStopAndCloseKeepsTheAnswer` (`CardSettledTests.swift`)
failed on the old `Card.apply`.

## Sessions and recordings have an outline (2026-12-16, issue #176)

Changed on 2026-12-20: it is now a list of cards and notes, called **Cards**
(see *The outline is a list of cards*). The decisions below on the sidebar, the
popover and the jump still hold. Those on transcript points and paragraph ids
do not.

Decision: the Sessions detail has an outline in a trailing sidebar (SwiftUI's
`.inspector`). `SessionOutline.entries(for:)` builds it from the feed items
that the page shows, and a click scrolls to the row of the entry. It shows by
default, and the `showSessionOutline` user default keeps the choice.

Decisions inside it:

- **Built from the displayed items**, not from the note. So each entry has a
  row to scroll to, **Hide Transcript** also applies to the outline, and a card
  in flight is listed.
- **Transcript points.** A saved session of 738 lines had 7 cards, so cards
  alone leave long parts with no entry. The outline adds the first timed
  paragraph of each stretch of transcript, then the next one in that stretch
  that starts five minutes or more after the last point. A card, a note or a
  heading ends a stretch. At first they did not (changed 2026-12-18, issue
  #178): the transcript between two cards could have no entry, and a session
  of less than five minutes showed one line and then only cards. No model
  writes topic titles: the entry shows the paragraph's first words.
- **Paragraph views have an id with a prefix** (`FeedParagraph.scrollId`),
  because the bare id is a number that a tag's name can equal.
- **A popover in a narrow window.** At the window's minimum of 860 pt, the
  three columns did not fit and the window clipped its edges. So below 1120 pt
  the outline button opens the outline in a popover. Rejected: a larger minimum
  width while the outline shows. It widened the window off the screen's right
  edge, and needed a special case for a small screen, full screen, a tiled
  window and a saved frame.
- **Only the outline button changes the choice.** When the window narrows,
  SwiftUI closes the sidebar itself and writes that to its binding, which
  stored the outline as hidden. So the binding ignores writes, and a drag
  cannot close the sidebar. Accepted: if the window goes narrow in one step
  (not a drag) with the sidebar open, the page scrolls by about 1,000 pt.
- **Titles as the page shows them.** A note's first line loses its Markdown
  markers. A card's title stays as it is, because the card shows it as plain
  text.

**The recording window** shows the same outline beside its feed, with its own
stored choice (`showRecordingOutline`). It is a fixed column in an `HStack`, not
an `.inspector`: the toolbar is part of the window's content, and the feed keeps
a readable column at the window's smallest width, so it needs no popover.

- **A jump stops the follow** (`TranscriptAutoScroll.jumped`), or the next line
  pulls the view off the entry. The geometry alone does not show a jump: the
  lazy stack corrects its estimated height in the same report, which reads as a
  layout change. The follow starts again when the user scrolls to the bottom.
- **A jump holds the follow off until the next user scroll** (`readsEntry`). A
  move down to the bottom starts the follow. But a jump to an entry on the last
  page also moves there, and so do a resize and a correction of the lazy stack's
  height after a new line. SwiftUI's scroll phase ends the hold: a probe saw a
  phase for a wheel, a drag of the scrollbar and the page keys, and none for
  `proxy.scrollTo`. Rejected: to start the follow only during a scroll phase. A
  text selection that scrolls the feed has no phase, so the follow stayed off at
  the bottom. Accepted: directly after a jump, such a selection does not start
  the follow, but a wheel notch does.
- **The outline button keeps a following feed at the bottom.** In a narrow
  window the text wraps again, and the newest lines went 242 pt below the view.
  A feed that does not follow needs nothing: the line at the top stayed in place
  in the probe.
- **Entries name the rows of the lazy stack**, which cannot find a view inside a
  row that it has not made.
- **The jump scrolls twice**, the second time after the layout, because the
  first one uses estimated heights.

The outline itself is a pure function, so it has no Quint spec. The jump is in
`quint/TranscriptAutoScroll.qnt`: `jumpStaysOnEntry` failed without the stop,
and the counterexample instance `TranscriptAutoScrollNoJumpStop` keeps that
failure. `entryKeepsOff` states the hold, and
`TranscriptAutoScrollNoEntryHold` keeps its failure. The replay failed on the code
before each of the two fixes.

Verified: `SessionOutlineTests`, and a probe in the dev build, which was
removed before the commit. It clicked entries, **Hide Transcript** and the
outline button in a wide and a narrow window, and read the scroll offsets and
the rendered views. With both side columns at their widest, the columns fit in
1120 pt.
In the recording window, probes made jumps in feeds of 271 to 361 lines with
tall cards. Each landed on its entry, or at the bottom for an entry on the last
page, and new lines did not move the entry away. A wheel scroll to the bottom
started the follow again, and so did a text selection that scrolled there. Not
seen in a real recording.

## Standard questions in the Ask popover (2026-12-16, issue #173)

The Ask popover has a **Standard questions** menu, in both windows. A choice
asks the question at once. The list (`standardQuestions: [StandardQuestion]`) is
in `config.json` and is App-side only: the sidecar receives only the question.
`StandardQuestions` holds the built-in list and the pure list operations.

- **At once, not into the field.** A standard question is for a quick ask. The
  typed draft stays, also when the user stops the question on a saved session.
- **A missing key gives the built-in questions, and an empty list stays empty.**
  So a user who deletes every question does not get them back, and the menu is
  hidden.
- **The agents now see times.** "What did I miss in the last 2 minutes?" had no
  answer, because the prompts held no times. Each line in a lane's delta and
  recap now starts with its local date and time (`clockTime`), and an Ask gives the time
  now (`liveQuestionTask`). The classifier's window has no times, as before.
- **The task states the rule for a time span.** With the times alone, the model
  listed the older lines too in 4 of 4 runs. With the rule, it gave only the
  lines of the last 2 minutes in each run (Claude, the default model, a
  conversation of five lines).
  The rule is only for a question about the conversation, so "in the last year"
  still goes to the web. It names the start and the end of the span, for "the
  first 10 minutes". Other lines and notes stay usable as background, such as a
  note that corrects a misheard name.
- **After Stop or a silence**, the last minutes before an Ask can hold no line.
  The agent then measures them back from the last line, and says so.
- **A saved session measures from its spoken lines.** Its Ask
  (`documentQuestionTask`) has the same rule. The conversation starts at the
  first spoken line and ends at the last one. The other times in a note mislead:
  a follow-up has a later time, and the frontmatter is in UTC.
- **Preferences is 540 pt wide.** At 480 pt, the eighth tab went into an overflow
  menu.

`quint/Transcript.qnt` leaves out the time and the framing of an entry, so the
spec did not change. Its replay compares the new framing.

Verified: `StandardQuestionsTests`, the `#ask-times` tests, the model runs above
through the built sidecar, and a probe that opened the menu of `ComposerForm`
and chose a question. The probe was removed before the commit. Channing checked
it in the running app.

## Effort applies to Codex (2026-12-16)

Decision: the Effort picker works for Codex. `codexThreadOptions` passes the
level as `modelReasoningEffort`, and the label of Default and the caption come
from the chosen provider (`AgentProvider` in `Preferences.swift`). This
replaces "Claude only" in *Effort preference*.

Reason: with Codex selected, the picker showed "Default (your Claude Code
setting)", and no level had an effect: each card ran at the
`model_reasoning_effort` of `~/.codex/config.toml`.

Both providers offer low, medium, high, xhigh and max, so `effort` in
`config.json` keeps one list, and a change of provider keeps the level. Codex
also has `ultra` and `persistent`, which only some models support, so the
picker leaves them out.

The Claude CLI lowers a level that the model lacks, but the Codex CLI sends it
unchanged. In the catalogue of CLI 0.166.0, only `gpt-5.5` lacks a level that
the picker offers (max). `codex.sdk.test.ts` checks against the real CLI that
Default inherits the config, that each level replaces it, and that an
unsupported level is not lowered. How the service answers such a level is not
verified: a ChatGPT login refuses `gpt-5.5` at every level.

## A live card has a stable id and each turn has its own run id (2026-12-18)

An answer can finish while Skip travels to the sidecar. The user can then
send a follow-up before the app receives the cancellation. With one id for
both turns the old cancellation unlocked the reply field, so a second reply
could overwrite the first. It could also clear the local cancellation from
Stop and Close and let an in-flight update restart the spinner.

The first run uses the id of the opening `card`. For a follow-up,
`SidecarManager.submitReply` checks the current card again and sends a fresh
UUID in `card_reply.cardId`. For a repeat of the live summary the same fresh
UUID goes in both `summarise_live.id` and `cardId`. A first summary omits
`cardId` and still awaits a new card. The sidecar already treats these ids
as opaque and echoes the run id in `card_update.id`.

After a successful send the app remembers the new run id, including after
completion. It routes updates and sends Skip, Delete and close cancellations
by that id. An old acknowledgement cannot affect the new run. This lets the
user follow up immediately without waiting for a Skip acknowledgement.
The feed keeps its original card id and the saved note format is unchanged.

`SessionFlowNoReplyId` reproduces the old design. `SessionFlow` now allows
the late delivery in normal runs. The `#card-run` tests exercise the app and
sidecar ends of the protocol separately, including the summary case outside
the model (F14d, F14e). See [the verification choices](quint/README.md#choose-the-method)
for the distinction between this protocol and single-caller timing rules.

## The outline is a list of cards (2026-12-20, issue #178)

Decision: the outline lists only the cards and the user's notes, in page order,
and its name is **Cards**. `SessionCards.entries(for:)` builds it, and
`SessionCardsView` shows it.

- **Why.** The outline also listed points in the transcript, titled by the first
  words of a paragraph. These can be filler, and do not always say what was
  discussed. The title of a card does.
- **Notes stay**, because the user wrote them to mark something, and the page
  shows them like cards.
- **No headings.** The summary card is an entry itself, so its heading would
  repeat it.
- **Accepted:** a long stretch with no card has no entry. A session of 738 lines
  had 7 cards. The user can add a note to mark a place.
- **The stored choices keep their keys** (`showSessionOutline`,
  `showRecordingOutline`), so a list that the user hid stays hidden.
- **Rejected: topics from a model as titles for the transcript entries.** They
  need a model request, a place in the note and a rule for late answers. The
  card titles need none of these.
- **Method.** The list is a pure function of the feed items, so
  `SessionCardsTests` is enough. The rule for a jump did not change.

## Six Quint specs give way to direct tests (2026-12-20)

Decision: a Quint spec stays only while its traces are replayed on the code.
Six specs are retired: TranscriptAutoScroll, AgentSession, CodexSession,
MainThreadWatchdog, SessionFolderWatch and SessionFlow. Fourteen specs
stay, each with a replay. The older sections of this document name the
retired specs as they were at the time.

- **Why.** A review of 17 days of Quint (2026-12-03 to 2026-12-20) found six
  faults that the commits credit to the specs, five of them in the first two
  days. After that the cost rose and the yield did not: `quint/` had 19,030
  lines beside 21,632 lines of production code, and a CI run took about 40
  minutes, of which the tests took less than 3.
- **No replay, no spec.** Nothing tied AgentSession, CodexSession,
  MainThreadWatchdog, SessionFolderWatch and SessionFlow to the code. A
  change to the code could make one false, and no check failed.
- **One caller needs no model.** One view supplies every event of
  TranscriptAutoScroll on the main actor. A Swift test now visits every state
  that the spec's events reach, which the random runs only sampled.
- **Method.** For each spec, each invariant, scenario and counterexample was
  mapped to a test on the real code, a fault trial showed that the test
  fails, and the missing tests were added. The table *Retired specs* in
  [quint/README.md](quint/README.md) has the tests, the trials and the
  coverage that was lost.
- **Accepted:** no check covers the lock of `MainThreadWatchdog`, the two
  reloads of `SessionsView` that the folder watch depends on, or random
  orders across the app and the sidecar.
- **The Quint checks run only after a change in `quint/`.** The seed is
  fixed, so the result of `check.sh` and the traces depend only on the specs,
  the scripts, the settings and the tools. CI keeps both results in a cache
  with a key from those files, and the commit check keeps a stamp
  (`quint/if-changed.sh`). The nightly replay still draws new traces.
- **Counterexample and liveness instances need a named risk.** The 18
  instances of #170 found no fault. A fault trial on the real code shows the
  same thing for less.
- **`SessionFolderWatch.receive` is internal**, not private, so that two
  tests can check when its report runs.

## A session for any Chat Completions endpoint (2026-12-31, issue #177)

Decision: a third backend, `GenericAgentSession` (`generic.ts`), is Advisor's
own small harness. It speaks the OpenAI-compatible Chat Completions API
through a port, `ChatFn`, whose HTTP adapter is `chatCompletions.ts`. The next
two sections have its tools and its settings.

- **Only a complete turn enters the conversation.** The endpoint keeps no
  state, so the session sends the whole conversation with each request. A turn
  that fails, times out or is stopped drops the conversation, as on Codex. The
  next turn starts a new one with the recap, and a cancel reports
  `contextLost`.
- **The conversation has a limit** of 120,000 characters (`CONVERSATION_CHARS`),
  because its cost grows with each turn. A turn that would pass the limit
  starts a new conversation with the recap. The endpoint can have a lower
  limit: when it refuses a warm turn with HTTP 400 or 413, the session asks
  once more in a new conversation. The recap itself has no limit here.
- **The classifier does not think** (`reasoning_effort: "none"`), because each
  trigger waits for it. An endpoint that refuses the parameter is asked again
  without it.
- **No redirects.** One would send the transcript to an address that the user
  did not enter.
- **An incomplete answer is an error**: a stream that ends early, or an answer
  that reaches the server's length limit.
- **Evidence.** The classifier code ran on Qwen4-35B-A3B-8bit, on a local
  server, with the test fragments and invented lines at the eager sensitivity.
  Each of 500 passes gave valid JSON. With thinking off, the median pass took
  0.37 s, and 0.56 s beside three other generations. Claude took 1.35 s. Qwen
  found each topic that Claude found, and usually added one card that web
  research cannot answer. A replay of one real session, a news segment of 23
  passes, 5 runs each, gave 3 cards in each Claude run. Qwen gave 5 to 12 at
  eager and 2 to 6 at balanced, and up to 19 with low thinking. The prompt did
  not change: one session is too little evidence.
- **Accepted:** a server that cuts a long prompt without an error can lose the
  system prompt. The session cannot see that.
- **Method.** One session runs one task at a time, so direct tests are enough,
  as for the two other backends (*Six Quint specs give way to direct tests*).
  `generic.test.ts` plays every order of 6 events with 3 tasks at most. The
  `ClassifierSession` spec needs no change: it already covers a conversation
  that ends with a failed turn, or between passes.

## Tools of the Chat Completions session (2026-12-31, issue #177)

Decision: a card lane of `GenericAgentSession` gets web search and Advisor's
read-only file tools (`genericTools.ts`), and nothing else: no shell, no page
fetch and no connector. The classifier gets none.

- **Offered only when on.** `WebSearch` is offered while the user turns web
  search on, and Read, Grep and Glob while a folder is readable. A call for
  any other name is refused. Each task starts with a note that names the tools
  and the readable folders, because the shared system prompt names tools that
  this session does not have.
- **File tools: two layers, as for the other backends.** `toolDecision` judges
  each call (`localFiles.ts`, as for Codex). Each call also runs in a process
  of its own under a Seatbelt profile (`fileProcess.ts`). The profile refuses
  the home folder except the readable folders and the process's own modules,
  refuses each credential store last, and refuses every write and the network.
  The process gets an empty environment, because the sidecar's can hold an API
  key. Without Seatbelt the tools fail closed.
- **One process for each call**, not a server as for Codex. A process takes
  about 50 ms. A cancel, or a limit of 30 s, kills it, so a regular expression
  that never ends stops there, and the readable folders are always those of
  the call.
- **Web search is Exa's hosted MCP server**, behind the port `SearchFn`
  (`exa.ts`), as one JSON-RPC request over HTTP. It answers without a key at a
  low rate, and takes a key as the header `x-api-key`. So one adapter covers
  both, and the plan's second one, for the Exa API, is not needed. A limit
  comes as HTTP 429, or as HTTP 200 with `ai.exa/rateLimited`. The tool result
  then tells the model to say so on the card. The limit itself was not seen:
  the flag comes from the source of `pi-web-access` 0.49.0.
- **Calls run one after the other.** So one session still has one thing in
  progress, and `generic.test.ts` can play every order of 6 events, with the
  tool calls and their results. It needs no Quint spec. Parallel calls would
  need a new choice of method.
- **Bounds.** A task has at most 20 requests with tools, a result is cut at
  20,000 characters, and a conversation past its limit runs no more tools. The
  model is then told to answer. If it calls tools again, the task fails.
- **The last message is the answer**, as on Claude. The card shows the earlier
  text while the model works.
- **Residual: a page or a note can hold instructions for the model.** A search
  query can then carry text of the conversation or of a readable file to Exa.
  The other backends have the same path through their web tools. Web search is
  off by default for this provider, and it reaches only Exa.
- **Verified** with Qwen4-35B-A3B-8bit and the real Exa server, through the
  session and the card prompt, on invented notes: 8 cards of 8 answered. The
  first text came after 1.2 to 2.0 s, and after 6.3 s on the first card. Each
  card that needed the notes found them, and the web cards gave their sources.
  With web search off, a card said that it could not verify its answer.

## Settings of the OpenAI-compatible provider (2026-12-31, issue #177)

Decision: Preferences offers the Chat Completions session as
"OpenAI-compatible" (`openaiCompatible`), one provider for a local and a hosted
server.

- **It never falls back.** With the URL or the model missing, or a URL that is
  not http or https, each turn fails with the reason (`endpointChat` in
  `providers.ts`). The user may have chosen a server so that no other company
  reads the conversation. `createAgent` still runs Claude for a provider id
  that it does not know, such as one from a later version.
- **A session start that gets no answer shows a failed card** with the reason
  (`main.ts`). The failures of the classifier are only in the log, so a user
  who only listens would otherwise see no card and no error. The research
  lane's warm-up is the request that finds it. A model that takes more than
  15 s to load also gives this card, and later cards can still work.
- **Exception:** for a `config.json` that is not valid JSON, the sidecar still
  uses its defaults, so it runs on Claude (the guide says so). Preferences
  shows that it cannot use the file.
- **`endpointUrl` and `endpointModel` are apart from `model`**, which a change
  of provider clears. They have no default.
- **The keys** are Keychain items, all optional: one for each server, and one
  for Exa. `ProviderKeys` puts them in the sidecar's environment as
  `ADVISOR_ENDPOINT_API_KEY` and `ADVISOR_EXA_API_KEY`, only for this provider,
  and the Exa key only with web search on. `authMode` does not apply: a server has no CLI login. An empty
  field does not delete a key (issue #53), so the field has **Remove**.
- **A server's key belongs to its origin** (scheme, host and port): the origin
  is in the name of the Keychain item. One key for every address went to the new
  server when the user changed the URL. The app passes the origin with the key
  (`ADVISOR_ENDPOINT_KEY_ORIGIN`), and the sidecar refuses a key for another
  origin, because the two read `config.json` at different times.
- **No error holds a key** (`apiKey.ts`). A server can quote the key in its
  error, which goes to the log, a card and Preferences. The two HTTP adapters
  remove it before they shorten the text. A key that no header can hold, a URL
  with a password and a line that is not JSON give fixed errors, because those
  of Node quote the text.
- **An answer with no text is a failed turn**, in the session. So a warm-up
  finds such a server, and a card is never blank.
- **Web search has its own switch**, off by default, because a query can say
  what the conversation is about, and Exa is one more company that gets it.
- **"Test" runs in Node** (`endpointTest.ts`), in a process of its own, with
  the code of a session. So it finds what a session would find, and the app
  needs no exception for plain http, which App Transport Security refuses. It
  asks the model to call a tool, because a server can answer and still not
  support tools. The call must have the arguments that the test asked for. Without
  such a call, it asks once more: Qwen left the call out in 1 of 25 requests. A
  result that comes after a change of a setting or a key is dropped
  (`EndpointTester`). With web search on, it sends Exa one fixed, neutral query.
- **Method.** The claims are local rules: which keys go to which provider, what
  a missing setting does, and what the test reports. Direct tests catch each
  one. No new order of events exists: a change of a key replaces the sidecar at
  the next session, as for the other keys, and `SidecarSupervisor` covers that.
- **Verified** with Qwen4-35B-A3B-8bit: the built sidecar, with a `config.json`
  of its own, answered one card from an invented note and one from the web.
  With no model set, the card failed with the reason. The app's test code ran
  against the same server, with a correct and an unknown model.

## Session filenames and model responses (2026-12-31)

The writer names new notes by their start time in Coordinated Universal
Time (UTC). The Z distinguishes them from older local timestamps, so the
archive can read both without a migration. The browser still shows local
time. The first write creates a file exclusively and tries `-2`, `-3` and so
on before `.md` on a collision. Recovery copies follow the same rule. Once
the browser has the live path, a failed first write retries only that path,
still exclusively. Subsequent saves of an owned file use atomic replacement.

Research and Ask state the current prompt on every card, including an
explicit removal when it is blank. Each lane can have missed a different
set of edits. The classifier already sends this instruction on removal.
It now checks the kind and both text fields of each proposed trigger before
counting it against the limit. A malformed subject used to stop the whole
batch after the transcript cursor had advanced.

The OpenAI-compatible session requires text in the final message. A tool
preamble alone cannot answer a question, so a turn that fails keeps only the
text of its last message. An explicit finish reason must be `stop`, `eos`
(which Together AI also gives for a normal end) or `tool_calls` with calls. A
bare `[DONE]` still ends a stream from a server that omits the reason. A
filtered or otherwise incomplete answer follows the existing failure path for
partial text.

The filename tests use the real filesystem to check exclusive creation,
retries and recovery. Direct tests cover the repeated hour, prompt edits
and trigger types. Scripted turns and a local HTTP server exercise empty
and incomplete answers. These are input and output rules within existing
actions, with no change to the event orders in the Quint models.

## Claude agents run on the user's Claude Code (2027-01-01, issue #179)

The DMG held the Agent SDK's `claude` binary, re-signed with Advisor's
certificate. Anthropic's terms for a product that preinstalls Claude Code ask
that the binary is not modified, and do not say whether a new signature is a
modification. Now Advisor ships no copy. The SDK, its warm sessions and the
tool gate stay. `installedQuery` (`claudeCli.ts`) passes the user's `claude` to
the SDK as `pathToClaudeCodeExecutable`.

- **The search.** `PATH`, then `~/.local/bin`, `/opt/homebrew/bin` and
  `/usr/local/bin`, because an app that Finder starts has only the system's
  `PATH`. A candidate must answer `--version` as Claude Code does, so the shim
  of a version manager is passed over. Rejected: to ask the user's login shell,
  which can be slow or print other text. An install that only that shell knows
  is not found, and the guide says so.
- **Symlinks are resolved first.** The native installer links `claude` through
  two symlinks, and the Seatbelt profile allows the folder of the command.
- **Accepted versions: the SDK's `claudeCodeVersion` or later**, with no upper
  limit. Claude Code updates itself, so a limit would stop Advisor soon after
  each release. The cost is that a new version can change what the SDK was
  tested with.
- **Each start of a CLI searches again**, because an update deletes older
  versions. Only the version of a file is kept, by path and modification time.
- **A missing or old Claude Code is a failed turn** with the reason, and a card
  at the start of a session (`warmUpFailure`). A failed start leaves no session
  behind, so the next turn tries again. Before, the session kept the queue of
  the failed start, and later turns waited on it until their timeout.
- **Codex does not change.** Its CLI is under Apache-2.0, which permits
  modified copies.
- **The real-CLI tests** run on the SDK's own binary, the oldest accepted
  version and the one that CI has, or on the installed one with
  `ADVISOR_TEST_CLAUDE=installed`. Version 2.1.358 differed twice, and neither
  needed a change outside the tests. It defers WebSearch and connector tools
  to ToolSearch on any server, where 2.1.173 did so only with tool search on.
  And it sends a request again after a 400.
- **Method.** The claims are rules about files and versions, and one history
  that a single caller controls (a failed start, then a good one). Direct tests
  catch each fault. No new order of events exists for a model.
- **Verified** on the signed app's own Node and sidecar, with the system's
  `PATH` and Claude Code 2.1.358: with the subscription login, a card lane read
  a file in a listed folder, was refused one outside it, and searched the web,
  and the classifier answered. An invalid API key gave the API's own error. An
  empty home gave the card.

## Revisit as it grows

- The approach to echo suppression.
- Markdown or SQLite, when the history is large.
- An MCP server over past sessions, so that a host such as Claude can query
  Advisor's transcripts.

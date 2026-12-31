# Advisor — Requirements

**Status:** Living document (first draft 2026-06-11).
Decision history is in [DESIGN.md](DESIGN.md).
**Owner:** Channing

## Vision

A personal macOS tool that listens to conversations in realtime (calls, in-person, any system audio), understands what's being discussed, and quietly surfaces answers, context, and fact-checks within seconds — drawing on the web, work tools, and the user's own notes and local files.

## Functional requirements

### Capture
- F1. Capture microphone audio (in-person conversations).
- F2. Capture system audio (Zoom/Meet/Teams or anything else playing) without a meeting bot.
- F3. Run both simultaneously, distinguishing "me" (mic) from "them" (system audio).
  - A microphone capture that stops by itself during a session starts again, and the session keeps its speech engines and system audio (issue #135). `#capture-mic-restart`
  - A microphone that cannot start again leaves a warning in the status line, and the session continues with the system audio. `#capture-mic-restart-failed`
  - A system-audio stream that stops by itself during a session starts again (issue #135). `#capture-system-restart`
  - A system-audio stream that cannot start again leaves a warning in the status line, and the session continues with the microphone. `#capture-system-restart-failed`
  - A source restarts at most three times a minute, then shows a warning; Resume starts a fresh bound. `#capture-restart-bounded`
- F4. Start/stop listening with one action; clear visual indicator when live.
  - A microphone permission denial leaves a working retry in the same Recording window (issue #83). `#recording-retry-permission`
  - An initial speech-engine failure leaves a working retry without replacing the session note. `#recording-retry-start`
  - Failed speech recovery leaves Resume available and preserves existing transcript and note ownership. `#recording-retry-recovery`
- F4a. Mute the microphone mid-session with one action; system audio keeps being captured and transcribed until unmuted.

### Understanding
- F5. Stream speech to text continuously with low latency.
  - Meaningful short microphone replies survive when system capture is enabled but has no matching speech (issue #80). `#echo-short-replies`
  - Matching system speech still suppresses microphone echoes, including exact short replies. `#echo-matching-speech`
- F5a. The speech-recognition locale is chosen in Preferences from those the on-device engine supports, defaulting to the system locale; a change applies at the next Listen.
- F6. Detect, in the transcript stream:
  - questions asked aloud,
  - entities/topics warranting background context (projects, people, tickets, technologies),
    - At the eager sensitivity, an unfamiliar term or acronym that a speaker names is worth a context card, also when the speaker defines it. So is a statement that implies numbers that nobody gives (cost, price, scale or supply). Balanced and conservative do not have these two rules. Every level keeps the rule for a topic discussed at length with useful data. `#classifier-terms-numbers`
  - factual claims worth verifying.
    - At the eager sensitivity, a claim stated as fact is a fact-check, not a context card, also when it names a person, role or topic. Balanced and conservative do not have this rule. `#classifier-claims-factcheck`
- F6a. Trigger sensitivity (conservative / balanced / eager) and a toggle per kind (answer / context / fact-check), set in Preferences, tune how readily cards appear.
  - A malformed trigger is discarded before applying the per-pass limit, so other valid triggers in the same response can still produce cards. `#classifier-fields`
- F7. Maintain rolling conversation context so retrieval is topic-aware, not utterance-by-utterance.
  - A research or query lane whose session lost the conversation, after a failed card, a cancelled Codex card or a Claude CLI that stopped between cards, is sent the whole conversation again, so its next card keeps the earlier context (issues #112, #126). `#context-lane-recycle`
  - When the trigger classifier's session or thread starts again, its next classification is sent the recent conversation as context, so a new line keeps its referent; a session that kept the conversation is not sent it again (issue #116). `#classifier-recap`
  - The trigger classifier starts a new conversation after a set number of classifications, so that a long meeting does not fill its conversation with its own empty answers. The new conversation gets the recent conversation as context. `#classifier-bounded`
- F7a. Session context: an optional name (titling the session in the browser) and session prompt (who's present, the topic, what to focus on), set before Listen or edited live; each edit steers the agents from the next card. Both clear when the session ends.
  - Clearing the prompt tells each reused research and Ask conversation to drop the old prompt on its next card. `#session-prompt-clear`
  - A question asked after a session ends, before the next Listen, carries neither that session's prompt nor its conversation (issue #113). `#session-prompt-end`
  - The session prompt also goes to the trigger classifier, so it steers which automatic cards appear: once for each classifier conversation, and again from the next classification after an edit, also an edit that removes it. `#classifier-context`
- F7b. Saved contexts (issue #10): a library of named contexts, managed in Preferences, that can be loaded into a session's context, or saved from it, instead of retyping common setups.

### Answering
- F8. Answer detected questions automatically.
  - Turning Auto cards off starts no further automatic card: a classification still running or waiting, and research waiting for a lane, are dropped (dropped subjects can come up again). `#auto-off-stops-cards`
  - Turning Auto cards back on classifies only what is said from then on. `#auto-resume-new-speech`
  - A detected subject in any script (not only Latin) produces a card, and is deduplicated as itself. `#trigger-subject-any-script`
- F8a. Auto cards: one toolbar toggle turns automatic cards (answers, context, fact-checks) off and on mid-session without stopping listening; manual actions and Ask keep working while it's off.
- F8b. Parallel agents: a preference sets how many research lanes run automatic cards at the same time.
  - A research lane starts when a card first needs one, up to the set number. A smaller number takes effect at once: an idle lane past it closes, and a lane past it that runs a card finishes the card and takes no more. A session start stops each card that runs and gives each lane a fresh session; a stopped card cannot move the new lane's place in the conversation. The warm-up of a session start holds its lane as a card does, so that no card waits behind it, and a stopped card stops its own turn (issue #168). `#lane-pool`
- F9. Surface background context for detected entities (relevant notes, tickets, docs, prior discussion).
- F10. Fact-check claims against web/internal sources, citing the source; say "couldn't verify" rather than guess when a claim can't be confirmed.
- F11. Search across: the web, work tools via the user's MCP connectors (e.g. Jira, Confluence, Slack), and the user's own notes and local files/repos (read-only; credential paths excluded). A Codex card searches local files through Advisor's own read-only file tools (N15), not through the shell (N12). Advisor holds no notes location of its own: personal context, such as where notes live, comes from the user's own agent configuration (for Claude, `~/.claude/CLAUDE.md`).
- F12. Every answer cites its source(s).

### Agent backend
- F12a. Choose the agent backend in Preferences — Claude (Agent SDK) or Codex — with a model; one choice serves every agent lane (classifier, research, query).
  - A turn that fails shows as a failed card, never as an answer, also when the CLI reports the failure as a success (as a logged-out CLI does) or echoes it as text. The card gives the CLI's own reason on one short line, and keeps the text written before the failure. A failure that the CLI survives keeps its warm session. `#result-error`
- F12b. Authentication defaults to the chosen provider's CLI subscription login; an API key is never required. An opt-in API-key mode takes an Anthropic or OpenAI key, kept in the macOS Keychain (never in the config file) and checked with the provider when entered.
- F12c. Effort: a preference sets how much the agent thinks before answering — Default (the user's own Claude Code or Codex setting, named for the chosen provider) or Low through Max — trading card speed for depth. It applies to every card, follow-up, Ask and Summarise, not to the trigger classifier.
  - Default sends the effort from the user's own Claude Code settings or Codex config, and a chosen level replaces it. With Claude, a level that the model does not support is lowered to one that it supports, so the card does not fail. Codex gets the level as it is. `#effort-pref`

### Interface
- F13. Live recording window: compact; updates as the conversation flows without stealing focus; can be kept on top of other windows on request (Float).
  - Float off gives the window back the collection behaviour that it had before Float, such as `.auxiliary` (issue #130).
  - After a close and a reopen, Float and the recording window agree: the window floats while Float shows on (issue #132).
- F14. On-demand query: Ask (a toolbar popover, ⌘K) about the current conversation or anything else, with conversation transcript as context.
  - An Ask or a right-click action while another runs gets its own card at once, within a cap on busy query lanes (three, plus a fresh lane after a session start); one past the cap gets a failed card that holds the question, never a silent refusal (issue #110). `#query-busy`
  - A session start gives Ask and right-click actions a fresh query lane. An answer that is still being written on the old lane finishes, and the old lane then closes. `#query-lane`
  - Standard questions (issue #173): a menu in the Ask popover, live and on a saved session, asks a question from the user's list at once and keeps a typed draft. Preferences manages the list, which starts with two built-in questions.
  - The agent sees the time of each line of the live conversation, and the time of an Ask, so a question can name a span such as the last 2 minutes (issue #173). `#ask-times`
- F14a. In-situ actions: right-click selected transcript text to run an action (Answer / Context / Fact check) on it — the same kinds the auto-classifier detects, gated by the same per-kind toggles; the resulting card is anchored under the originating line.
- F14b. Editorial notes (issue #34): right-click a transcript line to inject the user's own context as a distinct green NOTE card anchored at that line; the agents read it as part of the transcript (so it can inform or trigger research). Deletable; persisted with the session.
  - The toolbar's Note (⇧⌘N) adds one at the current point in the conversation, or at the end of a saved transcript; right-click opens the same popover placed at its line (issue #104).
  - A note added before Listen is kept when the session starts, opens its transcript, and reaches the agents once the session has started (issue #104).
  - When the agent process restarts during a session (after a crash, a failed start, or Resume), the new process gets the session's notes after the session start, in the order added: those added before Listen, during the session, and while no agent process ran. A deleted note is not sent again (issue #162). `#notes-after-restart`
  - A note that holds the tag of a prompt block, such as `</transcript>` or `<earlier>`, stays inside that block, and so do the lines after it (issues #125, #128, #129). `#note-in-block`
  - A question asked before Listen keeps its card when the session starts, and an answer still being written then finishes (issue #104).
- F14c. Transcript corrections (issue #32): right-click a mis-transcribed word or phrase to correct that instance or replace it throughout the session, live or in a saved session; the correction is saved to the transcript in place.
- F14d. Card follow-ups: a finished card takes a follow-up question, whose answer is appended to that card, so a card becomes a short thread.
  - Only one follow-up can run on a live card. A late update or Skip acknowledgement from an earlier turn cannot end the reply, admit another reply or undo Stop and Close. Delete and Stop and Close cancel the current turn. `#card-run`
  - A card body that holds `</card>`, or a follow-up that holds `</followup>`, stays inside its block of the follow-up prompt (issue #131). `#followup-in-block`
- F14e. Summarise (issue #30): on demand, live or on a saved session, distil the whole conversation into one Summary card kept with the note; summarising again updates it in place.
  - A late acknowledgement of Skip on a previous live summary cannot stop a new summary on the same card. `#card-run`
  - Live Summarise is off while a sent summary waits for its card or researches, also when it fails at the start, and a close frees it for the next window (issue #144). `#summarise-free`
- F15. Show live transcript (collapsible).
- F16. Session history: transcripts and surfaced items reviewable afterwards, stored as app-managed local markdown files. Agents never write to the user's notes or other files (read-only sources).
  - New notes use UTC filenames. A new recording or recovery copy never replaces another note with the same start time. Older local-time filenames remain readable. `req_session_filename`
  - The saved note keeps a card's last completed answer while a follow-up or re-summarise runs, and after one is cancelled. `#card-settled-note`
  - A failed re-summarise keeps the previous summary, in the window and the note. `#card-settled-summary`
  - An Ask answer or Summary for a saved note still saves if the note is filed into a folder meanwhile, and a deleted note is never recreated. `#saved-note-moved-save`
  - An Ask or Summarise on a saved note can be stopped while it runs; nothing is saved, and a stopped question returns to the Ask popover. `#sessions-answer-cancel`
- F16a. Ask a saved session: a question about a past session is answered from its note, and the answer is appended to that note under a Follow-ups heading.
- F16b. Manage saved sessions: rename (a short name titles the session in the list; blank falls back to its context), export a copy of the markdown, share it, open it in the default Markdown app (issue #127), reveal it in Finder, or delete it behind a confirmation. The live session can be exported from the recording window, but not deleted or opened in another app.
  - A note that another app changes on disk shows its new content in the list and the detail with no action in Advisor (issue #133); the app's own writes, and files that the browser does not list, do not reload it. `#sessions-reload-on-disk`
- F16c. Session folders (issues #25, #35): organise sessions into user-named folders in the browser; file a session by dragging it onto a folder or with Move to Folder, and start a recording straight into a folder. Deleting a folder keeps its sessions.
- F16d. Folder context (issue #36): a folder can hold a context that seeds the session prompt of every recording started in it, editable per session; it can be loaded from a saved context (F7b).
- F16e. Past sessions in cards (issue #154): with a Preferences toggle, off by default, the card agents can read the session folder as one more readable folder.
  - The folder is the one that the app writes (`sessionDir`, else the default), it is added only while the toggle is on, and the readable-folder rules apply to it. Turned off, it is refused at once. Each task says which readable folder holds the earlier sessions, and how the notes are named. `#past-sessions`
- F16f. Nested folders (issue #155): a folder can hold folders, to any depth, and each one works as a folder (filing, recording into it, context and tags).
  - Sessions and folders at every depth are listed with their folder path, each folder before its subfolders. `#nested-folders`
  - A new subfolder starts with a copy of its parent's context and tags; later edits of either do not change the other. `#nested-folder-inherit`
  - Deleting a folder moves its sessions and subfolders into its parent (out of all folders for a top-level folder), and moves nothing when one of their names is already used there or the folder holds another file. `#nested-folder-delete`
- F16g. Cards list (issues #176, #178): a sidebar in the session detail and in the recording window lists the cards and notes of the session, and a click on an entry scrolls to it. It can be hidden in each window.
  - It lists the cards and notes that the page shows, in page order, with no headings or transcript. `#session-cards`
  - In the recording window, each entry names a row that the feed can scroll to, and new lines do not move the view off the entry. `#session-cards-live`
- F17. Session tags (issue #15): a user-managed library of coloured tags (Preferences), applied to a session from the live toolbar or the browser, shown as coloured dots on session rows (and pills in the session detail) and searchable. Stored by name in the note's frontmatter.
- F17a. Folder tag defaults (issue #76): folders can hold tags from the library; a new recording started from that folder inherits them, with per-session editing still available. Existing sessions and sessions moved into the folder are unchanged.
- F17b. Owned session folders (issue #78):
  - Rename and delete are blocked while a folder contains a recording's owned note, including while stopped; subsequent transcript and cards remain saved. `#folder-owned-preserved`
  - Other folders remain editable, and the protected folder becomes editable once the writer releases its note. `#folder-owned-released`
- F18. Closing Recording (issue #79):
  - Save final microphone text already waiting for echo detection before releasing the note. `#close-mic-delay`
  - Save finals emitted while speech engines finish, retaining note ownership until the final save. `#close-speech-finals`
  - Retire the old generation only after saving; late old results cannot enter a reopened session. `#close-generation-isolation`
  - Closing still finishes if speech teardown hangs, after the quit deadline: the note is saved and released, and the window can open again (issue #140). `#close-deadline`
  - Closing with **Wait** stops waiting for speech teardown at the same deadline, so the finishing overlay waits only for the cards. `#close-wait-deadline`
  - Closing with **Wait** does not wait for ever: about 200 seconds after the click (longer than the agents' 180-second task timeout), the window closes with cards still in flight, and the close stops their agents. `#close-wait-backstop`
  - A question or summary that has no card yet counts as an agent task at the close, and Stop and Close stops it. A card that belongs to a closed recording never enters the next one. `#close-awaited-cards`
  - A question, right-click action or summary that has no card yet when the agent process crashes, or is replaced after an authentication change, shows as a failed card with the reason. Failed questions and summaries show in the order sent; a failed action shows under its line. One that is sent while no agent process runs shows the same way, and a re-summarise then keeps the summary with a line that says why (issue #161). `#lost-requests-fail`
  - The close stops the agent of each card that still researches, because that card can land nowhere. `#close-cancels-research`
  - After **Stop and Close**, a card that was researching stays cancelled: a stream frame that was on its way does not show it as researching again. An answer that arrives after the cancel is still kept. `#close-cancel-stands`
  - When the final save fails, the note is kept as a recovery copy outside the session folder, and a window close says where it is. `#close-save-recovery`
  - Quitting (⌘Q) saves the same tail — echo-delayed microphone text and finals emitted while the engines stop — before exiting. `#quit-saves-tail-finals`
  - Quitting still exits if speech teardown hangs, after a deadline, and saves the note first. `#quit-deadline`

## Non-functional requirements

- N1. **Latency:** best efforts; ~2–5 s after the triggering utterance is the aspiration, not a hard requirement (relaxed 2026-06-11).
  - A card's answer appears as the agent writes it, not when the agent finishes. `#card-token-stream`
  - While a card researches, it shows what the agent is doing (searching the web, reading a file, thinking); the line goes once the answer is being written or the card ends. `#card-activity`
  - The trigger classifier only decides what to research: it is offered no tools, built-in or connector, so it never searches or reads itself. (On Codex, a few built-ins no setting removes are still offered — plan, ask the user, view an image and, for some models, patch and search tools — and each is inert there.) `#classifier-no-tools`
- N2. **Platform:** macOS only (Apple Silicon).
- N3. **Privacy:** STT runs on-device (Apple SpeechAnalyzer); only text leaves the machine, and no audio is stored. Listening must be explicitly user-initiated.
- N4. **Cost:** STT is local (free); LLM cost per listening-hour must be tolerable for daily personal use.
- N5. **Single user:** no auth, multi-tenancy, or deployment concerns.
- N6. **Reliability:** capture pipeline must not drop audio during long sessions (1 h+).
- N7. **Claude credential sandbox (issue #77):**
  - Denied credential paths remain unreadable through both symlink aliases and their resolved targets. `#sandbox-symlink-read`
  - Recursive searches reject roots containing a resolved denied path. `#sandbox-symlink-search`
  - Ordinary files remain readable, and scoped searches without denied descendants remain permitted. `#sandbox-symlink-permitted`
  - Denied paths stay unreadable through the real CLI, including reads the SDK would approve before `canUseTool` (inside the working directory, or by an allow rule in the user's settings). `#sandbox-sdk-gate`
  - A search pattern cannot redirect a search outside its checked root (absolute, `~` and `..` patterns are refused, also when a brace alternative, a class or an escape spells them). `#sandbox-glob-pattern`
  - Only web, ToolSearch, read/search and gated connector tools run; every other tool is refused. `#sandbox-tool-allowlist`
  - With connector actions off, a connector tool runs only when its name says that it reads or searches. A tool that acts (such as `share_file`), and a compound name (such as `findAndReplace`), are refused. This holds through the real CLI. `#sandbox-mcp-gate`
  - File tools take absolute or `~` paths (not relative ones), so the policy judges the file the CLI opens. `#sandbox-explicit-paths`
  - A spelling that the filesystem treats as a denied path (such as `~/.ſsh` for `~/.ssh` on APFS) is denied. `#sandbox-fold-spelling`
  - Common credential stores are denied: shell history, cloud and registry credentials, the configuration of other MCP clients, and browser and app profiles. `#sandbox-credential-stores`
  - File tools read only inside the folders that the user lists as readable (Preferences → Files), none by default. A listed folder at, under or above a denied path, or outside the home folder, is not used. A folder removed from the list is refused at once. Each Claude task, and each refusal of a local path, names the folders that the agent can read. `#sandbox-readable-folders`
- N8. **Codex session ordering (issue #81):**
  - Warm-ups and requests execute FIFO per session, preserving initial instructions and the conversation thread on later requests. `#codex-session-fifo`
  - Reset cancels active and queued work; subsequent requests start fresh and ignore late events from abandoned turns. `#codex-session-reset`
  - Explicit cancellation settles active and queued work without dispatching queued requests; abandoned output cannot reach later cards. `#codex-session-cancel`
  - Failed startup or turns release the queue and retry with configured instructions. `#codex-session-recovery`
- N9. **Sidecar authentication (issue #82):**
  - The next recording session applies the selected authentication mode and current provider key, including key replacements and provider changes. A restart after a crash reads the setting again, so it can apply a change before the next session. `#sidecar-auth-refresh`
  - Subscription mode removes both provider API-key overrides from the child environment. `#sidecar-auth-subscription`
  - Unchanged effective authentication reuses the existing sidecar. `#sidecar-auth-stable`
  - Late termination, output and retry callbacks from a replaced sidecar cannot affect its replacement. `#sidecar-auth-generation`
- N10. **Codex connectors:**
  - Codex can't refuse a connector call by what it does, so without "Allow connector actions" a Codex card lane is offered no connectors: none of the MCP servers or plugins in `~/.codex/config.toml`, and no ChatGPT apps. With it, it has them all, as on Claude. `#codex-connectors`
- N11. **Hang diagnostics:**
  - When a ping to the main thread stays unanswered for 5 s, the app logs the stall and its length and saves one stack sample of itself in the logs folder. The app pings once a second, so a stall of about 7 s or more is caught, and a delayed timer (App Nap) can make it later. The length counts from the unanswered ping, not from the start of the stall. A long stall gives one sample, and the app logs when the main thread answers again. `#stall-sample`
  - The logs folder keeps the newest five stack samples. `#stall-sample-cap`
  - When the user closes the recording window (close button or ⌘W), the app logs whether agent tasks were running, the first responder of each visible window and, when the prompt appears, the choice. A close while the window is already finishing is ignored and not logged. `#close-log`
- N12. **Codex shell (issues #118, #119):**
  - A Codex card lane is offered no shell tool, on a code-mode model and on a classic model, with connector actions on and off. The classifier, the sidecar's own lanes and a sub-agent of a card lane are offered none either. `#codex-shell`
  - If a Codex release offers a shell again, a card lane still runs no shell command under the Seatbelt profile: the CLI cannot apply its own sandbox inside the profile, so a command fails before it reads an ordinary file or a denied path (such as `~/.ssh`). The user guide says that Codex cards cannot run shell commands. `#codex-shell`
- N13. **Codex reads (GHSA-6xc8-f55f-jxqr):**
  - In the home folder, the Codex CLI and each process that it starts read only the readable folders, Codex's own state, the CLI's program files and its working folder; the credential paths stay refused. A folder that the user removes is refused from the next turn. A connector that reads its own files in no readable folder does not start. `#codex-readable-folders`
- N14. **Claude CLI reads and writes (GHSA-6xc8-f55f-jxqr):**
  - On macOS, in the home folder, the Claude CLI and each process that it starts, its stdio connectors among them, read only the readable folders, the CLI's state (`~/.claude`, `~/.claude.json`), its program files and its working folder, and the login keychain only with a subscription login. A connector cannot read a file outside the readable folders. An idle session takes a changed list at its next task. `#claude-seatbelt`
  - They write only the temp folders, the CLI's transcripts and its connectors' logs for its working folder, and with a subscription login the login keychain. So a connector cannot move a store into a readable folder to read it there. `#claude-seatbelt`
- N15. **Codex file tools (issue #120):**
  - A Codex card lane reads local files through Advisor's own Read, Grep and Glob, with connector actions on and off; the classifier does not get them. Each call applies the Claude read policy: a path outside the readable folders, or in a credential path such as `~/.ssh` or `~/.codex`, is refused, and the refusal names the readable folders. The tools run under the Codex Seatbelt profile, and take the folder list of the turn. Glob and Grep walk the folder and follow no symlink, so no pattern takes them out of it. Each task names the folders and the tools. `#codex-files`
- N16. **Card links (GHSA-3xvp-r46q-p3gm):**
  - A link that Advisor shows in a card, a NOTE card or an Ask answer, live or saved, opens only an `http`, `https` or `mailto` address. A link with any other scheme (such as `file`, `shortcuts`, `smb` or `javascript`), or with no scheme, shows as its label and cannot be clicked. `#card-link-schemes`
- N17. **Agent process lifecycle:**
  - When the agent process stops during a session, the cards that it can never finish fail, and the app starts it again with the session's settings and session start. It restarts at most five times; a run longer than a minute starts the count again, and so does a recording session that starts a new agent process (because none runs, or because the authentication changed). After the last restart, the status line says to press Stop, then Resume; Resume starts the agent process again, with a new count, for a live session whose agent process is down. A dropped line does not hide the restart status, and a failed write to a running agent process shows in the status line. `#sidecar-crash`
  - The agent process exits at once when its input closes, through its exit handlers, which stop the CLI processes that it started. `#shutdown`
  - To stop the agent process, the app closes its input, and terminates the process if it still runs after 2 s. On quit, after the teardown and its 5 s deadline, the app waits at most 1 s for the exit, then terminates the process. `#sidecar-shutdown`
- N18. **Protocol contract:**
  - `protocol/examples.json` holds one example frame for each message type in each direction. Each frame that the app sends has the fields of its example, and the app handles each example frame that the sidecar sends. `#protocol-every`
- N19. **Chat Completions session (issue #177):** a session for any OpenAI-compatible endpoint, which Preferences offers as "OpenAI-compatible":
  - Tasks run one at a time in order. A failed, timed-out or stopped turn drops the conversation, and its late output reaches no later task. `#generic-session`
  - A conversation that grows past its limit, or past the endpoint's, starts again with the recap. `#generic-limit`
  - The request goes only to the address that the user entered, a cancel closes it, and an incomplete, filtered or empty final answer is an error even after preliminary text. `#generic-http`, `#generic-session`
  - A card can use web search, when the user turns it on, and read-only file tools, when a folder is readable. The classifier gets no tools. A task has a bound on its tool calls. `#generic-tools`
  - A file tool reads only the readable folders, and never a credential store. It cannot write or use the network, and a cancel or a time limit ends it. `#generic-files`
  - Web search sends a query only to Exa, with or without a key, and a rate limit is reported to the model. `#generic-search`
  - The settings choose the server and the model. A missing one fails each card with the reason, a session start shows a server that gives no answer, and no other provider answers. `#generic-provider`
  - The server's key and the Exa key go only to this provider's process, and the Exa key only with web search on. No other provider's key goes there. A server's key goes only to the address that it was saved for, and no error holds a key. `#generic-keys`, `req_generic_keys`
  - Preferences can test the server: that it answers, calls a tool with the correct arguments and, with web search on, can search. `#generic-check`, `req_generic_settings`

## Risks

- **Consent and legality:** in some jurisdictions, the recording of a call needs the consent of each participant. The app must make the recording status obvious. Advisor stores transcripts only, no audio.
- **Echo and duplication:** the user's own voice can reach both the mic and the system audio during a call.
- **Trigger precision:** a classifier that is too sensitive fills the feed with noise, and one that is too conservative gives no value. It needs a tuning loop.
- **Fact-check hallucination:** a fact-check must show its sources, and say "couldn't verify" rather than guess.

## Out of scope (v1)

- Meeting bots that join calls, and speech into the call.
- Team and multi-user features.
- Mobile, Windows and Linux.
- An MCP server over past sessions, so that a host such as Claude can query Advisor's transcripts. It is a possible later addition: see *Revisit as it grows* in DESIGN.md.

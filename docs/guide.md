# Using Advisor

The everyday guide: recording, the Sessions browser, preferences, providers,
safety and logs. For the short version, see
[Getting started](../README.md#getting-started).

## Recording

Advisor opens on the **Sessions** browser (see [below](#sessions-browser)). To
open the recording window, click the red record button at the top of the
sidebar, choose **File → New Recording**, or press ⌘N. Only one recording
window exists, so a second ⌘N brings it forward.

Click **Listen** in the recording window. Words show in grey as they are
spoken, and finalised sentences replace them. A card appears in the
conversation when the assistant finds something to answer, check or explain,
or when you **Ask**. If microphone permission or speech startup fails, fix the
problem that the window reports and press **Resume**. The transcript so far
stays.

If the microphone or the system audio stops during a session, for example when
you connect or remove a headset, Advisor starts it again and the status line
says so. If it cannot start again after three tries, or it stops more than
three times in a minute, the status line shows a warning and the session
continues with the source that still works. If the microphone has gone, press
**Stop**, choose another input, then press **Resume**.

If the agent process that writes the cards stops, Advisor starts it again and
the status line says so. If it still fails after five restarts, the status
line asks you to press **Stop**, then **Resume**. The session continues. The
new agent process gets the session's notes again, except the notes that you
deleted, but it hears only the speech after the restart. A question, a
right-click action or a summary that you send while the agent process does
not run shows as a failed card that says "sidecar not running". Send it
again when the agent process runs.

The recording window and the Sessions detail show the same feed: the
conversation as plain text, with the time of each paragraph in the margin, and
cards and notes in place on a faint fill. A past session reads as it did live.

In the recording window, the feed follows new content: new lines and the grey
text that is still being spoken, notes and cards, and the text of a card as its
answer arrives. Scroll up to stop it, for example to read a card. A scroll up of
only a few points, less than one wheel notch, does not stop it. Scroll back to
the bottom to follow again. When you open or close a card, the grey text does
not move the feed until new content comes or you scroll back to the bottom.

### Toolbar

The left side holds the record cluster (waveform, timer, mic mute, stop) and
the audio source. The right side holds **Ask**, **Note**, the target folder
(when you record into one), **Name**, **Context**, **Tags**, **Auto cards**,
**Hide transcript**, **Summarise**, **Float**, **Export** and the
[Cards](#cards-list) button. When idle, the
cluster is a single **Listen** button. Hover an icon for its tooltip, also when
another app is in front. In a narrow window, **Hide transcript**,
**Summarise**, **Float**, **Export** and the Cards button move into a
**More** (…) menu, as **Hide Transcript**, **Summarise**, **Float on Top**,
**Export…** and **Cards**. The other
controls then lose their labels.

- **Stop** pauses capture but keeps the session live, and **Resume** continues
  it with full context. The session ends when you close the recording window.
  If cards are still researching, or a question or summary has no answer yet,
  the close asks you to **Wait** for them or to **Stop and Close**. **Wait**
  closes the window when the last answer comes, or after about 200 seconds,
  when the app stops the cards that are still in progress. A close,
  and a quit with ⌘Q, adds the last speech to the note before the save. If
  speech recognition has not stopped after 5 seconds, the app saves the note
  without the rest. If the note cannot be saved (for example, the disk is full
  or the session folder's volume went away), the app saves a copy in
  `~/Library/Application Support/Advisor/Recovered`. After a window close, an
  alert tells you where the copy is.
- **Ask** (⌘K) opens a box for a question about the conversation, or about
  anything else. The answer comes as a card. **Return** sends it, and **⌥↵**
  starts a new line. You can ask again while an answer is in progress, and the
  answers come at the same time. When too many are in progress (normally
  three), or a question cannot start, it shows as a failed card with your
  question and the reason, so that you can ask it again later. The same
  happens when the agent process is not running when you send the question,
  and when it crashes, or restarts for an authentication change, before the
  answer starts.
  **Standard questions** in the box asks a question from your list at once, such
  as "What did I miss in the last 2 minutes?". Text that you typed stays in the
  box. You edit the list in Preferences → **Questions**.
- **Note** (⇧⌘N) opens a box for your own context, such as a name that the
  audio misheard, or what "the migration" means. It shows as a green **Note**
  card at this point in the conversation, and the assistant reads it as part of
  the conversation, so it can inform or start research.
- Ask and Note also work before **Listen**: they open the transcript, and an
  answer that is still in progress continues. A note reaches the assistant at
  once, so an Ask before Listen can use it. Both boxes keep your text if you
  click away, and a dot on the button shows a waiting draft.
- **Auto cards** turns the automatic answer, context and fact-check cards off
  and on. Off applies at once: research that waits does not start, but cards
  that already research finish. When you turn it on again, it starts from what
  is said next, not from the time while it was off.
- The **mic** button mutes your microphone. The session continues, and system
  audio is still transcribed. Click again to unmute.
- **Name** (before or during a session) is a short label that titles the
  session in the browser.
- **Context** (before or during a session) holds the **session prompt**: who is
  present, the topic, and what to focus on. Edit it live to steer the agents;
  each edit applies to the next card. Clearing it tells the agents to drop
  the previous prompt. It also tells the trigger classifier what
  the meeting is about. Name the projects or code that matter, so that
  automatic cards about them are more likely. **Load** fills it from a saved context,
  and **Save…** stores the current text as one. Name, context and tags clear
  when the recording window closes, not on Stop.
- **Tags** (before or during a session) applies tags from your library. Create
  tags in Preferences.
- **Hide transcript** (eye icon) shows only the cards and notes. Click again to
  show the transcript. While the transcript is hidden or the window floats,
  **More** shows in the accent colour.
- **Summarise** adds a Summary card of the conversation so far, or updates the
  existing one. It is off while a summary is in progress.
- **Float** keeps the window on top.
- **Export** (share icon) copies the session note to a location that you
  choose.

### Keyboard shortcuts

- **⌘N**: New Recording, or bring the recording window forward.
- **Space**: Listen, Stop or Resume, in the recording window (not while you
  type in a field).
- **Esc**: Stop, in the recording window (not while you type in a field).
- **⌘K**: Ask.
- **⇧⌘N**: Add Note.
- **⌘,**: Preferences.

### The transcript

You can select transcript text. **Right-click** a selection, or a paragraph
with no selection, to:

- run **Answer**, **Context** or **Fact check** on it. These are the actions
  that the assistant starts automatically, behind the same preference toggles.
  The card goes under the last line of the paragraph.
- correct a misheard word: **Correct "…"…** changes this occurrence, and
  **Replace all "…"…** changes every occurrence in the session. A paragraph
  shows several transcript lines together, and a selection across two lines
  cannot be corrected: the menu says so. Select within one line.
- **Add note here…**: the **Note** box opens and shows the line that the note
  goes under (✕ there sends it to the end). The note shows as a green **Note**
  card at that line. To delete a note, hover it and click ✕.
- copy the text.

### Cards

A finished card has a follow-up box. Ask a question about the card, and the
answer is added to the card, so a card becomes a short thread. A question that
is not sent, for example because the sidecar is not running, stays in the box.
Summary cards take no follow-ups. While a card researches, it shows what the agent does, such
as *Searching the web for “…”* or *Thinking…*, and the answer shows as it is
written. The ✕ beside *Researching* (**Skip this card**) asks the agent to
stop. If the first answer is cancelled, the card stays in the window marked
cancelled and the saved note leaves it out. If the answer finished just as
you clicked Skip, you can follow up straight away. The earlier Skip cannot
interrupt the new answer or a new summary.

A card keeps the answer that it already has. While a follow-up or a
re-summarise runs, the saved note keeps the previous answer, and a cancel puts
it back. A failed re-summarise keeps the old summary with a line that says so;
click Summarise again to retry.

A link in a card opens a web page or a new email. A link to anything else,
such as a file, an app or a shortcut, shows as text that you cannot click.
The saved note keeps each link as the agent wrote it, so another app that
opens the note can show such a link as a live link.

Hover a card for its controls: **Copy** (the title and the body), collapse or
expand (fact-checks start collapsed), and delete (✕). A delete of a card that
still researches stops its research.

### Where sessions are saved

Each session is a markdown note in
`~/Library/Application Support/Advisor/sessions/`, with the cards in place in
the conversation, as the window shows them. A summary is the exception: it
leads the note in its own `# Summary` section. You can choose another folder in
Preferences, which offers to move the existing notes. The Sessions browser then
lists the sessions in the new folder.

New filenames use the start time in Coordinated Universal Time (UTC), for
example `2026-10-25-003000Z.md`. If that name is taken, Advisor adds `-2`,
`-3` and so on before `.md`. The Sessions browser still shows local time
and reads older notes without the `Z`. You can leave their names as they are.

## Sessions browser

The **Sessions** browser is the main window, and it opens at launch. It shows
your past sessions, with a list on the left and the selected session on the
right.

### The list

The sidebar groups the sessions that are not in a folder by date (Today,
Yesterday, Earlier this week, This month and Earlier). A folder lists its
sessions without groups. **Search** also matches tags, and `#tag` filters by
tag only. The filter button at the end of the field switches between all
sessions and this week, and between newest and oldest first. It shows in the
accent colour while it shows this week only. Each row shows the session's
title (its name, else the context that you typed before Listen, else the
date), a gist, the duration, the card count and a coloured dot for each tag
(hover for the names).

When another app changes a session's note, for example an editor that you
opened with **Open in Default App**, the list and the detail show the change
in about a second. The selection stays. The live session shows the
transcript as it was when the list last updated.

### Folders

Folders show as collapsible sections above the sessions. To add one, hover the
**Folders** label and click `+`.

- **Subfolders.** A folder can hold other folders, to any depth. Right-click a
  folder header and choose **New Folder Inside…**. The new folder starts with a
  copy of its parent's context and tags. You can change them afterwards, and a
  later change to the parent does not change the subfolder. A subfolder shows
  indented under its parent, before the parent's own sessions. A folder's count
  includes the sessions in its subfolders, and collapsing a folder also hides
  its subfolders. While you search, a folder shows when it or one of its
  subfolders holds a match.
- **Filing.** Drag a session onto a folder, or right-click it and choose
  **Move to Folder** (a folder, **No Folder** for a session in a folder, or
  **New Folder…**). A folder that has subfolders opens its own menu: its first
  item is the folder itself.
- **Rename and delete.** Right-click a folder header. A rename keeps the folder
  in its parent. A delete moves the folder's sessions and subfolders into its
  parent folder, or out of all folders for a top-level folder, and keeps them.
  Nothing moves, and the folder stays, when a session or subfolder in it has
  the same name as one already in the parent, or when the folder holds a file
  that is not a session, also a hidden one. The hidden files that macOS adds
  itself, such as Finder's `.DS_Store`, do not count. A message then says so.
  The folder's context and tags are deleted with it. Folders are real folders in
  the storage folder, so Finder shows them too.
- **The live session.** You cannot move the session of the recording window
  until that window closes. You also cannot rename or delete its folder, or a
  folder that holds its folder, also while it is stopped.
- **Record into a folder.** Hover a folder header and click its red **record
  button**. The recording window opens, and the note is saved in that folder
  from the start. The folder is fixed when you press Listen; to move the
  session later, use **Move to Folder**.
- **Folder context.** The speech-bubble button sets a context (who is there,
  what it is about) that each recording started in the folder takes as its
  starting session context. You can edit it in each session. **Load** fills it
  from a saved context. The bubble is filled when the folder has a context.
- **Folder tags.** The tag button sets default tags from your library. Each new
  recording started from the folder takes them, and you can change them before
  or during the session. Existing sessions, and sessions that you move into the
  folder, do not change.

### Session detail

The detail shows the title and details of the session, the questions that you
asked, and the transcript in the same feed as the recording window. It has the
recording window's controls, and each edit is saved into the note:

- **Hover a card** to copy, collapse, expand or delete it (✕). Hover a note to
  delete it (✕). A delete of the summary or of the last follow-up removes its
  heading too.
- **Follow up on a finished card**: the answer is added to the card.
- **Right-click the transcript** for **Answer**, **Context** or **Fact check**
  (the card is saved when it finishes; a failed or skipped card is not), **Add
  note here…**, and **Correct "…"…** or **Replace all "…"…**.
- **Note** in the toolbar (⇧⌘N) adds a note at the end of the transcript.

If the note changed on disk after the detail showed it, an edit that no longer
fits is not made. The detail says so and reloads, and you can try again. Two
edits are different. A follow-up that cannot be saved stays on screen, so that
you can copy it. A note for a line that changed stays in the **Note** box, and
the detail says that it will go at the end of the transcript. Send it again, or
right-click to choose another line. An edit to a note that moved to another
folder (in Finder, for example) is saved where the note is now. Ask, Summarise,
a follow-up and the right-click research actions also read the note where it
is now. If the note cannot be read, for example because it was deleted in
Finder, nothing is sent, and the detail says so.

You can read and collapse the session that is still recording, and change its
name and tags. Other edits wait until it is fully saved.

The right end of the toolbar holds **Ask**, **Note**, **Hide Transcript**,
**Summarise**, **Tags**, the `…` menu and the **Cards** button. The `…` menu
has:

- **Rename…**: a short label for the list. Leave it blank to use the context.
- **Export…**: save a copy of the markdown.
- **Share…**: the macOS share sheet (Mail, AirDrop, Messages and others).
- **Open in Default App**: open the session's markdown file in the app that
  macOS uses for Markdown files. You cannot open the live session this way.
- **Reveal in Finder**: show the session's markdown file.
- **Delete…**: permanently remove the note from disk, after a confirmation. You
  cannot delete the live session.

The right-click menu of each list row has the same actions.

### Cards list

**Cards** on the right of the detail lists the cards of the session and your
notes, in page order. The summary and the answers to your follow-up questions
are cards too. Click an entry to scroll to it. To mark a place that has no card,
add a note there. The last button of the toolbar hides or shows the list, and
Advisor remembers the choice. In a narrow window, the button opens the list in a
popover instead.

The recording window has the same list, with its own button at the end of the
toolbar (in the `…` menu when the window is narrow). When you click an entry, the
feed stays there while the conversation continues. Scroll to the bottom to follow
the newest line again.

### Asking a past session

**Ask** in the toolbar (⌘K) takes a question about the selected session. The
answer shows at the bottom, and when it is finished, it is added to the note
under a `# Follow-ups` heading. While an answer or a Summarise runs, the ✕ on
its panel stops it: nothing is saved, and a stopped question goes back into the
Ask box. **Standard questions** works here too. If you stop a standard question,
the text in the Ask box stays as it was.

### Past sessions in cards

With **Agents can read past sessions** on in Preferences → **Files**, the
research agents can also read your session folder. Each task tells them that
the folder holds your earlier transcripts, so a card can draw on an earlier
meeting, decision or person when the conversation refers to one. It is off by
default. The same rules apply as for the other readable folders (see
[Safety](#safety)): a session folder outside your home folder is not used.

## Preferences

⌘, opens the settings:

- **Agent:** the backend (one provider and model for the classifier, the
  research lanes and the query lane), the card **effort**, authentication, the
  number of parallel agents, and connector actions.
- **Files:** the folders that the agents may read (see [Safety](#safety)),
  and **Agents can read past sessions**, which adds your session folder to
  them. Claude's own file tools refuse a removed folder at once. Other changes
  apply from the next card, or when a busy agent is idle.
- **Triggers:** sensitivity (conservative, balanced or eager), and a toggle for
  each card kind.
- **Transcription:** system-audio capture and the speech-recognition locale.
- **Contexts** and **Tags:** your saved contexts, and the tag library (add,
  rename, recolour, delete). A tag rename updates every session that uses it.
- **Questions:** the standard questions in the Ask box's menu (add, edit,
  delete). With no questions, the menu is hidden.
- **General:** appearance (system, light or dark), the session folder, and
  transcript text in the log (off by default; see [Logs](#logs)).

Agent settings apply at the next session start, and appearance at once.
**Parallel agents** applies at once while the recording window is open, and
otherwise at the next launch of Advisor. **Capture system audio** applies at the
next Listen or Resume.

**Effort** is the main control for card speed. **Default** uses the effort in
your own settings for the provider, which can be high for coding: `effortLevel`
in `~/.claude/settings.json` for Claude, or `model_reasoning_effort` in
`~/.codex/config.toml` for Codex. For an OpenAI-compatible server, it is the
server's own setting. **Low** is the fastest and **Max** the slowest.
It applies to every card, follow-up, Ask and Summarise, but not to the trigger
classifier. With Claude, a level that the model cannot use is lowered to one
that it can (Extra high becomes High on Sonnet; Haiku ignores effort). Codex
does not lower a level, so a card can fail if the model does not support it.
The current Codex models support every level in the list. When an
OpenAI-compatible server refuses a level, Advisor asks again without one.

## Providers and authentication

Every agent lane uses one backend: **Claude** (the Agent SDK) by default,
**Codex** (`@openai/codex-sdk`), or **OpenAI-compatible**, a server of your
choice. Choose it in Preferences. Codex uses your Codex CLI login, so log in to
the `codex` CLI first.

Claude runs on the Claude Code that is installed on your Mac, also when you use
an API key. Advisor includes no copy of it. Install it as
[its documentation](https://code.claude.com/docs/en/setup) describes. Advisor
needs version 2.1.173 or later, and looks for `claude` in these folders:

1. The folders of the `PATH` that Advisor started with. When you start it from
   Finder or the Dock, that is only the system's own folders.
2. `~/.local/bin`, where the native installer puts it.
3. `/opt/homebrew/bin` and `/usr/local/bin`.

If Claude Code is missing or too old, a card says so at the start of a
session. Install or update it, and the next card uses it: you need not restart
Advisor. An `npm` install under a Node version manager is in none of these
folders, so use the native installer or Homebrew instead.

Preferences has no Codex model of its own: Codex uses the `model` in
`~/.codex/config.toml`. Advisor runs the Codex CLI that it bundles, not the one
on your `PATH`, so the model must be one that the bundled CLI supports. If a
Codex card fails with "requires a newer version of Codex", the model is newer
than the bundled CLI. Choose an older model in `~/.codex/config.toml`, or
update Advisor.

**Authentication** uses your CLI subscription login by default (Claude Code or
Codex). On a Mac with no CLI login, set **Authentication** to *API key* and
paste an Anthropic or OpenAI key, to match the provider. Preferences checks the
key with the provider when you enter it. The key is kept in your macOS
Keychain, not in `config.json`. Use of the key is billed to that key, not to
your subscription. A change of authentication, key or provider applies at the
next recording session, or earlier when the agent process restarts after a
crash, because each start of the agent process reads the settings again. If a
hand edit leaves `config.json` with a syntax
error (a trailing comma, for example), a repeated key, or text that is not
UTF-8, the agents use the CLI login and not the key until you correct the file.
Preferences shows that it cannot use the file, and the app log says why. For a
value of the wrong type, Preferences names the setting, and shows the settings
that the app uses: the file's, with the default for that setting. They cannot
be changed until you correct the file and press **Reload**. For a
syntax error, the agents also use the default for every other setting, so they
run on Claude even when the file names Codex.

### An OpenAI-compatible server

Choose **OpenAI-compatible** to use a model on your own Mac or network, or a
hosted service, that has the OpenAI Chat Completions API. The transcript text
then goes to that server.

- **Server URL:** the base address, which usually ends in `/v1`, for example
  `http://localhost:8080/v1`. Use `https` for a server outside your own
  network.
- **Model:** the name that the server uses for the model. It has no default.
- **API key:** only when the server needs one. The key is for this address only
  (the scheme, host and port), so a new address needs its own key.
- **Web search:** off by default. When it is on, a card can search the web
  through [Exa](https://exa.ai). The search text goes to Exa, and can say what
  the conversation is about. An Exa key is optional: without one, Exa allows
  fewer searches.
- **Test** checks that the model answers and can call tools, and that web
  search works when it is on. A model that cannot call tools writes cards from
  its own knowledge only.

If the URL or the model is missing, or the server does not answer, a failed card
gives the reason when you start to record. Advisor does not use another provider
instead. A local model that takes more than 15 seconds to load can also give
this card. Later cards then work.

This backend has web search and the read-only file tools (see
[Safety](#safety)), and nothing else. It has no connectors, and it does not read
your Claude configuration (`~/.claude/CLAUDE.md`). Put what the model must know
in the session context.

For a local server:

- Set a large context length. A server that cuts a long prompt without an error
  can lose Advisor's instructions. Set no low limit on the length of an answer.
- Allow several requests at once, because the classifier and the cards run at
  the same time. If the server cannot, lower **Parallel agents**.
- If the model makes too many cards, set **Sensitivity** to balanced or
  conservative.
- macOS can ask whether Advisor may find devices on your local network. Allow
  it when the server is on another computer.

Advisor itself knows nothing about your notes. On Claude, the research agents
load your own Claude configuration (`~/.claude/CLAUDE.md`), which is where note
locations and personal context belong. The agents of the other backends do not load it, and cannot
read `~/.claude`. An agent, on any backend, reads a note folder only when it is
one of your readable folders (see [Safety](#safety)).

## Safety

On **Claude**, a tool policy limits each research agent call:

- Web search and fetch are allowed.
- Your MCP connectors (Slack, Jira, …) can read and search. Other connector
  tools, and tools that the policy does not recognise, need **Allow connector
  actions**. With it on, the agents may use every connector tool that starts,
  also one that controls apps and browsers or runs code, if your Claude
  configuration has such a connector. With it off, such a connector can still
  read through each tool whose name the policy takes as a read: a browser
  connector, for example, could read the pages that are open in your browser.
- Files can be read, but not changed, only inside your readable folders. Add
  and remove them in Preferences → **Files**. There are none by default, so the
  agents read no local file until you add a folder. **Agents can read past
  sessions** adds your session folder, and turning it off removes it. Claude's own file tools
  refuse a removed folder at once, also in a card that is in progress. Other
  changes apply from the next card. An agent that is busy, or has cards
  waiting, keeps its folders until it is idle: until then its connectors can
  read a removed folder, and it cannot read an added one. Each task names the
  readable folders to the agent, so it searches there first. A
  folder outside your home folder is not used, and nor is a symlink that leads
  out of it. Connectors can write only temp files and the agents' own logs,
  and with a subscription login the login keychain, where Claude keeps that
  login.
- A readable folder that is, holds or sits inside a credential path is not
  used. Credential paths are `~/.ssh`, `~/.aws`, `~/.claude`, `~/.codex`,
  keychains, shell history, browser profiles and more. So `~` and `~/Library`
  give nothing, but `~/Library/Mobile Documents` (iCloud Drive) works. Each
  path is judged where its symlinks lead, and in any spelling that the disk
  treats as the same name, such as a different letter case. A file search must
  name a folder inside a readable folder, and a search pattern that could
  leave that folder is refused: one with `..`, a leading `/` or `~`, or
  another spelling of them, such as `[.][.]`.
- No shell, and no other Claude Code tool (skills, scheduling, sub-agents, …).
- On macOS, Claude Code and the connectors that it starts on your Mac also run
  under a macOS Seatbelt profile. In your home folder they read only your
  readable folders and what Claude Code needs: its `~/.claude` settings,
  `~/.claude.json`, its program files, its working folder and, with a
  subscription login, your login keychain. A connector that reads its own
  files in your home folder starts only when that folder is a readable folder.
  With a subscription login, a connector that can run commands can read the
  keychain items that trust `/usr/bin/security`, and can overwrite the
  keychain file.

The policy applies before the permission rules of Claude Code, so allow rules
in your Claude settings cannot widen it.

On **Codex**, the Codex CLI runs under a macOS Seatbelt profile. In your home
folder, Codex and each process that it starts read only your readable folders
and what Codex needs to run: its own `~/.codex` state, its program files and
its working folder. They cannot read the credential paths, and can write only
to Codex's own state and temporary folders. Even there, they cannot change
Codex's configuration, hooks or instructions. A change to the readable folders
applies to Codex from its next turn. This is coarser than the Claude policy:
Codex can read its own `~/.codex` login, and it cannot allow connector reads
and refuse actions. So with **Allow connector actions** off it gets none of
your connectors (no MCP servers or plugins from `~/.codex/config.toml`, and no
ChatGPT apps), and with it on, it gets all of them. All of them includes a
plugin or server that controls apps and browsers or runs code, such as a
computer-use plugin or a Node REPL server. A connector that reads its
own files in your home folder starts only when that folder is a readable
folder.

Codex cards cannot run shell commands: Advisor gives Codex no shell tool. If a
Codex release offered one again, its commands would still fail, because the
Codex CLI cannot start its own sandbox inside the profile. A Codex
card reads your local notes through Advisor's own file tools instead: Read,
Grep and Glob, which apply the Claude policy to each call, under the profile.
It has them with **Allow connector actions** on or off. Grep and Glob do not
follow symlinks, so they do not list a symlinked note, or the notes in a
symlinked folder, inside a readable folder; Read can still open such a note. See
[DESIGN.md](../DESIGN.md).

On an **OpenAI-compatible** server, the cards have only web search, when you
turn it on, and the same Read, Grep and Glob tools under the same policy. Each
file call runs in a process of its own under a Seatbelt profile that refuses
every write and the network. There is no shell, page fetch or connector. The
text that the model reads from your readable folders goes to the server.

## Logs

The app and the sidecar write diagnostics to
`~/Library/Logs/Advisor/advisor.log`. Console.app shows the file under **Log
Reports**. To follow it live, run `tail -f ~/Library/Logs/Advisor/advisor.log`.
The file rotates at about 5 MB and keeps one previous copy (`advisor.log.1`).

By default the log holds no transcript text: each line shows as its length.
The agents' output (card text, and the classifier's triggers, which restate
what was said) is still logged, for the diagnosis of cards. To debug
transcription, turn on **Include transcript text in the log** under
Preferences → General. It applies at once, also during a recording. The log is
then session data, as the transcripts are. In both cases, the log stays on your
Mac.

If the main thread of the app stops for 5 seconds or more, the app can log the
stall and save a stack sample of itself next to the log, as
`hang-<n>-<time>.txt`. A stop of about 7 seconds or more is always caught. The
folder keeps the newest five. When you close the recording window, the log
also records which control had keyboard focus in each window. Attach the sample
and the log to a hang report.

## About

**Advisor → About Advisor** shows the version, what Advisor does, the main
components with their licences, and the copyright. Advisor is open source
under the MIT licence.

## Known limits

No single-stream speech recogniser can fully transcribe overlapping speakers
on a mixed mono feed. The trigger classifier and the research agents use your
provider subscription's allowance, or your API key when you set one. A server of
your own has no allowance.

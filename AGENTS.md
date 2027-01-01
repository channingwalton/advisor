# Advisor — agent guide

A personal macOS assistant. It listens to live conversations, transcribes them
on-device, and shows answer, context and fact-check cards that Claude or Codex
agents research through the web and the user's connectors. Single user
(Channing), runs locally, no server.

Read the document that matches the task:

- [docs/guide.md](docs/guide.md): app behaviour, as the user sees it.
- [DESIGN.md](DESIGN.md): architecture and decision history. Its dated
  sections give the reason for each decision: read the matching section before
  you change a decision.
- [REQUIREMENTS.md](REQUIREMENTS.md): scope, and the requirement tags that the
  tests carry.
- [docs/development.md](docs/development.md): packaging, signing and releases.

## Layout

- `App/`: the Swift/SwiftUI macOS app (SwiftPM, macOS 26, Swift language mode
  v5). Audio capture, on-device STT (Apple SpeechAnalyzer), echo dedup, the
  feed, the session markdown writer, the Sessions browser and preferences.
  Close and quit teardown are in `SessionClose` and `QuitSequence`, and their
  tasks start through the ports in `TeardownWaits`. The tasks of `Recorder`
  start through the port `RecorderTasks`, and the callbacks and timers of
  `SidecarManager` through `SidecarTasks`.
- `sidecar/`: Node 26 and TypeScript, with three agent backends, the Claude Agent
  SDK, the Codex SDK and Advisor's own Chat Completions session (`src/providers.ts`, kept in step with the app's
  Preferences). The trigger classifier, a persistent session fed only new
  lines, drives automatic cards (`autoPipeline.ts`). `lanes.ts` holds the
  pooled research and query lanes, and `oneShot.ts` the one-shot reply, document
  and summary lanes. NDJSON over stdio to the app (`src/protocol.ts`, both directions).
- `quint/`: Quint specs of components whose order of events matters, with a
  check script and a trace script. The trace-replay tests (`*.trace.test.ts` in the sidecar,
  `*TraceTests.swift` in the app) replay the spec's traces on the real code.
  See *Spec-first changes* below.
- `.agents/skills/`: copies of the official Quint skills, and of `quint-mbd`.
  `.claude/skills` is a link to this folder.
- `site/`: the one-page website, plain HTML with no build step.
  `.github/workflows/pages.yml` publishes it to GitHub Pages. Its video and
  poster come from `docs/demo/advisor.gif`.
- `protocol/examples.json`: one example frame for each message type in each
  direction. Both test suites load it (`sidecar/src/protocol.test.ts`,
  `App/Tests/AdvisorTests/ProtocolContractTests.swift`), so a field renamed on
  one side fails a test. Change it with the protocol.

## Build & test

```sh
bash quint/generate-traces.sh          # the Quint replay traces (git ignores them): before a plain swift test or npm test
cd App && sh xcode.sh swift build      # app, under the Xcode .xcode-version pins
cd App && sh xcode.sh swift test       # app tests
cd sidecar && npm run build            # tsc (npm install --include=dev first)
cd sidecar && npm test                 # tsc + node --test (incl. sandbox.sdk against the real CLI)
sh sidecar/test/replay.sh              # replay fragments through the pipeline (needs jq + built dist)
cd App && sh package.sh                # → dist/Advisor.app (self-contained; sign-local.sh: Developer ID › "Advisor Dev" › ad-hoc)
cd App && sh install.sh                # clean build + install to ~/Applications
cd App && sh dmg.sh                    # signed + notarised DMG (runs sign.sh; one notary round)
```

`mise.toml` defines more tasks. Run a task with mise (`mise run <task>`),
or run the commands that the task lists:

- `commit-check`: a clean build and test of both sides, with Swift warnings as
  errors, as in CI. After a change in `quint/`, it first runs the Quint checks
  and writes the traces again (`quint/if-changed.sh`, 10 minutes or more).
  These need `quint` 0.35.0 and `jq`.
- `release`: the DMG, the `vVERSION` tag, a push and a GitHub release.

The repo-root `VERSION` file is the single source of truth for the version:
`package.sh` stamps it into the bundle (build number = commit count), and
`dmg.sh` names the DMG from it. Commit the `VERSION` bump before you run the
`release` task, which refuses an uncommitted bump.

Resolve runtime resources through `AppResources` (the bundle when packaged,
`repoRoot` in a dev checkout).

CI (`.github/workflows/ci.yml`) builds and tests both sides on each push to
`main` and on each PR that changes a file in its `paths` list, which leaves
out the documentation and `VERSION`: the app on `macos-26` under the pinned
Xcode, the sidecar on `ubuntu-latest`. A `traces` job first writes the Quint
traces from the specs on Linux, and both jobs download them. A `quint` job
runs `quint/check.sh`. Both Quint jobs take their result from a cache when no
file in `quint/` changed: the seed is fixed, so the result is the same. Each
night, `nightly.yml` replays new traces with a new seed. Build both sides locally before you commit. The
`commit-check` task and CI compile Swift with `-warnings-as-errors`, but a
plain `swift build` does not. So a warning that a plain build accepts fails
the commit check and CI.

## Spec-first changes

For each change, follow *Choose the method* in
[quint/README.md](quint/README.md), even in a component with a spec. State
the claim, a plausible way it could fail and the simplest check that would
catch it. Record the choice and why in the plan, issue or change description.
Prefer direct tests for local rules, including histories a single caller
controls. Use integration tests for contracts with a real dependency.

For competing actions, crashes and late effects, consider which orders a
model could expose that those tests would miss. Discuss consequential design
choices, unresolved assumptions and the cost of a permanent model with the
developer while the approach is still open. Routine corrections can follow
an agreed design.

When a modelled rule changes, work spec-first. Show the fault in Quint, fix
the design and reproduce it on the real code before changing that code. If
the spec already states the right rule, start with the failing replay or
direct test. Keep relevant specs and tests in step. Check assumptions about
the Claude or Codex CLI against the real CLI.

Use the Quint skills in `.agents/skills/` (linked from `.claude/skills`):
`quint-lang` for the syntax, the CLI and counterexample traces,
`quint-modeling` to write or review a spec, and `quint-verification` only for a
check that goes further than simulation. `quint-mbd` helps to choose between a
spec and simpler tests, and in Claude Code only the user can start it. Where a skill differs from
[quint/README.md](quint/README.md), follow the README: *Quint skills for coding
agents* there lists the differences. Do not edit the skills, which are copies.

To check a change to a spec, run `bash quint/check.sh` (10 minutes or more; it
needs `quint` 0.35.0). While you work, run one instance with `quint run`.

## Verifying UI changes

Advisor is a native macOS GUI: a browser cannot drive it, and unit tests cannot
reach most visual and runtime behaviour (recording, STT, window lifecycle,
cards). For such a change, green builds and tests are not done. Observe the
change in the running app, or report it as unverified.

- Screenshot the dev build: run `cd App && sh xcode.sh swift build`, launch the
  `.build` binary, and capture its window with `screencapture -l <windowid>`
  (ids from CGWindowList). A full-screen `screencapture`, `osascript` clicks and
  computer-use tools such as cmux-cua need Accessibility and Screen Recording
  grants, and usually fail: a cmux-cua `launch_app` of Advisor hung and ended a
  session.
- **Verify the binary that the user runs.** A packaged `dist/Advisor.app` can be
  older than your edits. Confirm that it is rebuilt (its mtime, or a
  `package.sh` run) before you trust a report that a fault "still happens" or
  that a colour or layout is wrong.
- A screenshot that you Read comes back on every later turn: in #12, one 127 KB
  PNG became about 50 attachments. Capture small, cropped images, and give a
  visual check to a subagent, which returns a text verdict.

## Conventions & constraints

- Commit to `main`. Make a branch only when told to.
- Pin exact versions. Node is pinned in `.tool-versions`, which Node version
  managers, CI (`node-version-file`) and `package.sh` (which bundles that Node)
  all read.
  Xcode is pinned in `.xcode-version`. Every swift step (commit check,
  `package.sh`, `install.sh`, CI) runs through `App/xcode.sh`, which selects
  that Xcode by version and refuses to run without it. npm dependencies are
  exact in `sidecar/package.json`, and `sidecar/.npmrc` sets `save-exact`.
- Update the docs in the same change as the behaviour that they describe.
- Use British spelling in UI strings, prompts and docs.
- Keep the app generic: code holds no personal paths (a vault, for example).
  Personal context comes from the user's own Claude configuration
  (`~/.claude/CLAUDE.md`), which the agents load through
  `settingSources: ["user"]`.
- **The agent sandbox is a security boundary.** Before you change it, read its
  entries in DESIGN.md (*Agent sandboxing*, *Readable folders*, *The Claude
  CLI runs under a Seatbelt profile*, *Codex runs under a Seatbelt profile*,
  *Codex connectors follow the actions toggle*, *Tools of the Chat Completions
  session*). Change it only on purpose,
  record the change there, and verify it against the real CLI
  (`sandbox.sdk.test.ts`, `codex.sdk.test.ts`), not only the predicate.
  Before you commit a change to what an agent can read, run one card with a
  real model in the dev build: the SDK tests script the model to the correct
  path, so they cannot show that a model does not find a readable folder.
  - Claude: one policy, `toolDecision` (`sidecar/src/toolPolicy.ts`). The
    `sandboxGate` PreToolUse hook enforces it, because the SDK approves reads
    in the working directory, and the user's allow rules, before it asks
    `canUseTool`. MCP tools fail closed. On macOS the CLI also runs under a
    Seatbelt profile (`sidecar/src/claudeSandbox.ts`), so its stdio
    connectors read only the readable folders, and write only the temp
    folders and the CLI's transcripts and logs. The CLI is the user's own
    Claude Code (`sidecar/src/claudeCli.ts`): the app ships no copy.
  - Codex has no per-call hook, so its boundary is a Seatbelt profile
    (`sidecar/src/codexSandbox.ts`) built from the readable folders and the
    same `deniedPaths()` list. Each Codex session has the shell off
    (`codexClientOptions`, #119). Keep its own `sandboxMode: "read-only"` as
    the second layer: it cannot apply inside the profile, so a shell command
    fails closed (#118). A Codex card reads files through Advisor's own MCP
    server (`sidecar/src/localFiles.ts`), which applies `toolDecision` to each
    call under that profile.
  - The Chat Completions session (`sidecar/src/generic.ts`, "OpenAI-compatible"
    in Preferences) has only web search and Advisor's file tools. Each file call runs in
    its own process under a Seatbelt profile (`sidecar/src/fileProcess.ts`),
    after the same `toolDecision`.
  - All three profiles take their read rules from `sidecar/src/seatbelt.ts`,
    and the two CLI profiles their temp folders too.
- User preferences are in `~/Library/Application Support/Advisor/config.json`,
  mirrored by `App/.../Preferences.swift` and `sidecar/src/config.ts`. Change
  both together. Keys commented "App-side only" in Preferences.swift (such as
  `sttLocale`) are absent from the sidecar config on purpose. The sidecar
  reads `sessionDir` only for `readPastSessions`, by the app's rule
  (`sessionFolder`).
- Authentication defaults to the user's Claude Code or Codex CLI login
  (subscription), and an API key stays optional. API keys live in the macOS
  Keychain (`Keychain.swift`), not in `config.json`: see *Optional API-key
  auth* in DESIGN.md.
- Sessions and transcripts are user data, by default in
  `~/Library/Application Support/Advisor/sessions` (the `sessionDir`
  preference can move them). Read them freely when you debug, and keep their
  contents out of commits.
- Known limit: overlapping speakers on a mono feed cannot be fully
  transcribed. Leave it.
- Disable the blue focus ring on buttons (`.focusEffectDisabled()`).

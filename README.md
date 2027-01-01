# Advisor

[![CI](https://github.com/channingwalton/advisor/actions/workflows/ci.yml/badge.svg)](https://github.com/channingwalton/advisor/actions/workflows/ci.yml)

A personal macOS assistant that listens to conversations in realtime — meetings,
calls, videos, in-person — transcribes them locally, and proactively surfaces
answers, background context, and fact-checks as the conversation flows. Ask it
questions about (or beyond) the conversation at any time, or summarise the whole
conversation on demand (live or from a saved session). Your notes, the web,
and connected tools are its sources; nothing is recorded, only
transcripts are kept.

![Advisor transcribes a conversation as it plays and adds context, fact-check and answer cards under the lines they relate to](docs/demo/advisor.gif)

*The demo plays at double speed. [docs/demo](docs/demo/README.md) has the
script that makes it.*

Website: <https://channingwalton.github.io/advisor/>

## Getting started

1. **Install.** Download the DMG from the
   [latest release](https://github.com/channingwalton/advisor/releases/latest),
   or build it from source (see [docs/development.md](docs/development.md)).
   Open the DMG and drag Advisor to Applications.
2. **Grant permissions.** On first launch Advisor asks for **Microphone** and
   **Screen & System Audio Recording** — both are needed to hear the
   conversation.
3. **Choose your AI backend.** Open Preferences (⌘,) and pick a provider under
   the agent backend setting:
   - **Claude** — runs the Claude Code that is installed on this Mac, with its
     login (a Claude subscription). Advisor includes no copy, so
     [install Claude Code](https://code.claude.com/docs/en/setup) first.
   - **Codex** — uses your logged-in Codex CLI (an OpenAI/ChatGPT subscription).
   - **OpenAI-compatible** — a server of your choice, on your own Mac or hosted
     ([set-up](docs/guide.md#an-openai-compatible-server)).

   Pick whichever you already have signed in on this Mac; that's all the
   configuration most people need. (No CLI login? Switch **Authentication** to
   *API key* in Preferences and paste an Anthropic or OpenAI key instead —
   billed to that key. Claude needs Claude Code installed with a key too.)
4. **Add your notes folders.** The agents read no local file until you list a
   folder in Preferences → **Files**. They can read only those folders, and
   never credential paths such as `~/.ssh`. Version 0.4.18 and earlier read
   the whole home folder except those paths, so after an upgrade, add your
   notes folder here.
5. **Record.** Click the red record button at the top of the sidebar (or press
   ⌘N), then **Listen**. The conversation transcribes live and Advisor surfaces answer, context and fact-check cards as it goes.

That's it. Audio never leaves your Mac, and sessions are saved there. The
transcript text goes to your chosen AI provider, which finds what to research
and writes the cards. Its research can also send queries to the web and to your
connectors.

## Build from source

```sh
cd sidecar && npm install --include=dev && npm run build
cd ../App && sh xcode.sh swift build && .build/debug/Advisor
```

Requires macOS 26+ on Apple Silicon, Xcode 26.6 (pinned in `.xcode-version`;
`App/xcode.sh` runs the build under it) and Node 26.11.1 (pinned in
`.tool-versions`, which most Node version managers read).
Packaging, signing and releases are in
[docs/development.md](docs/development.md).

## Documentation

- [docs/guide.md](docs/guide.md) — using Advisor: recording, sessions,
  preferences, providers, safety, logs
- [docs/development.md](docs/development.md) — architecture, building,
  packaging, releasing
- [REQUIREMENTS.md](REQUIREMENTS.md) — what it must do
- [DESIGN.md](DESIGN.md) — architecture, protocol, milestones, tuning history

## Licence

MIT — see [LICENSE](LICENSE).

import { test, type TestContext } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { setImmediate, setTimeout as sleep } from "node:timers/promises";
import { AgentSession, AsyncQueue, agentCwd, type Agent, type QueryFn, type TaskResult } from "./agent.js";
import { claudeWriteFolders } from "./claudeSandbox.js";
import { AutoPipeline } from "./autoPipeline.js";
import { runCard, Transcript, type Lane } from "./lanes.js";
import { classifyOn } from "./trigger.js";

// A controllable fake of the SDK's `query()` stream: an async-iterable of
// messages the test pushes into `messages`, plus an `interrupt()` spy. Each call
// to the returned queryFn records a fresh spawn, so a test can assert whether the
// session recycled (a new spawn) or reused a warm one, and drive each generation
// independently. Injecting this exercises the full run/timeout/reset lifecycle
// without spawning a real SDK subprocess (see issue #46).
interface FakeSpawn {
  messages: AsyncQueue<unknown>;
  interrupted: boolean;
  /// How many times the session called `close()` on the stream.
  closed: number;
  args: unknown;
}

/// Pushed into a fake stream to make it throw, as the SDK's does when the CLI
/// subprocess dies.
const streamFailure = (err: Error) => ({ type: "__fail__", err });

function makeFakeQuery(): { queryFn: QueryFn; spawns: FakeSpawn[] } {
  const spawns: FakeSpawn[] = [];
  const queryFn = ((args: unknown) => {
    const messages = new AsyncQueue<unknown>();
    const rec: FakeSpawn = { messages, interrupted: false, closed: 0, args };
    spawns.push(rec);
    return {
      [Symbol.asyncIterator]: () => {
        const it = messages[Symbol.asyncIterator]();
        return {
          next: async () => {
            const r = await it.next();
            const v = r.value as { type?: string; err?: Error } | undefined;
            if (!r.done && v?.type === "__fail__") throw v.err;
            return r;
          },
        };
      },
      interrupt: async () => {
        rec.interrupted = true;
      },
      // As the SDK's: it ends the stream, which ends the session's loop.
      close: () => {
        rec.closed++;
        messages.end();
      },
    };
  }) as unknown as QueryFn;
  return { queryFn, spawns };
}

// A synthetic home, so sessions create their default working folder there
// rather than in the real ~/Library.
const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "advisor-agent-home-")));
process.on("exit", () => fs.rmSync(home, { recursive: true, force: true }));
const opts = { name: "test", systemPrompt: "", allowedTools: [], home };
const success = (result: string) => ({ type: "result", subtype: "success", result });
const textBlock = (text: string) => ({
  type: "assistant",
  message: { content: [{ type: "text", text }] },
});

// The wedge from issue #46: a turn that times out without a clean `result` (its
// interrupt best-effort) leaves its settled task at the queue head. The NEXT run
// must recycle the session rather than queue behind the wedged turn.
test("recycles a wedged session on the next run after a timeout (issue #46)", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  // Stream never emits a `result`; the short timeout resolves it as an error.
  const r1 = await session.run("task1", undefined, 20);
  assert.equal(r1.error, "timed out");
  assert.equal(spawns.length, 1);
  assert.equal(spawns[0].interrupted, true); // best-effort interrupt attempted

  // task1 is still the (settled) queue head, so run() must recycle: a new spawn.
  const r2p = session.run("task2", undefined, 100);
  assert.equal(spawns.length, 2);

  // task2's own stream resolves task2 — the stale head must not steal its result.
  spawns[1].messages.push(success("answer2"));
  const r2 = await r2p;
  assert.equal(r2.text, "answer2");
  assert.equal(r2.error, undefined);
});

// The desync half of #46: with a stale settled head, the loop's `!current.settled`
// guard would suppress the next task's streaming. After recycling, streaming and
// the final result must land on the new task.
test("streams text on the recycled session, stale head does not suppress it (issue #46)", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1 = await session.run("task1", undefined, 20);
  assert.equal(r1.error, "timed out");

  const chunks: string[] = [];
  const r2p = session.run("task2", { onText: (acc) => chunks.push(acc) }, 100);
  assert.equal(spawns.length, 2);
  spawns[1].messages.push(textBlock("hello"));
  spawns[1].messages.push(success("hello world"));
  const r2 = await r2p;
  assert.deepEqual(chunks, ["hello"]);
  assert.equal(r2.text, "hello world");
});

// The warm-session optimisation must survive the normal (success) path: a run
// that resolves via `result` leaves the queue empty, so the next run reuses the
// same spawn rather than paying a cold start.
test("does not recycle on success, the warm session is reused (issue #46)", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1p = session.run("task1", undefined, 100);
  assert.equal(spawns.length, 1);
  spawns[0].messages.push(success("a1"));
  assert.equal((await r1p).text, "a1");

  const r2p = session.run("task2", undefined, 100);
  assert.equal(spawns.length, 1); // reused — no new spawn
  spawns[0].messages.push(success("a2"));
  assert.equal((await r2p).text, "a2");
});

// reset() mid-flight (e.g. session_start rebuilding lanes, or the failure recycle)
// must settle an unresolved in-flight task so its caller's promise never hangs.
test("reset() settles an unresolved in-flight task (issue #46)", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1p = session.run("task1", undefined, 100);
  assert.equal(spawns.length, 1);
  session.reset();
  const r1 = await r1p;
  assert.equal(r1.error, "agent session reset");

  // A run after the reset spawns fresh and resolves normally.
  const r2p = session.run("task2", undefined, 100);
  assert.equal(spawns.length, 2);
  spawns[1].messages.push(success("a2"));
  assert.equal((await r2p).text, "a2");
});

// reset() + immediate run() on the SAME instance: the old stream's async
// teardown must splice only its own captured pending array, never the new
// task's. Were `pending` shared across spawns, the old finally would resolve
// task2 with "agent session ended" and the next result would desync the FIFO
// (issue #57). Guards the per-spawn capture from issue #46.
test("reset() then immediate run() keeps the new task off the old teardown (issue #57)", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1p = session.run("task1", undefined, 1000);
  assert.equal(spawns.length, 1);
  session.reset();
  assert.equal((await r1p).error, "agent session reset");

  // task2 spawns fresh (spawn 2) with its own pending array.
  const r2p = session.run("task2", undefined, 1000);
  assert.equal(spawns.length, 2);

  // Now let spawn 1's stream end so its finally runs *after* task2 is enqueued.
  spawns[0].messages.end();
  await new Promise((r) => setTimeout(r, 0));

  spawns[1].messages.push(success("answer2"));
  const r2 = await r2p;
  assert.equal(r2.text, "answer2"); // not "" with error "agent session ended"
  assert.equal(r2.error, undefined);
});

// #142: reset() must stop the CLI, not only end its input. A turn that never
// emits `result` otherwise keeps its process until the sidecar exits.
test("reset() closes the query of a turn that never emits a result (#142)", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const unhandled: unknown[] = [];
  const onUnhandled = (e: unknown) => unhandled.push(e);
  process.on("unhandledRejection", onUnhandled);
  try {
    const r1p = session.run("task1", undefined, 1000);
    session.reset();
    assert.equal((await r1p).error, "agent session reset");
    assert.equal(spawns[0].closed, 1, "reset closes the query");

    // The session no longer holds the old stream: interrupt reaches no one.
    await session.interrupt();
    assert.equal(spawns[0].interrupted, false);

    // The next generation is not affected by the old loop's end.
    const r2p = session.run("task2", undefined, 1000);
    assert.equal(spawns.length, 2);
    await setImmediate();
    spawns[1].messages.push(success("answer2"));
    const r2 = await r2p;
    assert.equal(r2.text, "answer2");
    assert.equal(r2.error, undefined);
    assert.equal(spawns[1].closed, 0);
    await setImmediate();
  } finally {
    process.off("unhandledRejection", onUnhandled);
  }
  assert.deepEqual(unhandled, []);
});

test("reset() of a session that never started does nothing (#142)", () => {
  const { queryFn } = makeFakeQuery();
  new AgentSession(opts, queryFn).reset();
});

/// The next user message the session sent to `spawn`'s CLI.
async function nextPrompt(spawn: FakeSpawn): Promise<string> {
  const prompt = (spawn.args as { prompt: AsyncQueue<{ message: { content: string } }> }).prompt;
  const next = await prompt[Symbol.asyncIterator]().next();
  return next.value.message.content;
}

test("#classifier-recap a recap goes before the first task of each new Claude conversation only", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1 = session.run("task1", undefined, 1000, "RECAP1 ");
  assert.equal(await nextPrompt(spawns[0]), "RECAP1 task1", "a new session starts a conversation");
  spawns[0].messages.push(success("a1"));
  await r1;

  const r2 = session.run("task2", undefined, 1000, "RECAP2 ");
  assert.equal(await nextPrompt(spawns[0]), "task2", "the warm session holds the conversation");
  // The CLI dies, and the next run spawns a new one with none of the conversation.
  spawns[0].messages.push(streamFailure(new Error("Claude Code process exited with code 1")));
  assert.match((await r2).error ?? "", /agent session ended/);

  const r3 = session.run("task3", undefined, 1000, "RECAP3 ");
  assert.equal(spawns.length, 2);
  assert.equal(await nextPrompt(spawns[1]), "RECAP3 task3");
  spawns[1].messages.push(success("a3"));
  await r3;
});

// The classifier resets its session at the pass limit (ClassifierSession).
test("#classifier-bounded a reset Claude session opens its next conversation with the recap", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1 = session.run("task1", undefined, 1000, "RECAP1 ");
  assert.equal(await nextPrompt(spawns[0]), "RECAP1 task1");
  spawns[0].messages.push(success("a1"));
  await r1;

  session.reset();
  const r2 = session.run("task2", undefined, 1000, "RECAP2 ");
  assert.equal(spawns.length, 2, "a reset spawns a new CLI");
  assert.equal(await nextPrompt(spawns[1]), "RECAP2 task2");
  spawns[1].messages.push(success("a2"));
  await r2;
});

// A session that reads local files starts each run with the folders that it
// can read at that moment. A warm session lives across changes to the list,
// so the system prompt cannot hold it (2026-11-11).
test("#sandbox-readable-folders each run names the folders that the agent can read now", async () => {
  const notes = path.join(home, "Notes");
  fs.mkdirSync(notes, { recursive: true });
  let folders = [notes, "~/Library"];
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession({ ...opts, readableFolders: () => folders }, queryFn);

  const r1 = session.run("task1", undefined, 1000, "RECAP ");
  const first = await nextPrompt(spawns[0]);
  assert.ok(first.includes(`: ${JSON.stringify(notes)}. `), first);
  // Glob finds nothing for a pattern that starts with a folder name, so the
  // note says how to call it (2026-11-12).
  assert.match(first, /put the folder in `path`[^\n]*`\*\*\/\*\.md`[^\n]*\n\nRECAP task1$/);
  assert.doesNotMatch(first, /Library/);
  spawns[0].messages.push(success("a1"));
  await r1;

  folders = [];
  const r2 = session.run("task2", undefined, 1000);
  // On macOS the changed list starts a new CLI, under a profile of its own.
  const latest = spawns[spawns.length - 1];
  const second = await nextPrompt(latest);
  assert.match(second, /^You can read no local file\b[^\n]*\n\ntask2$/);
  assert.doesNotMatch(second, /Glob/, "no folder, no search advice");
  latest.messages.push(success("a2"));
  await r2;
});

test("#past-sessions each run says which readable folder holds the earlier sessions", async () => {
  const sessions = path.join(home, "Sessions");
  fs.mkdirSync(sessions, { recursive: true });
  let on = true;
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(
    { ...opts, readableFolders: () => (on ? [sessions] : []), pastSessions: () => (on ? sessions : null) },
    queryFn
  );
  const r1 = session.run("task1", undefined, 1000);
  const first = await nextPrompt(spawns[0]);
  assert.ok(first.includes(`${JSON.stringify(sessions)} holds the transcripts of the user's earlier Advisor sessions`), first);
  spawns[0].messages.push(success("a1"));
  await r1;

  on = false; // the user turns it off
  const r2 = session.run("task2", undefined, 1000);
  const latest = spawns[spawns.length - 1];
  const second = await nextPrompt(latest);
  assert.doesNotMatch(second, /earlier Advisor sessions/);
  latest.messages.push(success("a2"));
  await r2;
});

/// The automatic-card classifier over `session`: `say` hears a line, and
/// `pass` lets the debounce fire and the classify reach the session. Needs the
/// test's setTimeout mocked.
function classifierOver(session: Agent, t: TestContext) {
  const transcript = new Transcript();
  const pipeline = new AutoPipeline({
    transcript,
    debounceMs: 0,
    classify: (window, covered, earlier) => classifyOn(session, window, covered, earlier),
    freeLane: () => undefined,
    research: async () => {},
    log: () => {},
  });
  pipeline.start();
  let n = 0;
  return {
    say(text: string) {
      transcript.push({ id: `u${++n}`, source: "them", text, ts: n });
      pipeline.heard();
    },
    async pass() {
      t.mock.timers.tick(0);
      await setImmediate();
    },
  };
}

const noTriggers = success('{"triggers":[]}');

test("#classifier-recap after a wedged Claude classify, the next pass carries the earlier conversation", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { queryFn, spawns } = makeFakeQuery();
  const c = classifierOver(new AgentSession(opts, queryFn), t);

  c.say("Our migration is named Cedar");
  await c.pass();
  assert.match(await nextPrompt(spawns[0]), /Cedar/);
  spawns[0].messages.push(noTriggers);
  await setImmediate();

  c.say("Who owns it?");
  await c.pass();
  assert.doesNotMatch(await nextPrompt(spawns[0]), /Cedar/, "the warm session holds it");
  // The classify times out, and its interrupted turn never sends a result.
  t.mock.timers.tick(30_000);
  await setImmediate();
  assert.equal(spawns[0].interrupted, true);

  c.say("And when does it ship?");
  await c.pass();
  assert.equal(spawns.length, 2, "the next run recycles the wedged session (#46)");
  const prompt = await nextPrompt(spawns[1]);
  assert.match(prompt, /^<earlier>\nthem: Our migration is named Cedar\n<\/earlier>\n\nAlready covered/);
  assert.match(prompt, /them: Who owns it\? And when does it ship\?/, "the failed window is re-fed");
  spawns[1].messages.push(noTriggers);
  await setImmediate();
});

test("#classifier-recap a Claude classify that times out but ends keeps its session, and the next pass sends no recap", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { queryFn, spawns } = makeFakeQuery();
  const c = classifierOver(new AgentSession(opts, queryFn), t);

  c.say("Our migration is named Cedar");
  await c.pass();
  await nextPrompt(spawns[0]);
  spawns[0].messages.push(noTriggers);
  await setImmediate();

  c.say("Who owns it?");
  await c.pass();
  await nextPrompt(spawns[0]);
  t.mock.timers.tick(30_000);
  await setImmediate();
  // The interrupt ends the turn, as a real interrupted turn does.
  spawns[0].messages.push({ type: "result", subtype: "error_during_execution", is_error: true });
  await setImmediate();

  c.say("And when does it ship?");
  await c.pass();
  assert.equal(spawns.length, 1, "the session is kept");
  const prompt = await nextPrompt(spawns[0]);
  assert.doesNotMatch(prompt, /Cedar/, "the session holds the earlier conversation");
  assert.match(prompt, /them: Who owns it\? And when does it ship\?/);
  spawns[0].messages.push(noTriggers);
  await setImmediate();
});

/// A research lane over `session`: `say` hears a line, and `card` runs a card
/// on the lane.
function laneOver(session: Agent) {
  const transcript = new Transcript();
  const lane: Lane = { name: "research0", busy: false, session };
  let n = 0;
  const deps = {
    transcript,
    nextCardId: () => `c${++n}`,
    sessionContext: () => "",
    cancelledCards: new Set<string>(),
    send: () => {},
  };
  return {
    say: (text: string) => transcript.push({ id: `u${transcript.entries.length + 1}`, source: "them", text, ts: 0 }),
    card: (task: string) => runCard(lane, "answer", task, task, undefined, deps),
  };
}

test("#context-lane-recycle a lane whose Claude CLI stopped while idle sends its next card the whole conversation", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const l = laneOver(new AgentSession(opts, queryFn));

  l.say("Our migration is named Cedar");
  const first = l.card("Answer: what is Cedar?");
  assert.match(await nextPrompt(spawns[0]), /them: Our migration is named Cedar/);
  spawns[0].messages.push(success("A billing rewrite."));
  await first;

  l.say("It ships in May");
  const second = l.card("Answer: when does it ship?");
  const warm = await nextPrompt(spawns[0]);
  assert.doesNotMatch(warm, /Cedar/, "a warm lane sends only the new lines");
  assert.match(warm, /them: It ships in May/);
  spawns[0].messages.push(success("May."));
  await second;

  // The CLI stops while no card runs (#126).
  spawns[0].messages.push(streamFailure(new Error("Claude Code process exited with code 1")));
  await setImmediate();

  l.say("Who owns it?");
  const third = l.card("Answer: who owns it?");
  assert.equal(spawns.length, 2, "the next card starts a new CLI");
  const cold = await nextPrompt(spawns[1]);
  const lines = ["Our migration is named Cedar", "It ships in May", "Who owns it?"].map((t) => cold.indexOf(`them: ${t}`));
  assert.ok(lines.every((at) => at >= 0), "the new conversation carries every line");
  assert.deepEqual([...lines].sort((a, b) => a - b), lines, "in the order said");
  assert.ok(cold.indexOf("Answer: who owns it?") > lines[2], "the task comes after the conversation");
  spawns[1].messages.push(success("Priya."));
  await third;

  l.say("Thanks");
  const fourth = l.card("Answer: thanks?");
  const warmAgain = await nextPrompt(spawns[1]);
  assert.doesNotMatch(warmAgain, /Cedar|Who owns it/, "the new session holds the conversation");
  assert.match(warmAgain, /them: Thanks/);
  spawns[1].messages.push(success("ok"));
  await fourth;
});

// On macOS the session starts the CLI itself, under its Seatbelt profile, and
// the SDK cannot reach that process's stderr: the session's hook must log it
// (code review 2026-11-11).
test("the sandboxed spawn logs the CLI's stderr", { skip: process.platform !== "darwin" && "requires macOS Seatbelt" }, async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const r1p = session.run("task1", undefined, 5000);
  type SpawnHook = (o: { command: string; args: string[]; cwd?: string; env: Record<string, string>; signal: AbortSignal }) =>
    { stdin: NodeJS.WritableStream };
  const { options } = spawns[0].args as { options: { spawnClaudeCodeProcess?: SpawnHook } };
  const spawnHook = options.spawnClaudeCodeProcess;
  assert.equal(typeof spawnHook, "function");
  const written: string[] = [];
  const orig = process.stderr.write;
  process.stderr.write = ((chunk: unknown) => {
    written.push(String(chunk));
    return true;
  }) as typeof process.stderr.write;
  const logged = (): boolean => written.some((line) => line.includes("test: cli stderr: CLI_STDERR_MARK"));
  try {
    const child = spawnHook!({
      command: "/bin/sh", args: ["-c", "echo CLI_STDERR_MARK >&2"], cwd: os.tmpdir(),
      env: { PATH: "/usr/bin:/bin" }, signal: new AbortController().signal,
    });
    child.stdin.end();
    // The log line itself, not the process's exit: Node can emit `exit`
    // before the last stderr data.
    for (let waited = 0; !logged() && waited < 5000; waited += 10) await sleep(10);
  } finally {
    process.stderr.write = orig;
  }
  assert.ok(logged(), JSON.stringify(written));
  spawns[0].messages.push(success("done"));
  await r1p;
});

// The profile lets the CLI write its transcripts and its connectors' logs only
// in its own folders, which it cannot create there, so the session creates
// them before it starts the CLI (decided 2026-11-14).
test("#claude-seatbelt the sandboxed spawn creates the CLI's transcript and log folders", { skip: process.platform !== "darwin" && "requires macOS Seatbelt" }, async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const r1p = session.run("task1", undefined, 5000);
  type SpawnHook = (o: { command: string; args: string[]; cwd?: string; env: Record<string, string>; signal: AbortSignal }) =>
    { stdin: NodeJS.WritableStream; once: (e: "exit", f: () => void) => void };
  const { options } = spawns[0].args as { options: { spawnClaudeCodeProcess: SpawnHook } };
  const folders = claudeWriteFolders(home, agentCwd(home));
  assert.equal(folders.length, 2);
  for (const dir of folders) fs.rmSync(dir, { recursive: true, force: true });
  const child = options.spawnClaudeCodeProcess({
    command: "/bin/sh", args: ["-c", "exit 0"], cwd: agentCwd(home), env: { PATH: "/usr/bin:/bin" }, signal: new AbortController().signal,
  });
  child.stdin.end();
  await new Promise<void>((resolve) => child.once("exit", resolve));
  for (const dir of folders) assert.ok(fs.statSync(dir).isDirectory(), dir);
  spawns[0].messages.push(success("done"));
  await r1p;
});

// The CLI's Seatbelt profile is fixed when it starts. After a change to the
// readable folders, an idle session starts a new CLI; a busy one keeps its CLI,
// so that the running task is not cut off (decided 2026-11-11).
test("#claude-seatbelt a folder change starts a new CLI only when the session is idle", { skip: process.platform !== "darwin" && "requires macOS Seatbelt" }, async () => {
  type SpawnHook = (o: { command: string; args: string[]; cwd?: string; env: Record<string, string>; signal: AbortSignal }) =>
    { kill: (signal?: NodeJS.Signals) => boolean };
  const { queryFn, spawns } = makeFakeQuery();
  let folders = [path.join(home, "A")];
  const session = new AgentSession({ ...opts, readableFolders: () => folders }, queryFn);
  const clis: { kill: (signal?: NodeJS.Signals) => boolean }[] = [];
  /// The SDK starts the newest spawn's CLI through the session's hook.
  const started = (): void => {
    const { options } = spawns[spawns.length - 1].args as { options: { spawnClaudeCodeProcess: SpawnHook } };
    clis.push(options.spawnClaudeCodeProcess({
      command: "/bin/cat", args: [], cwd: os.tmpdir(), env: { PATH: "/usr/bin:/bin" }, signal: new AbortController().signal,
    }));
  };
  const a = JSON.stringify(path.join(home, "A"));
  const b = JSON.stringify(path.join(home, "B"));
  try {
    const r1 = session.run("task1", undefined, 5000);
    started();
    assert.ok((await nextPrompt(spawns[0])).includes(a));
    folders = [path.join(home, "A"), path.join(home, "B")];
    const r2 = session.run("task2", undefined, 5000);
    assert.equal(spawns.length, 1, "a busy session keeps its CLI");
    // The running CLI's profile does not allow B, so the note leaves it out.
    const queued = await nextPrompt(spawns[0]);
    assert.ok(queued.includes(a) && !queued.includes(b), queued);
    // The gate agrees with the kernel: it refuses B, and its refusal names
    // only A, so the agent gets a refusal, not an `EPERM` (code review
    // 2026-11-14).
    const { options } = spawns[0].args as { options: { hooks: { PreToolUse: { hooks: ((...a: unknown[]) => Promise<unknown>)[] }[] } } };
    const gate = options.hooks.PreToolUse[0].hooks[0];
    const read = (await gate(
      { hook_event_name: "PreToolUse", tool_name: "Read", tool_input: { file_path: path.join(home, "B", "x.md") } },
      "toolu_b",
      { signal: new AbortController().signal },
    )) as { hookSpecificOutput?: { permissionDecision?: string; permissionDecisionReason?: string } };
    assert.equal(read.hookSpecificOutput?.permissionDecision, "deny", "B is refused until a new CLI starts");
    const reason = read.hookSpecificOutput?.permissionDecisionReason ?? "";
    assert.ok(reason.includes(a) && !reason.includes(b), reason);
    spawns[0].messages.push(success("a1"));
    assert.equal((await r1).text, "a1", "the running task is not cut off");
    spawns[0].messages.push(success("a2"));
    await r2;
    const r3 = session.run("task3", undefined, 5000);
    assert.equal(spawns.length, 2, "an idle session starts a new CLI after the change");
    started();
    assert.ok((await nextPrompt(spawns[1])).includes(b), "the new CLI can read B, and the note says so");
    spawns[1].messages.push(success("a3"));
    await r3;
    const r4 = session.run("task4", undefined, 5000);
    assert.equal(spawns.length, 2, "an unchanged list keeps the CLI");
    spawns[1].messages.push(success("a4"));
    await r4;
  } finally {
    session.reset();
    for (const cli of clis) cli.kill("SIGKILL");
  }
});

// The same folder in another spelling (`~/A`, then its absolute path) is the
// same grant: the CLI keeps running, and the note still names the folder
// (code review 2026-11-11).
test("#claude-seatbelt a folder listed in another spelling keeps the CLI and stays in the note", { skip: process.platform !== "darwin" && "requires macOS Seatbelt" }, async () => {
  const { queryFn, spawns } = makeFakeQuery();
  let folders = ["~/A"];
  const session = new AgentSession({ ...opts, readableFolders: () => folders }, queryFn);
  const a = JSON.stringify(path.join(home, "A"));
  try {
    const r1 = session.run("task1", undefined, 5000);
    assert.ok((await nextPrompt(spawns[0])).includes(a));
    spawns[0].messages.push(success("a1"));
    await r1;
    folders = [path.join(home, "A")];
    const r2 = session.run("task2", undefined, 5000);
    assert.equal(spawns.length, 1, "the same grant keeps the CLI");
    const second = await nextPrompt(spawns[0]);
    assert.ok(second.includes(a), second);
    spawns[0].messages.push(success("a2"));
    await r2;
  } finally {
    session.reset();
  }
});

// The CLI subprocess's stderr was dropped, so a spawn-time crash surfaced only
// as "exited with code 1" (the v0.2.0 DMG's entitlement break). The session
// must hand the SDK a stderr callback that logs lines under the session name.
test("passes the SDK a stderr callback that logs CLI stderr", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);

  const r1p = session.run("task1", undefined, 100);
  const { options } = spawns[0].args as { options: { stderr?: (data: string) => void } };
  assert.equal(typeof options.stderr, "function");

  const written: string[] = [];
  const orig = process.stderr.write;
  process.stderr.write = ((chunk: unknown) => {
    written.push(String(chunk));
    return true;
  }) as typeof process.stderr.write;
  try {
    // A real crash dump is one multi-KB chunk with the error at the END (the
    // v0.2.0 break: ~2.5KB of minified source context first). The error line
    // must survive logging, so the callback must split lines, not cap the chunk.
    options.stderr!(`${"x".repeat(3000)}\n\nReferenceError: SharedArrayBuffer is not defined\n`);
  } finally {
    process.stderr.write = orig;
  }
  assert.ok(
    written.some((s) => s.includes("test: cli stderr: ReferenceError: SharedArrayBuffer is not defined")),
    `buried stderr line not logged: ${JSON.stringify(written.map((s) => s.slice(0, 80)))}`,
  );

  spawns[0].messages.push(success("done"));
  await r1p;
});

// The SDK approves reads inside its cwd before canUseTool is asked, so the
// session must register the PreToolUse gate and run from Advisor's own empty
// folder rather than $HOME (code review 2026-10-06).
test("#sandbox-sdk-gate registers the PreToolUse gate and runs in Advisor's own folder", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const r1p = session.run("task1", undefined, 100);
  const { options } = spawns[0].args as {
    options: { cwd?: string; hooks?: { PreToolUse?: { hooks: ((...a: unknown[]) => Promise<unknown>)[] }[] } };
  };
  assert.equal(options.cwd, agentCwd(home));
  assert.ok(options.cwd!.startsWith(home + path.sep));
  const gate = options.hooks?.PreToolUse?.[0]?.hooks[0];
  assert.equal(typeof gate, "function");
  const out = (await gate!(
    { hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: { command: "cat ~/.ssh/id_rsa" } },
    "toolu_1",
    { signal: new AbortController().signal },
  )) as { hookSpecificOutput?: { permissionDecision?: string } };
  assert.equal(out.hookSpecificOutput?.permissionDecision, "deny");
  spawns[0].messages.push(success("done"));
  await r1p;
});

// The working directory is created by the session that needs it, not as a
// startup side effect of main.ts — a missing folder would make every spawn fail,
// and an unwritable one crashed the sidecar before its error handlers existed.
test("creates its working directory before spawning, and reports a failure as a failed run", {
  skip: process.getuid?.() === 0 ? "root ignores the read-only folder" : false,
}, async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "advisor-cwd-"));
  t.after(() => { fs.chmodSync(root, 0o755); fs.rmSync(root, { recursive: true, force: true }); });
  const cwd = path.join(root, "a", "agent-cwd");
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession({ ...opts, cwd }, queryFn);
  const r1p = session.run("task1", undefined, 100);
  assert.ok(fs.statSync(cwd).isDirectory());
  spawns[0].messages.push(success("done"));
  await r1p;

  fs.chmodSync(root, 0o555);
  const blocked = new AgentSession({ ...opts, cwd: path.join(root, "b", "agent-cwd") }, queryFn);
  // A result, not a rejection: callers such as classify() count it as a failed
  // turn (and bound retries) instead of bypassing their failure handling.
  const r2 = await blocked.run("task2", undefined, 100);
  assert.match(r2.error ?? "", /EACCES/);
});

// With no usable Claude Code the SDK is never started (`installedQuery`). The
// session must not keep the queue of that attempt: a later run would wait on it
// until its timeout, although the user has installed Claude Code by then.
test("#installed-claude a failed start fails the run with its reason, and the next run starts again", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  let installed = false;
  const session = new AgentSession(opts, ((args) => {
    if (!installed) throw new Error("Claude Code is not installed");
    return queryFn(args);
  }) as QueryFn);
  for (const task of ["task1", "task2"]) {
    const r = await session.run(task, undefined, 100);
    assert.equal(r.error, "could not start the agent: Claude Code is not installed");
  }
  installed = true;
  const r3p = session.run("task3", undefined, 100);
  spawns[0].messages.push(success("done"));
  assert.equal((await r3p).text, "done");
});

// The effort preference must reach the SDK, and be visible in the log so card
// latency can be compared by level. Unset, the option is omitted so the CLI
// keeps the user's own Claude setting.
test("passes the effort level to the SDK and logs it on each run", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession({ ...opts, effort: "low" }, queryFn);
  const written: string[] = [];
  const orig = process.stderr.write;
  process.stderr.write = ((chunk: unknown) => {
    written.push(String(chunk));
    return true;
  }) as typeof process.stderr.write;
  let r1p;
  try {
    r1p = session.run("task1", undefined, 1000);
  } finally {
    process.stderr.write = orig;
  }
  const { options } = spawns[0].args as { options: { effort?: string } };
  assert.equal(options.effort, "low");
  assert.ok(written.some((s) => s.includes("test: run start") && s.includes("effort=low")), written.join(""));
  spawns[0].messages.push(success("done"));
  await r1p;
});

test("logs each run's token usage", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const written: string[] = [];
  const orig = process.stderr.write;
  process.stderr.write = ((chunk: unknown) => {
    written.push(String(chunk));
    return true;
  }) as typeof process.stderr.write;
  try {
    const r1p = session.run("task1", undefined, 1000);
    spawns[0].messages.push({
      ...success("{\"triggers\":[]}"),
      usage: { input_tokens: 129, output_tokens: 412, cache_read_input_tokens: 2048, cache_creation_input_tokens: 96 },
    });
    await r1p;
  } finally {
    process.stderr.write = orig;
  }
  const done = written.find((s) => s.includes("test: run done"));
  assert.ok(done?.includes("tokens in=129 out=412 cache_read=2048 cache_write=96"), written.join(""));
});

test("omits the effort option when none is set", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const r1p = session.run("task1", undefined, 1000);
  const { options } = spawns[0].args as { options: Record<string, unknown> };
  assert.equal(options.effort, undefined);
  spawns[0].messages.push(success("done"));
  await r1p;
});

const streamEvent = (event: unknown, parent: string | null = null) =>
  ({ type: "stream_event", event, parent_tool_use_id: parent });
const assistant = (id: string, content: unknown[]) =>
  ({ type: "assistant", message: { id, content }, parent_tool_use_id: null });
/// A message with one text block streamed delta by delta: started, written,
/// and unless `finished` is false, completed as the CLI completes one — the
/// finished assistant message, then `message_stop`.
function streamText(spawn: FakeSpawn, id: string, deltas: string[], finished = true): void {
  spawn.messages.push(streamEvent({ type: "message_start", message: { id } }));
  spawn.messages.push(streamEvent({ type: "content_block_start", index: 0, content_block: { type: "text", text: "" } }));
  for (const text of deltas) {
    spawn.messages.push(streamEvent({ type: "content_block_delta", index: 0, delta: { type: "text_delta", text } }));
  }
  if (!finished) return;
  spawn.messages.push(assistant(id, [{ type: "text", text: deltas.join("") }]));
  spawn.messages.push(streamEvent({ type: "message_stop" }));
}

// Cards waited for each whole text block, which the model mostly writes in one
// go at the end of the turn (163 of 183 cards, 2026-10-09). Streaming the
// deltas puts text on the card while the model is still writing.
test("#card-token-stream text reaches the card as it is written, each block once", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const chunks: string[] = [];
  const rp = session.run("task", { onText: (acc) => chunks.push(acc) }, 1000);
  const { options } = spawns[0].args as { options: { includePartialMessages?: boolean } };
  assert.equal(options.includePartialMessages, true);

  streamText(spawns[0], "msg_1", ["Hello ", "world"]);
  streamText(spawns[0], "msg_2", ["Done."]);
  spawns[0].messages.push(success("Done."));
  await rp;
  assert.deepEqual(chunks, ["Hello ", "Hello world", "Hello world\n\nDone."]);
});

// Should the CLI ever deliver a message without its stream events (a
// non-streaming fallback), the finished block still reaches the card.
test("#card-token-stream a block that was not streamed is still added", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const chunks: string[] = [];
  const rp = session.run("task", { onText: (acc) => chunks.push(acc) }, 1000);
  streamText(spawns[0], "msg_1", ["From your notes: none."]);
  spawns[0].messages.push(assistant("msg_2", [{ type: "text", text: "Answer." }]));
  spawns[0].messages.push(success("Answer."));
  await rp;
  assert.deepEqual(chunks, ["From your notes: none.", "From your notes: none.\n\nAnswer."]);
});

// Only calls the sandbox lets run are shown: a denied read of a credential
// file must not appear on the card as if it happened.
test("#card-activity thinking and the tool calls the sandbox allows are reported as activity", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const activity: string[] = [];
  const rp = session.run("task", { onActivity: (a) => activity.push(a) }, 1000);
  const { options } = spawns[0].args as {
    options: { hooks: { PreToolUse: { hooks: ((...a: unknown[]) => Promise<unknown>)[] }[] } };
  };
  const gate = options.hooks.PreToolUse[0].hooks[0];
  const settle = () => new Promise((r) => setTimeout(r, 0));
  spawns[0].messages.push(streamEvent({ type: "message_start", message: { id: "msg_1" } }));
  spawns[0].messages.push(streamEvent({ type: "content_block_start", index: 0, content_block: { type: "thinking", thinking: "" } }));
  // As the CLI does it: the model's tool call, then the gate's decision on it.
  for (const [name, input] of [
    ["ToolSearch", { query: "slack" }],
    ["WebSearch", { query: "Cedar migration" }],
    ["Read", { file_path: "~/.ssh/id_rsa" }],
  ] as const) {
    spawns[0].messages.push(assistant("msg_1", [{ type: "tool_use", id: `t_${name}`, name, input }]));
    await settle();
    await gate(
      { hook_event_name: "PreToolUse", tool_name: name, tool_input: input },
      `t_${name}`,
      { signal: new AbortController().signal },
    );
  }
  spawns[0].messages.push(success("ok"));
  await rp;
  assert.deepEqual(activity, ["Thinking…", "Searching the web for “Cedar migration”"]);
});

// The CLI replaces a message whose stream broke off — retrying it, or falling
// back to a non-streaming request — under a new id. The broken message's text
// must leave the card, or it shows twice.
test("#card-token-stream a retried message replaces the one that broke off", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const chunks: string[] = [];
  const rp = session.run("task", { onText: (acc) => chunks.push(acc) }, 1000);
  streamText(spawns[0], "msg_1", ["From your notes: none."]);
  streamText(spawns[0], "msg_2", ["Cedar is ", "the"], false);
  streamText(spawns[0], "msg_3", ["Cedar is ", "the migration."]);
  spawns[0].messages.push(success("Cedar is the migration."));
  await rp;
  assert.equal(chunks.at(-1), "From your notes: none.\n\nCedar is the migration.");
  assert.ok(!chunks.some((c) => c.includes("the\n\nCedar")), JSON.stringify(chunks));
});

test("#card-token-stream a non-streaming fallback replaces the message that broke off", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const chunks: string[] = [];
  const rp = session.run("task", { onText: (acc) => chunks.push(acc) }, 1000);
  streamText(spawns[0], "msg_1", ["Cedar is ", "the"], false);
  spawns[0].messages.push(assistant("msg_2", [{ type: "text", text: "Cedar is the migration." }]));
  spawns[0].messages.push(success("Cedar is the migration."));
  await rp;
  assert.equal(chunks.at(-1), "Cedar is the migration.");
});

// The SDK reports some failures — a logged-out CLI's "Not logged in · Please
// run /login" among them (auth.sdk.test.ts has the real shape) — as a `success`
// result with `is_error` set and the message in `result`. Taking that at face
// value put the error on the card as a finished answer (code review 2026-10-17).
test("#result-error a success result flagged is_error is a failure, not an answer", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push({
    type: "result", subtype: "success", is_error: true, result: "Not logged in · Please run /login",
  });
  const r = await rp;
  assert.equal(r.text, "");
  assert.equal(r.error, "Not logged in · Please run /login");
});

// The CLI echoes the failure as an assistant block flagged with it (`error:
// "authentication_failed"`), after any text the model did stream. Neither the
// echo-only nor the echo-after-text shape may put the CLI's words in the answer.
test("#result-error the CLI's flagged echo of the error is not answer text", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push(textBlock("Cedar is the"));
  spawns[0].messages.push({
    type: "assistant", error: "server_error", message: { content: [{ type: "text", text: "Request failed" }] },
  });
  spawns[0].messages.push({ type: "result", subtype: "success", is_error: true, result: "Request failed" });
  const r = await rp;
  assert.equal(r.text, "Cedar is the");
  assert.equal(r.error, "Request failed");
});

// A message cut off by the output cap is flagged too, but its text is the
// model's answer so far and stays.
test("#result-error a max_output_tokens message keeps its text", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const chunks: string[] = [];
  const rp = session.run("task", { onText: (acc) => chunks.push(acc) }, 1000);
  spawns[0].messages.push({
    type: "assistant", error: "max_output_tokens", message: { content: [{ type: "text", text: "Cedar is the" }] },
  });
  // A flagged result, so the answer is the buffer: the cut-off text must be in it.
  spawns[0].messages.push({ type: "result", subtype: "success", is_error: true, result: "Output limit reached" });
  const r = await rp;
  assert.deepEqual(chunks, ["Cedar is the"]); // and it streamed to the card
  assert.equal(r.text, "Cedar is the");
  assert.equal(r.error, "Output limit reached");
});

// The CLI survives some flagged results (an API 400 such as "prompt is too
// long" — probed against the real CLI) and answers the next prompt, so the
// session is kept warm rather than cold-spawned on every recoverable error.
test("#result-error a flagged result does not throw away a live session", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const r1p = session.run("task1", undefined, 1000);
  spawns[0].messages.push({ type: "result", subtype: "success", is_error: true, result: "Prompt is too long" });
  assert.equal((await r1p).error, "Prompt is too long");
  const r2p = session.run("task2", undefined, 1000);
  assert.equal(spawns.length, 1); // reused
  spawns[0].messages.push(success("a2"));
  assert.equal((await r2p).text, "a2");
});

// The error goes onto the card as one italic line; the CLI's can be a JSON body
// or a stack trace.
test("#result-error a multi-line error is cut to its first line, bounded", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push({
    type: "result", subtype: "error_during_execution", is_error: true,
    errors: [`{"type":"error","message":"${"x".repeat(300)}"}\n    at stack line`],
  });
  const r = await rp;
  assert.ok(!r.error?.includes("\n"), r.error ?? "");
  assert.ok((r.error?.length ?? 0) <= "error_during_execution: ".length + 200, `${r.error?.length}`);
  assert.ok(r.error?.startsWith('error_during_execution: {"type":"error"'), r.error ?? "");
});

test("#result-error a success result with no result string is an empty answer, not a dead session", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push({ type: "result", subtype: "success", is_error: false });
  assert.deepEqual(await rp, { text: "" });
  const r2p = session.run("task2", undefined, 1000);
  assert.equal(spawns.length, 1); // the session survived
  spawns[0].messages.push(success("a2"));
  assert.equal((await r2p).text, "a2");
});

test("#result-error text streamed before a flagged failure is kept as a partial answer", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push(textBlock("Cedar is the"));
  spawns[0].messages.push({ type: "result", subtype: "success", is_error: true, result: "Request failed" });
  const r = await rp;
  assert.equal(r.text, "Cedar is the");
  assert.equal(r.error, "Request failed");
});

test("#result-error an error result carries the CLI's own message, not just its subtype", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push({
    type: "result", subtype: "error_during_execution", is_error: true, errors: ["rate limited"],
  });
  const r = await rp;
  assert.equal(r.error, "error_during_execution: rate limited");
});

// A CLI that is missing or crashes at spawn ends the stream with a throw. The
// card used to say only "agent session ended", with the cause in stderr alone.
test("#result-error a session that dies names its cause", async () => {
  const { queryFn, spawns } = makeFakeQuery();
  const session = new AgentSession(opts, queryFn);
  const rp = session.run("task", undefined, 1000);
  spawns[0].messages.push(streamFailure(new Error("Claude Code process exited with code 1")));
  const r = await rp;
  assert.equal(r.error, "agent session ended: Claude Code process exited with code 1");
});

// The order of the events of one session: runs, the text and the results of
// the CLI, timeouts, resets, cancels and the end of the CLI. Each example test
// above takes one order. This test plays every short order that the callers
// allow, and compares the session with a simple model: a task settles with the
// first event that reaches it, and a text or a result of the CLI goes only to
// the task that sent its turn (issues #46 and #57).
//
// The callers run one task at a time on a session, except that the first task
// of a new CLI (a warm-up) can still wait when the next task comes. The fake
// CLI ends each turn with a result, also an interrupted one, as the real CLI
// does (agent.interrupt.sdk.test.ts). The start of a CLI is slow on macOS
// (the readable roots), so the histories are short.
type Step = "run" | "text" | "result" | "timeout" | "reset" | "interrupt" | "die";
const STEPS: Step[] = ["run", "text", "result", "timeout", "reset", "interrupt", "die"];
const HISTORY_STEPS = 5;
const HISTORY_TASKS = 3;
const HISTORY_TIMEOUT_MS = 1000;

interface ModelTask {
  /// Undefined while the task waits.
  outcome?: TaskResult;
  buffer: string;
  /// What `onText` got.
  chunks: string[];
  prompt: string;
  /// The time at which its timeout fires. A later task has a later time.
  deadline: number;
}

/// What the test expects of one session, and the turns that its fake CLI holds.
class SessionModel {
  readonly tasks: ModelTask[] = [];
  /// How many CLIs the session started.
  spawns = 0;
  /// The turns that the session's CLI did not end, oldest first. Undefined
  /// when the session holds no CLI.
  open?: number[];
  /// The turns that got an interrupt.
  readonly interrupted = new Set<number>();
  /// The tasks that the session's CLI got.
  private ran: number[] = [];

  waiting(): number[] {
    return this.tasks.flatMap((task, k) => (task.outcome ? [] : [k]));
  }

  private settle(k: number, error: string): void {
    this.tasks[k].outcome = { text: this.tasks[k].buffer, error };
  }

  private end(error: string): void {
    for (const k of this.waiting()) this.settle(k, error);
    this.open = undefined;
  }

  /// Applies `step` at the time `now`. False: the callers or the CLI cannot
  /// take this step in this state.
  apply(step: Step, now: number): boolean {
    const waiting = this.waiting();
    const head = this.open?.[0];
    switch (step) {
      case "run": {
        const behindWarmUp = waiting.length === 1 && this.open !== undefined
          && this.ran.length === 1 && this.ran[0] === waiting[0];
        if (this.tasks.length === HISTORY_TASKS || (waiting.length > 0 && !behindWarmUp)) return false;
        // The CLI still holds the turn of a task that timed out: a new CLI starts.
        if (this.open?.some((k) => this.tasks[k].outcome)) this.end("agent session reset");
        const cold = this.open === undefined;
        if (cold) {
          this.spawns++;
          this.open = [];
          this.ran = [];
        }
        const k = this.tasks.length;
        this.tasks.push({
          buffer: "", chunks: [], prompt: `${cold ? `recap${k} ` : ""}task${k}`, deadline: now + HISTORY_TIMEOUT_MS + k,
        });
        this.open!.push(k);
        this.ran.push(k);
        return true;
      }
      case "text": {
        if (head === undefined) return false;
        const task = this.tasks[head];
        if (!task.outcome) {
          task.buffer += `${task.buffer ? "\n\n" : ""}text${head}`;
          task.chunks.push(task.buffer);
        }
        return true;
      }
      case "result": {
        if (head === undefined) return false;
        this.open!.shift();
        if (this.tasks[head].outcome) return true;
        if (this.interrupted.has(head)) this.settle(head, "error_during_execution");
        else this.tasks[head].outcome = { text: `answer${head}` };
        return true;
      }
      case "timeout":
        if (waiting.length === 0) return false;
        this.settle(waiting[0], "timed out");
        // The timeout interrupts the turn that the CLI runs.
        if (head !== undefined) this.interrupted.add(head);
        return true;
      case "interrupt":
        if (head === undefined) return false;
        this.interrupted.add(head);
        return true;
      case "reset":
        this.end("agent session reset");
        return true;
      case "die":
        if (this.open === undefined) return false;
        this.end("agent session ended: boom");
        return true;
    }
  }
}

test("each task of a Claude session settles with the first event that reaches it, in every short order of events", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  // The session logs each run. Keep the log of some thousand runs out of the output.
  const write = process.stderr.write;
  process.stderr.write = (() => true) as typeof process.stderr.write;
  t.after(() => { process.stderr.write = write; });
  let now = 0;

  const play = async (history: Step[]): Promise<void> => {
    const { queryFn: fake, spawns } = makeFakeQuery();
    // A CLI that the session dropped does not stop at once here: `close` does
    // nothing. In the next step it sends a late text and a late result, and
    // then it ends. They must change nothing.
    const queryFn = ((...args: Parameters<QueryFn>) => ({ ...fake(...args), close: () => {} })) as unknown as QueryFn;
    let dropped: FakeSpawn | undefined;
    const session = new AgentSession(opts, queryFn);
    const model = new SessionModel();
    const results: (TaskResult | undefined)[] = [];
    const chunks: string[][] = [];
    // The reset at the end leaves no task of this history in the next one.
    for (const [i, step] of [...history, "reset" as const].entries()) {
      const label = `step ${i + 1} of: ${history.join(" ")}`;
      const head = model.open?.[0];
      const oldest = model.tasks[model.waiting()[0]];
      const cli = spawns.at(-1);
      if (dropped) {
        dropped.messages.push(textBlock("late text"));
        dropped.messages.push(success("late answer"));
        dropped.messages.end();
      }
      // A reset, or a run that starts a new CLI, drops the CLI that the session holds.
      const held = model.open !== undefined;
      const spawned = model.spawns;
      model.apply(step, now);
      dropped = held && step !== "die" && (model.open === undefined || model.spawns > spawned) ? cli : undefined;
      if (step === "run") {
        const k = results.length;
        results.push(undefined);
        chunks.push([]);
        void session.run(`task${k}`, { onText: (acc) => chunks[k].push(acc) }, HISTORY_TIMEOUT_MS + k, `recap${k} `)
          .then((result) => { results[k] = result; });
        assert.equal(spawns.length, model.spawns, label);
        assert.equal(await nextPrompt(spawns.at(-1)!), model.tasks[k].prompt, label);
      } else if (step === "text") {
        cli!.messages.push(textBlock(`text${head}`));
      } else if (step === "result") {
        cli!.messages.push(model.interrupted.has(head!)
          ? { type: "result", subtype: "error_during_execution", is_error: true }
          : success(`answer${head}`));
      } else if (step === "timeout") {
        t.mock.timers.tick(oldest.deadline - now);
        now = oldest.deadline;
      } else if (step === "reset") {
        session.reset();
      } else if (step === "interrupt") {
        await session.interrupt();
      } else {
        cli!.messages.push(streamFailure(new Error("boom")));
      }
      await setImmediate();
      assert.deepEqual(results, model.tasks.map((task) => task.outcome), label);
      assert.deepEqual(chunks, model.tasks.map((task) => task.chunks), label);
    }
  };

  let played = 0;
  const extend = async (history: Step[]): Promise<void> => {
    if (history.length === HISTORY_STEPS) {
      played++;
      await play(history);
      return;
    }
    for (const step of STEPS) {
      const next = [...history, step];
      const model = new SessionModel();
      if (next.every((s) => model.apply(s, 0))) await extend(next);
    }
  };
  await extend([]);
  t.diagnostic(`${played} histories`);
  assert.ok(played > 500, `only ${played} histories`);
});

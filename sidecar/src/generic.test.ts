import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { after, test } from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import fs from "node:fs";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import { setImmediate } from "node:timers/promises";
import { AsyncQueue, type TaskResult } from "./agent.js";
import { chatCompletions, ChatRefusal, type ChatEvent, type ChatMessage, type ChatRequest } from "./chatCompletions.js";
import { checkEndpoint } from "./endpointCheck.js";
import { exaSearch } from "./exa.js";
import { SYNTHETIC_HOME_ROOT, removeHome } from "./fakeModel.js";
import { fileToolProfile, runFileCall } from "./fileProcess.js";
import { GenericAgentSession, RESULT_CHARS, TOOL_ROUNDS } from "./generic.js";
import { genericTools, type ToolBox } from "./genericTools.js";
import type { FileToolResult } from "./localFiles.js";
import { cardLaneOptions } from "./lanes.js";
import { createAgent } from "./providers.js";
import { ClassifierSession, classifierOptions } from "./trigger.js";
import { mergeConfig } from "./config.js";

const base = { name: "x", systemPrompt: "sp", allowedTools: [] as string[] };

// The tests log each failed turn. Keep that out of the output.
const write = process.stderr.write;
process.stderr.write = (() => true) as typeof process.stderr.write;
after(() => { process.stderr.write = write; });

// ------------------------------------------------- the session, on a fake ChatFn

interface Call {
  request: ChatRequest;
  signal: AbortSignal;
  /// The stream of the turn. An `Error` makes it throw. It ignores the abort,
  /// so that a test can send late events.
  events: AsyncQueue<ChatEvent | Error>;
}

function controlledChat() {
  const calls: Call[] = [];
  const chat = async function* (request: ChatRequest, signal: AbortSignal): AsyncIterable<ChatEvent> {
    const events = new AsyncQueue<ChatEvent | Error>();
    calls.push({ request, signal, events });
    for await (const ev of events) {
      if (ev instanceof Error) throw ev;
      yield ev;
    }
  };
  return { calls, chat };
}

function answer(call: Call, text: string): void {
  call.events.push({ type: "text", text });
  call.events.end();
}

/// The messages of a call, on one line each: `user:task0`.
const sent = (call: Call): string[] => call.request.messages.map((m: ChatMessage) =>
  `${m.role}:${m.content}${m.role === "assistant" && m.calls ? `[${m.calls.map((c) => c.arguments)}]` : ""}`);

/// Ends a message of the model with one tool call.
function askTool(call: Call, args = "{}", name = "Read"): void {
  call.events.push({ type: "call", call: { id: "c", name, arguments: args } });
  call.events.end();
}

/// A tool set with one tool, whose results the test gives.
function controlledTools() {
  const uses: { input: unknown; signal: AbortSignal; resolve: (r: FileToolResult) => void }[] = [];
  const tools: ToolBox = {
    specs: () => [{ name: "Read", description: "d", parameters: {} }],
    note: () => "note",
    call: (_name, input, signal) => new Promise((resolve) => { uses.push({ input, signal, resolve }); }),
  };
  return { uses, tools };
}

test("#generic-session a warm turn sends the conversation, and only its first turn has the recap", async () => {
  const { calls, chat } = controlledChat();
  const session = new GenericAgentSession(base, chat);
  const first = session.run("one", undefined, undefined, "recap ");
  await setImmediate();
  answer(calls[0], "1");
  assert.deepEqual(await first, { text: "1" });
  const second = session.run("two", undefined, undefined, "recap ");
  await setImmediate();
  answer(calls[1], "2");
  await second;
  assert.deepEqual(sent(calls[0]), ["system:sp", "user:recap one"]);
  assert.deepEqual(sent(calls[1]), ["system:sp", "user:recap one", "assistant:1", "user:two"]);
});

test("#generic-session text and thinking reach the card as they arrive", async () => {
  const { calls, chat } = controlledChat();
  const seen: string[] = [];
  const session = new GenericAgentSession({ ...base, effort: "low" }, chat);
  const run = session.run("one", { onText: (t) => seen.push(t), onActivity: (a) => seen.push(`(${a})`) });
  await setImmediate();
  calls[0].events.push({ type: "thinking" });
  calls[0].events.push({ type: "text", text: "Ce" });
  answer(calls[0], "dar");
  assert.equal((await run).text, "Cedar");
  assert.deepEqual(seen, ["(Thinking…)", "Ce", "Cedar"]);
  assert.equal(calls[0].request.effort, "low");
});

test("#generic-session a failed turn keeps its text and names the cause", async () => {
  const { calls, chat } = controlledChat();
  const run = new GenericAgentSession(base, chat).run("one");
  await setImmediate();
  calls[0].events.push({ type: "text", text: "half" });
  calls[0].events.push(new Error("fetch failed", { cause: { code: "ECONNREFUSED" } }));
  assert.deepEqual(await run, { text: "half", error: "fetch failed (ECONNREFUSED)" });
});

test("#generic-limit a turn that would pass the limit starts a new conversation with the recap", async () => {
  const { calls, chat } = controlledChat();
  // sp, one, 1, two: 9 characters. With 2 and three: 15.
  const session = new GenericAgentSession(base, chat, undefined, 14);
  for (const [i, task] of ["one", "two", "three"].entries()) {
    const run = session.run(task, undefined, undefined, i === 0 ? undefined : "recap ");
    await setImmediate();
    answer(calls[i], String(i + 1));
    await run;
  }
  assert.deepEqual(sent(calls[1]), ["system:sp", "user:one", "assistant:1", "user:two"]);
  assert.deepEqual(sent(calls[2]), ["system:sp", "user:recap three"]);
});

test("#generic-limit a warm turn that the endpoint refuses as too long is asked once more, in a new conversation", async () => {
  const { calls, chat } = controlledChat();
  const session = new GenericAgentSession(base, chat);
  const first = session.run("one");
  await setImmediate();
  answer(calls[0], "1");
  await first;
  const second = session.run("two", undefined, undefined, "recap ");
  await setImmediate();
  calls[1].events.push(new ChatRefusal(400, "HTTP 400: too long"));
  await setImmediate();
  assert.deepEqual(sent(calls[2]), ["system:sp", "user:recap two"]);
  calls[2].events.push(new ChatRefusal(400, "HTTP 400: too long"));
  assert.deepEqual(await second, { text: "", error: "HTTP 400: too long" });
  assert.equal(calls.length, 3);
});

test("#generic-session the classifier runs on it with thinking off", async () => {
  const { calls, chat } = controlledChat();
  const session = new ClassifierSession(new GenericAgentSession(classifierOptions(mergeConfig({})), chat));
  const pass = session.classify("them: what is SCIM", [], "", "");
  await setImmediate();
  answer(calls[0], '{"triggers":[{"kind":"context","subject":"SCIM","query":"What is SCIM?"}]}');
  assert.deepEqual(await pass, { ok: true, triggers: [{ kind: "context", subject: "SCIM", query: "What is SCIM?" }] });
  assert.equal(calls[0].request.effort, "none");
});

test("#generic-tools a tool result goes back to the model, and the last message is the answer", async () => {
  const { calls, chat } = controlledChat();
  const { uses, tools } = controlledTools();
  const seen: string[] = [];
  const session = new GenericAgentSession(base, chat, tools);
  const run = session.run("one", { onText: (t) => seen.push(t), onActivity: (a) => seen.push(`(${a})`) });
  await setImmediate();
  calls[0].events.push({ type: "text", text: "first" });
  askTool(calls[0], '{"file_path":"/n/a.md"}');
  await setImmediate();
  assert.deepEqual(uses[0].input, { file_path: "/n/a.md" });
  uses[0].resolve({ text: "note text" });
  await setImmediate();
  assert.deepEqual(sent(calls[1]), [
    "system:sp", "user:note\n\none", 'assistant:first[{"file_path":"/n/a.md"}]', "tool:note text",
  ]);
  assert.equal(calls[1].request.tools?.length, 1);
  answer(calls[1], "final");
  assert.deepEqual(await run, { text: "final" });
  assert.deepEqual(seen, ["first", "(Reading a.md)", "first\n\nfinal"]);
});

test("#generic-session preliminary tool text cannot stand in for a missing final answer", async () => {
  const { calls, chat } = controlledChat();
  const { uses, tools } = controlledTools();
  const session = new GenericAgentSession(base, chat, tools);
  const run = session.run("one");
  await setImmediate();
  calls[0].events.push({ type: "text", text: "I'll look it up." });
  askTool(calls[0]);
  await setImmediate();
  uses[0].resolve({ text: "42" });
  await setImmediate();
  calls[1].events.end();
  assert.deepEqual(await run, { text: "", error: "the server gave an empty answer" });
  const next = session.run("two", undefined, undefined, "recap ");
  await setImmediate();
  assert.deepEqual(sent(calls[2]), ["system:sp", "user:note\n\nrecap two"]);
  answer(calls[2], "final");
  await next;
});

test("#generic-session a turn that fails after a tool call keeps the text of its last message only", async () => {
  for (const [last, text] of [["", ""], ["The result is", "The result is"]]) {
    const { calls, chat } = controlledChat();
    const { uses, tools } = controlledTools();
    const run = new GenericAgentSession(base, chat, tools).run("one");
    await setImmediate();
    calls[0].events.push({ type: "text", text: "I'll look it up." });
    askTool(calls[0]);
    await setImmediate();
    uses[0].resolve({ text: "42" });
    await setImmediate();
    if (last) calls[1].events.push({ type: "text", text: last });
    calls[1].events.push(new Error("the server filtered the answer"));
    assert.deepEqual(await run, { text, error: "the server filtered the answer" });
  }
});

test("#generic-tools a session with no tools offers none, whatever it is given", async () => {
  const { calls, chat } = controlledChat();
  void new GenericAgentSession({ ...base, noTools: true }, chat, controlledTools().tools).run("one");
  await setImmediate();
  assert.equal(calls[0].request.tools, undefined);
  assert.deepEqual(sent(calls[0]), ["system:sp", "user:one"]);
});

test("#generic-tools arguments that are not JSON run no tool, and do not stay in the conversation", async () => {
  const { calls, chat } = controlledChat();
  const { uses, tools } = controlledTools();
  void new GenericAgentSession(base, chat, tools).run("one");
  await setImmediate();
  askTool(calls[0], '{"file_');
  await setImmediate();
  assert.equal(uses.length, 0);
  assert.deepEqual(sent(calls[1]).slice(2), ["assistant:[{}]", "tool:The arguments of Read are not valid JSON."]);
});

test("#generic-tools a long result is cut, and a full conversation runs no more tools", async () => {
  const { calls, chat } = controlledChat();
  const { uses, tools } = controlledTools();
  void new GenericAgentSession(base, chat, tools, RESULT_CHARS).run("one");
  await setImmediate();
  askTool(calls[0]);
  await setImmediate();
  uses[0].resolve({ text: "x".repeat(RESULT_CHARS + 5) });
  await setImmediate();
  assert.match(calls[1].request.messages.at(-1)!.content, /^x{20000}\n\n\(Cut at 20000 characters\.\)$/);
  askTool(calls[1]);
  await setImmediate();
  assert.equal(uses.length, 1);
  assert.match(calls[2].request.messages.at(-1)!.content, /runs no more tools/);
});

test("#generic-tools a model that only calls tools is told to answer, and then fails", async () => {
  const { calls, chat } = controlledChat();
  let used = 0;
  const tools: ToolBox = { ...controlledTools().tools, call: async () => { used++; return { text: "r" }; } };
  const run = new GenericAgentSession(base, chat, tools).run("one");
  for (let i = 0; i < TOOL_ROUNDS + 2; i++) {
    await setImmediate();
    askTool(calls[i]);
  }
  assert.match((await run).error ?? "", /no answer after 22 requests/);
  assert.equal(used, TOOL_ROUNDS);
});

// Every short order of the events of one session, against a simple model: the
// oldest queued task starts when no task runs, a task settles with the first
// event that reaches it, and a turn sends exactly the complete turns since the
// last failure or stop. (`codex.test.ts` has the same test for Codex.)
// `call` ends the model's message with a tool call, and `result` gives the
// tool's result, which starts the next request of the same task.
type Step = "run" | "text" | "call" | "result" | "done" | "fails" | "timeout" | "reset" | "interrupt";
const STEPS: Step[] = ["run", "text", "call", "result", "done", "fails", "timeout", "reset", "interrupt"];
const HISTORY_STEPS = 6;
const HISTORY_TASKS = 3;
const HISTORY_TIMEOUT_MS = 1000;

class SessionModel {
  /// One entry for each run. Undefined while the task waits.
  readonly outcomes: (TaskResult | undefined)[] = [];
  /// The messages of each turn that started.
  readonly calls: string[][] = [];
  /// The task that runs: the text of the current message, and whether a tool
  /// runs. A tool call ends the message, whose text is then no answer.
  active?: { task: number; message: string; tool: boolean };
  private conversation: string[] = [];
  private queue: number[] = [];

  private drain(): void {
    const task = this.active ? undefined : this.queue.shift();
    if (task === undefined) return;
    this.active = { task, message: "", tool: false };
    const recap = this.conversation.length === 0 ? `recap${task} ` : "";
    this.conversation.push(`user:note\n\n${recap}task${task}`);
    this.calls.push(["system:sp", ...this.conversation]);
  }

  private finish(outcome: Omit<TaskResult, "text">, complete = false): void {
    const { task, message } = this.active!;
    this.outcomes[task] = { text: message, ...outcome };
    if (complete) this.conversation.push(`assistant:${message}`);
    else this.conversation = [];
    this.active = undefined;
    this.drain();
  }

  /// Applies `step`. False: the step cannot occur in this state.
  apply(step: Step): boolean {
    if (step === "run") {
      if (this.outcomes.length === HISTORY_TASKS) return false;
      this.queue.push(this.outcomes.push(undefined) - 1);
      this.drain();
      return true;
    }
    if (step === "reset" || step === "interrupt") {
      if (step === "interrupt" && !this.active) return false;
      const end = step === "reset" ? { error: "agent session reset" } : { contextLost: true };
      const queued = this.queue.splice(0);
      if (this.active) this.finish(end);
      this.conversation = [];
      for (const task of queued) this.outcomes[task] = { text: "", ...end };
      return true;
    }
    const active = this.active;
    if (!active || (step !== "timeout" && active.tool !== (step === "result"))) return false;
    if (step === "text") {
      active.message += "t";
    } else if (step === "call") {
      this.conversation.push(`assistant:${active.message}[{}]`);
      active.message = "";
      active.tool = true;
    } else if (step === "result") {
      this.conversation.push("tool:r");
      active.tool = false;
      this.calls.push(["system:sp", ...this.conversation]);
    }
    // Only the final message can answer the task.
    else if (step === "done") {
      if (active.message) this.finish({}, true);
      else this.finish({ error: "the server gave an empty answer" });
    }
    else this.finish({ error: step === "fails" ? "turn failed" : "timed out" });
    return true;
  }
}

test("#generic-session a session runs one turn at a time, in run order, in every short order of events", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });

  const play = async (history: Step[]): Promise<void> => {
    const { calls, chat } = controlledChat();
    const { uses, tools } = controlledTools();
    const session = new GenericAgentSession(base, chat, tools);
    const model = new SessionModel();
    const results: (TaskResult | undefined)[] = [];
    const texts: string[] = [];
    // The reset at the end leaves no task of this history in the next one.
    for (const [i, step] of [...history, "reset" as const].entries()) {
      const label = `step ${i + 1} of: ${history.join(" ")}`;
      const running = model.active && { ...model.active };
      const call = calls.at(-1);
      model.apply(step);
      if (step === "run") {
        const k = results.push(undefined) - 1;
        texts.push("");
        void session.run(`task${k}`, { onText: (text) => { texts[k] = text; } }, HISTORY_TIMEOUT_MS, `recap${k} `)
          .then((result) => { results[k] = result; });
      } else if (step === "text") {
        call!.events.push({ type: "text", text: "t" });
      } else if (step === "call") {
        askTool(call!);
      } else if (step === "result") {
        uses.at(-1)!.resolve({ text: "r" });
      } else if (step === "done") {
        call!.events.end();
      } else if (step === "fails") {
        call!.events.push(new Error("turn failed"));
      } else {
        if (step === "timeout") t.mock.timers.tick(HISTORY_TIMEOUT_MS);
        else if (step === "reset") session.reset();
        else await session.interrupt();
        // The stream of a stopped turn can still give text and end well.
        if (running) {
          assert.equal(call!.signal.aborted, true, label);
          if (running.tool) {
            assert.equal(uses.at(-1)!.signal.aborted, true, label);
            uses.at(-1)!.resolve({ text: "late" });
          } else answer(call!, "late");
        }
      }
      await setImmediate();
      assert.deepEqual(results, model.outcomes, label);
      assert.deepEqual(calls.map(sent), model.calls, label);
      assert.ok(texts.every((text) => !text.includes("late")), label);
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
      if (next.every((s) => model.apply(s))) await extend(next);
    }
  };
  await extend([]);
  t.diagnostic(`${played} histories`);
  assert.ok(played > 500, `only ${played} histories`);
});

// ------------------------------------------------- the adapter, on a real HTTP server

type Reply = (res: http.ServerResponse, body: Record<string, unknown>, req: http.IncomingMessage) => void;

/// An endpoint that answers each request with the next reply.
async function server(...replies: Reply[]) {
  const bodies: Record<string, unknown>[] = [];
  const srv = http.createServer((req, res) => {
    let raw = "";
    req.on("data", (d) => { raw += d; }).on("end", () => {
      const body = JSON.parse(raw) as Record<string, unknown>;
      bodies.push({ ...body, path: req.url, auth: req.headers.authorization });
      replies[bodies.length - 1](res, body, req);
    });
  });
  await new Promise<void>((done) => { srv.listen(0, "127.0.0.1", done); });
  after(() => { srv.closeAllConnections(); srv.close(); });
  return { bodies, srv, url: `http://127.0.0.1:${(srv.address() as AddressInfo).port}/v1/` };
}

const chunk = (delta: object, finish_reason: string | null = null) =>
  `data: ${JSON.stringify({ choices: [{ index: 0, delta, finish_reason }] })}\n\n`;
const stream = (...parts: (string | Buffer)[]): Reply => (res) => {
  res.writeHead(200, { "content-type": "text/event-stream" });
  for (const part of parts) res.write(part);
  res.end();
};
const refuse = (status: number, message: string): Reply => (res) => {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify({ error: { message } }));
};

async function collect(url: string, effort?: string, apiKey?: string): Promise<ChatEvent[]> {
  const chat = chatCompletions({ url, model: "m", apiKey });
  const got: ChatEvent[] = [];
  for await (const ev of chat({ messages: [{ role: "user", content: "hi" }], effort }, new AbortController().signal)) {
    got.push(ev);
  }
  return got;
}

test("#generic-http a request names the model, the effort and the key, and streams the answer", async () => {
  const { url, bodies } = await server(stream(
    ": ping\r\n\r\n", chunk({ role: "assistant", content: "" }), chunk({ reasoning_content: "hm" }),
    chunk({ content: "Ce" }), chunk({ content: "dar" }), chunk({}, "stop"), "data: [DONE]\n\n",
  ));
  assert.deepEqual(await collect(url, "low", "k"), [
    { type: "thinking" }, { type: "text", text: "Ce" }, { type: "text", text: "dar" },
  ]);
  assert.deepEqual(bodies, [{
    model: "m", messages: [{ role: "user", content: "hi" }], stream: true, reasoning_effort: "low",
    path: "/v1/chat/completions", auth: "Bearer k",
  }]);
});

test("#generic-http a request without a key or an effort sends neither", async () => {
  const { url, bodies } = await server(stream(chunk({ content: "a" }, "stop")));
  await collect(url);
  assert.equal(bodies[0].auth, undefined);
  assert.equal("reasoning_effort" in bodies[0], false);
});

test("#generic-http a character and a line split between two reads arrive whole", async () => {
  const bytes = Buffer.from(chunk({ content: "é" }, "stop"));
  const cut = bytes.indexOf(0xc3) + 1;
  const { url } = await server((res) => {
    res.writeHead(200);
    res.write(bytes.subarray(0, cut));
    setTimeout(() => res.end(bytes.subarray(cut)), 30);
  });
  assert.deepEqual(await collect(url), [{ type: "text", text: "é" }]);
});

test("#generic-http an endpoint that refuses the effort is asked without it, then and later", async () => {
  const ok = stream(chunk({ content: "a" }, "stop"));
  const { url, bodies } = await server(refuse(400, "Unsupported parameter: reasoning_effort"), ok, ok);
  const chat = chatCompletions({ url, model: "m" });
  for (let i = 0; i < 2; i++) {
    for await (const _ of chat({ messages: [], effort: "none" }, new AbortController().signal)) { /* read it all */ }
  }
  assert.deepEqual(bodies.map((b) => b.reasoning_effort), ["none", undefined, undefined]);
});

test("#generic-http each incomplete answer is an error", async () => {
  const { url } = await server(
    refuse(401, "bad key"),
    stream(chunk({ content: "a" })),
    stream(chunk({ content: "a" }, "length")),
    stream(`data: ${JSON.stringify({ error: { message: "out of memory" } })}\n\n`),
  );
  await assert.rejects(collect(url), (e: unknown) => e instanceof ChatRefusal && e.status === 401 && e.message === "HTTP 401: bad key");
  await assert.rejects(collect(url), /ended before the answer was complete/);
  await assert.rejects(collect(url), /length limit/);
  await assert.rejects(collect(url), /out of memory/);
});

test("#generic-http the finish reason eos is a complete answer", async () => {
  const { url } = await server(stream(chunk({ content: "Cedar" }, "eos"), "data: [DONE]\n\n"));
  assert.deepEqual(await collect(url), [{ type: "text", text: "Cedar" }]);
});

for (const reason of ["content_filter", "error", "unknown", "tool_calls"]) {
  test(`#generic-http partial text with finish reason ${reason} and no calls is incomplete`, async () => {
    const { url } = await server(stream(chunk({ content: "The result is" }, reason), "data: [DONE]\n\n"));
    await assert.rejects(collect(url), /filtered|complete|tool call/);
  });
}

test("#generic-http a redirect is refused, so the transcript goes only to the address that the user entered", async () => {
  const other = await server(stream(chunk({ content: "a" }, "stop")));
  const { url } = await server((res) => {
    res.writeHead(307, { location: `${other.url}chat/completions` });
    res.end();
  });
  await assert.rejects(collect(url));
  assert.equal(other.bodies.length, 0);
});

test("#generic-http a cancel closes the request, so the server stops its work", async () => {
  let closed: () => void;
  const gone = new Promise<void>((done) => { closed = done; });
  const { url } = await server((res) => {
    res.on("close", () => closed());
    res.writeHead(200);
    res.write(chunk({ content: "half" }));
  });
  const session = new GenericAgentSession(base, chatCompletions({ url, model: "m" }));
  const run = session.run("one", { onText: () => void session.interrupt() });
  assert.deepEqual(await run, { text: "half", contextLost: true });
  await gone;
});

test("#generic-tools the tools go to the endpoint, and a call that comes in parts arrives whole", async () => {
  const part = (index: number, f: object, id?: string) => chunk({ tool_calls: [{ index, ...(id ? { id } : {}), function: f }] });
  const { url, bodies } = await server(stream(
    chunk({ content: "a" }), part(0, { name: "Read", arguments: "" }, "x"), part(0, { arguments: '{"file' }),
    part(0, { arguments: '_path":"/a"}' }), part(1, { name: "Glob", arguments: "{}" }), chunk({}, "tool_calls"),
  ));
  const messages: ChatMessage[] = [
    { role: "assistant", content: "", calls: [{ id: "p", name: "Read", arguments: "{}" }] },
    { role: "tool", callId: "p", content: "r" },
  ];
  const got: ChatEvent[] = [];
  const tools = [{ name: "Read", description: "d", parameters: { type: "object" } }];
  for await (const ev of chatCompletions({ url, model: "m" })({ messages, tools }, new AbortController().signal)) got.push(ev);
  assert.deepEqual(got, [
    { type: "text", text: "a" },
    { type: "call", call: { id: "x", name: "Read", arguments: '{"file_path":"/a"}' } },
    { type: "call", call: { id: "call_1", name: "Glob", arguments: "{}" } },
  ]);
  assert.deepEqual(bodies[0].messages, [
    { role: "assistant", content: "", tool_calls: [{ id: "p", type: "function", function: { name: "Read", arguments: "{}" } }] },
    { role: "tool", tool_call_id: "p", content: "r" },
  ]);
  assert.deepEqual(bodies[0].tools, [{ type: "function", function: tools[0] }]);
});

// ------------------------------------------------- web search

const rpc = (result: object): Reply => (res) => {
  res.writeHead(200, { "content-type": "text/event-stream" });
  res.end(`event: message\ndata: ${JSON.stringify({ jsonrpc: "2.0", id: 1, result })}\n\n`);
};

test("#generic-search a search returns the text of Exa's tool, as an event or as JSON", async () => {
  const { url, bodies } = await server(
    rpc({ content: [{ type: "text", text: "Title: A" }] }),
    (res) => { res.writeHead(200, { "content-type": "application/json" }); res.end('{"result":{"content":[]}}'); },
  );
  const search = exaSearch(undefined, url);
  assert.equal(await search("what is A", new AbortController().signal), "Title: A");
  assert.equal(await search("B", new AbortController().signal), "No results.");
  assert.deepEqual((bodies[0].params as { arguments: object }).arguments, {
    query: "what is A", objective: "what is A", numResults: 5,
  });
});

test("#generic-search a rate limit in either form, and an error, fail the search", async () => {
  const { url } = await server(
    refuse(429, "slow down"), rpc({ content: [], _meta: { "ai.exa/rateLimited": true } }),
    rpc({ isError: true, content: [{ text: "bad query" }] }),
  );
  const search = exaSearch("k", url);
  await assert.rejects(search("a", new AbortController().signal), /search limit is reached/);
  await assert.rejects(search("a", new AbortController().signal), /search limit is reached/);
  await assert.rejects(search("a", new AbortController().signal), /bad query/);
});

test("#generic-search the key goes in Exa's header", async () => {
  let key: unknown;
  const { url } = await server((res, body, req) => { key = req.headers["x-api-key"]; rpc({ content: [] })(res, body, req); });
  await exaSearch("k", url)("a", new AbortController().signal);
  assert.equal(key, "k");
});

// ------------------------------------------------- the tool set and the file process

/// A home with a note in a readable folder, one outside it, and a key.
function fakeHome(): { home: string; notes: string } {
  const home = fs.realpathSync(fs.mkdtempSync(path.join(SYNTHETIC_HOME_ROOT, "advisor-generic-")));
  after(() => removeHome(home));
  const notes = path.join(home, "Notes");
  for (const [file, text] of [["Notes/a.md", "cedar"], ["Private/p.md", "private plan"], [".ssh/id_rsa", "PRIVATE KEY"]]) {
    fs.mkdirSync(path.join(home, path.dirname(file)), { recursive: true });
    fs.writeFileSync(path.join(home, file), text);
  }
  return { home, notes };
}

test("#generic-tools only what the user turned on is offered, and a call for anything else is refused", async () => {
  const { home, notes } = fakeHome();
  let folders: string[] = [];
  const runFile = async () => ({ text: "ran" });
  const names = (t: ToolBox) => t.specs().map((s) => s.name);
  const off = genericTools({ home, folders: () => folders, runFile });
  assert.deepEqual(names(off), []);
  assert.match(off.note(), /You have no tools\. You cannot search the web/);
  const refused = await off.call("WebSearch", { query: "a" }, new AbortController().signal);
  assert.equal(refused.isError, true);
  folders = [notes];
  assert.deepEqual(names(off), ["Read", "Grep", "Glob"]);
  assert.match(off.note(), /only inside these folders: .*Notes/);
  const on = genericTools({ home, folders: () => [], runFile, search: async (q) => { if (q === "bad") throw new Error("limit"); return `found ${q}`; } });
  assert.deepEqual(names(on), ["WebSearch"]);
  assert.deepEqual(await on.call("WebSearch", { query: "a" }, new AbortController().signal), { text: "found a" });
  assert.deepEqual(await on.call("WebSearch", { query: "bad" }, new AbortController().signal), { text: "WebSearch failed: limit", isError: true });
  assert.equal((await on.call("Bash", {}, new AbortController().signal)).isError, true);
});

const darwin = { skip: process.platform !== "darwin" ? "requires macOS Seatbelt" : false };

test("#generic-files a call reads the readable folder, and nothing else in the home folder", darwin, async () => {
  const { home, notes } = fakeHome();
  const tools = genericTools({ home, folders: () => [notes], runFile: runFileCall });
  const read = (file: string) => tools.call("Read", { file_path: path.join(home, file) }, new AbortController().signal);
  assert.deepEqual(await read("Notes/a.md"), { text: "     1\tcedar" });
  for (const file of ["Private/p.md", ".ssh/id_rsa"]) {
    const got = await read(file);
    assert.equal(got.isError, true);
    assert.doesNotMatch(got.text, /private plan|PRIVATE KEY/);
  }
  const found = await tools.call("Grep", { path: notes, pattern: "ced" }, new AbortController().signal);
  assert.deepEqual(found, { text: path.join(notes, "a.md") });
});

test("#generic-files the profile alone refuses the rest of the home folder, writes and the network", darwin, async () => {
  const { home, notes } = fakeHome();
  const { url } = await server();
  const { spawnSync } = await import("node:child_process");
  const probe = (code: string) => spawnSync("/usr/bin/sandbox-exec",
    ["-p", fileToolProfile(home, [notes]), process.execPath, "-e", code], { cwd: "/", env: {}, encoding: "utf8" });
  const read = (file: string) => probe(`process.stdout.write(require("fs").readFileSync(${JSON.stringify(path.join(home, file))}))`);
  assert.equal(read("Notes/a.md").stdout, "cedar");
  assert.match(read("Private/p.md").stderr, /EPERM/);
  assert.match(read(".ssh/id_rsa").stderr, /EPERM/);
  for (const file of [path.join(notes, "new"), "/private/tmp/advisor-generic-new"]) {
    assert.match(probe(`require("fs").writeFileSync(${JSON.stringify(file)}, "x")`).stderr, /EPERM/);
  }
  assert.match(probe(`fetch(${JSON.stringify(url)}).catch((e) => console.error(e.cause.code))`).stderr, /EPERM/);
});

// `readableRoots` drops a folder that holds a store, so no read can show this
// second layer. The last rule that matches wins, so the order is the claim.
test("#generic-files the last read rule of the profile refuses the credential stores", () => {
  const { home, notes } = fakeHome();
  const rules = fileToolProfile(home, [notes]).split("\n").filter((l) => l.includes(" file-read* "));
  const last = rules.at(-1) ?? "";
  assert.ok(last.startsWith("(deny ") && last.includes(`(subpath "${home}/.ssh")`), last);
});

test("#generic-files a cancel, and the time limit, end a search that never ends", darwin, async () => {
  const { home, notes } = fakeHome();
  fs.writeFileSync(path.join(notes, "b.md"), `${"a".repeat(60)}!`);
  const call = { home, cwd: home, folders: [notes], name: "Grep", input: { path: notes, pattern: "^(a+)+$" } };
  const limited = await runFileCall(call, new AbortController().signal, { timeoutMs: 700 });
  assert.match(limited.text, /no result in 0\.7 s/);
  const cancel = new AbortController();
  setTimeout(() => cancel.abort(), 300);
  assert.equal((await runFileCall(call, cancel.signal)).isError, true);
});

test("#generic-files the file process starts from an app in the home folder, with only its own modules", darwin, async () => {
  const { home, notes } = fakeHome();
  const dist = path.join(home, "Applications", "sidecar", "dist");
  fs.mkdirSync(dist, { recursive: true });
  for (const m of ["localFilesCall.js", "localFiles.js", "toolPolicy.js"]) {
    fs.copyFileSync(new URL(`./${m}`, import.meta.url), path.join(dist, m));
  }
  fs.copyFileSync(new URL("../package.json", import.meta.url), path.join(path.dirname(dist), "package.json"));
  const call = { home, cwd: home, folders: [notes], name: "Read", input: { file_path: path.join(notes, "a.md") } };
  assert.deepEqual(await runFileCall(call, new AbortController().signal, { dist }), { text: "     1\tcedar" });
});

// ------------------------------------------------- the provider and its settings

test("#generic-provider the settings choose the server and the model, and the defaults choose none", async () => {
  const c = mergeConfig({});
  assert.deepEqual([c.endpointUrl, c.endpointModel, c.webSearch], ["", "", false]);
  const { url, bodies } = await server(stream(chunk({ content: "a" }, "stop")), stream(chunk({ content: "b" }, "stop")));
  const config = mergeConfig({ provider: "openaiCompatible", model: "opus", endpointUrl: ` ${url} `, endpointModel: "m", webSearch: true });
  assert.equal((await createAgent(config.provider, cardLaneOptions(config, "research0")).run("t")).text, "a");
  assert.equal((await createAgent(config.provider, classifierOptions(config)).run("t")).text, "b");
  assert.deepEqual(bodies.map((b) => b.model), ["m", "m"]);
  const tools = bodies[0].tools as { function: { name: string } }[];
  assert.ok(tools.some((f) => f.function.name === "WebSearch"));
  assert.equal(bodies[1].tools, undefined);
});

test("#generic-provider a missing or wrong setting fails the card, and no other provider answers", async () => {
  for (const [settings, why] of [
    [{}, /no server URL is set/], [{ endpointUrl: "http://a/v1" }, /no model is set/],
    [{ endpointUrl: "localhost:8080", endpointModel: "m" }, /not an http or https address/],
  ] as const) {
    const config = mergeConfig({ provider: "openaiCompatible", ...settings });
    const agent = createAgent(config.provider, cardLaneOptions(config, "research0"));
    assert.ok(agent instanceof GenericAgentSession);
    assert.match((await agent.run("t")).error ?? "", why);
  }
});

test("#generic-check the test says whether the server answers, calls a tool and can search", async () => {
  const gives = (...evs: ChatEvent[]) => async function* () { yield* evs; };
  const call: ChatEvent = { type: "call", call: { id: "c", name: "check", arguments: '{"word":"cedar"}' } };
  let clock = 0;
  const check = (chat: Parameters<typeof checkEndpoint>[0], search?: Parameters<typeof checkEndpoint>[1]) =>
    checkEndpoint(chat, search, new AbortController().signal, (e) => (e as Error).message, () => (clock += 500));
  assert.deepEqual(await check(gives(call)), { ok: true, message: "The model answered in 0.5 s and can use tools." });
  assert.match((await check(gives({ type: "text", text: "cedar" }))).message, /did not call a tool/);
  assert.match((await check(gives({ type: "thinking" }))).message, /empty answer/);
  assert.deepEqual(await check(() => { throw new Error("no"); }), { ok: false, message: "The test failed: no." });
  assert.match((await check(gives(call), async () => "r")).message, /Web search works/);
  const failed = await check(gives(call), async () => { throw new Error("limit"); });
  assert.deepEqual([failed.ok, /web search failed: limit/.test(failed.message)], [false, true]);
});

test("#generic-provider a session start on a wrong server shows one failed card with the reason", async (t) => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "advisor-start-"));
  const dir = path.join(home, "Library/Application Support/Advisor");
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "config.json"), JSON.stringify({ provider: "openaiCompatible", endpointUrl: "http://a/v1" }));
  const child = spawn(process.execPath, [path.join(import.meta.dirname, "main.js")], { env: { HOME: home }, stdio: ["pipe", "pipe", "ignore"] });
  t.after(() => { child.kill(); fs.rmSync(home, { recursive: true, force: true }); });
  child.stdin.write(JSON.stringify({ type: "session_start", sessionId: "s", ts: 0 }) + "\n");
  for await (const line of createInterface({ input: child.stdout })) {
    const msg = JSON.parse(line) as { type: string; state?: string; body?: string };
    if (msg.type !== "card") continue;
    assert.equal(msg.state, "failed");
    assert.match(msg.body ?? "", /no model is set/);
    return;
  }
  assert.fail("no card came");
});

// ------------------------------------------------------------------- the keys

const KEY = "sk-fake/key-0123456789";

/// The errors of a card and of a search, from a server that answers with
/// `status` and `body`.
async function errorsFrom(status: number, body: string, key = KEY): Promise<string[]> {
  const s = http.createServer((req, res) => { req.resume(); res.writeHead(status, { "content-type": "text/event-stream" }).end(body); });
  await new Promise<void>((ok) => s.listen(0, "127.0.0.1", ok));
  after(() => s.close());
  const url = `http://127.0.0.1:${(s.address() as AddressInfo).port}`;
  const agent = new GenericAgentSession({ name: "keys", systemPrompt: "s", allowedTools: [] } as never, chatCompletions({ url, model: "m", apiKey: key }));
  const search = await exaSearch(key, url)("q", new AbortController().signal).then(() => "no error", (e) => String(e));
  return [(await agent.run("t")).error ?? "no error", search];
}

test("#generic-keys no error holds the key, or a part of it", async () => {
  const quoted = JSON.stringify(KEY).replace("/", "\\/");
  for (const [status, body] of [
    [401, JSON.stringify({ error: { message: `bad key Bearer ${KEY}` } })],
    [401, `<p>bad key ${KEY}</p>`],
    [401, `{"detail": ${quoted}}`],
    // The cut at 200 characters falls in the key.
    [401, `${"x".repeat(190)}${KEY}`],
    [200, `data: ${JSON.stringify({ error: { message: `bad key ${KEY}` } })}\n\n`],
    [200, `data: ${KEY} is bad\n\n`],
  ] as const) {
    for (const error of await errorsFrom(status, body)) {
      assert.notEqual(error, "no error");
      assert.doesNotMatch(error, /sk-fake|0123/, `${status} ${body}`);
    }
  }
});

test("#generic-keys a key that no header can hold fails with a reason that does not quote it", async () => {
  for (const key of ["sk-fake\n0123", "sk-fake 0123", "sk-fake\u20140123"]) {
    for (const error of await errorsFrom(200, "", key)) {
      assert.match(error, /API key has a space, a line break or another character/);
      assert.doesNotMatch(error, /sk-fake|0123/);
    }
  }
});

test("#generic-keys a URL that holds a user name or password is refused, and not quoted", async () => {
  const config = mergeConfig({ provider: "openaiCompatible", endpointUrl: "http://me:secret@127.0.0.1:9/v1", endpointModel: "m" });
  const { error } = await createAgent(config.provider, cardLaneOptions(config, "research0")).run("t");
  assert.match(error ?? "", /holds a user name or password/);
  assert.doesNotMatch(error ?? "", /secret/);
});

test("#generic-keys the key goes only to the address that it was saved for", async (t) => {
  t.after(() => { delete process.env.ADVISOR_ENDPOINT_API_KEY; delete process.env.ADVISOR_ENDPOINT_KEY_ORIGIN; });
  const seen: (string | undefined)[] = [];
  const s = http.createServer((req, res) => {
    req.resume();
    seen.push(req.headers.authorization);
    res.end(`data: ${JSON.stringify({ choices: [{ delta: { content: "a" }, finish_reason: "stop" }] })}\n\n`);
  });
  await new Promise<void>((ok) => s.listen(0, "127.0.0.1", ok));
  after(() => s.close());
  const origin = `http://127.0.0.1:${(s.address() as AddressInfo).port}`;
  const config = mergeConfig({ provider: "openaiCompatible", endpointUrl: `${origin}/v1`, endpointModel: "m" });
  const run = () => createAgent(config.provider, cardLaneOptions(config, "research0")).run("t");
  process.env.ADVISOR_ENDPOINT_API_KEY = KEY;
  process.env.ADVISOR_ENDPOINT_KEY_ORIGIN = "https://other.example";
  assert.match((await run()).error ?? "", /API key is for another server/);
  delete process.env.ADVISOR_ENDPOINT_KEY_ORIGIN;
  assert.match((await run()).error ?? "", /API key is for another server/);
  assert.deepEqual(seen, []);
  process.env.ADVISOR_ENDPOINT_KEY_ORIGIN = origin;
  assert.equal((await run()).text, "a");
  assert.deepEqual(seen, [`Bearer ${KEY}`]);
});

test("#generic-session an answer with no text is an error", async () => {
  for (const events of [[], [{ type: "thinking" }], [{ type: "text", text: " \n" }]] as ChatEvent[][]) {
    const agent = new GenericAgentSession({ name: "empty", systemPrompt: "s", allowedTools: [] } as never, async function* () { yield* events; });
    assert.equal((await agent.run("t")).error, "the server gave an empty answer");
  }
});

test("#generic-check a tool call counts only with the arguments that the test asked for", async () => {
  const check = (args: string) => checkEndpoint(
    async function* () { yield { type: "call", call: { id: "c", name: "check", arguments: args } }; },
    undefined, new AbortController().signal, String);
  assert.equal((await check('{"word":"Cedar"}')).ok, true);
  for (const args of ["{bad", "", "{}", "null", '{"word":5}', '{"word":"oak"}']) {
    const report = await check(args);
    assert.equal(report.ok, false, args);
    assert.match(report.message, /wrong arguments/);
  }
});

test("#generic-check the test asks a second time before it says that tool calls fail", async () => {
  const text: ChatEvent = { type: "text", text: "cedar" };
  const call = (args: string): ChatEvent => ({ type: "call", call: { id: "c", name: "check", arguments: args } });
  const good = call('{"word":"cedar"}');
  for (const [replies, ok, asked] of [
    [[good], true, 1], [[text, good], true, 2], [[call("{}"), good], true, 2], [[text, text, good], false, 2],
  ] as [ChatEvent[], boolean, number][]) {
    let requests = 0;
    const report = await checkEndpoint(async function* () { yield replies[requests++]; }, undefined, new AbortController().signal, String);
    assert.deepEqual([report.ok, requests], [ok, asked]);
  }
});

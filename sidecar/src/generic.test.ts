import { after, test } from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import type { AddressInfo } from "node:net";
import { setImmediate } from "node:timers/promises";
import { AsyncQueue, type TaskResult } from "./agent.js";
import { chatCompletions, ChatRefusal, type ChatEvent, type ChatMessage, type ChatRequest } from "./chatCompletions.js";
import { GenericAgentSession } from "./generic.js";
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
const sent = (call: Call): string[] => call.request.messages.map((m: ChatMessage) => `${m.role}:${m.content}`);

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
  const session = new GenericAgentSession(base, chat, 14);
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

// Every short order of the events of one session, against a simple model: the
// oldest queued task starts when no task runs, a task settles with the first
// event that reaches it, and a turn sends exactly the complete turns since the
// last failure or stop. (`codex.test.ts` has the same test for Codex.)
type Step = "run" | "text" | "done" | "fails" | "timeout" | "reset" | "interrupt";
const STEPS: Step[] = ["run", "text", "done", "fails", "timeout", "reset", "interrupt"];
const HISTORY_STEPS = 6;
const HISTORY_TASKS = 3;
const HISTORY_TIMEOUT_MS = 1000;

class SessionModel {
  /// One entry for each run. Undefined while the task waits.
  readonly outcomes: (TaskResult | undefined)[] = [];
  /// The messages of each turn that started.
  readonly calls: string[][] = [];
  active?: { task: number; text: string };
  private conversation: string[] = [];
  private queue: number[] = [];

  private drain(): void {
    const task = this.active ? undefined : this.queue.shift();
    if (task === undefined) return;
    this.active = { task, text: "" };
    this.conversation.push(this.conversation.length === 0 ? `user:recap${task} task${task}` : `user:task${task}`);
    this.calls.push(["system:sp", ...this.conversation]);
  }

  private finish(outcome: Omit<TaskResult, "text">, complete = false): void {
    const { task, text } = this.active!;
    this.outcomes[task] = { text, ...outcome };
    if (complete) this.conversation.push(`assistant:${text}`);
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
    if (!this.active) return false;
    if (step === "text") this.active.text += "t";
    else if (step === "done") this.finish({}, true);
    else this.finish({ error: step === "fails" ? "turn failed" : "timed out" });
    return true;
  }
}

test("#generic-session a session runs one turn at a time, in run order, in every short order of events", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });

  const play = async (history: Step[]): Promise<void> => {
    const { calls, chat } = controlledChat();
    const session = new GenericAgentSession(base, chat);
    const model = new SessionModel();
    const results: (TaskResult | undefined)[] = [];
    const texts: string[] = [];
    // The reset at the end leaves no task of this history in the next one.
    for (const [i, step] of [...history, "reset" as const].entries()) {
      const label = `step ${i + 1} of: ${history.join(" ")}`;
      const running = model.active !== undefined;
      const call = calls.at(-1);
      model.apply(step);
      if (step === "run") {
        const k = results.push(undefined) - 1;
        texts.push("");
        void session.run(`task${k}`, { onText: (text) => { texts[k] = text; } }, HISTORY_TIMEOUT_MS, `recap${k} `)
          .then((result) => { results[k] = result; });
      } else if (step === "text") {
        call!.events.push({ type: "text", text: "t" });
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
          answer(call!, "late");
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

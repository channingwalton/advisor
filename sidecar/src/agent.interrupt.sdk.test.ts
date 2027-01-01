import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import { AgentSession } from "./agent.js";
import { fakeModelQuery, removeHome, sse, SYNTHETIC_HOME_ROOT } from "./fakeModel.js";

// What the real Claude CLI does with a turn that is interrupted or
// that fails. The sidecar relies on it in two places (see quint/README.md):
// - An interrupted turn ends with a `result`. So a task that waits behind it
//   in the same CLI gets its own result, not the result of the turn before it.
//   Without it, a warm-up that times out can take the result of the next
//   task. The history test of agent.test.ts has a fake CLI with this behaviour.
// - A first turn that fails or is interrupted stays in the conversation, with
//   its recap. So the conversation holds the session prompt that the recap
//   carried (quint/ClassifierSession.qnt; ClassifierSessionLostColdTurn shows
//   what goes wrong without).

/// How the fake model answers one request: never, with a 400, or with text.
type Reply = "hold" | "error400" | "answer";

/// The task that a request ends with. A repeat can differ from its request in
/// the reminders that the CLI puts before the task, but not in this.
const taskOf = (turns: string[]): string | undefined => turns.at(-1)?.split("\n").at(-1);

/// A fake Messages API that answers the requests as `plan` says (request `i`
/// answers "answer i"), and keeps the text of the user turns of each request.
/// Newer CLIs send a request again after a 400, without some of its options.
/// Such a repeat gets the 400 again and is not one more request.
async function fakeApi(plan: Reply[]) {
  const requests: string[][] = [];
  const held: http.ServerResponse[] = [];
  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      if (!req.url?.startsWith("/v1/messages") || req.url.includes("count_tokens")) {
        res.writeHead(200, { "content-type": "application/json" });
        res.end("{}");
        return;
      }
      const messages = (JSON.parse(body).messages ?? []) as { role: string; content: string | { text?: string }[] }[];
      const turns = messages.filter((m) => m.role === "user").map((m) =>
        typeof m.content === "string" ? m.content : m.content.map((c) => c.text ?? "").join("\n"));
      const last = requests.length - 1;
      const repeat = plan[last] === "error400" && taskOf(turns) === taskOf(requests[last]);
      const i = repeat ? last : requests.length;
      requests[i] = turns;
      const reply = plan[i] ?? "answer";
      if (reply === "hold") {
        held.push(res);
      } else if (reply === "error400") {
        res.writeHead(400, { "content-type": "application/json" });
        res.end(JSON.stringify({ type: "error", error: { type: "invalid_request_error", message: "bad request" } }));
      } else {
        sse(res, [{ type: "text", text: `answer ${i}` }], "end_turn");
      }
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as { port: number };
  const close = () => {
    for (const res of held) res.destroy();
    server.close();
  };
  return { port, requests, close };
}

/// An AgentSession on the real CLI against `api`, in a synthetic home.
function withSession(
  plan: Reply[],
  body: (session: AgentSession, requests: string[][]) => Promise<void>
): () => Promise<void> {
  return async () => {
    const home = fs.realpathSync(fs.mkdtempSync(path.join(SYNTHETIC_HOME_ROOT, "advisor-sdk-interrupt-")));
    fs.mkdirSync(path.join(home, ".claude"));
    fs.mkdirSync(path.join(home, "work"));
    const api = await fakeApi(plan);
    const session = new AgentSession(
      {
        name: "sdk-interrupt", systemPrompt: "test", model: "claude-test", allowedTools: [],
        cwd: path.join(home, "work"), home, readableFolders: () => [],
      },
      fakeModelQuery(home, api.port)
    );
    try {
      await body(session, api.requests);
    } finally {
      session.reset();
      api.close();
      removeHome(home);
    }
  };
}

async function until(what: string, ok: () => boolean, ms: number): Promise<void> {
  const end = Date.now() + ms;
  while (!ok()) {
    if (Date.now() > end) assert.fail(`timed out waiting for: ${what}`);
    await sleep(100);
  }
}

/// The tasks that wait for a result in `session`.
const pending = (session: AgentSession): unknown[] => session["pending"];

test(
  "an interrupted turn ends with a result, so the task that waits behind it gets its own answer",
  withSession(["hold", "answer"], async (session, requests) => {
    // The warm-up at a session start, with the first card behind it.
    const warmUp = session.run("WARM-UP", undefined, 4_000);
    await until("the warm-up reaches the model", () => requests.length > 0, 30_000);
    const card = session.run("CARD", undefined, 30_000);

    assert.equal((await warmUp).error, "timed out");
    const answer = await card;
    assert.equal(answer.error, undefined);
    assert.equal(answer.text, "answer 1");
    assert.match(requests[1].at(-1) ?? "", /CARD/);
    assert.deepEqual(pending(session), []);
  })
);

test(
  "a first turn that fails stays in the conversation with its recap",
  withSession(["error400", "answer"], async (session, requests) => {
    const first = await session.run("FIRST", undefined, 30_000, "RECAP-ONE\n\n");
    assert.ok(first.error, "the first turn fails");

    const second = await session.run("SECOND", undefined, 30_000, "RECAP-TWO\n\n");
    assert.equal(second.text, "answer 1");
    const held = requests[1].join("\n");
    assert.match(held, /RECAP-ONE\s+FIRST/, "the conversation keeps the failed turn and its recap");
    assert.doesNotMatch(held, /RECAP-TWO/, "the conversation goes on, so the second turn has no recap");
  })
);

test(
  "a first turn that is interrupted stays in the conversation with its recap",
  withSession(["hold", "answer"], async (session, requests) => {
    const first = await session.run("FIRST", undefined, 4_000, "RECAP-ONE\n\n");
    assert.equal(first.error, "timed out");
    // The interrupted turn's result arrives after the timeout. Until it does,
    // the next run recycles the session and starts a new conversation.
    await until("the interrupted turn's result", () => pending(session).length === 0, 15_000);

    const second = await session.run("SECOND", undefined, 30_000, "RECAP-TWO\n\n");
    assert.equal(second.text, "answer 1");
    const held = requests[1].join("\n");
    assert.match(held, /RECAP-ONE\s+FIRST/, "the conversation keeps the interrupted turn and its recap");
    assert.doesNotMatch(held, /RECAP-TWO/, "the conversation goes on, so the second turn has no recap");
  })
);

/// Replays the traces of quint/ClassifierSession.qnt on the real
/// ClassifierSession. A fake agent plays the environment of the spec: it keeps
/// the session prompt that its conversation holds, from the recap and the
/// prompt text of each turn, and ends each turn as the trace says. After each
/// step the test checks the private fields, the prompt text, the recap, the
/// result and the conversation against the state of the spec.
/// `quint/generate-traces.sh` writes the traces (see quint/README.md).
import { test } from "node:test";
import assert from "node:assert/strict";
import { ClassifierSession, SESSION_CONTEXT_REMOVED } from "./trigger.js";
import { sessionContextPrefix } from "./prompts.js";
import type { Agent, TaskResult } from "./agent.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

type Conversation = { tag: "Fresh" } | { tag: "Holds"; prompt: string };
type Outcome = "Ok" | "FailKept" | "FailDropped" | "FailLost";

/// The session prompt in a block that `sessionContextPrefix` made, or "".
function promptIn(text: string): string {
  const head = sessionContextPrefix("\u0000").split("\u0000")[0];
  if (!text.startsWith(head)) return "";
  return text.slice(head.length, text.indexOf("\n\n", head.length));
}

/// The agent as the spec's environment sees it.
class FakeAgent implements Agent {
  conv: Conversation = { tag: "Fresh" };
  resets = 0;
  runs = 0;
  /// How the next turn ends. The test sets it before each call.
  outcome: Outcome = "Ok";
  lastTask = "";
  lastRecap: string | undefined;

  async run(task: string, _progress?: unknown, _timeoutMs?: number, recap?: string): Promise<TaskResult> {
    this.runs++;
    this.lastTask = task;
    this.lastRecap = recap;
    const cold = this.conv.tag === "Fresh";
    let reached: Conversation = cold ? { tag: "Holds", prompt: promptIn(recap ?? "") } : this.conv;
    if (task.startsWith(SESSION_CONTEXT_REMOVED)) reached = { tag: "Holds", prompt: "" };
    else if (promptIn(task) !== "") reached = { tag: "Holds", prompt: promptIn(task) };
    switch (this.outcome) {
      case "Ok":
      case "FailKept":
        this.conv = reached;
        break;
      case "FailDropped":
        this.conv = { tag: "Fresh" };
        break;
      case "FailLost":
        if (cold) this.conv = { tag: "Holds", prompt: "" };
        break;
    }
    return this.outcome === "Ok" ? { text: '{"triggers": []}' } : { text: "", error: "turn failed" };
  }

  reset(): void {
    this.resets++;
    this.conv = { tag: "Fresh" };
  }

  async interrupt(): Promise<void> {}
}

function conversation(v: unknown): Conversation {
  const { tag, value } = itf.variant(v);
  return tag === "Holds" ? { tag, prompt: itf.str(value) } : { tag: "Fresh" };
}

function spec(state: ItfState) {
  const known = itf.variant(state.variable("lastContext"));
  return {
    passes: itf.int(state.variable("passes")),
    lastContext: known.tag === "KnownContext" ? itf.str(known.value) : undefined,
    recapPending: itf.bool(state.variable("recapPending")),
    conv: conversation(state.variable("conv")),
    resets: itf.int(state.variable("agentResets")),
    runs: itf.int(state.variable("runs")),
  };
}

function real(session: ClassifierSession, agent: FakeAgent) {
  return {
    passes: session["passes"],
    lastContext: session["lastContext"],
    recapPending: session["recapPending"],
    conv: agent.conv,
    resets: agent.resets,
    runs: agent.runs,
  };
}

/// The prompt text that the spec says the pass sends before the window.
function updateText(v: unknown): string {
  const { tag, value } = itf.variant(v);
  if (tag === "SendContext") return sessionContextPrefix(itf.str(value));
  if (tag === "Removed") return SESSION_CONTEXT_REMOVED;
  return "";
}

const traces = loadTraces(traceFolder("ClassifierSession"));

test("the ClassifierSession traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`ClassifierSession follows the Quint trace ${file}`, async () => {
    const agent = new FakeAgent();
    // LIMIT is a constant of the spec instance (ClassifierSessionSmall).
    const session = new ClassifierSession(agent, 3);
    assert.deepEqual(real(session, agent), spec(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      switch (state.action) {
        case "classify": {
          const context = itf.str(state.pick("context"));
          const outcome = itf.variant(state.pick("o")).tag as Outcome;
          agent.outcome = outcome;
          const result = await session.classify("me: hello", [], "", context);
          assert.equal(result.ok, outcome === "Ok", clue);
          const pass = state.variable("lastPass");
          const update = updateText(itf.field(pass, "update"));
          assert.ok(agent.lastTask.startsWith(`${update}Already covered:`), `${clue}: prompt ${JSON.stringify(agent.lastTask)}`);
          assert.equal(agent.lastRecap, sessionContextPrefix(context) || undefined, clue);
          break;
        }
        case "warm":
          agent.outcome = itf.bool(state.pick("ok")) ? "Ok" : "FailDropped";
          await session.warm();
          break;
        case "reset":
          session.reset();
          break;
        case "convEnds":
          agent.conv = { tag: "Fresh" };
          break;
        default:
          assert.fail(`${clue}: unknown action`);
      }
      assert.deepEqual(real(session, agent), spec(state), clue);
    }
    recordReplay();
  });
}

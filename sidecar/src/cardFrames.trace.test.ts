/// Replays the traces of quint/CardFrames.qnt on the real runCard, guardedRun,
/// throttle and handleCancel. The test plays the environment of the spec:
/// agents that it answers by hand (a timeout is the result that `run` gives
/// then), the clock, and the timers, which it holds until the spec's step for
/// them, because an event can come before a timer that is due. After each step
/// it checks the lanes, `cancelledCards`, the throttle's timers, the interrupts
/// and every frame sent against the state of the spec. The steps of the app
/// change nothing in the sidecar, so they check only that. The app's half of
/// the spec (`Card.apply`) is not replayed.
/// `quint/generate-traces.sh` writes the traces (see quint/README.md).
import { test, type TestContext } from "node:test";
import assert from "node:assert/strict";
import type { RunProgress, TaskResult } from "./agent.js";
import { handleCancel } from "./cancel.js";
import { runCard, Transcript, type Lane } from "./lanes.js";
import type { Outbound } from "./protocol.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

const flush = () => new Promise((resolve) => setImmediate(resolve));

/// INTERVAL is 2 ticks in the spec, and 150 ms in guardedRun.
const TICK_MS = 75;
const ACTIVITY = "Searching the web";

interface Frame {
  frame: string;
  /// The length of the answer text in the body.
  body: number;
  activity: boolean;
}

interface Run {
  text: string;
  frames: Frame[];
  interrupts: number;
  progress: RunProgress;
  answer(result: TaskResult): void;
  fail(err: Error): void;
}

/// What the spec says of a frame: its kind, its text and its activity line.
function frameOf(msg: Outbound): Frame {
  assert.ok(msg.type === "card" || msg.type === "card_update");
  const activity = msg.type === "card_update" ? msg.activity : undefined;
  if (activity !== undefined) assert.equal(activity, ACTIVITY);
  const frame = (kind: string, body = 0): Frame => ({ frame: kind, body, activity: activity !== undefined });
  const text = (body: string) => {
    assert.match(body, /^x+$/, "the body holds the text of the agent");
    return body.length;
  };
  switch (msg.state) {
    case "pending":
      assert.equal(msg.body, "…");
      return frame(msg.type === "card" ? "Open" : "Pending");
    case "streaming":
      return frame("Stream", text(msg.body));
    case "done":
      return frame("Done", text(msg.body.replace("\n\n*Stopped early: timed out.*", "")));
    case "failed":
      assert.match(msg.body, /^(no answer produced|failed: agent error|failed: timed out|error: agent threw)$/);
      return frame("Failed");
    case "cancelled":
      assert.equal(msg.body, "cancelled");
      return frame("Cancelled");
  }
}

function harness(t: TestContext) {
  t.mock.timers.enable({ apis: ["Date"] });
  let now = 0;
  const runs = new Map<string, Run>();
  const cancelledCards = new Set<string>();
  const transcript = new Transcript();
  /// The card that starts, or whose agent sends an event.
  let active = "";
  const timers = new Map<object, { card: string; due: number; fire: () => void }>();
  t.mock.method(globalThis, "setTimeout", (fire: () => void, ms: number) => {
    const timer = {};
    timers.set(timer, { card: active, due: now + ms / TICK_MS, fire });
    return timer;
  });
  t.mock.method(globalThis, "clearTimeout", (timer: object) => { timers.delete(timer); });

  const send = (msg: Outbound): void => {
    assert.ok(msg.type === "card" || msg.type === "card_update");
    if (msg.type === "card") runs.set(msg.id, { frames: [], text: "", interrupts: 0 } as unknown as Run);
    const run = runs.get(msg.id);
    assert.ok(run, `a frame of the unknown card ${msg.id}`);
    run.frames.push(frameOf(msg));
  };
  const lanes = [1, 2].map((n) => {
    const lane = { name: `research${n}`, busy: false } as Lane;
    lane.session = {
      run: (_task: string, progress: RunProgress) =>
        new Promise<TaskResult>((answer, fail) => {
          Object.assign(runs.get(lane.currentCardId!)!, { progress, answer, fail });
        }),
      reset: () => {},
      interrupt: async () => { runs.get(lane.currentCardId!)!.interrupts += 1; },
    } as unknown as Lane["session"];
    return lane;
  });

  return {
    runs,
    start(lane: number, id: string): Promise<void> {
      active = id;
      return runCard(lanes[lane - 1], "answer", "title", "task", undefined, {
        transcript, nextCardId: () => id, sessionContext: () => "", cancelledCards, send,
      });
    },
    event(id: string, text: boolean) {
      active = id;
      const run = runs.get(id)!;
      if (text) run.progress.onText!((run.text += "x"));
      else run.progress.onActivity!(ACTIVITY);
    },
    fireTimer(id: string) {
      const held = [...timers].find(([, timer]) => timer.card === id);
      assert.ok(held, `card ${id} has a timer`);
      timers.delete(held[0]);
      held[1].fire();
    },
    cancel: (id: string) => handleCancel(id, { cancelledCards, cardLanes: lanes, documentLanes: [], send }),
    tick() {
      now += 1;
      t.mock.timers.setTime(now * TICK_MS);
    },
    real: () => ({
      currentCard: lanes.map((lane) => lane.currentCardId),
      cancelledCards: [...cancelledCards].sort(),
      timers: [...timers.values()].map(({ card, due }) => ({ card, due })).sort((a, b) => a.card.localeCompare(b.card)),
      runs: [...runs].map(([id, run]) => ({ id, frames: run.frames, interrupted: run.interrupts > 0 })),
    }),
  };
}

const idOf = (v: unknown) => String(itf.int(v));

function spec(state: ItfState) {
  const byId = (name: string) =>
    itf.map(state.variable(name)).map(([id, v]) => ({ id: idOf(id), v })).sort((a, b) => a.id.localeCompare(b.id));
  const sent = new Map(byId("sent").map(({ id, v }) => [id, itf.list(v)]));
  return {
    currentCard: byId("currentCard").map(({ v }) => (itf.int(v) === 0 ? undefined : idOf(v))),
    cancelledCards: itf.set(state.variable("cancelledCards")).map(idOf).sort(),
    timers: byId("runs")
      .map(({ id, v }) => ({ card: id, due: itf.int(itf.field(v, "timer")) }))
      .filter(({ due }) => due !== -1),
    runs: byId("runs").map(({ id, v }) => ({
      id,
      frames: sent.get(id)!.map((m): Frame => ({
        frame: itf.variant(itf.field(m, "frame")).tag,
        body: itf.int(itf.field(m, "body")),
        activity: itf.bool(itf.field(m, "activity")),
      })),
      interrupted: itf.bool(itf.field(v, "interrupted")) || itf.bool(itf.field(v, "ignored")),
    })),
  };
}

const traces = loadTraces(traceFolder("CardFrames"));

test("the CardFrames traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`runCard follows the Quint trace ${file}`, async (t) => {
    const h = harness(t);
    assert.deepEqual(h.real(), spec(states[0]), "state 0");

    for (const [i, state] of states.entries()) {
      if (i === 0) continue;
      const before = states[i - 1];
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      const id = () => idOf(state.pick("id"));
      switch (state.action) {
        case "startCard":
          h.start(itf.int(state.pick("lane")), String(h.runs.size + 1))
            .catch((err) => assert.fail(`${clue}: ${err}`));
          break;
        case "agentEvent":
          h.event(id(), itf.bool(state.pick("text")));
          break;
        case "timerFires":
          h.fireTimer(id());
          break;
        case "runEnds": {
          const run = h.runs.get(id())!;
          const text = run.text + (itf.bool(state.pick("more")) ? "x" : "");
          // A run with no text fails in one of three ways: use each in turn.
          if (text) run.answer({ text });
          else if (i % 3 === 0) run.answer({ text });
          else if (i % 3 === 1) run.answer({ text, error: "agent error" });
          else run.fail(new Error("agent threw"));
          break;
        }
        case "timeOut":
        case "interruptEnds": {
          const run = h.runs.get(id())!;
          run.answer({ text: run.text, error: state.action === "timeOut" ? "timed out" : "interrupted" });
          break;
        }
        case "sidecarCancel":
          h.cancel(idOf(itf.list(before.variable("toSidecar"))[0]));
          break;
        case "tick":
          h.tick();
          break;
        case "appReceive":
        case "appCancel":
        case "appSkip":
        case "appDelete":
          break;
        default:
          assert.fail(`${clue}: unknown action`);
      }
      await flush();
      assert.deepEqual(h.real(), spec(state), clue);
    }
    recordReplay();
  });
}

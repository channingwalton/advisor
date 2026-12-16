/// Replays the traces of quint/OneShotLanes.qnt on the real OneShotLanes, with
/// the real guardedRun and handleCancel. The test plays the environment of the
/// spec: agents that it answers by hand (a timeout is the result that `run`
/// gives then), a `makeLane` that can throw, and a clock that passes the frame
/// throttle between text events, because the spec leaves the throttle out.
/// After each step it checks the slots, the lane lists, `cancelledCards`, the
/// session resets and every frame sent against the state of the spec.
/// `quint/generate-traces.sh` writes the traces (see quint/README.md).
import { test, type TestContext } from "node:test";
import assert from "node:assert/strict";
import type { RunProgress, TaskResult } from "./agent.js";
import type { Lane } from "./lanes.js";
import { OneShotLanes } from "./oneShot.js";
import type { Outbound } from "./protocol.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

const flush = () => new Promise((resolve) => setImmediate(resolve));

type Kind = "Reply" | "Document" | "Summary";

/// A request that got a lane, by the spec's run number.
interface Run {
  kind: Kind;
  id: string;
  lane: Lane;
  frames: string[];
  text: string;
  resets: number;
  interrupts: number;
  progress?: RunProgress;
  answer?: (result: TaskResult) => void;
}

function harness(t: TestContext) {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const runs = new Map<number, Run>();
  const cancelledCards = new Set<string>();
  /// The frames of requests that got no lane, and the cancelled frames.
  let refusals = 0;
  const cancelled: Outbound[] = [];
  /// The request under replay: its run number, and whether an agent can be made.
  let request: { run: number; kind: Kind; id: string; made: boolean } | undefined;
  let summaryShown = false;

  const lanes = new OneShotLanes({
    makeLane: (name) => {
      assert.ok(request, "a lane is made only for a request");
      if (!request.made) throw new Error("no agent");
      const run: Run = { kind: request.kind, id: request.id, lane: undefined!, frames: [], text: "", resets: 0, interrupts: 0 };
      run.lane = {
        name,
        busy: false,
        session: {
          run: (_task: string, progress?: RunProgress) => {
            run.progress = progress;
            return new Promise<TaskResult>((resolve) => { run.answer = resolve; });
          },
          reset: () => { run.resets += 1; },
          interrupt: async () => { run.interrupts += 1; },
        },
      };
      runs.set(request.run, run);
      return run.lane;
    },
    nextCardId: () => request!.id,
    sessionContext: () => "",
    cancelledCards,
    send: (msg) => {
      assert.ok(msg.type === "card" || msg.type === "card_update" || msg.type === "document_answer");
      if (msg.state === "cancelled") {
        cancelled.push(msg);
        return;
      }
      // The latest run of the id sent it: the app starts no second run of an id.
      const run = [...runs.values()].reverse().find((r) => r.id === msg.id);
      const kind = request?.id === msg.id ? request.kind : run?.kind;
      assert.equal(msg.type === "document_answer", kind === "Document", `the frame type of a ${kind}`);
      if (request && !runs.has(request.run)) {
        assert.equal(msg.id, request.id);
        assert.equal(msg.state, "failed");
        refusals += 1;
      } else {
        run!.frames.push(msg.state);
      }
    },
  });

  return {
    lanes, runs, cancelled,
    request(run: number, kind: Kind, id: string, made: boolean) {
      request = { run, kind, id, made };
      const refusedBefore = refusals;
      const document = "document";
      let done: Promise<void>;
      if (kind === "Reply") {
        done = lanes.reply({ type: "card_reply", cardId: id, kind: "answer", title: "t", base: "b", replyText: "r" });
      } else if (kind === "Summary") {
        done = lanes.summariseLive({ type: "summarise_live", id: "request", transcript: "t", ...(summaryShown ? { cardId: id } : {}) });
        summaryShown = true;
      } else {
        // The four document requests take the same path: use each in turn.
        done = [
          () => lanes.askDocument({ type: "ask_document", id, question: "q", document }),
          () => lanes.researchDocument({ type: "research_document", id, action: "answer", text: "t", document }),
          () => lanes.replyDocument({ type: "reply_document", id, kind: "answer", title: "t", base: "b", replyText: "r", document }),
          () => lanes.summariseDocument({ type: "summarise_document", id, transcript: document }),
        ][run % 4]();
      }
      request = undefined;
      return { done, refused: refusals > refusedBefore };
    },
    stream(run: Run) {
      t.mock.timers.tick(1000);
      run.text += "x";
      run.progress!.onText!(run.text);
    },
    real: () => {
      const numbers = new Map([...runs].map(([n, r]) => [r.lane, n]));
      const listed = (list: Lane[]) => list.map((l) => numbers.get(l)!).sort((a, b) => a - b);
      return {
        active: { Reply: lanes["replySlots"].inUse, Document: lanes["documentSlots"].inUse },
        lanes: {
          Reply: listed(lanes["replyLanes"]),
          Document: listed(lanes["documentLanes"]),
          Summary: listed(lanes["summaryLanes"]),
        },
        cancelledCards: [...cancelledCards].sort(),
        refusals,
        runs: [...runs].map(([n, r]) => ({
          n, kind: r.kind, id: r.id, frames: r.frames, resets: r.resets, reached: r.interrupts > 0,
          answers: r.lane.currentCardId,
        })),
      };
    },
  };
}

const FRAMES: Record<string, string> = { Pending: "pending", Stream: "streaming", Done: "done", Failed: "failed" };
const idOf = (v: unknown) => String(itf.int(v));

function spec(state: ItfState) {
  const byKind = <T>(name: string, read: (v: unknown) => T) =>
    Object.fromEntries(itf.map(state.variable(name)).map(([k, v]) => [itf.variant(k).tag, read(v)]));
  const active = byKind("active", itf.int);
  const lanes = byKind("lanes", (v) => itf.set(v).map(itf.int).sort((a, b) => a - b));
  return {
    active: { Reply: active.Reply, Document: active.Document },
    lanes: { Reply: lanes.Reply, Document: lanes.Document, Summary: lanes.Summary },
    cancelledCards: itf.set(state.variable("cancelledCards")).map(idOf).sort(),
    refusals: itf.int(state.variable("refusals")),
    runs: itf.map(state.variable("runs")).map(([n, r]) => {
      const going = itf.bool(itf.field(r, "going"));
      const id = idOf(itf.field(r, "id"));
      return {
        n: itf.int(n),
        kind: itf.variant(itf.field(r, "kind")).tag,
        id,
        frames: itf.list(itf.field(r, "frames")).map((f) => FRAMES[itf.variant(f).tag]),
        resets: going ? 0 : 1,
        reached: itf.bool(itf.field(r, "reached")),
        answers: going ? id : undefined,
      };
    }).sort((a, b) => a.n - b.n),
  };
}

const traces = loadTraces(traceFolder("OneShotLanes"));

test("the OneShotLanes traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`OneShotLanes follows the Quint trace ${file}`, async (t) => {
    const h = harness(t);
    assert.deepEqual(h.real(), spec(states[0]), "state 0");

    for (const [i, state] of states.entries()) {
      if (i === 0) continue;
      const before = states[i - 1];
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      const run = () => h.runs.get(itf.int(state.pick("r")))!;
      switch (state.action) {
        case "request": {
          const { done, refused } = h.request(
            itf.int(before.variable("nextRun")),
            itf.variant(state.pick("k")).tag as Kind,
            idOf(state.pick("id")),
            itf.int(state.pick("madeRoll")) > 1
          );
          // A refused request is over; a run is checked through its end.
          if (refused) await done;
          else done.catch((err) => assert.fail(`${clue}: ${err}`));
          break;
        }
        case "stream":
          h.stream(run());
          break;
        case "finish":
          run().answer!(itf.int(state.pick("okRoll")) > 1 ? { text: "answer" } : { text: "", error: "agent error" });
          break;
        case "timeOut":
          run().answer!({ text: run().text, error: "timed out" });
          break;
        case "cancel": {
          const id = idOf(state.pick("anyId"));
          const sent = h.cancelled.length;
          const runsDocument = itf.map(before.variable("runs")).some(([, r]) =>
            itf.bool(itf.field(r, "going")) && idOf(itf.field(r, "id")) === id && itf.variant(itf.field(r, "kind")).tag === "Document");
          h.lanes.cancel(id, []);
          assert.deepEqual(
            h.cancelled.slice(sent),
            [{ type: runsDocument ? "document_answer" : "card_update", id, body: "cancelled", state: "cancelled" }],
            clue
          );
          break;
        }
        default:
          assert.fail(`${clue}: unknown action`);
      }
      await flush();
      assert.deepEqual(h.real(), spec(state), clue);
      assert.deepEqual(h.lanes.all.length, Object.values(spec(state).lanes).flat().length, clue);
    }
    recordReplay();
  });
}

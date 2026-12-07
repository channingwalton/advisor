/// Replays the traces of quint/AutoPipeline.qnt (the AutoPipelineReplay
/// instance) on the real AutoPipeline, with the real Transcript and
/// LiveSession. The test plays the environment of the spec: a fake timer for
/// the debounce, a classifier, research lanes and warm-ups that it answers by
/// hand, and a clock. After each step it checks the private fields, the transcript, the
/// lanes, the classify calls in flight and the research that started against
/// the state of the spec. `quint/generate-traces.sh` writes the traces (see
/// quint/README.md).
import { test } from "node:test";
import assert from "node:assert/strict";
import { AutoPipeline } from "./autoPipeline.js";
import { LiveSession, type Lane } from "./lanes.js";
import type { ClassifyResult } from "./trigger.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

/// One tick of the spec's clock. COVERED_TTL_MS (10 minutes) is TTL = 2 ticks.
const TICK_MS = 5 * 60 * 1000;
/// LANES of the spec instance.
const LANES = 2;

const flush = async () => {
  for (let i = 0; i < 3; i++) await new Promise((resolve) => setImmediate(resolve));
};

type Queued = { subject: string; anchor: number };

function harness(t: { mock: { method: (o: object, name: string, fn: unknown) => unknown } }) {
  /// The debounce timer: the pending callbacks, by id.
  const timers = new Map<number, () => void>();
  let nextTimer = 1;
  t.mock.method(globalThis, "setTimeout", (fn: () => void) => {
    const id = nextTimer++;
    timers.set(id, fn);
    return id;
  });
  t.mock.method(globalThis, "clearTimeout", (id?: number) => {
    if (id !== undefined) timers.delete(id);
  });

  const live = new LiveSession();
  let clock = 0;
  /// The classify calls that are not answered yet, by pass id (call order).
  const pending = new Map<number, (r: ClassifyResult) => void>();
  const calls: { window: string; covered: string[] }[] = [];
  /// The research on each lane, and every research that started.
  const running = new Map<number, Queued & { done: () => void }>();
  const dispatched: Queued[] = [];
  /// The warm-up on each lane: the call that ends it.
  const warming = new Map<number, () => void>();
  const pool: Lane[] = Array.from({ length: LANES }, (_, i) => ({
    name: `research${i}`,
    busy: false,
    session: { run: async () => ({ text: "" }), reset: () => {}, interrupt: async () => {} },
  })) as unknown as Lane[];

  const pipeline = new AutoPipeline({
    transcript: live.transcript,
    classify: (window, covered) => {
      const id = calls.length;
      calls.push({ window, covered });
      return new Promise((resolve) => pending.set(id, resolve));
    },
    freeLane: () => pool.find((l) => !l.busy),
    research: (lane, trigger) =>
      new Promise<void>((resolve) => {
        const q = { subject: trigger.subject, anchor: Number(trigger.anchorId) };
        dispatched.push(q);
        running.set(pool.indexOf(lane), { ...q, done: () => { running.delete(pool.indexOf(lane)); resolve(); } });
      }),
    log: () => {},
    now: () => clock,
  });

  const real = () => ({
    auto: pipeline["auto"],
    sessionActive: pipeline["sessionActive"],
    timerArmed: timers.size > 0,
    classifying: pipeline["classifying"],
    rerunWanted: pipeline["rerunWanted"],
    failStreak: pipeline["classifyFailStreak"],
    covered: [...pipeline["covered"].entries()].map(([k, v]) => [k, v / TICK_MS]).sort(),
    queue: pipeline["queue"].map((q) => ({ subject: q.subject, anchor: Number(q.anchorId) })),
    epoch: pipeline["epoch"],
    entries: live.transcript.entries.map((e) => Number(e.id)),
    cursor: live.transcript.cursor("classifier"),
    busy: pool.map((l) => l.busy),
    researching: [...running.entries()].map(([lane, q]) => [lane, { subject: q.subject, anchor: q.anchor }]).sort(),
    warming: [...warming.keys()].sort(),
    inflight: [...pending.keys()],
    now: clock / TICK_MS,
    dispatched: [...dispatched],
  });

  const warmUp = () =>
    pipeline.warmUp(
      (lane) =>
        new Promise<void>((resolve) => {
          const i = pool.indexOf(lane);
          warming.set(i, () => { warming.delete(i); resolve(); });
        })
    );

  return {
    pipeline, live, timers, pending, calls, running, warming, real, warmUp,
    tick: () => { clock += TICK_MS; },
    fire: () => {
      assert.equal(timers.size, 1, "one debounce timer");
      const [[id, fn]] = timers;
      timers.delete(id);
      fn();
    },
  };
}

const queued = (v: unknown): Queued => ({
  subject: itf.str(itf.field(v, "subject")),
  anchor: itf.int(itf.field(v, "anchor")),
});

function spec(state: ItfState) {
  const st = state.variable("st");
  const ab = state.variable("ab");
  const f = (name: string) => itf.field(st, name);
  return {
    auto: itf.bool(f("auto")),
    sessionActive: itf.bool(f("sessionActive")),
    timerArmed: itf.bool(f("timerArmed")),
    classifying: itf.bool(f("classifying")),
    rerunWanted: itf.bool(f("rerunWanted")),
    failStreak: itf.int(f("failStreak")),
    covered: itf.map(f("covered")).map(([k, v]) => [itf.str(k), itf.int(v)]).sort(),
    queue: itf.list(f("queue")).map(queued),
    epoch: itf.int(f("epoch")),
    entries: itf.list(f("entries")).map(itf.int),
    cursor: itf.int(f("cursor")),
    busy: itf.list(f("busy")).map(itf.bool),
    researching: itf.map(f("researching")).map(([k, v]) => [itf.int(k), queued(v)]).sort(),
    warming: itf.set(f("warming")).map(itf.int).sort(),
    inflight: itf.list(f("inflight")).map((p) => itf.int(itf.field(p, "id"))),
    now: itf.int(f("now")),
    dispatched: itf.list(itf.field(ab, "dispatched")).map(queued),
  };
}

const passes = (state: ItfState) => itf.list(itf.field(state.variable("st"), "inflight"));

const traces = loadTraces(traceFolder("AutoPipeline"));

test("the AutoPipeline traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`AutoPipeline follows the Quint trace ${file}`, async (t) => {
    const h = harness(t);
    assert.deepEqual(h.real(), spec(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      const before = states[state.index - 1];
      switch (state.action) {
        case "sessionStart":
          h.live.start("");
          h.pipeline.start();
          h.warmUp();
          break;
        case "sessionEnd":
          h.pipeline.end();
          h.live.end();
          break;
        case "utterance": {
          const id = itf.int(itf.field(before.variable("st"), "nextLine"));
          h.live.transcript.push({ id: String(id), source: "them", text: `line ${id}`, ts: id });
          h.pipeline.heard();
          break;
        }
        case "setAuto":
          h.pipeline.setAuto(itf.bool(state.pick("on")));
          break;
        case "timerFires": {
          const started = h.calls.length;
          h.fire();
          await flush();
          // A new pass sends the window and the covered subjects of the spec.
          const after = passes(state);
          if (h.calls.length > started) {
            const pass = after[after.length - 1];
            const window = itf.list(itf.field(pass, "window")).map(itf.int);
            assert.equal(h.calls[started].window, `them: ${window.map((id) => `line ${id}`).join(" ")}`, clue);
            assert.deepEqual([...h.calls[started].covered].sort(), itf.set(itf.field(pass, "covered")).map(itf.str).sort(), clue);
          }
          break;
        }
        case "classifyEnds": {
          const pass = passes(before)[itf.int(state.pick("idx"))];
          const id = itf.int(itf.field(pass, "id"));
          const subjects = itf.list(state.pick("ts")).map(itf.str);
          const result: ClassifyResult = itf.bool(state.pick("ok"))
            ? { ok: true, triggers: subjects.map((subject) => ({ kind: "question", subject, query: subject })) }
            : { ok: false };
          const resolve = h.pending.get(id);
          assert.ok(resolve, `${clue}: no classify call ${id}`);
          h.pending.delete(id);
          resolve(result);
          await flush();
          break;
        }
        case "researchEnds": {
          const lane = itf.int(state.pick("lane"));
          const card = h.running.get(lane);
          assert.ok(card, `${clue}: no research on lane ${lane}`);
          card.done();
          await flush();
          break;
        }
        case "warmUpEnds": {
          const lane = itf.int(state.pick("lane"));
          const end = h.warming.get(lane);
          assert.ok(end, `${clue}: no warm-up on lane ${lane}`);
          end();
          await flush();
          break;
        }
        case "tick":
          h.tick();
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

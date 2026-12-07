/// Replays the traces of quint/LanePool.qnt on the real LanePool. After each
/// step it checks the private fields, the lanes, the lanes that `shed` got and
/// the session resets against the state of the spec. `quint/generate-traces.sh`
/// writes the traces (see quint/README.md).
import { test } from "node:test";
import assert from "node:assert/strict";
import { LanePool, type Lane } from "./lanes.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

/// The pool's lanes as the spec sees them: ids in creation order.
function harness(size: number) {
  const ids = new Map<Lane, number>();
  const byId: Lane[] = [];
  const resets: number[] = [];
  const shed: number[] = [];
  const made: string[] = [];
  const pool = new LanePool(
    (name) => {
      const id = byId.length;
      const lane: Lane = {
        name,
        busy: false,
        session: { run: async () => ({ text: "" }), reset: () => { resets[id] += 1; }, interrupt: async () => {} } as unknown as Lane["session"],
      };
      ids.set(lane, id);
      byId.push(lane);
      resets.push(0);
      made.push(name);
      return lane;
    },
    size,
    (lane) => shed.push(ids.get(lane)!)
  );
  const real = () => ({
    lanes: pool["lanes"].map((l) => ids.get(l)!),
    retired: pool["retired"].map((l) => ids.get(l)!),
    max: pool["max"],
    info: byId.map((l) => ({ name: l.name, busy: l.busy })),
    shed: [...shed],
    resets: [...resets],
    made: [...made],
  });
  return { pool, byId, ids, real };
}

function spec(state: ItfState) {
  const p = state.variable("pool");
  const info = itf.map(itf.field(p, "info")).sort(([a], [b]) => itf.int(a) - itf.int(b));
  const resets = itf.map(itf.field(p, "resets")).sort(([a], [b]) => itf.int(a) - itf.int(b));
  return {
    lanes: itf.list(itf.field(p, "lanes")).map(itf.int),
    retired: itf.list(itf.field(p, "retired")).map(itf.int),
    max: itf.int(itf.field(p, "max")),
    info: info.map(([, r]) => ({ name: `research${itf.int(itf.field(r, "name"))}`, busy: itf.bool(itf.field(r, "busy")) })),
    shed: itf.list(itf.field(p, "shed")).map(itf.int),
    resets: resets.map(([, n]) => itf.int(n)),
    made: itf.list(itf.field(p, "made")).map((n) => `research${itf.int(n)}`),
  };
}

const traces = loadTraces(traceFolder("LanePool"));

test("the LanePool traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`LanePool follows the Quint trace ${file}`, () => {
    const h = harness(itf.int(itf.field(states[0].variable("pool"), "max")));
    assert.deepEqual(h.real(), spec(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      const lastFree = itf.int(state.variable("lastFree"));
      switch (state.action) {
        case "free": {
          const lane = h.pool.free();
          assert.equal(lane ? h.ids.get(lane) : -1, lastFree, clue);
          break;
        }
        case "claim": {
          const lane = h.pool.free();
          assert.equal(lane ? h.ids.get(lane) : -1, lastFree, clue);
          if (lane) lane.busy = true; // AutoPipeline.drain
          break;
        }
        case "release":
          h.pool.release(h.byId[itf.int(state.pick("id"))]);
          break;
        case "resize":
          h.pool.resize(itf.int(state.pick("n")));
          break;
        case "reset":
          h.pool.reset();
          break;
        default:
          assert.fail(`${clue}: unknown action`);
      }
      assert.deepEqual(h.real(), spec(state), clue);
      assert.equal(h.pool.size, spec(state).max, clue);
      assert.deepEqual(h.pool.all.map((l) => h.ids.get(l)), [...spec(state).lanes, ...spec(state).retired], clue);
    }
    recordReplay();
  });
}

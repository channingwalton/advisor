/// Replays the traces of quint/QueryLanes.qnt on the real QueryLanes. After
/// each step it checks the private fields, the lanes, the lanes that `shed`
/// got, the session resets and the result of `take()` against the state of the
/// spec. `quint/generate-traces.sh` writes the traces (see quint/README.md).
import { test } from "node:test";
import assert from "node:assert/strict";
import { QueryLanes, type Lane } from "./lanes.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

function harness(max: number) {
  const ids = new Map<Lane, number>();
  const byId: Lane[] = [];
  const resets: number[] = [];
  const shed: number[] = [];
  const made: string[] = [];
  /// False while the step under replay picked a `make` that throws.
  let makeOk = true;
  const queries = new QueryLanes(
    (name) => {
      if (!makeOk) throw new Error("no agent");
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
    (lane) => shed.push(ids.get(lane)!),
    max
  );
  const real = () => ({
    current: ids.get(queries["current"])!,
    transient: queries["transient"].map((l) => ids.get(l)!),
    info: byId.map((l) => ({ name: l.name, busy: l.busy })),
    shed: [...shed],
    resets: [...resets],
    made: [...made],
  });
  return { queries, byId, ids, real, setMakeOk: (ok: boolean) => { makeOk = ok; } };
}

function spec(state: ItfState) {
  const q = state.variable("lanes");
  const byKey = (m: unknown) => itf.map(m).sort(([a], [b]) => itf.int(a) - itf.int(b));
  return {
    current: itf.int(itf.field(q, "current")),
    transient: itf.list(itf.field(q, "transient")).map(itf.int),
    info: byKey(itf.field(q, "info")).map(([, r]) => ({ name: `query${itf.int(itf.field(r, "name"))}`, busy: itf.bool(itf.field(r, "busy")) })),
    shed: itf.list(itf.field(q, "shed")).map(itf.int),
    resets: byKey(itf.field(q, "resets")).map(([, n]) => itf.int(n)),
    made: itf.list(itf.field(q, "made")).map((n) => `query${itf.int(n)}`),
  };
}

const traces = loadTraces(traceFolder("QueryLanes"));

test("the QueryLanes traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`QueryLanes follows the Quint trace ${file}`, () => {
    // MAX is a constant of the spec instance (QueryLanesSmall).
    const h = harness(2);
    assert.deepEqual(h.real(), spec(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      switch (state.action) {
        case "take": {
          h.setMakeOk(itf.bool(state.pick("makeOk")));
          const { tag, value } = itf.variant(state.variable("lastTake"));
          if (tag === "Threw") {
            assert.throws(() => h.queries.take(), /no agent/, clue);
          } else {
            const lane = h.queries.take();
            assert.equal(lane ? h.ids.get(lane) : "refused", tag === "Granted" ? itf.int(value) : "refused", clue);
          }
          break;
        }
        case "release":
          h.queries.release(h.byId[itf.int(state.pick("id"))]);
          break;
        case "reset": {
          const makeOk = itf.bool(state.pick("makeOk"));
          h.setMakeOk(makeOk);
          if (makeOk) h.queries.reset();
          else assert.throws(() => h.queries.reset(), /no agent/, clue);
          break;
        }
        default:
          assert.fail(`${clue}: unknown action`);
      }
      h.setMakeOk(true);
      assert.deepEqual(h.real(), spec(state), clue);
      assert.deepEqual(h.queries.all.map((l) => h.ids.get(l)), [spec(state).current, ...spec(state).transient], clue);
    }
    recordReplay();
  });
}

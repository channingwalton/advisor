/// Replays the traces of quint/AsyncQueue.qnt on the real AsyncQueue. After
/// each step it checks that the private fields and the result of each call of
/// `next()` equal the state of the spec. `quint/generate-traces.sh` writes the
/// traces (see quint/README.md).
import { test } from "node:test";
import assert from "node:assert/strict";
import { AsyncQueue } from "./agent.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

type Result = { tag: "Waiting" } | { tag: "Value"; value: number } | { tag: "Done" };

const flush = () => new Promise((resolve) => setImmediate(resolve));

function specResults(state: ItfState): Result[] {
  return itf
    .map(state.variable("results"))
    .sort(([a], [b]) => itf.int(a) - itf.int(b))
    .map(([, r]) => {
      const { tag, value } = itf.variant(r);
      return tag === "Value" ? { tag, value: itf.int(value) } : ({ tag } as Result);
    });
}

function specQueue(state: ItfState) {
  return {
    items: itf.list(state.variable("items")).map(itf.int),
    waiting: itf.list(state.variable("resolvers")).length,
    done: itf.bool(state.variable("done")),
  };
}

function realQueue(q: AsyncQueue<number>) {
  return {
    items: [...q["items"]],
    waiting: q["resolvers"].length,
    done: q["done"],
  };
}

const traces = loadTraces(traceFolder("AsyncQueue"));

test("the AsyncQueue traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`AsyncQueue follows the Quint trace ${file}`, async () => {
    const q = new AsyncQueue<number>();
    const it = q[Symbol.asyncIterator]();
    const results: Result[] = [];
    assert.deepEqual(realQueue(q), specQueue(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      switch (state.action) {
        case "push":
          q.push(itf.int(state.pick("v")));
          break;
        case "end":
          q.end();
          break;
        case "callNext": {
          const slot = results.length;
          results.push({ tag: "Waiting" });
          void it.next().then((r) => {
            results[slot] = r.done ? { tag: "Done" } : { tag: "Value", value: r.value };
          });
          break;
        }
        default:
          assert.fail(`${clue}: unknown action`);
      }
      await flush();
      assert.deepEqual(realQueue(q), specQueue(state), clue);
      assert.deepEqual(results, specResults(state), clue);
    }
    recordReplay();
  });
}

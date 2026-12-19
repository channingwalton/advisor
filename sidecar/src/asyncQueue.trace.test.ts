/// Replays the traces of quint/AsyncQueue.qnt on the real AsyncQueue. After
/// each step it checks the result of each call of `next()`. A final drain
/// checks for lost or duplicated values. `quint/generate-traces.sh` writes the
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

const traces = loadTraces(traceFolder("AsyncQueue"));

test("the AsyncQueue traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`AsyncQueue follows the Quint trace ${file}`, async () => {
    const q = new AsyncQueue<number>();
    const it = q[Symbol.asyncIterator]();
    const results: Result[] = [];
    function read() {
      const slot = results.length;
      results.push({ tag: "Waiting" });
      void it.next().then((r) => {
        results[slot] = r.done ? { tag: "Done" } : { tag: "Value", value: r.value };
      });
    }
    assert.deepEqual(results, specResults(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      switch (state.action) {
        case "push":
          q.push(itf.int(state.pick("v")));
          break;
        case "end":
          q.end();
          break;
        case "callNext":
          read();
          break;
        default:
          assert.fail(`${clue}: unknown action`);
      }
      await flush();
      assert.deepEqual(results, specResults(state), clue);
    }

    // Bound the drain by the input history. An unresolved next() will
    // remain visible as Waiting instead of hanging the test.
    const last = states[states.length - 1];
    const pushed = itf.list(last.variable("pushed")).map(itf.int);
    const delivered = itf.list(last.variable("delivered")).length;
    q.end();
    for (let i = delivered; i <= pushed.length; i++) read();
    await flush();
    assert.ok(results.every((r) => r.tag !== "Waiting"), `${file}: end left a waiter`);
    assert.deepEqual(results.flatMap((r) => r.tag === "Value" ? [r.value] : []), pushed, `${file}: FIFO`);
    assert.deepEqual(results.at(-1), { tag: "Done" }, `${file}: end of queue`);
    recordReplay();
  });
}

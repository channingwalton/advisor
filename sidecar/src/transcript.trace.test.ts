/// Replays the traces of quint/Transcript.qnt on the real Transcript. After
/// each step it checks the entries, the cursors and the result of each read
/// against the state of the spec. `quint/generate-traces.sh` writes the traces
/// (see quint/README.md).
import { test } from "node:test";
import assert from "node:assert/strict";
import { Transcript, type TranscriptEntry } from "./lanes.js";
import { clockTime, escapeTags, transcriptLine } from "./prompts.js";
import { itf, loadTraces, NO_TRACES, traceFolder, type ItfState } from "./itf.js";

const entry = (id: number): TranscriptEntry => ({ id: String(id), source: "them", text: `line ${id}`, ts: id });

/// The prompt block that `delta` and `recap` give for `ids` (`framed` in lanes.ts).
function framed(heading: string, ids: number[]): string {
  if (ids.length === 0) return "";
  const text = escapeTags(ids.map((id) => `[${clockTime(id)}] ${transcriptLine("them", `line ${id}`)}`).join("\n"));
  return `${heading}:\n<transcript>\n${text}\n</transcript>\n\n`;
}

function specState(state: ItfState) {
  return {
    items: itf.list(state.variable("items")).map(itf.int),
    cursors: itf.map(state.variable("cursors")).map(([k, v]) => [itf.str(k), itf.int(v)]).sort(),
  };
}

function realState(t: Transcript) {
  return {
    items: t.entries.map((e) => Number(e.id)),
    cursors: [...t["cursors"].entries()].sort(),
  };
}

const traces = loadTraces(traceFolder("Transcript"));

test("the Transcript traces exist", () => {
  assert.ok(traces.length > 0, NO_TRACES);
});

for (const { file, states, recordReplay } of traces) {
  test(`Transcript follows the Quint trace ${file}`, () => {
    const t = new Transcript();
    assert.deepEqual(realState(t), specState(states[0]), "state 0");

    for (const state of states.slice(1)) {
      const clue = `${file}, state ${state.index}, after ${state.action}`;
      const result = itf.list(state.variable("lastResult")).map(itf.int);
      const reader = () => itf.str(state.pick("r"));
      switch (state.action) {
        case "push":
          t.push(entry(itf.int(states[state.index - 1].variable("nextId"))));
          break;
        case "clear":
          t.clear();
          break;
        case "setCursor":
          t.setCursor(reader(), itf.int(state.pick("end")));
          break;
        case "forget":
          t.forget(reader());
          break;
        case "unseen": {
          const { fresh, end } = t.unseen(reader());
          assert.deepEqual(fresh.map((e) => Number(e.id)), result, clue);
          assert.equal(end, itf.int(state.variable("lastEnd")), clue);
          break;
        }
        case "delta":
          assert.equal(t.delta(reader()), framed("Conversation since my last message", result), clue);
          break;
        case "recap":
          assert.equal(t.recap(reader()), framed("Earlier conversation", result) || undefined, clue);
          break;
        default:
          assert.fail(`${clue}: unknown action`);
      }
      assert.deepEqual(realState(t), specState(state), clue);
    }
    recordReplay();
  });
}

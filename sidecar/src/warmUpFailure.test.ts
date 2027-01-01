import { test } from "node:test";
import assert from "node:assert/strict";
import { warmUpFailure } from "./warmUpFailure.js";

const ready = () => ({ path: "/claude", version: "2.1.358" });
const missing = () => ({ problem: "Claude Code is not installed" });

test("#installed-claude a session with no usable Claude Code says so at its start", () => {
  assert.deepEqual(warmUpFailure("claude", "could not start the agent", missing), {
    title: "Claude Code is not ready", body: "failed: Claude Code is not installed",
  });
  // An unknown provider runs on Claude (`createAgent`).
  assert.ok(warmUpFailure("newer", "could not start the agent", missing));
});

test("#installed-claude a slow warm-up on a good Claude Code shows no card", () => {
  assert.equal(warmUpFailure("claude", "timed out", ready), undefined);
});

test("#installed-claude other providers do not need Claude Code", () => {
  assert.equal(warmUpFailure("codex", "timed out", missing), undefined);
  assert.deepEqual(warmUpFailure("openaiCompatible", "no model is set", missing), {
    title: "The AI server gave no answer", body: "failed: no model is set",
  });
});

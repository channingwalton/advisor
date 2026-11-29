import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

/// Timers that must not keep the test process alive once it has passed.
const after = (ms: number, label: string) =>
  new Promise<string>((resolve) => setTimeout(() => resolve(label), ms).unref());

type Frame = { type: string } & Record<string, unknown>;

/// The built sidecar under an empty home, with its stdout read as frames.
function startSidecar(home: string) {
  const sidecar = spawn(process.execPath, [fileURLToPath(new URL("./main.js", import.meta.url))], {
    env: { PATH: process.env.PATH ?? "", TMPDIR: os.tmpdir(), HOME: home },
    stdio: ["pipe", "pipe", "pipe"],
  });
  const exited = new Promise<number | null>((resolve) => sidecar.on("exit", (code) => resolve(code)));
  const lines: string[] = [];
  let wake = () => {};
  readline.createInterface({ input: sidecar.stdout }).on("line", (line) => {
    lines.push(line);
    wake();
  });
  const frames = (): Frame[] =>
    lines.flatMap((line) => {
      try {
        return [JSON.parse(line) as Frame];
      } catch {
        return []; // a non-JSON line is not a frame
      }
    });
  /// The first frame that `match` accepts; fails the test when none comes.
  async function frame(label: string, match: (frame: Frame) => boolean): Promise<Frame> {
    const deadline = after(10_000, `no ${label} within 10 s`);
    for (;;) {
      const found = frames().find(match);
      if (found) return found;
      const line = new Promise<string>((resolve) => { wake = () => resolve("line"); });
      const woke = await Promise.race([line, exited.then((code) => `exited (${code}) before ${label}`), deadline]);
      if (woke !== "line") assert.fail(`${woke}; stdout so far: ${lines.join(" | ")}`);
    }
  }
  const send = (message: object) => sidecar.stdin.write(JSON.stringify(message) + "\n");
  return { sidecar, exited, frame, send };
}

// The shutdown contract with the app (SidecarManager.discardProcess): the app
// closes the sidecar's stdin and the sidecar exits at once — through Node's
// exit handlers, where the Agent SDK kills the CLI processes it spawned. (A
// SIGTERM would skip those and orphan them; the app sends one only as a late
// backstop.) The sidecar used to wait until its lanes were idle first, which
// nothing needed: the app has already failed every in-flight card by then.
test("#shutdown the sidecar exits promptly when its stdin closes", async () => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "advisor-stdin-"));
  const { sidecar, exited, frame } = startSidecar(home);
  try {
    await frame("hello", (f) => f.type === "hello");
    sidecar.stdin.end();
    const code = await Promise.race([exited, after(2000, "still running after 2 s")]);
    assert.equal(code, 0, String(code));
  } finally {
    sidecar.kill();
    fs.rmSync(home, { recursive: true, force: true });
  }
});

// The app matches each card to the request that opened it, so a card for a
// request of a closed recording is refused there (code review 2026-11-29).
test("#close-awaited-cards the card that answers a query or a live summary carries the request's id", async () => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "advisor-request-"));
  const { sidecar, exited, frame, send } = startSidecar(home);
  try {
    await frame("hello", (f) => f.type === "hello");
    send({ type: "query", id: "q1", text: "What is Cedar?" });
    send({ type: "summarise_live", id: "s1", transcript: "them: Cedar is the billing rewrite." });
    const query = await frame("query card", (f) => f.type === "card" && f.kind === "query");
    const summary = await frame("summary card", (f) => f.type === "card" && f.kind === "summary");
    assert.equal(query.request, "q1");
    assert.equal(summary.request, "s1");
  } finally {
    // Close stdin first, so the sidecar's exit handlers stop the agents it started.
    sidecar.stdin.end();
    await Promise.race([exited, after(2000, "")]);
    sidecar.kill();
    fs.rmSync(home, { recursive: true, force: true });
  }
});

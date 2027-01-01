import { test, type TestContext } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { findClaude, sdkClaudeVersion, type ClaudeLookup } from "./claudeCli.js";

// Which `claude` the agents run on (issue #179), on real files: each stand-in
// is a script that prints what `claude --version` prints.

/// A home with no Claude Code, and a lookup that searches only inside it.
function emptyHome(t: TestContext): { home: string; lookup: ClaudeLookup } {
  const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "advisor-claude-cli-")));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  return {
    home,
    lookup: { home, searchPath: "/nonexistent", installFolders: [path.join(home, ".local", "bin")], minimum: "2.1.173" },
  };
}

function program(file: string, prints: string): string {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, `#!/bin/sh\necho "${prints}"\n`, { mode: 0o755 });
  return file;
}

test("#installed-claude an install folder is searched when PATH has no claude", (t) => {
  const { home, lookup } = emptyHome(t);
  const file = program(path.join(home, ".local", "bin", "claude"), "2.1.358 (Claude Code)");
  assert.deepEqual(findClaude(lookup), { path: file, version: "2.1.358" });
});

test("#installed-claude a chain of symlinks resolves to the program", (t) => {
  const { home, lookup } = emptyHome(t);
  const file = program(path.join(home, "bundles", "a", "claude"), "2.1.358 (Claude Code)");
  const version = path.join(home, "versions", "2.1.358");
  fs.mkdirSync(path.dirname(version));
  fs.symlinkSync(file, version);
  fs.mkdirSync(path.join(home, ".local", "bin"), { recursive: true });
  fs.symlinkSync(version, path.join(home, ".local", "bin", "claude"));
  assert.deepEqual(findClaude(lookup), { path: file, version: "2.1.358" });
});

test("#installed-claude PATH comes first, without its relative folders", (t) => {
  const { home, lookup } = emptyHome(t);
  program(path.join(home, ".local", "bin", "claude"), "2.1.358 (Claude Code)");
  const first = program(path.join(home, "first", "claude"), "2.1.200 (Claude Code)");
  const relative = path.relative(process.cwd(), path.join(home, ".local", "bin"));
  const searchPath = [relative, "", path.dirname(first)].join(path.delimiter);
  assert.deepEqual(findClaude({ ...lookup, searchPath }), { path: first, version: "2.1.200" });
});

test("#installed-claude a program that is not Claude Code, or is too old, is passed over", (t) => {
  const { home, lookup } = emptyHome(t);
  const good = program(path.join(home, ".local", "bin", "claude"), "2.1.173 (Claude Code)");
  const shim = program(path.join(home, "shim", "claude"), "2027.1.0 macos-arm64");
  const old = program(path.join(home, "old", "claude"), "2.1.99 (Claude Code)");
  const searchPath = [shim, old].map((f) => path.dirname(f)).join(path.delimiter);
  assert.deepEqual(findClaude({ ...lookup, searchPath }), { path: good, version: "2.1.173" });
});

test("#installed-claude versions compare by number, part by part", (t) => {
  for (const [version, accepted] of [
    ["2.1.172", false], ["2.0.999", false], ["1.9.999", false], ["2.1.99", false],
    ["2.1.173", true], ["2.1.1000", true], ["2.2.0", true], ["3.0.0", true],
  ] as const) {
    const { home, lookup } = emptyHome(t);
    program(path.join(home, ".local", "bin", "claude"), `${version} (Claude Code)`);
    assert.equal("path" in findClaude(lookup), accepted, version);
  }
});

test("#installed-claude an old install is named, with its version and the one needed", (t) => {
  const { home, lookup } = emptyHome(t);
  program(path.join(home, ".local", "bin", "claude"), "2.1.99 (Claude Code)");
  const found = findClaude(lookup);
  assert.ok("problem" in found);
  assert.match(found.problem, /2\.1\.99 \(~\/\.local\/bin\/claude\) is too old: Advisor needs 2\.1\.173 or later/);
});

test("#installed-claude an install or an update is found without a restart", (t) => {
  const { home, lookup } = emptyHome(t);
  const missing = findClaude(lookup);
  assert.ok("problem" in missing);
  assert.match(missing.problem, /not installed/);

  const file = program(path.join(home, ".local", "bin", "claude"), "2.1.99 (Claude Code)");
  fs.utimesSync(file, 1, 1);
  assert.ok("problem" in findClaude(lookup));
  program(file, "2.1.358 (Claude Code)");
  assert.deepEqual(findClaude(lookup), { path: file, version: "2.1.358" });
});

test("#installed-claude the SDK names the version that it was built with", () => {
  assert.match(sdkClaudeVersion(), /^\d+\.\d+\.\d+$/);
});

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import path from "node:path";
import { query } from "@anthropic-ai/claude-agent-sdk";
import type { QueryFn } from "./agent.js";

// The user's own Claude Code, which every Claude agent runs on (issue #179).
// Advisor ships no copy of it.

/// The `claude` to run, its symlinks resolved, or why there is none. The
/// problem is a sentence for the user: it goes onto a card.
export type ClaudeCli = { path: string; version: string } | { problem: string };

export interface ClaudeLookup {
  home: string;
  /// The `PATH` to search first. An app that Finder starts gets only the
  /// system's folders in it.
  searchPath: string;
  /// Where the installers put `claude`, for an app without the user's `PATH`.
  installFolders: readonly string[];
  /// The oldest version that Advisor accepts.
  minimum: string;
}

const SETUP_URL = "https://code.claude.com/docs/en/setup";
const VERSION_TIMEOUT_MS = 10_000;

/// The Claude Code version that the SDK was built and tested with. An older
/// CLI may not know an option that the SDK passes. A newer one is accepted:
/// Claude Code updates itself, so an upper limit would stop Advisor within
/// days of each release.
export function sdkClaudeVersion(resolve = createRequire(import.meta.url).resolve): string {
  const manifest = path.join(path.dirname(resolve("@anthropic-ai/claude-agent-sdk")), "package.json");
  const { claudeCodeVersion } = JSON.parse(fs.readFileSync(manifest, "utf8")) as { claudeCodeVersion?: string };
  if (!claudeCodeVersion) throw new Error(`no claudeCodeVersion in ${manifest}`);
  return claudeCodeVersion;
}

function isOlder(version: string, minimum: string): boolean {
  const [a, b] = [version, minimum].map((v) => v.split(".").map(Number));
  const differs = b.findIndex((part, i) => a[i] !== part);
  return differs >= 0 && a[differs] < b[differs];
}

/// What `claude --version` prints. Another program of that name, such as the
/// shim of a version manager, prints something else.
const VERSION_LINE = /^(\d+\.\d+\.\d+)\S* \(Claude Code\)/;

/// The version of each file that answered, by path and modification time, so
/// that a session start does not run `claude --version` again for each lane.
const versions = new Map<string, string>();

/// The version of the program at `file`, or undefined if it is not a Claude
/// Code that runs.
function versionOf(file: string): string | undefined {
  try {
    const key = `${file}\0${fs.statSync(file).mtimeMs}`;
    const known = versions.get(key);
    if (known) return known;
    const out = execFileSync(file, ["--version"], {
      encoding: "utf8", timeout: VERSION_TIMEOUT_MS, stdio: ["ignore", "pipe", "ignore"],
    });
    const version = VERSION_LINE.exec(out)?.[1];
    if (version) versions.set(key, version);
    return version;
  } catch {
    return undefined;
  }
}

/// The file behind `file`, or undefined if there is none. The Seatbelt profile
/// lets the CLI read the folder of the command, and the folder of a symlink
/// does not hold the program.
function resolved(file: string): string | undefined {
  try {
    return fs.realpathSync(file);
  } catch {
    return undefined;
  }
}

/// Find the first Claude Code that is new enough. Nothing is kept between
/// calls except the versions: an update deletes the older program, and a user
/// who installs Claude Code need not restart Advisor.
export function findClaude(lookup: ClaudeLookup): ClaudeCli {
  const { home, searchPath, installFolders, minimum } = lookup;
  const folders = [...searchPath.split(path.delimiter).filter(path.isAbsolute), ...installFolders];
  let old: { found: string; version: string } | undefined;
  for (const found of new Set(folders.map((folder) => path.join(folder, "claude")))) {
    const file = resolved(found);
    const version = file && versionOf(file);
    if (!file || !version) continue;
    if (!isOlder(version, minimum)) return { path: file, version };
    old ??= { found, version };
  }
  if (!old) return { problem: `Claude Code is not installed, or Advisor cannot find it. To install it, see ${SETUP_URL}` };
  const shown = old.found.startsWith(home + path.sep) ? `~${old.found.slice(home.length)}` : old.found;
  return { problem: `Claude Code ${old.version} (${shown}) is too old: Advisor needs ${minimum} or later. Run "claude update"` };
}

/// The user's Claude Code, as it is now.
export function installedClaude(): ClaudeCli {
  const home = homedir();
  return findClaude({
    home,
    searchPath: process.env.PATH ?? "",
    installFolders: [path.join(home, ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin"],
    minimum: sdkClaudeVersion(),
  });
}

/// The SDK's `query` on the user's Claude Code. Throws the problem when there
/// is no usable one, so the turn fails with it.
export const installedQuery: QueryFn = (args) => {
  const cli = installedClaude();
  if ("problem" in cli) throw new Error(cli.problem);
  return query({ ...args, options: { ...args.options, pathToClaudeCodeExecutable: cli.path } });
};

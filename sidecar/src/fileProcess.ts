import { spawn } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { FileToolResult } from "./localFiles.js";
import type { FileCall } from "./localFilesCall.js";
import { homeReadRules, seatbeltProfile, storeDenials } from "./seatbelt.js";

/// The process side of the generic provider's file tools (issue #177). Each
/// call runs in a new process under a Seatbelt profile of its own, with the
/// readable folders of that moment. A cancel or the time limit ends the
/// process: a regular expression that the model writes can run without end.

const DIST = path.dirname(fileURLToPath(import.meta.url));
const TIMEOUT_MS = 30_000;

/// The profile of one call: it reads only the readable folders in the home
/// folder, and its own modules, which are there in a dev checkout. It writes
/// no file, and it has no network, so what it reads goes only to its stdout.
export function fileToolProfile(home: string, folders: readonly string[], dist: string = DIST): string {
  const own = [dist, path.join(path.dirname(dist), "package.json")];
  return seatbeltProfile({
    ...homeReadRules(home, [...folders, ...own], []),
    readPatterns: [],
    readDenials: storeDenials(home, []),
    confineWrites: true,
    writableRoots: ["/dev"],
    writePatterns: [],
    writeDenials: [],
  }) + "(deny network*)\n";
}

/// Run one file tool call. A failure of the process is an error result. Throws
/// on a system without Seatbelt, because the profile is half of the boundary.
export async function runFileCall(
  call: FileCall,
  signal: AbortSignal,
  { dist = DIST, timeoutMs = TIMEOUT_MS }: { dist?: string; timeoutMs?: number } = {}
): Promise<FileToolResult> {
  if (process.platform !== "darwin") throw new Error("the file tools require macOS: their sandbox is Seatbelt-based");
  const profile = fileToolProfile(call.home, call.folders, dist);
  const limit = AbortSignal.timeout(timeoutMs);
  return new Promise((resolve) => {
    const failed = (why: string): void => resolve({ text: `Advisor's file tool failed: ${why}`, isError: true });
    const child = spawn("/usr/bin/sandbox-exec", ["-p", profile, process.execPath, path.join(dist, "localFilesCall.js")], {
      // Not the sidecar's environment, which can hold an API key.
      cwd: "/", env: {}, signal: AbortSignal.any([signal, limit]), killSignal: "SIGKILL", stdio: "pipe",
    });
    let out = "";
    let err = "";
    child.stdout.setEncoding("utf8").on("data", (d) => { out += d; });
    child.stderr.setEncoding("utf8").on("data", (d) => { err += d; });
    child.on("error", (e) => failed(limit.aborted ? `no result in ${timeoutMs / 1000} s: narrow the pattern or the path` : e.message));
    child.on("close", () => {
      try {
        resolve(JSON.parse(out) as FileToolResult);
      } catch {
        failed(err.trim().split("\n").at(-1) || "it gave no result");
      }
    });
    // A process that ended early closes the pipe. `close` reports it.
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify(call));
  });
}

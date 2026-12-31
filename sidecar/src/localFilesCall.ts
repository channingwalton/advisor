import { fileTool, type FileToolResult } from "./localFiles.js";

/// One call of Advisor's file tools, in a process of its own (fileProcess.ts):
/// a JSON `FileCall` on stdin, and the `FileToolResult` as JSON on stdout. The
/// logic is in localFiles.ts. It loads only Node's own modules and the policy.
export interface FileCall {
  home: string;
  cwd: string;
  folders: readonly string[];
  name: string;
  input: unknown;
}

let request = "";
process.stdin.setEncoding("utf8").on("data", (d) => { request += d; }).on("end", () => {
  let result: FileToolResult;
  try {
    const { home, cwd, folders, name, input } = JSON.parse(request) as FileCall;
    result = fileTool(name, input, { home, cwd, allowMcpActions: false, readableFolders: folders });
  } catch (e) {
    result = { text: `Advisor's file tool failed: ${e instanceof Error ? e.message : String(e)}`, isError: true };
  }
  process.stdout.write(JSON.stringify(result));
});

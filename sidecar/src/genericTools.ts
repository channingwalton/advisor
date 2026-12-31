import { agentCwd } from "./agent.js";
import type { ToolSpec } from "./chatCompletions.js";
import type { SearchFn } from "./exa.js";
import { FILE_TOOLS, type FileToolResult } from "./localFiles.js";
import type { FileCall } from "./localFilesCall.js";
import { honouredFolders, readableFoldersNote, REALPATH } from "./toolPolicy.js";

/// The tools of a generic session (issue #177): web search when the user turns
/// it on, and Advisor's read-only file tools when a folder is readable. There
/// is no shell, no page fetch and no connector.
export interface ToolBox {
  /// The tools that the model can call now.
  specs(): ToolSpec[];
  /// What each task starts with: the tools and the readable folders of now.
  note(): string;
  /// Run one call. It does not throw, except after an abort.
  call(name: string, input: unknown, signal: AbortSignal): Promise<FileToolResult>;
}

export interface GenericToolDeps {
  home: string;
  /// Read at each call, so a folder that the user removes is refused at once.
  folders: () => readonly string[];
  sessions?: () => string | null;
  runFile: (call: FileCall, signal: AbortSignal) => Promise<FileToolResult>;
  /// Undefined while web search is off.
  search?: SearchFn;
}

const WEB_SEARCH: ToolSpec = {
  name: "WebSearch",
  description:
    "Search the web. Returns the title, the URL and extracts of the best pages. Describe the page that you want " +
    "in one sentence, and name the facts that you need from it.",
  parameters: {
    type: "object",
    properties: { query: { type: "string", description: "What to search for." } },
    required: ["query"],
  },
};

const FILE_SPECS: ToolSpec[] = FILE_TOOLS.map(({ name, description, inputSchema }) => ({
  name, description, parameters: inputSchema,
}));

export function genericTools(deps: GenericToolDeps): ToolBox {
  const { home, folders, runFile, search } = deps;
  const specs = (): ToolSpec[] => [
    ...(search ? [WEB_SEARCH] : []),
    ...(honouredFolders(home, folders(), REALPATH).length > 0 ? FILE_SPECS : []),
  ];
  return {
    specs,
    note() {
      const names = specs().map((s) => s.name);
      const tools = names.length > 0 ? `Your only tools are ${names.join(", ")}.` : "You have no tools.";
      const web = search ? "" : " You cannot search the web, so say when a fact comes only from what you know.";
      return `${tools}${web} You have no connected tools and no configuration file. ` +
        readableFoldersNote(home, folders(), REALPATH, deps.sessions?.() ?? null);
    },
    async call(name, input, signal) {
      try {
        if (name === WEB_SEARCH.name && search) {
          const query = (input as { query?: unknown } | null)?.query;
          if (typeof query !== "string" || !query.trim()) return { text: "WebSearch needs a `query`.", isError: true };
          return { text: await search(query, signal) };
        }
        if (FILE_SPECS.some((s) => s.name === name)) {
          return await runFile({ home, cwd: agentCwd(home), folders: folders(), name, input }, signal);
        }
        return { text: `There is no tool with that name. ${this.note()}`, isError: true };
      } catch (err) {
        if (signal.aborted) throw err;
        return { text: `${name} failed: ${err instanceof Error ? err.message : String(err)}`, isError: true };
      }
    },
  };
}

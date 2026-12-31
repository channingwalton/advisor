import { headerKey, serverJson } from "./apiKey.js";
import { dataLines, errorText } from "./chatCompletions.js";

/// Web search through Exa's hosted MCP server (issue #177), as plain JSON-RPC
/// over HTTP. It answers without a key at a low rate, and takes a key as a
/// header for more.

/// The web search port: the results for a query as text for the model. Throws
/// when the search gives none.
export type SearchFn = (query: string, signal: AbortSignal) => Promise<string>;

export const EXA_URL = "https://mcp.exa.ai/mcp";
const RESULTS = 5;
const TIMEOUT_MS = 30_000;

const LIMITED = "the web search limit is reached. Say so in your answer. An Exa API key in Advisor's Preferences raises it";

export function exaSearch(apiKey?: string, url: string = EXA_URL): SearchFn {
  return async (query, signal) => {
    const res = await fetch(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        ...(apiKey ? { "x-api-key": headerKey(apiKey) } : {}),
      },
      body: JSON.stringify({
        jsonrpc: "2.0", id: 1, method: "tools/call",
        // The tool requires an objective. The model gives one text for both.
        params: { name: "web_search_exa", arguments: { query, objective: query, numResults: RESULTS } },
      }),
      redirect: "error",
      signal: AbortSignal.any([signal, AbortSignal.timeout(TIMEOUT_MS)]),
    });
    if (res.status === 429) throw new Error(LIMITED);
    if (!res.ok) throw new Error(`HTTP ${res.status}: ${errorText(await res.text(), apiKey)}`);
    const reply = await rpcReply(res);
    if (reply.error) throw new Error(errorText(reply.error.message ?? "the search failed", apiKey));
    const { result } = reply;
    // The free rate answers a limit with HTTP 200 and this flag.
    if (result?._meta?.["ai.exa/rateLimited"] === true) throw new Error(LIMITED);
    const text = (result?.content ?? []).map((c) => c.text ?? "").join("\n\n").trim();
    if (result?.isError) throw new Error(errorText(text, apiKey));
    return text || "No results.";
  };
}

interface RpcReply {
  error?: { message?: string };
  result?: { content?: { text?: string }[]; isError?: boolean; _meta?: Record<string, unknown> };
}

/// The reply, which comes as JSON or as a server-sent event.
async function rpcReply(res: Response): Promise<RpcReply> {
  if (!res.headers.get("content-type")?.includes("text/event-stream")) return serverJson(await res.text()) as RpcReply;
  for await (const data of dataLines(res)) {
    const message = serverJson(data) as RpcReply;
    if (message.result || message.error) return message;
  }
  throw new Error("the search gave no reply");
}

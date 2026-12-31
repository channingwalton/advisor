/// The HTTP side of the generic provider (issue #177): one streamed request to
/// an OpenAI-compatible Chat Completions endpoint. The conversation is in
/// `generic.ts`, which takes this as a `ChatFn`.

import { headerKey, serverJson, withoutKey } from "./apiKey.js";

export interface ChatEndpoint {
  /// The base URL, such as `http://localhost:8080/v1`.
  url: string;
  model: string;
  /// Many local servers need none.
  apiKey?: string;
}

/// A call that the model asks for. `arguments` is the JSON text that it wrote.
export interface ToolCall {
  id: string;
  name: string;
  arguments: string;
}

export type ChatMessage =
  | { role: "system" | "user"; content: string }
  | { role: "assistant"; content: string; calls?: ToolCall[] }
  | { role: "tool"; content: string; callId: string };

export interface ToolSpec {
  name: string;
  description: string;
  /// A JSON schema.
  parameters: object;
}

export interface ChatRequest {
  messages: ChatMessage[];
  tools?: ToolSpec[];
  /// Sent as `reasoning_effort`. "none" turns thinking off.
  effort?: string;
}

/// Text of the answer, a sign that the model thinks, or a complete tool call,
/// which comes after the text.
export type ChatEvent = { type: "text"; text: string } | { type: "thinking" } | { type: "call"; call: ToolCall };

/// One turn. The stream ends after a complete answer, and throws for any other
/// end. An abort of `signal` ends it with a throw.
export type ChatFn = (request: ChatRequest, signal: AbortSignal) => AsyncIterable<ChatEvent>;

/// The endpoint refused the request, before any text.
export class ChatRefusal extends Error {
  constructor(readonly status: number, message: string) {
    super(message);
  }
}

const ERROR_CHARS = 200;

/// The `ChatFn` for an endpoint. The effort is optional in the API, so an
/// endpoint that refuses it is asked again without it, and later requests
/// leave it out.
export function chatCompletions(endpoint: ChatEndpoint, fetchFn: typeof fetch = fetch): ChatFn {
  const url = `${endpoint.url.trim().replace(/\/+$/, "")}/chat/completions`;
  let takesEffort = true;

  const post = async ({ messages, tools, effort }: ChatRequest, signal: AbortSignal): Promise<Response> => {
    const res = await fetchFn(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        ...(endpoint.apiKey ? { authorization: `Bearer ${headerKey(endpoint.apiKey)}` } : {}),
      },
      body: JSON.stringify({
        model: endpoint.model, messages: messages.map(wireMessage), stream: true,
        ...(tools?.length ? { tools: tools.map((f) => ({ type: "function", function: f })) } : {}),
        ...(effort && takesEffort ? { reasoning_effort: effort } : {}),
      }),
      // A redirect would send the transcript to an address that the user did
      // not enter.
      redirect: "error",
      signal,
    });
    if (res.ok) return res;
    throw new ChatRefusal(res.status, `HTTP ${res.status}: ${errorText(await res.text(), endpoint.apiKey)}`);
  };

  return async function* (request, signal) {
    let res: Response;
    try {
      res = await post(request, signal);
    } catch (err) {
      const effortRefused = err instanceof ChatRefusal && (err.status === 400 || err.status === 422)
        && request.effort && takesEffort && /reasoning|effort/i.test(err.message);
      if (!effortRefused) throw err;
      takesEffort = false;
      res = await post(request, signal);
    }
    yield* events(res, endpoint.apiKey);
  };
}

/// A message in the form of the API.
function wireMessage(m: ChatMessage): object {
  if (m.role === "tool") return { role: "tool", tool_call_id: m.callId, content: m.content };
  if (m.role !== "assistant" || !m.calls?.length) return { role: m.role, content: m.content };
  return {
    role: "assistant",
    content: m.content,
    tool_calls: m.calls.map((c) => ({ id: c.id, type: "function", function: { name: c.name, arguments: c.arguments } })),
  };
}

interface CallDelta {
  index?: number;
  id?: string | null;
  function?: { name?: string | null; arguments?: string | null };
}

/// The events of a server-sent event stream of completion chunks.
async function* events(res: Response, apiKey?: string): AsyncIterable<ChatEvent> {
  let finish: string | undefined;
  // A call comes in parts: its name first, then its arguments, by index.
  const calls: ToolCall[] = [];
  for await (const data of dataLines(res)) {
    if (data === "[DONE]") {
      finish ??= "stop";
      break;
    }
    const chunk = serverJson(data) as {
      error?: unknown;
      choices?: {
        delta?: { content?: string | null; reasoning_content?: string | null; reasoning?: string | null; tool_calls?: CallDelta[] };
        finish_reason?: string | null;
      }[];
    };
    if (chunk.error) throw new Error(errorText(data, apiKey));
    const choice = chunk.choices?.[0];
    if (choice?.delta?.reasoning_content || choice?.delta?.reasoning) yield { type: "thinking" };
    if (choice?.delta?.content) yield { type: "text", text: choice.delta.content };
    choice?.delta?.tool_calls?.forEach((part, i) => {
      const at = part.index ?? i;
      const call = calls[at] ??= { id: `call_${at}`, name: "", arguments: "" };
      if (part.id) call.id = part.id;
      call.name += part.function?.name ?? "";
      call.arguments += part.function?.arguments ?? "";
    });
    if (choice?.finish_reason) finish = choice.finish_reason;
  }
  if (finish === undefined) throw new Error("the stream ended before the answer was complete");
  if (finish === "length") throw new Error("the answer reached the length limit of the server");
  if (finish === "content_filter") throw new Error("the server filtered the answer");
  if (finish === "tool_calls" && !calls.length) throw new Error("the server omitted the requested tool calls");
  // Together AI also gives "eos" for a normal end.
  if (!["stop", "eos", "tool_calls"].includes(finish)) throw new Error("the server did not complete the answer");
  for (const call of calls) if (call) yield { type: "call", call };
}

/// The value of each `data:` line. A line, or a character, can be split
/// between two reads.
export async function* dataLines(res: Response): AsyncIterable<string> {
  if (!res.body) return;
  const decoder = new TextDecoder();
  let rest = "";
  for await (const bytes of res.body) {
    const lines = (rest + decoder.decode(bytes, { stream: true })).split("\n");
    rest = lines.pop()!;
    yield* lines.flatMap(dataOf);
  }
  yield* dataOf(rest);
}

function dataOf(line: string): string[] {
  const data = line.startsWith("data:") ? line.slice("data:".length).trim() : "";
  return data ? [data] : [];
}

/// The message of an error body, on one short line, without the key.
export function errorText(body: string, apiKey?: string): string {
  let text = body;
  try {
    const { error } = JSON.parse(body) as { error?: string | { message?: string } };
    text = (typeof error === "string" ? error : error?.message) ?? body;
  } catch { /* not JSON: show it as it is */ }
  const line = withoutKey(text, apiKey).replace(/\s+/g, " ").trim();
  return line.length > ERROR_CHARS ? `${line.slice(0, ERROR_CHARS - 1)}…` : line || "no message";
}

import type { ChatFn } from "./chatCompletions.js";
import type { SearchFn } from "./exa.js";

/// What Preferences shows after "Test".
export interface EndpointReport {
  ok: boolean;
  message: string;
}

const CHECK_TOOL = {
  name: "check",
  description: "Checks that tool calls work.",
  parameters: { type: "object", properties: { word: { type: "string" } }, required: ["word"] },
};

/// Whether the arguments of the call are the ones that the test asks for.
function asked(json: string): boolean {
  try {
    const word = (JSON.parse(json) as { word?: unknown } | null)?.word;
    return typeof word === "string" && word.trim().toLowerCase() === "cedar";
  } catch {
    return false;
  }
}

/// One small request to the server, or two when the first brings no correct
/// tool call, with the code that a session uses: does it
/// answer, and does it call a tool? With web search on, one neutral search too.
/// `why` gives an error's text.
export async function checkEndpoint(
  chat: ChatFn, search: SearchFn | undefined, signal: AbortSignal, why: (err: unknown) => string,
  now: () => number = Date.now
): Promise<EndpointReport> {
  let answered = false;
  let called: "no" | "badly" | "well" = "no";
  let seconds = "";
  try {
    const messages = [{ role: "user" as const, content: 'Call the tool `check` with the word "cedar".' }];
    // One reply without the call is weak evidence: a model that can use tools
    // sometimes leaves it out.
    for (let attempt = 0; attempt < 2 && called !== "well"; attempt++) {
      const t0 = now();
      answered = false;
      called = "no";
      for await (const ev of chat({ messages, tools: [CHECK_TOOL] }, signal)) {
        if (ev.type !== "thinking") answered = true;
        if (ev.type === "call" && ev.call.name === CHECK_TOOL.name) called = asked(ev.call.arguments) ? "well" : "badly";
      }
      seconds = ((now() - t0) / 1000).toFixed(1);
    }
  } catch (err) {
    return { ok: false, message: `The test failed: ${why(err)}.` };
  }
  if (!answered) return { ok: false, message: "The server gave an empty answer." };
  const time = `The model answered in ${seconds} s`;
  if (called === "badly") return { ok: false, message: `${time}, but it called a tool with wrong arguments. Web search and file reads can fail.` };
  if (called === "no") return { ok: false, message: `${time}, but it did not call a tool. Cards cannot search the web or read your files.` };
  if (!search) return { ok: true, message: `${time} and can use tools.` };
  try {
    await search("Node.js release schedule", signal);
    return { ok: true, message: `${time} and can use tools. Web search works.` };
  } catch (err) {
    return { ok: false, message: `${time} and can use tools, but web search failed: ${why(err)}.` };
  }
}

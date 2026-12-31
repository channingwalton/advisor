import { homedir } from "node:os";
import { AgentSession, type Agent, type AgentSessionOptions } from "./agent.js";
import { CodexAgentSession } from "./codex.js";
import type { Provider } from "./config.js";
import { chatCompletions, type ChatFn } from "./chatCompletions.js";
import { exaSearch } from "./exa.js";
import { runFileCall } from "./fileProcess.js";
import { GenericAgentSession } from "./generic.js";
import { genericTools } from "./genericTools.js";
import { log } from "./protocol.js";

/// One agent backend. Adding a provider = one entry here (sidecar) plus the
/// matching descriptor in the app's Preferences (cross-language, so mirrored).
export interface ProviderSpec {
  id: Provider;
  label: string;
  create(opts: AgentSessionOptions): Agent;
}

export const PROVIDERS: Record<string, ProviderSpec> = {
  claude: { id: "claude", label: "Claude", create: (o) => new AgentSession(o) },
  codex: { id: "codex", label: "Codex", create: (o) => new CodexAgentSession(o) },
  openaiCompatible: { id: "openaiCompatible", label: "OpenAI-compatible", create: (o) => genericSession(o) },
};

/// The variables in which the app passes the Keychain keys of the
/// "openaiCompatible" provider (`SidecarManager.apiKeyEnv`).
export const ENDPOINT_KEY = "ADVISOR_ENDPOINT_API_KEY";
export const EXA_KEY = "ADVISOR_EXA_API_KEY";
/// The origin (scheme, host and port) of the server that the key is for.
export const ENDPOINT_KEY_ORIGIN = "ADVISOR_ENDPOINT_KEY_ORIGIN";

/// The `ChatFn` for the server that the user entered. With a setting missing or
/// wrong, each turn fails with the reason. It must never run on another
/// provider: the user may have chosen a server so that no other one reads the
/// conversation. The app and this process read config.json at different times, so
/// a key for another address is refused here too.
export function endpointChat(endpoint: AgentSessionOptions["endpoint"], env: NodeJS.ProcessEnv): ChatFn {
  const { url = "", model = "" } = endpoint ?? {};
  const apiKey = env[ENDPOINT_KEY];
  const server = URL.canParse(url) ? new URL(url) : undefined;
  const wrong = !url ? "no server URL is set"
    : !model ? "no model is set"
    : server?.protocol !== "http:" && server?.protocol !== "https:" ? "the server URL is not an http or https address"
    // The error of `fetch` for such a URL quotes it.
    : server.username || server.password ? "the server URL holds a user name or password. Use the API key instead"
    : apiKey && env[ENDPOINT_KEY_ORIGIN] !== server.origin ? "the API key is for another server"
    : undefined;
  if (!wrong) return chatCompletions({ url, model, apiKey });
  return () => { throw new Error(`${wrong} (Preferences, Agent)`); };
}

function genericSession(opts: AgentSessionOptions, env: NodeJS.ProcessEnv = process.env): Agent {
  const tools = genericTools({
    home: opts.home ?? homedir(),
    folders: opts.readableFolders ?? (() => []),
    sessions: opts.pastSessions,
    runFile: runFileCall,
    search: opts.endpoint?.webSearch ? exaSearch(env[EXA_KEY]) : undefined,
  });
  return new GenericAgentSession(opts, endpointChat(opts.endpoint, env), tools);
}

/// Build the agent backend for a component. Unknown provider ids fall back to
/// Claude (forward-compatible with configs written by a newer app).
export function createAgent(provider: Provider, opts: AgentSessionOptions): Agent {
  const spec = PROVIDERS[provider];
  if (!spec) {
    log(`unknown provider "${provider}", falling back to claude`);
    return PROVIDERS.claude.create(opts);
  }
  return spec.create(opts);
}

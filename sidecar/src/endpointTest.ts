import { checkEndpoint } from "./endpointCheck.js";
import { exaSearch } from "./exa.js";
import { message } from "./generic.js";
import { ENDPOINT_KEY, EXA_KEY, endpointChat } from "./providers.js";

/// The "Test" button of Preferences for the "openaiCompatible" provider
/// (issue #177), in a process of its own: the settings as JSON on stdin, the
/// keys in the environment, and an `EndpointReport` as JSON on stdout. The app
/// does not ask the server itself: macOS refuses it many plain http addresses.
const TIMEOUT_MS = 60_000;

let raw = "";
for await (const part of process.stdin.setEncoding("utf8")) raw += part;
const { url, model, webSearch } = JSON.parse(raw) as { url: string; model: string; webSearch: boolean };
const report = await checkEndpoint(
  endpointChat({ url, model, webSearch }, process.env[ENDPOINT_KEY]),
  webSearch ? exaSearch(process.env[EXA_KEY]) : undefined,
  AbortSignal.timeout(TIMEOUT_MS),
  message
);
process.stdout.write(JSON.stringify(report), () => process.exit(0));

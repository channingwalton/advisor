import type { ClaudeCli } from "./claudeCli.js";
import type { Provider } from "./config.js";

/// The card to show when the warm-up of a session fails, or undefined when the
/// log is enough. The classifier's failures are only in the log, so a wrong
/// server setting, or a Mac with no usable Claude Code, would look like a
/// conversation with nothing to research. Any other failure of Claude or Codex
/// can be a slow start, which the next turn may not have.
export function warmUpFailure(
  provider: Provider,
  error: string,
  claude: () => ClaudeCli
): { title: string; body: string } | undefined {
  if (provider === "openaiCompatible") return { title: "The AI server gave no answer", body: `failed: ${error}` };
  if (provider === "codex") return undefined;
  const cli = claude();
  return "problem" in cli ? { title: "Claude Code is not ready", body: `failed: ${cli.problem}` } : undefined;
}

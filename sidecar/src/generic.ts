import { describeToolUse, THINKING } from "./activity.js";
import type { Agent, AgentSessionOptions, RunProgress, TaskResult } from "./agent.js";
import { ChatRefusal, type ChatFn, type ChatMessage, type ToolCall } from "./chatCompletions.js";
import type { ToolBox } from "./genericTools.js";
import { log } from "./protocol.js";

/// The longest conversation that a session sends, in characters: about 30,000
/// tokens of English. Each request sends the whole conversation, so its cost
/// and its delay grow with each turn.
export const CONVERSATION_CHARS = 120_000;

/// Requests of one task in which the model can use tools. The time limit of the
/// task is the main bound (as `maxTurns` in agent.ts).
export const TOOL_ROUNDS = 20;

/// The longest result of one tool call, in characters.
export const RESULT_CHARS = 20_000;

const NO_MORE_TOOLS = "Advisor runs no more tools for this task. Answer now with what you have.";

interface PendingTask {
  task: string;
  progress?: RunProgress;
  timeoutMs: number;
  recap?: string;
  resolve: (result: TaskResult) => void;
}

/**
 * A session of the generic provider (issue #177): Advisor's own harness on a
 * Chat Completions endpoint. `tools` are what the model can call. A session
 * with `noTools`, or with no `tools`, offers none.
 *
 * The endpoint keeps no state, so the conversation is here. Only a complete
 * turn enters it. A turn that fails, times out or is stopped drops the
 * conversation, as in a Codex session, so the next turn starts a new one and
 * carries the recap. A turn that would pass `limit` also starts a new one.
 */
export class GenericAgentSession implements Agent {
  /// The complete turns of the conversation, without the system prompt.
  private history: ChatMessage[] = [];
  private pending: PendingTask[] = [];
  private active?: { stop: (error?: string) => void };

  constructor(
    private readonly opts: AgentSessionOptions,
    private readonly chat: ChatFn,
    private readonly tools?: ToolBox,
    private readonly limit = CONVERSATION_CHARS
  ) {
    if (opts.noTools) this.tools = undefined;
  }

  run(task: string, progress?: RunProgress, timeoutMs = 180_000, recap?: string): Promise<TaskResult> {
    return new Promise((resolve) => {
      this.pending.push({ task, progress, timeoutMs, recap, resolve });
      this.drain();
    });
  }

  reset(): void {
    // Detach queued tasks before the stop of the active turn drains the queue.
    const pending = this.pending.splice(0);
    this.history = [];
    this.active?.stop("agent session reset");
    for (const task of pending) task.resolve({ text: "", error: "agent session reset" });
  }

  /// Stops the turn that runs, and discards the queue: a cancelled card can
  /// wait there (see `CodexAgentSession.interrupt`).
  async interrupt(): Promise<void> {
    const pending = this.pending.splice(0);
    this.active?.stop();
    for (const task of pending) task.resolve({ text: "", contextLost: true });
  }

  private drain(): void {
    if (this.active) return;
    const task = this.pending.shift();
    if (!task) return;

    const controller = new AbortController();
    const t0 = Date.now();
    /// The text of all the messages, which the card shows while it streams.
    let text = "";
    /// The text of the current message. A tool call ends the message, and
    /// what came before the call was preliminary, so it is no answer.
    let answer = "";
    let settled = false;
    /// Settles the task, with the text of the current message.
    const finish = (result: Omit<TaskResult, "text">, turn: ChatMessage[] = []): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      this.active = undefined;
      this.history = turn;
      task.resolve({ text: answer, ...result });
      this.drain();
    };
    this.active = {
      stop: (error) => {
        controller.abort();
        // With no error (a cancel), the result says that the conversation is
        // gone, or the lane keeps its transcript cursor (#112).
        finish(error === undefined ? { contextLost: true } : { error });
      },
    };
    const timer = setTimeout(() => {
      log(`${this.opts.name}: task timed out`);
      this.active?.stop("timed out");
    }, task.timeoutMs);
    timer.unref();

    void (async () => {
      try {
        const note = this.tools ? `${this.tools.note()}\n\n` : "";
        const first: ChatMessage = { role: "user", content: note + (task.recap ?? "") + task.task };
        const next: ChatMessage = { role: "user", content: note + task.task };
        let turn = this.fits(next) ? [...this.history, next] : [first];

        /// One request: the text and the calls of the model's message.
        const ask = async (): Promise<{ content: string; calls: ToolCall[] }> => {
          let content = "";
          const calls: ToolCall[] = [];
          for await (const ev of this.chat(this.request(turn), controller.signal)) {
            // A stopped turn can still have events in its stream.
            if (settled) break;
            if (ev.type === "thinking") task.progress?.onActivity?.(THINKING);
            else if (ev.type === "call") calls.push(ev.call);
            else {
              if (!text) log(`${this.opts.name}: first text +${Date.now() - t0}ms`);
              // The texts of two messages are two paragraphs.
              if (!content && text) text += "\n\n";
              content += ev.text;
              answer = content;
              text += ev.text;
              task.progress?.onText?.(text);
            }
          }
          return { content, calls };
        };

        for (let round = 1; ; round++) {
          let reply: Awaited<ReturnType<typeof ask>>;
          try {
            reply = await ask();
          } catch (err) {
            // The endpoint can have a lower limit than ours. A refusal comes
            // before any text, so a new conversation can take the task.
            const tooLong = err instanceof ChatRefusal && (err.status === 400 || err.status === 413);
            if (settled || !tooLong || round > 1 || turn.length === 1) throw err;
            log(`${this.opts.name}: ${err.message}; asking again in a new conversation`);
            turn = [first];
            reply = await ask();
          }
          if (settled) return;
          const { content, calls } = reply;
          if (calls.length === 0) {
            // A blank card, or a warm-up that seems to work, would hide it.
            if (!content.trim()) {
              answer = "";
              throw new Error("the server gave an empty answer");
            }
            log(`${this.opts.name}: run done +${Date.now() - t0}ms (messages=${turn.length}, requests=${round})`);
            finish({}, [...turn, { role: "assistant", content }]);
            return;
          }
          answer = "";
          if (round > TOOL_ROUNDS + 1) throw new Error(`no answer after ${round} requests with tool calls`);
          turn.push({ role: "assistant", content, calls: calls.map(validCall) });
          for (const call of calls) {
            const more = round <= TOOL_ROUNDS && this.size(turn) <= this.limit;
            const result = more ? await this.use(call, task, controller.signal) : NO_MORE_TOOLS;
            // A late result of a stopped turn.
            if (settled) return;
            turn.push({ role: "tool", callId: call.id, content: result });
          }
        }
      } catch (err) {
        if (settled) return;
        log(`${this.opts.name}: turn failed: ${err}`);
        finish({ error: message(err) });
      }
    })();
  }

  /// Run one tool call and give the text for the model. The log gets the name
  /// only, because the input can quote the conversation.
  private async use(call: ToolCall, task: PendingTask, signal: AbortSignal): Promise<string> {
    const input = parsed(call.arguments);
    if (input === undefined) return `The arguments of ${call.name} are not valid JSON.`;
    if (!this.tools) return NO_MORE_TOOLS;
    const line = this.tools.specs().some((s) => s.name === call.name) ? describeToolUse(call.name, input) : undefined;
    if (line) task.progress?.onActivity?.(line);
    const t0 = Date.now();
    const { text, isError } = await this.tools.call(call.name, input, signal);
    log(`${this.opts.name}: tool ${call.name} ${isError ? "failed" : "done"} +${Date.now() - t0}ms (${text.length} chars)`);
    return text.length > RESULT_CHARS ? `${text.slice(0, RESULT_CHARS)}\n\n(Cut at ${RESULT_CHARS} characters.)` : text;
  }

  private size(messages: ChatMessage[]): number {
    const calls = (m: ChatMessage) => (m.role === "assistant" ? m.calls ?? [] : []);
    return messages.reduce(
      (sum, m) => sum + m.content.length + calls(m).reduce((n, c) => n + c.arguments.length, 0),
      this.opts.systemPrompt.length
    );
  }

  /// Whether the conversation goes on with `next`: it has turns, and stays
  /// within the limit.
  private fits(next: ChatMessage): boolean {
    return this.history.length > 0 && this.size([...this.history, next]) <= this.limit;
  }

  private request(turn: ChatMessage[]) {
    return {
      messages: [{ role: "system" as const, content: this.opts.systemPrompt }, ...turn],
      tools: this.tools?.specs(),
      // The classifier gets no tools and must answer at once: each trigger
      // waits for it. Many models think when the request does not say.
      effort: this.opts.noTools ? "none" : this.opts.effort,
    };
  }
}

/// The JSON value of a call's arguments, or undefined. Some models write
/// nothing for a call without arguments.
function parsed(json: string): unknown {
  try {
    return JSON.parse(json || "{}") as unknown;
  } catch {
    return undefined;
  }
}

/// The call as the conversation keeps it: a server can refuse a conversation
/// that holds arguments that are not JSON.
function validCall(call: ToolCall): ToolCall {
  return parsed(call.arguments) === undefined || !call.arguments ? { ...call, arguments: "{}" } : call;
}

/// An error's message. A failed `fetch` says only "fetch failed", and has the
/// reason (such as `ECONNREFUSED`) in its cause.
export function message(err: unknown): string {
  if (!(err instanceof Error)) return String(err);
  const cause = err.cause as { code?: string; message?: string } | undefined;
  const why = cause?.code ?? cause?.message;
  return why ? `${err.message} (${why})` : err.message;
}

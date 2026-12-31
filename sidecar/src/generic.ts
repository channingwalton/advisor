import { THINKING } from "./activity.js";
import type { Agent, AgentSessionOptions, RunProgress, TaskResult } from "./agent.js";
import { ChatRefusal, type ChatFn, type ChatMessage } from "./chatCompletions.js";
import { log } from "./protocol.js";

/// The longest conversation that a session sends, in characters: about 30,000
/// tokens of English. Each request sends the whole conversation, so its cost
/// and its delay grow with each turn.
export const CONVERSATION_CHARS = 120_000;

interface PendingTask {
  task: string;
  progress?: RunProgress;
  timeoutMs: number;
  recap?: string;
  resolve: (result: TaskResult) => void;
}

/**
 * A session of the generic provider (issue #177): Advisor's own harness on a
 * Chat Completions endpoint. It has no tools yet.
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
    private readonly limit = CONVERSATION_CHARS
  ) {}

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
    let text = "";
    let settled = false;
    const finish = (result: Omit<TaskResult, "text">, turn: ChatMessage[] = []): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      this.active = undefined;
      this.history = turn;
      task.resolve({ text, ...result });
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
        const user = { role: "user" as const, content: task.task };
        const first = { role: "user" as const, content: (task.recap ?? "") + task.task };
        let turn = this.fits(user) ? [...this.history, user] : [first];
        const ask = async (): Promise<void> => {
          for await (const ev of this.chat(this.request(turn), controller.signal)) {
            // A stopped turn can still have events in its stream.
            if (settled) return;
            if (ev.type === "thinking") {
              task.progress?.onActivity?.(THINKING);
              continue;
            }
            if (!text) log(`${this.opts.name}: first text +${Date.now() - t0}ms`);
            text += ev.text;
            task.progress?.onText?.(text);
          }
        };
        try {
          await ask();
        } catch (err) {
          // The endpoint can have a lower limit than ours. A refusal comes
          // before any text, so a new conversation can take the task.
          const tooLong = err instanceof ChatRefusal && (err.status === 400 || err.status === 413);
          if (settled || !tooLong || turn.length === 1) throw err;
          log(`${this.opts.name}: ${err.message}; asking again in a new conversation`);
          turn = [first];
          await ask();
        }
        log(`${this.opts.name}: run done +${Date.now() - t0}ms (messages=${turn.length})`);
        finish({}, [...turn, { role: "assistant", content: text }]);
      } catch (err) {
        if (settled) return;
        log(`${this.opts.name}: turn failed: ${err}`);
        finish({ error: message(err) });
      }
    })();
  }

  /// Whether the conversation goes on with `next`: it has turns, and stays
  /// within the limit.
  private fits(next: ChatMessage): boolean {
    if (this.history.length === 0) return false;
    const size = [...this.history, next].reduce((sum, m) => sum + m.content.length, this.opts.systemPrompt.length);
    return size <= this.limit;
  }

  private request(turn: ChatMessage[]) {
    return {
      messages: [{ role: "system" as const, content: this.opts.systemPrompt }, ...turn],
      // The classifier gets no tools and must answer at once: each trigger
      // waits for it. Many models think when the request does not say.
      effort: this.opts.noTools ? "none" : this.opts.effort,
    };
  }
}

/// An error's message. A failed `fetch` says only "fetch failed", and has the
/// reason (such as `ECONNREFUSED`) in its cause.
function message(err: unknown): string {
  if (!(err instanceof Error)) return String(err);
  const cause = err.cause as { code?: string; message?: string } | undefined;
  const why = cause?.code ?? cause?.message;
  return why ? `${err.message} (${why})` : err.message;
}

import { handleCancel } from "./cancel.js";
import { cardUpdateFrame, guardedRun } from "./guardedRun.js";
import { OneShotSlots, openSummary, type Lane } from "./lanes.js";
import { documentQuestionTask, sessionContextPrefix, summaryTask } from "./prompts.js";
import { log, type Inbound, type Outbound } from "./protocol.js";
import { documentResearchTask, replyTask, researchKind } from "./trigger.js";

/// Each reply spawns a fresh SDK subprocess; cap concurrent ones so a burst of
/// taps can't fork unbounded processes.
const MAX_CONCURRENT_REPLIES = 3;
/// The same cap for tasks on a saved transcript.
const MAX_CONCURRENT_DOC_QUESTIONS = 2;

/// What the one-shot lanes need from the sidecar. Injected so they are testable
/// without main.ts, which starts the sidecar when it is imported.
export interface OneShotDeps {
  makeLane(name: string): Lane;
  nextCardId(): string;
  /// The live session prompt, read fresh at dispatch.
  sessionContext(): string;
  /// Shared with the pooled lanes.
  cancelledCards: Set<string>;
  send(msg: Outbound): void;
}

/// The one-shot lanes: follow-up replies to a card, tasks on a saved transcript
/// (the Sessions browser), and the live summary. Each request runs on a
/// transient session created and disposed here, so it never consumes a
/// research-pool lane (the pool stays free for new triggers), carries no
/// cross-card state, and is parallel-safe.
///
/// The in-flight lanes of each kind are listed, with the id that they answer in
/// `currentCardId`, so a `cancel` can find and interrupt them: they live outside
/// the research pool and the query lanes. quint/OneShotLanes.qnt specifies this
/// class, and oneShot.trace.test.ts replays its traces.
export class OneShotLanes {
  private readonly replySlots = new OneShotSlots(
    MAX_CONCURRENT_REPLIES, "too many replies in flight — wait for one to finish"
  );
  private readonly documentSlots = new OneShotSlots(
    MAX_CONCURRENT_DOC_QUESTIONS, "too many questions in flight — wait for one to finish"
  );
  private readonly replyLanes: Lane[] = [];
  private readonly documentLanes: Lane[] = [];
  private readonly summaryLanes: Lane[] = [];

  constructor(private readonly deps: OneShotDeps) {}

  /// Every lane in flight, where the exit path looks.
  get all(): readonly Lane[] {
    return [...this.replyLanes, ...this.documentLanes, ...this.summaryLanes];
  }

  /// Cancel the run behind `cardId`: one of these lanes, or one of `pooled`
  /// (the research and query lanes).
  cancel(cardId: string, pooled: readonly Lane[]): void {
    handleCancel(cardId, {
      cancelledCards: this.deps.cancelledCards,
      cardLanes: [...pooled, ...this.replyLanes, ...this.summaryLanes],
      documentLanes: this.documentLanes,
      send: this.deps.send,
    });
  }

  /// Answer a follow-up typed into an existing card. The app supplies the card's
  /// current body and a transcript slice; we reproduce the prefix the app already
  /// shows so the streamed body stays consistent.
  async reply(msg: Extract<Inbound, { type: "card_reply" }>): Promise<void> {
    const { cancelledCards, send } = this.deps;
    const header = `${msg.base}\n\n---\n\n**You:** ${msg.replyText}\n\n`;
    const slot = this.replySlots.take(() => this.deps.makeLane("reply"));
    if ("reason" in slot) {
      log(`reply refused: ${slot.reason}`);
      send({ type: "card_update", id: msg.cardId, body: header + `failed: ${slot.reason}`, state: "failed" });
      return;
    }
    const { lane } = slot;
    lane.currentCardId = msg.cardId;
    this.replyLanes.push(lane);
    send({ type: "card_update", id: msg.cardId, body: header + "…", state: "pending" });
    try {
      const task =
        sessionContextPrefix(this.deps.sessionContext()) +
        replyTask(msg.kind, msg.title, msg.base, msg.replyText, msg.transcript ?? "");
      await guardedRun(
        lane.session, msg.cardId, task, cardUpdateFrame(msg.cardId, header),
        "reply error", { cancelledCards, send }
      );
    } finally {
      this.dispose(lane, this.replyLanes, msg.cardId);
      this.replySlots.release();
    }
  }

  /// Run a one-shot task over a self-contained document (a saved transcript),
  /// streaming the result back as document_answer on `id`. Shared by the document
  /// requests below, which differ only in the prompt. The document is the whole
  /// context, with no live-session state, so it works mid-session. Cancel-aware
  /// like `reply`: a `cancel` for `id` interrupts the run and suppresses the
  /// remaining sends so the app's "cancelled" stands.
  private async documentTask(id: string, prompt: string): Promise<void> {
    const { cancelledCards, send } = this.deps;
    const slot = this.documentSlots.take(() => this.deps.makeLane("document"));
    if ("reason" in slot) {
      log(`document task refused: ${slot.reason}`);
      send({ type: "document_answer", id, body: `failed: ${slot.reason}`, state: "failed" });
      return;
    }
    const { lane } = slot;
    lane.currentCardId = id;
    this.documentLanes.push(lane);
    send({ type: "document_answer", id, body: "…", state: "pending" });
    try {
      await guardedRun(
        lane.session, id, prompt,
        (body, state) => ({ type: "document_answer", id, body, state }),
        "document task error", { cancelledCards, send }
      );
    } finally {
      this.dispose(lane, this.documentLanes, id);
      this.documentSlots.release();
    }
  }

  /// A question about a saved transcript.
  askDocument(msg: Extract<Inbound, { type: "ask_document" }>): Promise<void> {
    return this.documentTask(msg.id, documentQuestionTask(msg.question, msg.document));
  }

  /// Right-click research on a saved transcript.
  async researchDocument(msg: Extract<Inbound, { type: "research_document" }>): Promise<void> {
    const kind = researchKind(msg.action);
    if (!kind) {
      this.deps.send({ type: "document_answer", id: msg.id, body: `failed: unknown action ${msg.action}`, state: "failed" });
      return;
    }
    return this.documentTask(msg.id, documentResearchTask(kind, msg.text, msg.document));
  }

  /// A follow-up on a saved card.
  replyDocument(msg: Extract<Inbound, { type: "reply_document" }>): Promise<void> {
    return this.documentTask(
      msg.id, replyTask(msg.kind, msg.title, msg.base, msg.replyText, msg.document, { saved: true })
    );
  }

  /// The Summarise button on a saved transcript.
  summariseDocument(msg: Extract<Inbound, { type: "summarise_document" }>): Promise<void> {
    return this.documentTask(msg.id, summaryTask(msg.transcript));
  }

  /// Summarise the live session into a single "summary" card. The first call opens
  /// a new card; a re-summarise passes the existing card id and updates it in place
  /// (card_update), so there is only ever one summary card per session.
  async summariseLive(msg: Extract<Inbound, { type: "summarise_live" }>): Promise<void> {
    const { cancelledCards, send } = this.deps;
    const { cardId, lane, frame } = openSummary(
      (name) => this.deps.makeLane(name), msg, () => this.deps.nextCardId()
    );
    send(frame);
    if (!lane) return; // the frame failed the card
    lane.currentCardId = cardId;
    this.summaryLanes.push(lane);
    try {
      await guardedRun(
        lane.session, cardId, summaryTask(msg.transcript), cardUpdateFrame(cardId),
        "summarise error", { cancelledCards, send }
      );
    } finally {
      this.dispose(lane, this.summaryLanes, cardId);
    }
  }

  /// `lane`'s run is over: drop its transient session, take it from `list`, and
  /// clear its id from `cancelledCards` (issue #55).
  private dispose(lane: Lane, list: Lane[], id: string): void {
    lane.session.reset();
    lane.currentCardId = undefined;
    const i = list.indexOf(lane);
    if (i >= 0) list.splice(i, 1);
    this.deps.cancelledCards.delete(id);
  }
}

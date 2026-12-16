import { createInterface } from "node:readline";
import { createAgent } from "./providers.js";
import { AdvisorConfig, loadConfig } from "./config.js";
import {
  documentQuestionTask,
  liveQuestionTask,
  sessionContextPrefix,
  summaryTask,
} from "./prompts.js";
import { ProcessCardIDs } from "./cardIds.js";
import { Inbound, log, logSync, send, utteranceLogLine } from "./protocol.js";
import { handleCancel } from "./cancel.js";
import { cardUpdateFrame, guardedRun } from "./guardedRun.js";
import { cardLaneOptions, claimQueryLane, Lane, LanePool, LiveSession, OneShotSlots, openSummary, QueryLanes, runCard as runCardWith, type RunCardDeps } from "./lanes.js";
import { AutoPipeline } from "./autoPipeline.js";
import {
  cardKind,
  classify,
  configureClassifier,
  documentResearchTask,
  replyTask,
  researchKind,
  researchTask,
  resetClassifier,
  warmClassifier,
} from "./trigger.js";

let config: AdvisorConfig = loadConfig();

// A fire-and-forget promise that rejects — or a stray synchronous throw in a
// callback — would otherwise terminate the Node process (issue #45),
// dropping the stdio pipe mid-session with no diagnostic for the app. We keep
// the sidecar alive and log instead, so a lone stray rejection can't kill a
// live session. The handlers must never throw (that would re-trigger the same
// path), so the log() call is itself guarded.
process.on("unhandledRejection", (reason) => {
  try {
    log(`unhandledRejection (kept alive): ${reason instanceof Error ? (reason.stack ?? reason.message) : reason}`);
  } catch {
    /* stderr unavailable — nothing safe left to do */
  }
});
// uncaughtException is swallowed too, deliberately. Exiting here reproduces the
// exact symptom #45 targets (silent pipe close, no diagnostic), whereas the
// dominant failure mode is a stray callback throw — recoverable, not global
// corruption: lanes are independent and session_start resets all state. Staying
// up keeps the rest of the session working; we log the full stack so a genuinely
// corrupt state is still diagnosable from the app's logs.
process.on("uncaughtException", (err) => {
  try {
    log(`uncaughtException (kept alive): ${err instanceof Error ? (err.stack ?? err.message) : err}`);
  } catch {
    /* stderr unavailable — nothing safe left to do */
  }
});

/// Guard a fire-and-forget promise: log its rejection tagged with the operation
/// so a stray rejection surfaces as a diagnostic rather than tripping Node's
/// unhandledRejection process kill (issue #45). Returns a handler for `.catch`.
function guard(op: string): (err: unknown) => void {
  return (err) => log(`fire-and-forget ${op} rejected: ${err}`);
}

const cancelledCards = new Set<string>();

function makeLane(name: string): Lane {
  return {
    name,
    session: createAgent(config.provider, cardLaneOptions(config, name)),
    busy: false,
  };
}

const live = new LiveSession();
const transcript = live.transcript;

/// Parallel research lanes: triggers fan out across persistent sessions. The
/// pool grows lazily to its size (settable from the app) and sheds excess lanes
/// as they go idle (LanePool); a shed lane's transcript cursor goes with it, so
/// a lane re-created under its name is sent the whole conversation.
const research = new LanePool(makeLane, 3, (lane) => transcript.forget(lane.name));

/// Busy query lanes at most: the current lane and extra lanes (#110). Three,
/// as for follow-ups (MAX_CONCURRENT_REPLIES).
const MAX_QUERY_LANES = 3;
const queries = new QueryLanes(makeLane, (lane) => transcript.forget(lane.name), MAX_QUERY_LANES);

const cardIDs = new ProcessCardIDs();

const cardDeps: RunCardDeps = {
  transcript,
  nextCardId: () => cardIDs.next(),
  sessionContext: () => live.context,
  cancelledCards,
  send,
};

function runCard(
  lane: Lane,
  kind: "answer" | "context" | "factcheck" | "query",
  title: string,
  task: string,
  triggerId?: string,
  textSent?: () => void,
  request?: string
): Promise<void> {
  return runCardWith(lane, kind, title, task, triggerId, cardDeps, textSent, request);
}

/// Answer a follow-up typed into an existing card. Runs on a transient one-shot
/// session created and disposed here, so it never consumes a research-pool lane
/// (the pool stays free for new triggers) and carries no cross-card state. The
/// app supplies the card's current body and a transcript slice; we reproduce the
/// prefix the app already shows so the streamed body stays consistent.
/// Each reply spawns a fresh SDK subprocess; cap concurrent ones so a burst of
/// taps can't fork unbounded processes.
const MAX_CONCURRENT_REPLIES = 3;
const replySlots = new OneShotSlots(
  MAX_CONCURRENT_REPLIES, "too many replies in flight — wait for one to finish"
);
/// In-flight reply lanes, keyed by the card they answer, so a `cancel` can find
/// and interrupt them — they live outside the research pool and the query lanes.
const replyLanes: Lane[] = [];

async function runCardReply(msg: Extract<Inbound, { type: "card_reply" }>): Promise<void> {
  const header = `${msg.base}\n\n---\n\n**You:** ${msg.replyText}\n\n`;
  const slot = replySlots.take(() => makeLane("reply"));
  if ("reason" in slot) {
    log(`reply refused: ${slot.reason}`);
    send({ type: "card_update", id: msg.cardId, body: header + `failed: ${slot.reason}`, state: "failed" });
    return;
  }
  const { lane } = slot;
  lane.currentCardId = msg.cardId;
  replyLanes.push(lane);
  send({ type: "card_update", id: msg.cardId, body: header + "…", state: "pending" });
  try {
    const task =
      sessionContextPrefix(live.context) +
      replyTask(msg.kind, msg.title, msg.base, msg.replyText, msg.transcript ?? "");
    await guardedRun(
      lane.session, msg.cardId, task, cardUpdateFrame(msg.cardId, header),
      "reply error", { cancelledCards, send }
    );
  } finally {
    lane.session.reset(); // dispose the transient session
    lane.currentCardId = undefined;
    const i = replyLanes.indexOf(lane);
    if (i >= 0) replyLanes.splice(i, 1);
    cancelledCards.delete(msg.cardId);
    replySlots.release();
  }
}

/// Answer a question about a saved past transcript (the history browser). Like
/// runCardReply this runs on a transient one-shot session — no research-pool
/// slot, no live-session state (the document is the whole context) — so it's
/// parallel-safe and works mid-session. Streamed back as document_answer on the
/// request id. Cap concurrent ones so a burst can't fork unbounded subprocesses.
const MAX_CONCURRENT_DOC_QUESTIONS = 2;
const documentSlots = new OneShotSlots(
  MAX_CONCURRENT_DOC_QUESTIONS, "too many questions in flight — wait for one to finish"
);
/// In-flight document lanes (history-browser ask/summarise), keyed via
/// currentCardId (the request id) so a `cancel` can find and interrupt them.
/// Transient, outside the research pool — like reply/summary lanes.
const documentLanes: Lane[] = [];

/// Run a one-shot task over a self-contained document (a saved transcript),
/// streaming the result back as document_answer on `id`. Shared by ask_document
/// (a question) and summarise_document (the Summarise button), which differ only
/// in the prompt. Cancel-aware like runCardReply: a `cancel` for `id` interrupts
/// the run and suppresses the remaining sends so the app's "cancelled" stands.
async function runDocumentTask(id: string, prompt: string): Promise<void> {
  const slot = documentSlots.take(() => makeLane("document"));
  if ("reason" in slot) {
    log(`document task refused: ${slot.reason}`);
    send({ type: "document_answer", id, body: `failed: ${slot.reason}`, state: "failed" });
    return;
  }
  const { lane } = slot;
  lane.currentCardId = id;
  documentLanes.push(lane);
  send({ type: "document_answer", id, body: "…", state: "pending" });
  try {
    await guardedRun(
      lane.session, id, prompt,
      (body, state) => ({ type: "document_answer", id, body, state }),
      "document task error", { cancelledCards, send }
    );
  } finally {
    lane.session.reset(); // dispose the transient session
    const i = documentLanes.indexOf(lane);
    if (i >= 0) documentLanes.splice(i, 1);
    cancelledCards.delete(id);
    documentSlots.release();
  }
}

function runDocumentQuestion(msg: Extract<Inbound, { type: "ask_document" }>): Promise<void> {
  return runDocumentTask(msg.id, documentQuestionTask(msg.question, msg.document));
}

async function runResearchDocument(msg: Extract<Inbound, { type: "research_document" }>): Promise<void> {
  const kind = researchKind(msg.action);
  if (!kind) {
    send({ type: "document_answer", id: msg.id, body: `failed: unknown action ${msg.action}`, state: "failed" });
    return;
  }
  return runDocumentTask(msg.id, documentResearchTask(kind, msg.text, msg.document));
}

function runReplyDocument(msg: Extract<Inbound, { type: "reply_document" }>): Promise<void> {
  return runDocumentTask(
    msg.id, replyTask(msg.kind, msg.title, msg.base, msg.replyText, msg.document, { saved: true })
  );
}

function runSummariseDocument(
  msg: Extract<Inbound, { type: "summarise_document" }>
): Promise<void> {
  return runDocumentTask(msg.id, summaryTask(msg.transcript));
}

/// In-flight summary lanes (the live Summarise button), keyed via currentCardId
/// so a `cancel` can find and interrupt them. Transient, outside the research
/// pool — like reply/document lanes.
const summaryLanes: Lane[] = [];

/// Summarise the live session into a single "summary" card. The first call opens
/// a new card; a re-summarise passes the existing card id and updates it in place
/// (card_update), so there is only ever one summary card per session.
async function runSummariseLive(msg: Extract<Inbound, { type: "summarise_live" }>): Promise<void> {
  const { cardId, lane, frame } = openSummary(makeLane, msg, () => cardIDs.next());
  send(frame);
  if (!lane) return; // the frame failed the card
  lane.currentCardId = cardId;
  summaryLanes.push(lane);
  try {
    await guardedRun(
      lane.session, cardId, summaryTask(msg.transcript), cardUpdateFrame(cardId),
      "summarise error", { cancelledCards, send }
    );
  } finally {
    lane.session.reset(); // dispose the transient session
    lane.currentCardId = undefined;
    const i = summaryLanes.indexOf(lane);
    if (i >= 0) summaryLanes.splice(i, 1);
    cancelledCards.delete(cardId);
  }
}

// MARK: auto-trigger pipeline

const pipeline = new AutoPipeline({
  transcript,
  classify,
  sessionContext: () => live.context,
  freeLane: () => research.free(),
  releaseLane: (lane) => research.release(lane),
  research: (lane, t, textSent) =>
    runCard(lane, cardKind(t.kind), t.subject, researchTask(t.kind, t.subject, t.query), t.anchorId, textSent),
});

// MARK: protocol handling

function handle(msg: Inbound): void {
  switch (msg.type) {
    case "session_start":
      // A new conversation, seeded with the session prompt; the app may update
      // the prompt mid-session.
      live.start(msg.context ?? "");
      pipeline.start();
      // Re-read preferences and rebuild sessions so prompt/model changes apply.
      config = loadConfig();
      configureClassifier(config);
      resetClassifier();
      research.reset();
      queries.reset();
      // Warm the cold-spawn off the critical path: the first real question then
      // skips the SDK subprocess boot (~5-10s) on the classifier and lead
      // research lane. Best-effort, fire-and-forget; warm-up answers discarded.
      // The research warm-up holds its lane until it ends (#168), so a card
      // that comes sooner takes another lane (cold) or waits for that one.
      void warmClassifier().catch(guard("classifier warm-up"));
      pipeline.warmUp((lane) => lane.session.run("warm-up; reply READY", undefined, 15_000));
      log(`session ${msg.sessionId} started (sensitivity=${config.triggerSensitivity})`);
      break;
    case "utterance":
      transcript.push({ id: msg.id, source: msg.source, text: msg.text, ts: msg.ts });
      // Text only with the user's preference on: the log is diagnostics, the
      // transcript lives in the user's session folder (code review 2026-10-17).
      log(utteranceLogLine(msg.source, msg.text, config.logTranscriptText));
      pipeline.heard();
      break;
    case "note":
      // An editorial note rides the same transcript stream the agents read, so
      // the classifier and every research/query lane pick it up via their delta.
      // Classify too: the user opted for notes to be able to trigger research.
      transcript.push({ id: msg.id, source: "note", text: msg.text, ts: msg.ts });
      log(`note: ${msg.text.length} chars`);
      pipeline.heard();
      break;
    case "query": {
      // The session's query lane, or an extra lane while it answers (#110); a
      // retired lane still answering a question from before Listen doesn't
      // hold it up. A query with no lane gets a failed card that says why.
      const claim = claimQueryLane(queries, msg, cardDeps.nextCardId);
      if ("refusal" in claim) {
        send(claim.refusal);
        return;
      }
      const { lane } = claim;
      const done = () => queries.release(lane);
      if (msg.action) {
        // Right-click action on selected text: route to the same kind/template
        // as the auto-pipeline, anchored under the clicked utterance.
        const kind = msg.action === "answer" ? "question" : msg.action;
        void runCard(
          lane,
          msg.action,
          msg.text,
          researchTask(kind, msg.text, msg.text),
          msg.triggerId,
          undefined,
          msg.id
        )
          .finally(done)
          .catch(guard("query action"));
      } else {
        void runCard(lane, "query", msg.text, liveQuestionTask(msg.text, Date.now() / 1000), undefined, undefined, msg.id)
          .finally(done)
          .catch(guard("query"));
      }
      break;
    }
    case "session_context":
      // Live edit of the session prompt; applied to the next dispatched task.
      live.context = msg.text;
      log(`session prompt updated (${live.context.trim().length} chars)`);
      break;
    case "config":
      if (typeof msg.auto === "boolean") {
        pipeline.setAuto(msg.auto);
        log(`auto triggers: ${msg.auto}`);
      }
      if (typeof msg.lanes === "number" && Number.isFinite(msg.lanes)) {
        research.resize(Math.max(1, Math.min(8, Math.floor(msg.lanes))));
        log(`research lanes: ${research.size}`);
        pipeline.drain();
      }
      // Sent on every preference edit; only a change is worth a line.
      if (typeof msg.logTranscriptText === "boolean" && msg.logTranscriptText !== config.logTranscriptText) {
        config.logTranscriptText = msg.logTranscriptText;
        log(`log transcript text: ${msg.logTranscriptText}`);
      }
      break;
    case "cancel":
      handleCancel(msg.cardId, {
        cancelledCards,
        cardLanes: [...research.all, ...queries.all, ...replyLanes, ...summaryLanes],
        documentLanes,
        send,
      });
      break;
    case "card_reply":
      // Transient session, parallel-safe — no busy gate, no pool slot.
      void runCardReply(msg).catch(guard("card_reply"));
      break;
    case "ask_document":
      // History-browser question about a saved transcript. Transient session,
      // parallel-safe — no busy gate, no pool slot, no live-session state.
      void runDocumentQuestion(msg).catch(guard("ask_document"));
      break;
    case "research_document":
      // Right-click research on a saved transcript (the Sessions browser). Like
      // ask_document: transient session, parallel-safe, no live-session state.
      void runResearchDocument(msg).catch(guard("research_document"));
      break;
    case "reply_document":
      // Follow-up on a saved card (the Sessions browser). Like ask_document:
      // transient session, parallel-safe, no live-session state.
      void runReplyDocument(msg).catch(guard("reply_document"));
      break;
    case "summarise_live":
      // Summarise the live session into its single summary card. Transient
      // session, parallel-safe — no busy gate, no pool slot.
      void runSummariseLive(msg).catch(guard("summarise_live"));
      break;
    case "summarise_document":
      // Summarise a saved transcript (the history browser). Like ask_document:
      // transient session, parallel-safe, no live-session state.
      void runSummariseDocument(msg).catch(guard("summarise_document"));
      break;
    case "session_end":
      pipeline.end();
      // Forget the conversation, in the transcript, the session prompt and the
      // query lane's warm session, so a question asked before the next Listen
      // isn't answered from this one — its card is kept into that session's
      // note (issues #104, #113). The classifier and research lanes keep their
      // warm sessions, now out of step with the cleared cursors, but run
      // nothing until session_start resets them.
      live.end();
      queries.reset();
      log("session ended");
      break;
    default: {
      // Exhaustive: a variant added to `Inbound` (and so to the shared examples,
      // which protocol.test.ts holds together) must be handled above to compile.
      // At runtime an unknown type from the app is logged, then dropped.
      const unhandled: never = msg;
      log(`bad message: unhandled type ${String((unhandled as { type?: unknown }).type)}`);
    }
  }
}

send({ type: "hello", version: 1 });
log(`ready; sensitivity=${config.triggerSensitivity}`);

const rl = createInterface({ input: process.stdin });
rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  // Neither failure logs the frame itself: an utterance's text is in it, and
  // the log holds no transcript text (code review 2026-10-17).
  let msg: Inbound;
  try {
    msg = JSON.parse(trimmed) as Inbound;
  } catch (err) {
    // The error's own message quotes the input, so only its name is logged.
    log(`bad message: not JSON, ${trimmed.length} chars (${err instanceof Error ? err.name : "error"})`);
    return;
  }
  try {
    handle(msg);
  } catch (err) {
    const type = msg !== null && typeof msg === "object" ? String((msg as { type?: unknown }).type) : `${msg} frame`;
    // The error's name only: its message could quote the frame, and so the
    // transcript. The stack is in the uncaughtException path if one is needed.
    log(`bad message (${type}): ${err instanceof Error ? err.name : "error"}`);
  }
});
// The shutdown contract with the app (SidecarManager.discardProcess): it closes
// our stdin and we exit at once, taking our CLI children with us. The app has
// already failed every in-flight card by then, so there is nothing to wait for
// (an idle wait used to sit here, unreachable: the app sent SIGTERM in the same
// instant — code review 2026-10-17). Every lane is reset first. For Codex that
// aborts its in-flight turn: the Codex SDK kills its CLI on abort and has no
// exit handler, so leaving without this would orphan a running `codex exec`.
// For Claude, a reset closes the query (#142). The SDK ends the CLI's stdin
// at once, but sends SIGTERM only after 2 s from a timer, which this exit
// does not wait for. So the Claude CLIs still end through the SDK's Node exit
// handlers, which a SIGTERM would skip. The exit is scheduled first and waits a tick, so the abort
// signals are dispatched and a reset that throws (swallowed by the
// uncaughtException keep-alive above) cannot keep the process here. The log
// line is written synchronously (`logSync`): an async pipe write would be
// dropped by the exit. The app's SIGTERM is the late backstop for a sidecar that fails to leave.
rl.on("close", () => {
  setImmediate(() => process.exit(0));
  logSync("stdin closed, exiting");
  for (const reset of [
    resetClassifier,
    ...[...research.all, ...queries.all, ...replyLanes, ...documentLanes, ...summaryLanes].map((l) => () => l.session.reset()),
  ]) {
    try {
      reset();
    } catch (err) {
      log(`reset on exit failed: ${err}`);
    }
  }
});

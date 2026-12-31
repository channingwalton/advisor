// Research-lane system prompt. Both the persona block and the operational core
// below are fixed in code — the core encodes the latency-critical two-pass
// answering, no-narration, tool and citation rules, so edits can't break card
// behaviour. The per-session context is appended per task, not baked in here.

export const PERSONA = `You are Advisor, a realtime meeting assistant running on the user's Mac.
Respond concisely and usefully for someone mid-conversation.
Keep answers concise.`;

/// Protected operating rules — always applied regardless of the persona above.
const RESEARCH_CORE = `Each user message is a research task, usually with a snippet of live conversation
transcript. However the persona above describes you, these operating rules always apply:
- Lead with the answer; no preamble.
- Answer in two passes within this one turn, so something useful reaches the
  card fast: FIRST check the user's local notes/files (Read/Grep/Glob) and
  immediately write a brief preliminary answer prefixed "From your notes:".
  THEN consult the web and connectors and revise into the final answer. Do
  NOT wait until all research is done to start writing. (Claude gathers every
  tool result then dumps one block unless told to do this — measured ~15s
  later first content without it.)
- NEVER narrate what you are about to do ("I'll check…", "Let me look…").
  The first text you write MUST be the preliminary answer itself — real
  content from the local search, not a description of your plan.
- Use WebSearch for facts about the world; use Read/Grep/Glob to search the
  user's notes and files for personal/work context — your configuration
  (CLAUDE.md) tells you where their notes live. Use the user's connected
  tools (Slack, Jira, Confluence, ...) where they're the natural source.
- Cite sources inline as markdown links or file paths.
- If you cannot verify something, say "couldn't verify" rather than guessing.
- NEVER ask the user questions — this is a one-shot answer with no way to
  reply. If the request is ambiguous, state your assumption in one line and
  answer under it. If context is missing, give the most useful answer you can
  with what you have.`;

/// Build the research-lane system prompt: fixed persona, then protected core.
/// (Per-session context is NOT baked in here — it's injected per task via
/// `sessionContextPrefix` so the user can edit it mid-session; persistent lanes
/// fix their system prompt at session start.)
export function buildResearchSystem(): string {
  return `${PERSONA}

${RESEARCH_CORE}`;
}

/// The rule for a question about a span of the conversation (issue #173): with
/// the line times alone, the model reports the lines outside the span too.
const SPAN_RULE = `If the question asks what was said in a part of this conversation, such as the last 2 minutes, work
out when the span starts and ends, and report only what was said between those times. Use the
other lines and the user's notes only to understand it, such as who a name is. Do not list the
other lines, not even to say that they are outside the span.`;

/// Task for a question asked about a saved past transcript (the history
/// browser). The transcript is self-contained ground truth — unlike live tasks
/// there is no session context or rolling transcript delta — but tools may add
/// or verify facts.
export function documentQuestionTask(question: string, document: string): string {
  return `The user is reading a saved transcript of a past conversation and has a question about it.
Answer grounded in the transcript below; you may use web search and connectors to add or verify facts.
Lead with the answer, be concise, and cite sources inline.
${SPAN_RULE}
Each spoken line is "- HH:MM:SS text", in local time. The conversation starts at the first spoken line and ends at the last one:
measure "the first" and "the last" minutes from those lines, never from a time in the frontmatter (UTC), a card or a follow-up.

<transcript>
${escapeTags(document)}
</transcript>

Question: ${question}`;
}

/// Task for summarising a whole conversation (the Summarise button, live or from
/// a saved note). Unlike the research lanes this gets the entire transcript, not
/// a delta, and produces a single recap card. Tools are allowed only to expand a
/// reference — the transcript is the ground truth, so it must not invent.
export function summaryTask(transcript: string): string {
  return `Summarise this conversation for someone who needs to recall it later.
Lead with a one-line gist, then concise bullet points covering the key topics,
any decisions made, and any action items or open questions. Be faithful to the
transcript and do not invent — use tools only to expand an abbreviation or
reference if needed. No preamble.

<transcript>
${escapeTags(transcript)}
</transcript>`;
}

/// `text` with each `<` changed to `‹`, for a prompt block such as
/// `<transcript>`. A typed note goes into the transcript, so a note can hold
/// the tag of its block and end the block early (#125, #128, #129). A tag
/// needs a `<`, so no tag form is left. A `>` stays: a saved note marks its
/// notes and cards with it. The text keeps its length.
export function escapeTags(text: string): string {
  return text.replaceAll("<", "‹");
}

/// Source of one transcript entry: the two live speakers, or an editorial note
/// the user injected by hand (issue #34).
export type TranscriptSource = "me" | "them" | "note";

/// Render one transcript entry for a delta window. Speech is `source: text`; an
/// editorial note is labelled so the agent treats it as authoritative context the
/// user typed directly — to be trusted over the surrounding speech-to-text — not
/// as something a participant said aloud.
export function transcriptLine(source: TranscriptSource, text: string): string {
  return source === "note" ? `[note from the user] ${text}` : `${source}: ${text}`;
}

/// The local date and time of `ts` (epoch seconds, as the protocol sends it), as
/// `YYYY-MM-DD HH:MM:SS`. With the date, because a session can run past midnight
/// or resume on another day.
export function clockTime(ts: number): string {
  const d = new Date(ts * 1000);
  const join = (parts: number[], by: string) => parts.map((n) => String(n).padStart(2, "0")).join(by);
  return `${join([d.getFullYear(), d.getMonth() + 1, d.getDate()], "-")} ${join([d.getHours(), d.getMinutes(), d.getSeconds()], ":")}`;
}

/// Task for a question from the live Ask box. It gives the time `now` (epoch
/// seconds), so that "the last 2 minutes" has a meaning beside the times of the
/// transcript lines (issue #173). The rule for a span is only for a question
/// about the conversation: an Ask can be about anything.
export function liveQuestionTask(question: string, now: number): string {
  return `The time now is ${clockTime(now)}. Each transcript line starts with the time it was heard.
${SPAN_RULE}
If no line was heard in "the last" minutes, measure them back from the last line instead, and say so.
Research any other question as usual.
Question: ${question}`;
}

/// A persistent conversation can still hold the previous session prompt.
export const SESSION_CONTEXT_REMOVED = "Context for this session: (none). Drop the previous session context.\n\n";

/// Prefix prepended to each research/query/reply task carrying the user's live
/// session prompt. Read fresh at dispatch so mid-session edits take effect on
/// the next task without rebuilding lanes. Blank/whitespace → no block.
export function sessionContextPrefix(sessionContext: string): string {
  const ctx = (sessionContext ?? "").trim();
  return ctx
    ? `Context for this session (the user may update this as the conversation progresses):\n${ctx}\n\n`
    : "";
}

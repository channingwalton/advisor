// -*- mode: Bluespec; -*-
/**
 * The classifier's agent session, which opens a new conversation after each
 * `passLimit` passes, and sends the session prompt only when the
 * conversation does not hold it.
 *
 * Source: sidecar/src/trigger.ts, class ClassifierSession and classifyOn.
 *
 * The code state mirrors the private fields `passes`, `lastContext` (a known
 * prompt, or `undefined`) and `recapPending`. The agent is the environment:
 * the abstract model is the session prompt that the agent's conversation
 * holds (`conv`): `Fresh` when the next turn starts a conversation (and so
 * carries the recap), else `Holds(prompt)`, where "" is no prompt.
 *
 * A pass sends the prompt in its text when it is an edit (`SendContext`, or
 * `Removed` for a blank prompt), and always passes the prompt in the recap,
 * which the agent sends only on the first turn of a conversation.
 *
 * Failed turns: a failed turn reaches the conversation (`FailKept`), or the
 * conversation ends with it (`FailDropped`, as a Codex failure or a Claude
 * timeout that the next run recycles), or the turn does not reach a
 * conversation that goes on (`FailLost`). The agent's CLI can also end by
 * itself between passes (`convEnds`).
 *
 * Main property (`knownContextIsHeld`): when `lastContext` is known, the
 * conversation holds that prompt. So a pass that sends no prompt is correct,
 * and each successful pass judged its lines with the current prompt.
 *
 * LOST_COLD_TURN = false assumes that a lost turn happens only in a
 * conversation that already holds the prompt. With true, the model also lets
 * the first turn of a conversation that the classifier did not reset (after
 * `convEnds` or a dropped turn) be lost. That instance finds a violation: the
 * conversation holds no prompt, `lastContext` stays known, and later passes
 * send no prompt until an edit or the pass limit. check.sh expects that
 * violation; see the README. The bundled Claude CLI does not lose such a
 * turn: sidecar/src/agent.interrupt.sdk.test.ts shows that a first turn that
 * fails (a 400) or is interrupted stays in the conversation with its recap,
 * and a turn that times out before its result comes makes the next run
 * recycle the session (`FailDropped`).
 *
 * `warm()` is enabled only before the first pass, as main.ts calls it on a new
 * ClassifierSession, and after a reset, where it does nothing: on a
 * conversation that ended, its turn would start a conversation with no prompt.
 *
 * Left out: the window, the covered list, the earlier lines (the recap's
 * lines are the AutoPipeline's concern), and whitespace at the ends of a
 * prompt (the code compares trimmed prompts; the prompts here have none).
 */
module ClassifierSession {
  /// The session prompts. "" is a blank prompt.
  const CONTEXTS: Set[str]
  /// `passLimit`.
  const LIMIT: int
  /// See the header.
  const LOST_COLD_TURN: bool

  type Known = KnownContext(str) | UnknownContext
  type Conversation = Fresh | Holds(str)
  type Outcome = Ok | FailKept | FailDropped | FailLost | NoPassYet
  /// The prompt text of a pass: none, the prompt, or SESSION_CONTEXT_REMOVED.
  type PromptUpdate = NoUpdate | SendContext(str) | Removed

  type Pass = {
    context: str,
    newConversation: bool,
    cold: bool,
    update: PromptUpdate,
    outcome: Outcome,
    heldAfter: Conversation,
  }

  var passes: int
  var lastContext: Known
  var recapPending: bool

  /// The abstract model: what the agent's conversation holds.
  var conv: Conversation
  /// How many times the session reset the agent.
  var agentResets: int
  /// How many turns the session ran (passes and warm-ups).
  var runs: int
  /// The last pass, for the replay and the invariants.
  var lastPass: Pass
  /// How many passes ran on this object.
  var passCount: int

  // ---------------------------------------------------------------- functional layer

  pure def heldText(c: Conversation): str = match c { | Holds(h) => h | Fresh => "" }

  /// `edited` in `classify`: the conversation may not hold the prompt.
  pure def isEdit(newConversation: bool, known: Known, context: str): bool =
    not(newConversation) and (match known { | KnownContext(c) => c != context | UnknownContext => true })

  pure def updateFor(edited: bool, context: str): PromptUpdate =
    if (not(edited)) NoUpdate else if (context == "") Removed else SendContext(context)

  /// What the conversation holds after a turn that reached it. The first turn
  /// of a conversation carries the recap, which holds the prompt ("" adds none).
  pure def heldAfterTurn(before: Conversation, edited: bool, context: str): Conversation =
    if (before == Fresh or edited) Holds(context) else before

  /// The outcomes that the environment can give a pass.
  pure def canHappen(lostColdTurn: bool, newConversation: bool, cold: bool, o: Outcome): bool =
    o != FailLost or not(cold) or newConversation or lostColdTurn

  /// `lastContext` after a pass.
  pure def knownAfter(known: Known, edited: bool, newConversation: bool, context: str, o: Outcome): Known =
    if (o == Ok) KnownContext(context)
    else if (edited or newConversation) UnknownContext
    else known

  // ---------------------------------------------------------------- state machine

  action init = all {
    passes' = 0,
    lastContext' = KnownContext(""),
    recapPending' = false,
    conv' = Fresh,
    agentResets' = 0,
    runs' = 0,
    lastPass' = { context: "", newConversation: false, cold: false, update: NoUpdate, outcome: NoPassYet, heldAfter: Fresh },
    passCount' = 0,
  }

  /// One classify pass with the session prompt `context`, which ends with `o`.
  action classify(context: str, o: Outcome): bool = {
    val limitReached = passes >= LIMIT
    val pending0 = recapPending or limitReached
    val conv0 = if (limitReached) Fresh else conv
    val newConversation = pending0
    val edited = isEdit(newConversation, lastContext, context)
    val cold = conv0 == Fresh
    val reached = heldAfterTurn(conv0, edited, context)
    val after =
      if (o == Ok or o == FailKept) reached
      else if (o == FailDropped) Fresh
      else if (cold) Holds("")
      else conv0
    all {
      canHappen(LOST_COLD_TURN, newConversation, cold, o),
      passes' = (if (limitReached) 0 else passes) + 1,
      lastContext' = knownAfter(lastContext, edited, newConversation, context, o),
      recapPending' = false,
      conv' = after,
      agentResets' = if (limitReached) agentResets + 1 else agentResets,
      runs' = runs + 1,
      lastPass' = {
        context: context,
        newConversation: newConversation,
        cold: cold,
        update: updateFor(edited, context),
        outcome: o,
        heldAfter: after,
      },
      passCount' = passCount + 1,
    }
  }

  /// `warm()` before the first pass. `ok` is false when its turn times out,
  /// so that the next run starts a new conversation.
  action warm(ok: bool): bool = all {
    passCount == 0 or recapPending,
    passes' = passes,
    lastContext' = lastContext,
    recapPending' = recapPending,
    conv' = if (recapPending) conv else if (not(ok)) Fresh else if (conv == Fresh) Holds("") else conv,
    agentResets' = agentResets,
    runs' = if (recapPending) runs else runs + 1,
    lastPass' = lastPass,
    passCount' = passCount,
  }

  /// Drop the conversation. The next pass starts a new one.
  action reset: bool = all {
    passes' = 0,
    lastContext' = lastContext,
    recapPending' = true,
    conv' = Fresh,
    agentResets' = agentResets + 1,
    runs' = runs,
    lastPass' = lastPass,
    passCount' = passCount,
  }

  /// The agent's CLI ends by itself (a crash, or a recycle). No code state changes.
  action convEnds: bool = all {
    conv != Fresh,
    passes' = passes,
    lastContext' = lastContext,
    recapPending' = recapPending,
    conv' = Fresh,
    agentResets' = agentResets,
    runs' = runs,
    lastPass' = lastPass,
    passCount' = passCount,
  }

  action step = {
    nondet context = CONTEXTS.oneOf()
    nondet o = Set(Ok, FailKept, FailDropped, FailLost).oneOf()
    nondet ok = Set(true, false).oneOf()
    any {
      classify(context, o),
      warm(ok),
      reset,
      convEnds,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// The conversation never runs past its pass limit.
  invariant passesBound: bool = 0 <= passes and passes <= LIMIT

  /// The main property: a known prompt is what the conversation holds.
  invariant knownContextIsHeld: bool =
    match lastContext {
      | KnownContext(c) => match conv { | Holds(h) => h == c | Fresh => true }
      | UnknownContext => true
    }

  /// After a reset, the next turn starts a conversation, with the recap.
  invariant recapPendingMeansFresh: bool = recapPending implies conv == Fresh

  /// A successful pass judged its lines with the current prompt.
  invariant okPassSawContext: bool =
    lastPass.outcome == Ok implies lastPass.heldAfter == Holds(lastPass.context)

  /// The pass that starts a new conversation sends the prompt in its recap only.
  invariant newConversationHasNoUpdate: bool =
    lastPass.newConversation implies lastPass.update == NoUpdate

  // ---------------------------------------------------------------- observations

  observation limitReset: bool = agentResets > 0 and passCount > LIMIT
  observation updateSent: bool = match lastPass.update { | SendContext(_) => true | _ => false }
  observation removalSent: bool = lastPass.update == Removed
  observation contextUnknown: bool = lastContext == UnknownContext
  /// A pass started a conversation that the classifier did not reset.
  observation silentRestart: bool = lastPass.cold and not(lastPass.newConversation) and passCount > 1
  observation warmed: bool = runs > passCount
  observation failedTurnKept: bool = lastPass.outcome == FailKept
  observation failedTurnLost: bool = lastPass.outcome == FailLost
  observation failedTurnDropped: bool = lastPass.outcome == FailDropped
}

/// The instance that `quint run` uses.
module ClassifierSessionSmall {
  import ClassifierSession(CONTEXTS = Set("", "A", "B"), LIMIT = 3, LOST_COLD_TURN = false).*
}

/// The gap: the first turn of a conversation that the classifier did not
/// reset is lost. A simulation finds a violation of `knownContextIsHeld`.
module ClassifierSessionLostColdTurn {
  import ClassifierSession(CONTEXTS = Set("", "A", "B"), LIMIT = 3, LOST_COLD_TURN = true).*
}

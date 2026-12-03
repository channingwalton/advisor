// -*- mode: Bluespec; -*-
/// Scenario tests for ClassifierSession.qnt. They follow the
/// #classifier-context and #classifier-bounded tests in
/// sidecar/src/trigger.test.ts. "A" stands for "Cedar" and "B" for
/// "Cedar and Birch". A turn that fails there stays in the conversation
/// (`failingAgent`), which is `FailKept` here.
module ClassifierSession_test {
  import ClassifierSession(CONTEXTS = Set("", "A", "B"), LIMIT = 3, LOST_COLD_TURN = false).* from "./ClassifierSession"

  /// The copies of the session prompt in the turn of a pass: its update, and
  /// the recap of a turn that starts a conversation.
  pure def copies(p: Pass): int =
    (if (p.update == NoUpdate) 0 else 1) + (if (p.cold and p.context != "") 1 else 0)

  /// The session prompt goes to a conversation once, and again after an edit.
  run onceAndAgainAfterEditTest =
    init
      .then(warm(true))
      .then(classify("A", Ok))
      .expect(copies(lastPass) == 1)
      .then(classify("A", Ok))
      .expect(copies(lastPass) == 0)
      .then(classify("B", Ok))
      .expect(copies(lastPass) == 1 and lastPass.update == SendContext("B"))
      .then(classify("B", Ok))
      .expect(copies(lastPass) == 1 and lastPass.newConversation and lastPass.update == NoUpdate)
      .then(classify("B", Ok))
      .expect(copies(lastPass) == 0)

  /// A removed session prompt goes to the conversation as none.
  run removedPromptTest =
    init
      .then(classify("", Ok))
      .expect(copies(lastPass) == 0)
      .then(classify("A", Ok))
      .expect(lastPass.update == SendContext("A"))
      .then(classify("", Ok))
      .expect(lastPass.update == Removed)
      .then(classify("", Ok))
      .expect(lastPass.update == NoUpdate)

  /// A warm-up after a reset leaves the first turn to the pass and its recap.
  run warmAfterResetTest =
    init
      .then(warm(true))
      .then(classify("A", Ok))
      .then(reset)
      .then(warm(true))
      .expect(runs == 2)
      .then(classify("A", Ok))
      .expect(runs == 3 and lastPass.cold and lastPass.newConversation and copies(lastPass) == 1)

  /// A failed pass with no update sends no copy in the next pass.
  run failedPassNoUpdateTest =
    init
      .then(warm(true))
      .then(classify("A", Ok))
      .then(classify("A", FailKept))
      .then(classify("A", Ok))
      .expect(copies(lastPass) == 0)

  /// An edit in a failed pass goes again in the next pass.
  run failedEditGoesAgainTest =
    init
      .then(classify("A", Ok))
      .then(classify("B", FailKept))
      .expect(lastPass.update == SendContext("B") and lastContext == UnknownContext)
      .then(classify("B", Ok))
      .expect(lastPass.update == SendContext("B"))

  /// A reset counts the passes from zero again.
  run resetCountsFromZeroTest =
    init
      .then(classify("", Ok))
      .then(reset)
      .then(classify("", Ok))
      .then(classify("", Ok))
      .then(classify("", Ok))
      .expect(passes == 3 and agentResets == 1)
      .then(classify("", Ok))
      .expect(passes == 1 and agentResets == 2 and lastPass.newConversation)

  /// The pass that starts a conversation that the classifier did not reset
  /// carries the prompt in its recap (the agent's CLI ended by itself).
  run silentRestartTest =
    init
      .then(classify("A", Ok))
      .then(convEnds)
      .then(classify("A", Ok))
      .expect(lastPass.cold and not(lastPass.newConversation) and lastPass.update == NoUpdate
              and copies(lastPass) == 1 and knownContextIsHeld)

  /// `warm()` is disabled after the first pass of a conversation that the
  /// classifier did not reset.
  run warmAfterPassIsDisabledTest =
    init
      .then(classify("A", Ok))
      .expect(passCount == 1)
      .then(warm(true).fail())
}

/// The tests with a pass limit of 1.
module ClassifierSessionLimit1_test {
  import ClassifierSession(CONTEXTS = Set("", "A", "B"), LIMIT = 1, LOST_COLD_TURN = false).* from "./ClassifierSession"

  pure def copies(p: Pass): int =
    (if (p.update == NoUpdate) 0 else 1) + (if (p.cold and p.context != "") 1 else 0)

  /// An edit on the pass that starts a new conversation goes in the recap only.
  run editOnNewConversationTest =
    init
      .then(warm(true))
      .then(classify("A", Ok))
      .expect(copies(lastPass) == 1)
      .then(classify("B", Ok))
      .expect(copies(lastPass) == 1 and lastPass.update == NoUpdate)
      .then(classify("", Ok))
      .expect(copies(lastPass) == 0)
}

/// The tests with a pass limit of 2.
module ClassifierSessionLimit2_test {
  import ClassifierSession(CONTEXTS = Set("", "A", "B"), LIMIT = 2, LOST_COLD_TURN = false).* from "./ClassifierSession"

  /// After a failed first pass of a new conversation, the next pass sends the prompt.
  run failedFirstPassTest =
    init
      .then(warm(true))
      .then(classify("A", Ok))
      .then(classify("A", Ok))
      .then(classify("A", FailKept))
      .expect(lastPass.newConversation and lastContext == UnknownContext)
      .then(classify("A", Ok))
      .expect(lastPass.update == SendContext("A"))

  /// After a failed first pass of a new conversation, a removal goes to the conversation.
  run failedFirstPassRemovalTest =
    init
      .then(warm(true))
      .then(classify("A", Ok))
      .then(classify("A", Ok))
      .then(classify("A", FailKept))
      .then(classify("", Ok))
      .expect(lastPass.update == Removed)

  /// The classifier starts a new conversation after its pass limit:
  /// run+recap, run, reset, run+recap, run, reset, run+recap.
  run passLimitTest =
    init
      .then(classify("", Ok))
      .expect(lastPass.cold)
      .then(classify("", Ok))
      .expect(not(lastPass.cold))
      .then(classify("", Ok))
      .expect(lastPass.cold and agentResets == 1)
      .then(classify("", Ok))
      .then(classify("", Ok))
      .expect(lastPass.cold and agentResets == 2)
}

/// The gap, as a fixed trace (see the header of ClassifierSession.qnt).
module ClassifierSessionLostColdTurn_test {
  import ClassifierSession(CONTEXTS = Set("", "A", "B"), LIMIT = 3, LOST_COLD_TURN = true).* from "./ClassifierSession"

  run lostColdTurnTest =
    init
      .then(classify("A", Ok))
      .then(convEnds)
      .then(classify("A", FailLost))
      .expect(and {
        lastContext == KnownContext("A"),
        conv == Holds(""),
        not(knownContextIsHeld),
      })
      .then(classify("A", Ok))
      .expect(lastPass.update == NoUpdate and not(okPassSawContext))
}

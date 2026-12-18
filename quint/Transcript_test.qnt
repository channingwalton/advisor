// -*- mode: Bluespec; -*-
/// Scenario tests for Transcript.qnt. They follow the #context-lane-recycle
/// tests in sidecar/src/lanes.test.ts.
module Transcript_test {
  import Transcript(READERS = Set("classifier", "research0"), CLEAR_DROPS_CURSORS = true, FORGET_DROPS_CURSOR = true).* from "./Transcript"

  /// A warm lane is sent only what it has not seen.
  run warmLaneGetsOnlyNewEntriesTest =
    init
      .then(push)
      .then(push)
      .then(delta("research0"))
      .expect(lastResult == List(1, 2))
      .then(push)
      .then(delta("research0"))
      .expect(lastResult == List(3) and resultsAgree)

  /// A lane restarted after a failed card is sent the whole conversation again.
  run forgottenLaneGetsAllTest =
    init
      .then(push)
      .then(delta("research0"))
      .then(push)
      .then(forget("research0"))
      .then(delta("research0"))
      .expect(lastResult == List(1, 2))

  /// The recap is what the lane had; the recap and the delta are the whole conversation.
  run recapThenDeltaTest =
    init
      .then(push)
      .then(delta("research0"))
      .then(push)
      .then(recap("research0"))
      .expect(lastResult == List(1))
      .then(delta("research0"))
      .expect(lastResult == List(2) and recapAndDeltaCoverAll)

  /// The classifier commits only what it judged: `unseen` moves nothing.
  run unseenThenCommitTest =
    init
      .then(push)
      .then(push)
      .then(unseen("classifier"))
      .expect(lastResult == List(1, 2) and lastEnd == 2 and cursors == Map())
      .then(push)
      .then(setCursor("classifier", 2))
      .then(unseen("classifier"))
      .expect(lastResult == List(3))

  /// A new session: no conversation, nothing sent.
  run clearTest =
    init
      .then(push)
      .then(delta("research0"))
      .then(clear)
      .expect(items == List() and cursors == Map())
      .then(push)
      .then(delta("research0"))
      .expect(lastResult == List(2))

  /// A cursor past the end is refused (see the header of Transcript.qnt).
  run cursorPastEndIsDisabledTest =
    init
      .then(push)
      .expect(items.length() == 1)
      .then(setCursor("classifier", 2).fail())
}

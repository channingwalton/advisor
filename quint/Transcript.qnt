// -*- mode: Bluespec; -*-
/**
 * The live conversation, and how much of it each persistent session has had.
 *
 * Source: sidecar/src/lanes.ts, class Transcript.
 *
 * The code state mirrors the two private fields: `items` (the entries, here
 * by id) and `cursors` (a Map from reader name to the number of entries that
 * the reader has had; a reader with no key has had none). The abstract model
 * is the conversation (`conversation`) and, for each reader, the entries
 * that its session has had (`received`): the entries of each `delta`, or the
 * entries up to a cursor that the reader committed with `setCursor`.
 *
 * The spec checks the property that the card lanes depend on (#126): the
 * recap and the delta of a reader split the conversation at its cursor, so
 * `recap(r)` followed by `delta(r)` is the whole conversation, and no entry
 * is sent twice or skipped.
 *
 * `setCursor(r, end)` needs `end <= entries.length`. The code does not check
 * it: after `clear()`, a cursor past the end would make the reader skip the
 * next entries. AutoPipeline meets the condition through its epoch check
 * (AutoPipeline.qnt), so the action here is disabled for a larger `end`.
 *
 * Left out: the text, source and time of an entry, and the framing of the
 * prompt text (`framed`, `escapeTags`): the replay compares the entries.
 */
module Transcript {
  /// The reader names: the classifier and the lane names.
  const READERS: Set[str]
  /// `clear` drops the cursors.
  const CLEAR_DROPS_CURSORS: bool
  /// `forget` drops the cursor of the reader.
  const FORGET_DROPS_CURSOR: bool

  type EntryId = int

  var items: List[EntryId]
  var cursors: str -> int

  /// The abstract conversation, oldest first.
  var conversation: List[EntryId]
  /// The entries that each reader's session has had, oldest first.
  var received: str -> List[EntryId]
  /// The id of the next pushed entry.
  var nextId: EntryId
  /// How many times `forget` dropped a reader that had entries (for an observation).
  var forgets: int
  /// The entries that the last read returned (`unseen`, `delta`, `recap`),
  /// and `end` for `unseen`. The code result and the abstract result.
  var lastResult: List[EntryId]
  var lastEnd: int
  var expectedResult: List[EntryId]
  var expectedEnd: int

  // ---------------------------------------------------------------- functional layer

  pure def cursorOf(cs: str -> int, r: str): int =
    if (cs.keys().contains(r)) cs.get(r) else 0

  pure def receivedOf(rs: str -> List[EntryId], r: str): List[EntryId] =
    if (rs.keys().contains(r)) rs.get(r) else List()

  pure def without(m: str -> int, r: str): str -> int =
    m.keys().exclude(Set(r)).mapBy(k => m.get(k))

  pure def withoutList(m: str -> List[EntryId], r: str): str -> List[EntryId] =
    m.keys().exclude(Set(r)).mapBy(k => m.get(k))

  /// `items.slice(c)` in JavaScript: empty when `c` is past the end.
  pure def sliceFrom(l: List[EntryId], c: int): List[EntryId] =
    if (c >= l.length()) List() else l.slice(c, l.length())

  /// `items.slice(0, c)` in JavaScript: the whole list when `c` is past the end.
  pure def sliceTo(l: List[EntryId], c: int): List[EntryId] =
    if (c >= l.length()) l else l.slice(0, c)

  /// The guard of `setCursor`: see the header.
  pure def canSetCursor(l: List[EntryId], end: int): bool = 0 <= end and end <= l.length()

  // ---------------------------------------------------------------- state machine

  action init = all {
    items' = List(),
    cursors' = Map(),
    conversation' = List(),
    received' = Map(),
    nextId' = 1,
    forgets' = 0,
    lastResult' = List(),
    lastEnd' = 0,
    expectedResult' = List(),
    expectedEnd' = 0,
  }

  /// The results stay as they were.
  action keepResults: bool = all {
    lastResult' = lastResult,
    lastEnd' = lastEnd,
    expectedResult' = expectedResult,
    expectedEnd' = expectedEnd,
  }

  action push: bool = all {
    items' = items.append(nextId),
    cursors' = cursors,
    conversation' = conversation.append(nextId),
    received' = received,
    nextId' = nextId + 1,
    forgets' = forgets,
    keepResults,
  }

  /// A new session: no conversation, nothing sent.
  action clear: bool = all {
    items' = List(),
    cursors' = if (CLEAR_DROPS_CURSORS) Map() else cursors,
    conversation' = List(),
    received' = Map(),
    nextId' = nextId,
    forgets' = forgets,
    keepResults,
  }

  /// A reader commits that it has had the entries before `end`.
  action setCursor(r: str, end: int): bool = all {
    canSetCursor(items, end),
    items' = items,
    cursors' = cursors.put(r, end),
    conversation' = conversation,
    received' = received.put(r, conversation.slice(0, end)),
    nextId' = nextId,
    forgets' = forgets,
    keepResults,
  }

  /// The reader's session was dropped: it has had nothing.
  action forget(r: str): bool = all {
    items' = items,
    cursors' = if (FORGET_DROPS_CURSOR) without(cursors, r) else cursors,
    conversation' = conversation,
    received' = withoutList(received, r),
    nextId' = nextId,
    forgets' = if (cursorOf(cursors, r) > 0) forgets + 1 else forgets,
    keepResults,
  }

  /// `unseen(r)`: the entries past the cursor, and the end to commit. No change.
  action unseen(r: str): bool = all {
    items' = items,
    cursors' = cursors,
    conversation' = conversation,
    received' = received,
    nextId' = nextId,
    forgets' = forgets,
    lastResult' = sliceFrom(items, cursorOf(cursors, r)),
    lastEnd' = items.length(),
    expectedResult' = conversation.slice(receivedOf(received, r).length(), conversation.length()),
    expectedEnd' = conversation.length(),
  }

  /// `delta(r)`: the entries that the reader has not had, marked as sent.
  action delta(r: str): bool = {
    val fresh = conversation.slice(receivedOf(received, r).length(), conversation.length())
    all {
      items' = items,
      cursors' = cursors.put(r, items.length()),
      conversation' = conversation,
      received' = received.put(r, receivedOf(received, r).concat(fresh)),
      nextId' = nextId,
      forgets' = forgets,
      lastResult' = sliceFrom(items, cursorOf(cursors, r)),
      lastEnd' = items.length(),
      expectedResult' = fresh,
      expectedEnd' = conversation.length(),
    }
  }

  /// `recap(r)`: the entries that the reader has had. No change.
  action recap(r: str): bool = all {
    items' = items,
    cursors' = cursors,
    conversation' = conversation,
    received' = received,
    nextId' = nextId,
    forgets' = forgets,
    lastResult' = sliceTo(items, cursorOf(cursors, r)),
    lastEnd' = items.length(),
    expectedResult' = receivedOf(received, r),
    expectedEnd' = conversation.length(),
  }

  action step = {
    nondet r = READERS.oneOf()
    nondet end = 0.to(items.length()).oneOf()
    any {
      push,
      clear,
      setCursor(r, end),
      forget(r),
      unseen(r),
      delta(r),
      recap(r),
    }
  }

  // ---------------------------------------------------------------- invariants

  /// Each cursor is within the entries, and only readers have cursors.
  invariant cursorsInRange: bool = and {
    cursors.keys().subseteq(READERS),
    cursors.keys().forall(r => 0 <= cursors.get(r) and cursors.get(r) <= items.length()),
  }

  /// The abstraction function: the entries are the conversation, and each
  /// cursor counts exactly the entries that its reader has had, which are
  /// the start of the conversation.
  invariant cursorsCountReceived: bool = and {
    items == conversation,
    READERS.forall(r => receivedOf(received, r) == conversation.slice(0, cursorOf(cursors, r))),
    cursors.keys() == received.keys(),
  }

  /// Each read returned what the abstract model gives.
  invariant resultsAgree: bool = lastResult == expectedResult and lastEnd == expectedEnd

  /// The recap and the delta of a reader are the whole conversation (#126).
  invariant recapAndDeltaCoverAll: bool =
    READERS.forall(r =>
      sliceTo(items, cursorOf(cursors, r)).concat(sliceFrom(items, cursorOf(cursors, r))) == conversation)

  // ---------------------------------------------------------------- observations

  /// A delta sent entries to a reader that had some already.
  observation deltaAfterDelta: bool = READERS.exists(r => cursorOf(cursors, r) > 0 and cursorOf(cursors, r) < items.length())
  /// A read returned entries.
  observation readReturnedEntries: bool = lastResult.length() > 0
  /// Two readers are at different points.
  observation readersApart: bool = READERS.exists(a => READERS.exists(b =>
    cursorOf(cursors, a) != cursorOf(cursors, b) and cursorOf(cursors, a) > 0 and cursorOf(cursors, b) > 0))
  /// A reader was forgotten after it had entries: its next delta carries all of them.
  observation forgottenWithEntries: bool = forgets > 0 and items.length() > 0
  /// A clear came after entries were sent.
  observation clearedAfterUse: bool = items.length() == 0 and nextId > 2
  /// A committed cursor that is not at the end.
  observation partialCommit: bool = cursors.keys().exists(r => cursors.get(r) > 0 and cursors.get(r) < items.length() - 1)
}

/// The instance that `quint run` uses.
module TranscriptSmall {
  import Transcript(
    READERS = Set("classifier", "research0"), CLEAR_DROPS_CURSORS = true, FORGET_DROPS_CURSOR = true
  ).*
}

/// A counterexample instance: after a new session, a reader skips the first
/// entries. `quint run` must find a violation of `cursorsInRange` and of
/// `resultsAgree`.
module TranscriptClearKeepsCursors {
  import Transcript(
    READERS = Set("classifier", "research0"), CLEAR_DROPS_CURSORS = false, FORGET_DROPS_CURSOR = true
  ).*
}

/// A counterexample instance: a new agent session never gets the entries that
/// the dropped session had. `quint run` must find a violation of
/// `cursorsCountReceived` and of `resultsAgree`.
module TranscriptForgetKeepsCursor {
  import Transcript(
    READERS = Set("classifier", "research0"), CLEAR_DROPS_CURSORS = true, FORGET_DROPS_CURSOR = false
  ).*
}

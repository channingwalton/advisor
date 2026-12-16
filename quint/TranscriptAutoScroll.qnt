// -*- mode: Bluespec; -*-
/**
 * When the live feed follows its tail: a user scroll up stops the follow, a
 * move down to the bottom starts it again, and a change of the layout never
 * stops it (#109). A user scroll that ends within a few points of the bottom
 * (less than one wheel line) starts it again, and a feed whose content fits
 * in the window always follows (#175). A change of the feed's content
 * scrolls a following feed to the bottom, but not while the user types in a
 * field (#37). A change of the interim line does too, except after the user
 * opens or closes a card, until the next change of the content or until the
 * view is at the bottom again (#175). A jump to an entry of the outline stops
 * the follow, until the user scrolls to the bottom (#176).
 *
 * Source: App/Sources/Advisor/TranscriptAutoScroll.swift
 * (`TranscriptAutoScroll`, `TranscriptViewport`), and its calls in
 * TranscriptView.swift (`onScrollGeometryChange`, `onScrollPhaseChange`,
 * `onChange(of: feedContent)`, `onChange(of: interimText)`, `onToggleCard`, the
 * outline's `onSelect`). Showing or hiding the outline changes the height of
 * the text, and scrolls as `interimChange` does (`onChange(of: showOutline)`).
 *
 * The code state is `followsTail`, `interimHeld` (`held`) and `readsEntry`
 * (`onEntry`). The
 * environment is the scroll view's geometry (`vp`: the visible bottom, the
 * content height and the container height, in points), and whether a text
 * field is in edit (`editing`). Each action changes the
 * geometry as one cause does, and records the reports that
 * `onScrollGeometryChange` gives for it (`reports`, each a previous and a
 * current viewport); `followsTail` is the result of `viewportChanged` on each
 * report in order. A change of the feed's content or of the interim line
 * records whether the view scrolls (`scrolled`), and its scroll to the bottom
 * is a second report in the same action: `proxy.scrollTo` runs in the same
 * turn.
 *
 * The abstract model is the user's intent (`wantsTail`), and whether the user
 * reads a card that they opened or closed (`reading`), from the cause of each
 * change, which the code does not see: the code infers a user scroll from the
 * geometry alone. The design rules: the feed follows its tail exactly when
 * the user wants it to; a following feed is at the bottom after a change of
 * its content, unless the user types; a following feed is at the bottom after
 * a change of the interim line, unless the user types or reads a card.
 *
 * USE_CLAMP_CHECK = false removes the check that a user scroll starts
 * inside the content. That instance is a counterexample demo (#109): when a
 * card at the bottom gets shorter, the scroll view's clamp of the visible
 * bottom reads as a user scroll up, and the follow stops.
 *
 * STOP_ON_JUMP = false removes the call of `jumped(from:)`, also as a
 * counterexample demo (#176): a jump whose report also has a new content
 * height does not read as a scroll, so the feed still follows, and the next
 * line pulls the view off the entry.
 *
 * USE_ENTRY_HOLD = false removes the check of `readsEntry`, also as a demo
 * (#176): after a jump to an entry on the last page, the jump itself, a layout
 * change or a resize moves the view to the bottom and starts the follow.
 *
 * Assumptions: SwiftUI reports each change of geometry alone. It can put two
 * changes in one report (a scroll step and a change of the content), which
 * the spec leaves out for a scroll up. A jump, a layout change and a scroll
 * down can also come with a new height (`scrollDownAndGrow`).
 * The report of a new height comes before `onChange`
 * decides; the probe saw both orders (#175). The other order gives the same
 * decisions, except that a held view whose new height is within the
 * tolerance scrolls at the next change, not at this one
 * (`holdIsAwayFromBottom`). SwiftUI's scroll phase is not idle during a
 * user scroll: each wheel event, a drag of the scrollbar and the page keys.
 * The phase changes before the first report, and goes idle after the last one.
 * `proxy.scrollTo` has no phase, and neither has a text selection that scrolls
 * the feed (`selectionScroll`; seen in the dev build, #175, #176). A scroll
 * can start and end with no move. A card toggle changes
 * the height, so it gives a report (`toggleCard`); a toggle that gives none
 * keeps its hold until the next change of the content.
 *
 * Left out: fractional points (the replay uses whole points), the content
 * itself (`Content`: a change of it is an action), the animation of a scroll,
 * and the second scroll after a change of the content, on the next turn of
 * the main queue: a guard against a scroll that SwiftUI resolves before the
 * layout of the new content (seen once in the dev build, #175). In the spec,
 * the first scroll always ends at the bottom, so the second one changes
 * nothing.
 */
module TranscriptAutoScroll {
  /// true models the check `previous.visibleBottom <= previous.contentHeight`
  /// of `movedAway`.
  const USE_CLAMP_CHECK: bool
  /// true models the call of `jumped(from:)` before a jump to an outline entry.
  const STOP_ON_JUMP: bool
  /// true models the check of `readsEntry` in `viewportChanged`.
  const USE_ENTRY_HOLD: bool
  /// `bottomTolerance`, in points.
  const TOLERANCE: int
  /// `restTolerance`, in points: less than one wheel line.
  const REST_TOLERANCE: int
  /// The container heights that a resize picks from.
  const CONTAINERS: Set[int]
  /// The content heights that a change picks from.
  const HEIGHTS: Set[int]
  /// The step of a user scroll, in points.
  const SCROLL_STEP: int

  /// `TranscriptViewport`.
  type Viewport = { visibleBottom: int, contentHeight: int, containerHeight: int }

  /// One `onScrollGeometryChange` report.
  type Report = { prev: Viewport, cur: Viewport }

  type Cause =
    Start | UserUp | UserDown | ScrollEnd | ContentChange | InterimChange | ToggleCard | LayoutChange | Clamp
    | Resize | EditToggle | Jump | ScrollBegin | SelectionDown

  /// `followsTail`.
  var followsTail: bool
  /// `interimHeld`.
  var held: bool
  /// `readsEntry`: the user picked an entry of the outline, and did not scroll
  /// after it.
  var onEntry: bool
  /// The scroll view's geometry.
  var vp: Viewport
  /// Whether an editable text field has the focus (`isEditingTextField`).
  var editing: bool
  /// The reports of the last action.
  var reports: List[Report]
  /// Whether the last change of the content or of the interim line scrolled.
  var scrolled: bool
  /// `followsTail` before the last action (for the observations).
  var wasFollowing: bool
  /// The cause of the last change (abstract).
  var cause: Cause
  /// The user's intent (abstract).
  var wantsTail: bool
  /// Whether the user reads a card that they opened or closed, and no
  /// content came since (abstract).
  var reading: bool

  // ---------------------------------------------------------------- functional layer

  /// `isAtBottom`.
  pure def isAtBottom(v: Viewport): bool = v.visibleBottom >= v.contentHeight - TOLERANCE

  /// `restsAtBottom`: within a few points of the bottom, which an accidental
  /// touch can scroll, but not a wheel notch.
  pure def restsAtBottom(v: Viewport): bool = v.visibleBottom >= v.contentHeight - REST_TOLERANCE

  /// `fits`: the whole content shows, so nothing can scroll.
  pure def fits(v: Viewport): bool = v.contentHeight <= v.containerHeight

  /// `movedAway(from:)`.
  pure def movedAway(cur: Viewport, prev: Viewport): bool = and {
    cur.containerHeight == prev.containerHeight,
    cur.contentHeight == prev.contentHeight,
    not(USE_CLAMP_CHECK) or prev.visibleBottom <= prev.contentHeight,
    cur.visibleBottom < prev.visibleBottom,
  }

  /// A move down to the bottom.
  pure def reaches(cur: Viewport, prev: Viewport): bool = isAtBottom(cur) and cur.visibleBottom > prev.visibleBottom

  /// `viewportChanged(from:to:)`.
  pure def viewportChanged(follows: bool, entry: bool, r: Report): bool =
    if (fits(r.cur)) true
    else if (movedAway(r.cur, r.prev)) false
    else if (not(entry and USE_ENTRY_HOLD) and reaches(r.cur, r.prev)) true
    else follows

  /// `followsTail` after the reports, in order.
  pure def applyReports(follows: bool, entry: bool, rs: List[Report]): bool =
    rs.foldl(follows, (f, r) => viewportChanged(f, entry, r))

  /// `readsEntry` after the reports: content that fits in the window ends it.
  pure def entryAfter(entry: bool, rs: List[Report]): bool = rs.foldl(entry, (e, r) => e and not(fits(r.cur)))

  /// `interimHeld` after the reports, in order: `viewportChanged` ends the
  /// hold at a viewport within the tolerance of the bottom.
  pure def releasedBy(hold: bool, rs: List[Report]): bool = rs.foldl(hold, (h, r) => h and not(isAtBottom(r.cur)))

  /// `scrollEnded(at:)`. A jump can stop a scroll that still moves: its end
  /// starts nothing.
  pure def scrollEnded(follows: bool, entry: bool, v: Viewport): bool = (restsAtBottom(v) and not(entry)) or follows

  /// `jumped(from:)`: a jump stops the follow, unless the content fits in the
  /// window, where nothing can scroll.
  pure def jumped(follows: bool, v: Viewport): bool = if (STOP_ON_JUMP) fits(v) else follows

  /// `contentChanged(editingText:)`.
  pure def scrollsOnContentChange(follows: bool, editingText: bool): bool = follows and not(editingText)

  /// `scrollsToBottom(editingText:)`: for a change of the interim line.
  pure def scrollsToBottom(follows: bool, editingText: bool, isHeld: bool): bool =
    follows and not(editingText) and not(isHeld)

  /// The visible bottom at the end of the content: the content's end, or
  /// the container's height when the content is shorter.
  pure def bottomOf(v: Viewport): int =
    if (v.contentHeight > v.containerHeight) v.contentHeight else v.containerHeight

  /// The positions that a user scroll can reach.
  pure def positions(v: Viewport): Set[int] = {
    val top = bottomOf(v)
    v.containerHeight.to(top).filter(p => (p - v.containerHeight) % SCROLL_STEP == 0 or p == top)
  }

  // ---------------------------------------------------------------- state machine

  action init = {
    nondet c = CONTAINERS.oneOf()
    nondet h = HEIGHTS.oneOf()
    val v = { visibleBottom: if (h > c) h else c, contentHeight: h, containerHeight: c }
    all {
      followsTail' = true,
      held' = false,
      onEntry' = false,
      vp' = v,
      editing' = false,
      reports' = List(),
      scrolled' = false,
      wasFollowing' = true,
      cause' = Start,
      wantsTail' = true,
      reading' = false,
    }
  }

  /// Apply one action that changes the geometry: the new geometry, its
  /// reports, the intent, and the hold of the interim line. A feed whose
  /// content fits in the window has no position to keep, so the user wants
  /// its tail. A user who sees the bottom again reads no card in place.
  /// A view that moves down to the bottom is what the user wants, whatever moves
  /// it, except while the user reads an entry of the outline (`entry`).
  action change(
    v: Viewport, rs: List[Report], sc: bool, why: Cause, wants: bool, hold: bool, reads: bool, entry: bool
  ): bool = all {
    followsTail' = applyReports(followsTail, entry, rs),
    onEntry' = entryAfter(entry, rs),
    held' = releasedBy(hold, rs),
    reading' = (reads and not(isAtBottom(v))),
    vp' = v,
    editing' = editing,
    reports' = rs,
    scrolled' = sc,
    wasFollowing' = followsTail,
    cause' = why,
    wantsTail' = (wants or fits(v) or (not(entry) and reaches(v, vp))),
  }

  /// The user scrolls to `target`, which ends the hold of an outline entry. A
  /// scroll starts inside the content: not while
  /// the visible bottom is past the end, before the scroll view clamps it.
  action userScroll(target: int): bool = {
    val v = { ...vp, visibleBottom: target }
    all {
      vp.visibleBottom <= bottomOf(vp),
      positions(vp).contains(target),
      target != vp.visibleBottom,
      if (target < vp.visibleBottom)
        change(v, List({ prev: vp, cur: v }), false, UserUp, false, held, reading, false)
      else
        change(v, List({ prev: vp, cur: v }), false, UserDown, wantsTail, held, reading, false),
    }
  }

  /// The user drags a text selection past the edge, which scrolls the feed to
  /// `target` with no scroll phase. So it does not end the hold of an entry.
  action selectionScroll(target: int): bool = {
    val v = { ...vp, visibleBottom: target }
    all {
      vp.visibleBottom <= bottomOf(vp),
      positions(vp).contains(target),
      target != vp.visibleBottom,
      if (target < vp.visibleBottom)
        change(v, List({ prev: vp, cur: v }), false, UserUp, false, held, reading, onEntry)
      else
        change(v, List({ prev: vp, cur: v }), false, SelectionDown, wantsTail, held, reading, onEntry),
    }
  }

  /// The user picks an entry of the outline (#176), and the view jumps to
  /// `target`. The lazy stack can correct its estimate of the height in the
  /// same report, so the content height becomes `h`. The user wants to read
  /// the entry, also one on the last page, where the jump ends at the bottom.
  /// A jump ends a scroll of the user. A jump to an entry that is in place
  /// already gives no report. Content that fits in the window does not move.
  action jump(target: int, h: int): bool = {
    val v = { ...vp, visibleBottom: target, contentHeight: h }
    val rs = if (v == vp) List() else List({ prev: vp, cur: v })
    all {
      HEIGHTS.contains(h),
      positions({ ...vp, contentHeight: h }).contains(target),
      fits(vp) implies v == vp,
      followsTail' = applyReports(jumped(followsTail, vp), not(fits(vp)), rs),
      onEntry' = entryAfter(not(fits(vp)), rs),
      held' = releasedBy(held, rs),
      reading' = (reading and not(isAtBottom(v))),
      vp' = v,
      editing' = editing,
      reports' = rs,
      scrolled' = false,
      wasFollowing' = followsTail,
      cause' = Jump,
      wantsTail' = fits(v),
    }
  }

  /// The user scrolls down to `target`, and the content height becomes `h` in the
  /// same report: a card streams, or the lazy stack corrects its height.
  action scrollDownAndGrow(target: int, h: int): bool = {
    val v = { ...vp, visibleBottom: target, contentHeight: h }
    all {
      vp.visibleBottom <= bottomOf(vp),
      HEIGHTS.contains(h),
      h != vp.contentHeight,
      target > vp.visibleBottom,
      positions({ ...vp, contentHeight: h }).contains(target),
      change(v, List({ prev: vp, cur: v }), false, UserDown, wantsTail, held, reading, false),
    }
  }

  /// The user's scroll starts, and nothing moved yet (`scrollBegan`): the scroll
  /// phase becomes `tracking` or `interacting`. Only after a jump does this
  /// change the state.
  action scrollBegin: bool = all {
    onEntry,
    change(vp, List(), false, ScrollBegin, wantsTail, held, reading, false),
  }

  /// The user's scroll ends: the scroll phase goes idle. A scroll that ends
  /// within a few points of the bottom is at the bottom for the user; a wheel
  /// notch up is a scroll away from it.
  action scrollEnd: bool = all {
    followsTail' = scrollEnded(followsTail, onEntry, vp),
    onEntry' = onEntry,
    held' = held,
    vp' = vp,
    editing' = editing,
    reports' = List(),
    scrolled' = false,
    wasFollowing' = followsTail,
    cause' = ScrollEnd,
    wantsTail' = (wantsTail or (restsAtBottom(vp) and not(onEntry))),
    reading' = reading,
  }

  /// The report of a new height `h`, if the height changes.
  pure def heightReport(v: Viewport, h: int): List[Report] =
    if (h == v.contentHeight) List() else List({ prev: v, cur: { ...v, contentHeight: h } })

  /// A change that can scroll: the height becomes `h`, and the view scrolls
  /// to the bottom in the same turn when `sc` is true. The caller decides
  /// `sc` from `followsTail` after the report of the new height.
  action grow(h: int, why: Cause, sc: bool, hold: bool, reads: bool): bool = {
    val v1 = { ...vp, contentHeight: h }
    val r1 = heightReport(vp, h)
    val v2 = { ...v1, visibleBottom: bottomOf(v1) }
    val rs = if (sc and v2 != v1) r1.append({ prev: v1, cur: v2 }) else r1
    all {
      HEIGHTS.contains(h),
      change(if (sc) v2 else v1, rs, sc, why, wantsTail, hold, reads, onEntry),
    }
  }

  /// The feed's content changes (a line, a note, a card's text, state or
  /// activity), and its height becomes `h`. A following feed scrolls to the
  /// bottom, unless the user types. The change ends a hold of the interim
  /// line: the view no longer stays on a card that the user opened.
  action contentChange(h: int): bool = all {
    grow(h, ContentChange, scrollsOnContentChange(applyReports(followsTail, onEntry, heightReport(vp, h)), editing), false, false),
  }

  /// The interim line changes, and the height becomes `h`. A following feed
  /// scrolls to the bottom, unless the user types or the interim line is
  /// held.
  action interimChange(h: int): bool = all {
    grow(h, InterimChange,
      scrollsToBottom(applyReports(followsTail, onEntry, heightReport(vp, h)), editing, releasedBy(held, heightReport(vp, h))),
      held, reading),
  }

  /// The user opens or closes a card: the height becomes `h`, nothing scrolls,
  /// and the interim line is held until the next change of the content, or
  /// until the view is at the bottom again. A collapse at the bottom leaves
  /// the view at the bottom, so it holds nothing.
  action toggleCard(h: int): bool = {
    val v = { ...vp, contentHeight: h }
    all {
      HEIGHTS.contains(h),
      h != vp.contentHeight,
      change(v, List({ prev: vp, cur: v }), false, ToggleCard, wantsTail, true, true, onEntry),
    }
  }

  /// The layout changes with no change of content and no action of the user
  /// (a card that gets shorter, a correction of the lazy stack's height
  /// estimates): the height becomes `h`, and nothing scrolls.
  action layoutChange(h: int): bool = {
    val v = { ...vp, contentHeight: h }
    all {
      HEIGHTS.contains(h),
      h != vp.contentHeight,
      change(v, List({ prev: vp, cur: v }), false, LayoutChange, wantsTail, held, reading, onEntry),
    }
  }

  /// The lazy stack corrects its height to `h`, and the scroll view moves the
  /// visible bottom to `target` in the same report, with no action of the user
  /// (seen in the dev build after a new line, #176).
  action layoutShift(target: int, h: int): bool = {
    val v = { ...vp, visibleBottom: target, contentHeight: h }
    all {
      HEIGHTS.contains(h),
      h != vp.contentHeight,
      target != vp.visibleBottom,
      positions({ ...vp, contentHeight: h }).contains(target),
      change(v, List({ prev: vp, cur: v }), false, LayoutChange, wantsTail, held, reading, onEntry),
    }
  }

  /// The scroll view clamps a visible bottom past the end of the content.
  action clamp: bool = {
    val v = { ...vp, visibleBottom: bottomOf(vp) }
    all {
      vp.visibleBottom > bottomOf(vp),
      change(v, List({ prev: vp, cur: v }), false, Clamp, wantsTail, held, reading, onEntry),
    }
  }

  /// The window resizes: the top of the visible part stays, so the visible
  /// bottom moves with the container's height, inside the content. A move
  /// down to the bottom is a move down, as a scroll is.
  action resize(c: int): bool = {
    val top = vp.visibleBottom - vp.containerHeight
    val moved = top + c
    val end = if (vp.contentHeight > c) vp.contentHeight else c
    val bottom = if (moved > end) end else if (moved < c) c else moved
    val v = { visibleBottom: bottom, contentHeight: vp.contentHeight, containerHeight: c }
    val r = { prev: vp, cur: v }
    all {
      vp.visibleBottom <= bottomOf(vp),
      c != vp.containerHeight,
      change(v, List(r), false, Resize, wantsTail, held, reading, onEntry),
    }
  }

  /// A text field gets or loses the focus.
  action toggleEditing: bool = all {
    followsTail' = followsTail,
    onEntry' = onEntry,
    held' = held,
    vp' = vp,
    editing' = not(editing),
    reports' = List(),
    scrolled' = false,
    wasFollowing' = followsTail,
    cause' = EditToggle,
    wantsTail' = wantsTail,
    reading' = reading,
  }

  action step = {
    nondet h = HEIGHTS.oneOf()
    nondet c = CONTAINERS.oneOf()
    nondet target = positions(vp).oneOf()
    nondet entry = positions({ ...vp, contentHeight: h }).oneOf()
    any {
      userScroll(target),
      selectionScroll(target),
      scrollDownAndGrow(entry, h),
      scrollBegin,
      scrollEnd,
      jump(entry, h),
      contentChange(h),
      interimChange(h),
      toggleCard(h),
      layoutChange(h),
      layoutShift(entry, h),
      clamp,
      resize(c),
      toggleEditing,
    }
  }

  // ---------------------------------------------------------------- invariants

  /// The feed follows its tail exactly when the user wants it to.
  invariant followAgrees: bool = followsTail == wantsTail

  /// The interim line is held exactly while the user reads a card that they
  /// opened or closed.
  invariant holdAgrees: bool = held == reading

  /// A following feed is at the bottom after a change of its content,
  /// unless the user types.
  invariant contentChangeEndsAtBottom: bool =
    (cause == ContentChange and followsTail and not(editing)) implies vp.visibleBottom == bottomOf(vp)

  /// A following feed is at the bottom after a change of the interim line,
  /// unless the user types or reads a card that they opened or closed.
  invariant interimChangeEndsAtBottom: bool =
    (cause == InterimChange and followsTail and not(editing) and not(reading)) implies
      vp.visibleBottom == bottomOf(vp)

  /// A hold means that the view is away from the bottom: a report at the
  /// bottom ends it. So the order of a height report and `onChange` cannot
  /// change whether a held interim change scrolls, unless that report lands
  /// within the tolerance itself.
  invariant holdIsAwayFromBottom: bool = held implies not(isAtBottom(vp))

  /// A change of the interim line does not move a card that the user opened
  /// or closed.
  invariant interimLeavesOpenedCard: bool = (cause == InterimChange and reading) implies not(scrolled)

  /// A user scroll up always stops the follow, also within the tolerance.
  invariant scrollUpStops: bool = cause == UserUp implies not(followsTail)

  /// After a jump to an outline entry, also one on the last page, the feed does
  /// not follow, so the next line does not pull the view off the entry (#176).
  invariant jumpStaysOnEntry: bool = (cause == Jump and not(fits(vp))) implies not(followsTail)

  /// The feed does not follow while the user reads an entry of the outline: no
  /// resize and no layout change starts the follow (#176).
  invariant entryKeepsOff: bool = onEntry implies not(followsTail)

  /// A user scroll that ends within a few points of the bottom follows.
  invariant restAtBottomFollows: bool = (cause == ScrollEnd and restsAtBottom(vp) and not(onEntry)) implies followsTail

  /// A scroll up that ends further from the bottom, such as a wheel notch,
  /// keeps the follow off, also within the tolerance (#109).
  invariant restAwayKeepsOff: bool =
    (cause == ScrollEnd and not(wasFollowing) and not(restsAtBottom(vp))) implies not(followsTail)

  /// A feed whose content fits in the window follows.
  invariant fitFollows: bool = fits(vp) implies followsTail

  /// A change of the layout never stops the follow.
  invariant layoutKeepsFollow: bool =
    Set(LayoutChange, Clamp, ContentChange, InterimChange, ToggleCard).contains(cause) implies
      (followsTail == wantsTail)

  // ---------------------------------------------------------------- observations

  observation stoppedByScroll: bool = cause == UserUp and isAtBottom(vp)
  observation restartedByScroll: bool = cause == UserDown and followsTail
  observation restartedAtRest: bool = cause == ScrollEnd and not(wasFollowing) and followsTail
  observation restedAway: bool = cause == ScrollEnd and not(followsTail)
  observation scrolledToBottom: bool = cause == ContentChange and scrolled and reports.length() > 0
  observation interimScrolled: bool = cause == InterimChange and scrolled and reports.length() == 2
  observation interimHeldForCard: bool = cause == InterimChange and reading and wasFollowing and not(isAtBottom(vp))
  observation cardToggled: bool = cause == ToggleCard and followsTail
  observation noScrollWhileEditing: bool = cause == ContentChange and editing and not(scrolled) and wantsTail
  observation clamped: bool = cause == Clamp and followsTail
  observation shrankWhileFollowing: bool = cause == LayoutChange and followsTail and vp.visibleBottom > vp.contentHeight
  observation resizedToBottom: bool =
    cause == Resize and not(followsTail) and isAtBottom(vp) and reports.length() > 0
      and vp.visibleBottom > reports[0].prev.visibleBottom
  observation restartedBySelection: bool = cause == SelectionDown and not(wasFollowing) and followsTail
  observation endedAfterJump: bool = cause == ScrollEnd and onEntry and restsAtBottom(vp)
  observation restartedWithNewHeight: bool =
    cause == UserDown and not(wasFollowing) and followsTail and not(fits(vp)) and reports.length() > 0
      and reports[0].prev.contentHeight != vp.contentHeight
  observation grewWhileScrolledUp: bool = cause == ContentChange and not(followsTail) and isAtBottom(vp)
  observation jumpedAway: bool = cause == Jump and wasFollowing and not(followsTail) and not(isAtBottom(vp))
  observation jumpedWithNewHeight: bool =
    cause == Jump and not(followsTail) and reports.length() > 0 and reports[0].prev.contentHeight != vp.contentHeight
  observation jumpedInPlace: bool = cause == Jump and wasFollowing and not(followsTail) and reports.length() == 0
  observation jumpedToBottom: bool =
    cause == Jump and reports.length() > 0 and isAtBottom(vp) and not(followsTail)
      and vp.visibleBottom > reports[0].prev.visibleBottom
  observation jumpedInAFeedThatFits: bool = cause == Jump and fits(vp) and reports.length() == 0
  observation shiftedToBottom: bool =
    cause == LayoutChange and not(followsTail) and isAtBottom(vp) and reports.length() > 0
      and vp.visibleBottom > reports[0].prev.visibleBottom
  observation restartedByFit: bool = not(wasFollowing) and followsTail and fits(vp)
}

/// The instance that `quint run` and the replay use: the code's tolerance
/// (24 points), and small heights.
module TranscriptAutoScrollSmall {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    STOP_ON_JUMP = true,
    USE_ENTRY_HOLD = true,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).*
}

/// Counterexample demo: no clamp check in `movedAway` (#109).
module TranscriptAutoScrollNoClampCheck {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = false,
    STOP_ON_JUMP = true,
    USE_ENTRY_HOLD = true,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).*
}

/// Counterexample demo: a jump that does not stop the follow (#176).
module TranscriptAutoScrollNoJumpStop {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    STOP_ON_JUMP = false,
    USE_ENTRY_HOLD = true,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).*
}

/// Counterexample demo: a jump does not hold the follow off (#176).
module TranscriptAutoScrollNoEntryHold {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
    STOP_ON_JUMP = true,
    USE_ENTRY_HOLD = false,
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).*
}

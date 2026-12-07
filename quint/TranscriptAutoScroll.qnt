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
 * view is at the bottom again (#175).
 *
 * Source: App/Sources/Advisor/TranscriptAutoScroll.swift
 * (`TranscriptAutoScroll`, `TranscriptViewport`), and its calls in
 * TranscriptView.swift (`onScrollGeometryChange`, `onScrollPhaseChange`,
 * `onChange(of: feedContent)`, `onChange(of: interimText)`, `onToggleCard`).
 *
 * The code state is `followsTail` and `interimHeld` (`held`). The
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
 * Assumptions: SwiftUI reports each change of geometry alone. It can put two
 * changes in one report (a scroll step and a change of the content), which
 * the spec leaves out. The report of a new height comes before `onChange`
 * decides; the probe saw both orders (#175). The other order gives the same
 * decisions, except that a held view whose new height is within the
 * tolerance scrolls at the next change, not at this one
 * (`holdIsAwayFromBottom`). SwiftUI's scroll phase goes idle after a user
 * scroll, also after each wheel event, and not after `proxy.scrollTo` (seen
 * in the dev build, #175). An idle phase can also come with no move, so the
 * end of a scroll (`scrollEnd`) can happen at any time. A card toggle changes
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
    | Resize | EditToggle

  /// `followsTail`.
  var followsTail: bool
  /// `interimHeld`.
  var held: bool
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

  /// `viewportChanged(from:to:)`.
  pure def viewportChanged(follows: bool, r: Report): bool =
    if (fits(r.cur)) true
    else if (movedAway(r.cur, r.prev)) false
    else if (isAtBottom(r.cur) and r.cur.visibleBottom > r.prev.visibleBottom) true
    else follows

  /// `followsTail` after the reports, in order.
  pure def applyReports(follows: bool, rs: List[Report]): bool = rs.foldl(follows, viewportChanged)

  /// `interimHeld` after the reports, in order: `viewportChanged` ends the
  /// hold at a viewport within the tolerance of the bottom.
  pure def releasedBy(hold: bool, rs: List[Report]): bool = rs.foldl(hold, (h, r) => h and not(isAtBottom(r.cur)))

  /// `scrollEnded(at:)`.
  pure def scrollEnded(follows: bool, v: Viewport): bool = restsAtBottom(v) or follows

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
  action change(v: Viewport, rs: List[Report], sc: bool, why: Cause, wants: bool, hold: bool, reads: bool): bool = all {
    followsTail' = applyReports(followsTail, rs),
    held' = releasedBy(hold, rs),
    reading' = (reads and not(isAtBottom(v))),
    vp' = v,
    editing' = editing,
    reports' = rs,
    scrolled' = sc,
    wasFollowing' = followsTail,
    cause' = why,
    wantsTail' = (wants or fits(v)),
  }

  /// The user scrolls to `target`. A scroll starts inside the content: not while
  /// the visible bottom is past the end, before the scroll view clamps it.
  action userScroll(target: int): bool = {
    val v = { ...vp, visibleBottom: target }
    all {
      vp.visibleBottom <= bottomOf(vp),
      positions(vp).contains(target),
      target != vp.visibleBottom,
      if (target < vp.visibleBottom)
        change(v, List({ prev: vp, cur: v }), false, UserUp, false, held, reading)
      else
        change(v, List({ prev: vp, cur: v }), false, UserDown, if (isAtBottom(v)) true else wantsTail, held, reading),
    }
  }

  /// The user's scroll ends: the scroll phase goes idle. A scroll that ends
  /// within a few points of the bottom is at the bottom for the user; a wheel
  /// notch up is a scroll away from it.
  action scrollEnd: bool = all {
    followsTail' = scrollEnded(followsTail, vp),
    held' = held,
    vp' = vp,
    editing' = editing,
    reports' = List(),
    scrolled' = false,
    wasFollowing' = followsTail,
    cause' = ScrollEnd,
    wantsTail' = (wantsTail or restsAtBottom(vp)),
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
      change(if (sc) v2 else v1, rs, sc, why, wantsTail, hold, reads),
    }
  }

  /// The feed's content changes (a line, a note, a card's text, state or
  /// activity), and its height becomes `h`. A following feed scrolls to the
  /// bottom, unless the user types. The change ends a hold of the interim
  /// line: the view no longer stays on a card that the user opened.
  action contentChange(h: int): bool = all {
    grow(h, ContentChange, scrollsOnContentChange(applyReports(followsTail, heightReport(vp, h)), editing), false, false),
  }

  /// The interim line changes, and the height becomes `h`. A following feed
  /// scrolls to the bottom, unless the user types or the interim line is
  /// held.
  action interimChange(h: int): bool = all {
    grow(h, InterimChange,
      scrollsToBottom(applyReports(followsTail, heightReport(vp, h)), editing, releasedBy(held, heightReport(vp, h))),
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
      change(v, List({ prev: vp, cur: v }), false, ToggleCard, wantsTail, true, true),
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
      change(v, List({ prev: vp, cur: v }), false, LayoutChange, wantsTail, held, reading),
    }
  }

  /// The scroll view clamps a visible bottom past the end of the content.
  action clamp: bool = {
    val v = { ...vp, visibleBottom: bottomOf(vp) }
    all {
      vp.visibleBottom > bottomOf(vp),
      change(v, List({ prev: vp, cur: v }), false, Clamp, wantsTail, held, reading),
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
      change(v, List(r), false, Resize,
        if (isAtBottom(v) and v.visibleBottom > vp.visibleBottom) true else wantsTail, held, reading),
    }
  }

  /// A text field gets or loses the focus.
  action toggleEditing: bool = all {
    followsTail' = followsTail,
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
    any {
      userScroll(target),
      scrollEnd,
      contentChange(h),
      interimChange(h),
      toggleCard(h),
      layoutChange(h),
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

  /// A user scroll that ends within a few points of the bottom follows.
  invariant restAtBottomFollows: bool = (cause == ScrollEnd and restsAtBottom(vp)) implies followsTail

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
  observation resizedToBottom: bool = cause == Resize and followsTail and reports.length() > 0 and not(isAtBottom(reports[0].prev))
  observation grewWhileScrolledUp: bool = cause == ContentChange and not(followsTail) and isAtBottom(vp)
  observation restartedByFit: bool = not(wasFollowing) and followsTail and fits(vp)
}

/// The instance that `quint run` and the replay use: the code's tolerance
/// (24 points), and small heights.
module TranscriptAutoScrollSmall {
  import TranscriptAutoScroll(
    USE_CLAMP_CHECK = true,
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
    TOLERANCE = 24,
    REST_TOLERANCE = 8,
    CONTAINERS = Set(200, 300),
    HEIGHTS = Set(160, 240, 256, 320, 400),
    SCROLL_STEP = 8).*
}
